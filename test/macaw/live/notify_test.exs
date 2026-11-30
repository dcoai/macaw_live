defmodule Macaw.Live.NotifyTest do
  # Pooling within a page and change notification (spec/03 §5, §7), on the manual clock.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Data.Clock.Manual
  alias Macaw.Live.Notify
  alias Macaw.Live.Test.Fixtures

  setup :start_live

  doctest Macaw.Live.Notify

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  defp mw(instance, name, value) do
    %{"mw" => JSON.encode!(%{"instance" => instance, "name" => name, "value" => value})}
  end

  defp event(view, instance, name, value) do
    render_hook(view, "mw-event", mw(instance, name, value))
    settle(view)
  end

  defp flush(tag) do
    receive do
      message when elem(message, 0) == tag -> [message | flush(tag)]
    after
      0 -> []
    end
  end

  defp requested(source), do: for({:requested, ^source, r} <- flush(:requested), do: r)

  # The managers the view's page reads of `source`.
  defp pools(view, source), do: managers(view, source)

  defp rows(view, surface, cell) do
    held = page(view).surfaces[surface].cells[cell]
    held.run.inputs.deliveries["rows"] |> delivered() |> Macaw.Data.Delivery.rows!() |> length()
  end

  # live-data-pool-page-rule
  @tag verifies: ["spec/03-live-data.md#live-data-pool-page-rule"]
  test "two surfaces' cells reading one source with different budgets subscribe to one manager, which reads it once, each reduced to its own; a reader whose request moves in what it finishes keeps its manager, one whose params move leaves it, and a manager left with no reader is unsubscribed after its linger",
       context do
    pool_page(context)
  end

  defp pool_page(context) do
    {a, b} = {unique("a"), unique("b")}
    mounts = [{{:budgeted, a}, [notify: self()]}, {{:budgeted, b}, [notify: self()]}]
    {:ok, view, _html} = connect(context, mounts, fn -> flush(:requested) end)
    settle(view)

    # Both surfaces' tallies subscribe to services' one manager, warmed by the socketless
    # render: nothing more is read.
    assert requested("services") == []
    assert length(pools(view, "services")) == 1

    # Different budgets: one manager still, each reduced to its own, nothing read.
    event(view, "#{b}-picker", "pick", %{"budget" => 2})
    assert requested("services") == []
    assert rows(view, a, "tally") == 3 and rows(view, b, "tally") == 2

    # A larger budget reads nothing either: the manager holds the window whole.
    event(view, "#{b}-picker", "pick", %{"budget" => 20})
    assert requested("services") == []
    assert length(pools(view, "services")) == 1
    assert rows(view, a, "tally") == 3 and rows(view, b, "tally") == 3

    # A reader whose request moves in its order keeps its manager: one for every reader.
    {s, t} = {unique("s"), unique("t")}
    mounts = [{{:status, s}, [notify: self()]}, {{:status, t}, [notify: self()]}]
    {:ok, view, _html} = visit(context, mounts)
    settle(view)
    assert length(pools(view, "services")) == 1
    flush(:unsubscribed)
    flush(:requested)

    sort = %{"sort" => "host", "order" => "asc"}
    event(view, "#{s}-table_services", "sort", sort)
    assert length(pools(view, "services")) == 1
    assert requested("services") == []

    # Readers whose params move leave their manager, which, left with none, lingers and
    # is unsubscribed.
    [{old, _info}] = pools(view, "metrics")
    event(view, "#{s}-label", "pick", %{"label" => "x", "agg" => "max"})
    event(view, "#{t}-label", "pick", %{"label" => "x", "agg" => "max"})
    assert [{new, _info}] = pools(view, "metrics")
    assert new != old
    assert flush(:unsubscribed) == []
    Manual.advance(context.clock, 5_000)
    until(fn -> not Process.alive?(old) end)
    assert [{:unsubscribed, "metrics"}] = flush(:unsubscribed)
  end

  # live-data-notify-rule
  @tag verifies: ["spec/03-live-data.md#live-data-notify-rule"]
  test "a notification by source name reaches every manager of that name, which reads it again once for a burst and tells every page reading it; a manager with no reader left is no reader of it; Local reaches this node and PubSub a second node; two supervisors sharing a PubSub never hear each other's topics",
       context do
    notify(context)
  end

  defp notify(context) do
    clock = context.clock
    {s, t} = {unique("s"), unique("t")}
    {:ok, one, _html} = visit(context, [{{:status, s}, [notify: self()]}])
    {:ok, two, _html} = visit(context, [{{:status, t}, [notify: self()]}])
    settle(one)
    settle(two)
    flush(:fetched)

    # A burst of three, by the host's name: services' one manager, shared by both pages
    # (one source, one viewer), reads it again once.
    [{manager, _info}] = pools(one, "services")
    assert [{^manager, _info}] = pools(two, "services")

    # The burst in its mailbox at once: a notice after its read has begun is read again
    # (spec/03 §7), since the read may predate its write.
    :ok = :sys.suspend(manager, :infinity)
    for _write <- 1..3, do: assert(Macaw.Live.notify(context.live, "services") == :ok)
    :ok = :sys.resume(manager, :infinity)
    {:ok, _info} = Macaw.Data.Manager.info(manager, :infinity)
    settle(one)
    settle(two)
    fetched = for {:fetched, "services", _params, _now} <- flush(:fetched), do: :services
    assert length(fetched) == 1

    # Managers hear the topic, pages don't; a manager of a page that unmounted lingers,
    # and still reads for the page that reads it.
    :ok =
      run(two, fn socket ->
        {:ok, socket} = Macaw.Live.unmount(socket, t)
        {:ok, socket}
      end)

    topic = Notify.topic(context.live, :source, "services")
    topics = Macaw.Live.Supervisor.child(context.live, :topics)
    refute topic in Registry.keys(topics, two.pid)
    refute topic in Registry.keys(topics, one.pid)
    assert topic in Registry.keys(topics, manager)
    Macaw.Live.notify(context.live, "services")
    {:ok, _info} = Macaw.Data.Manager.info(manager, :infinity)
    settle(one)
    Manual.advance(clock, 250)
    settle(one)
    assert length(flush(:fetched)) == 1

    # Local reaches this node's subscribers.
    assert Notify.subscribe(context.live, "macaw:test:local") == :ok
    assert Notify.subscribe(context.live, "macaw:test:local") == :ok
    assert Notify.broadcast(context.live, "macaw:test:local", :hello) == :ok
    assert_received :hello
    refute_received :hello
    assert Notify.unsubscribe(context.live, "macaw:test:local") == :ok
    Notify.broadcast(context.live, "macaw:test:local", :again)
    refute_received :again

    # Faults by key.
    assert Macaw.Live.notify(Nope.Live, "services") ==
             {:error, [{[:live], {:not_running, Nope.Live}}]}

    assert Macaw.Live.notify(context.live, :services) == {:error, [{[:name], {:type, :string}}]}
    _ = Fixtures
  end
end
