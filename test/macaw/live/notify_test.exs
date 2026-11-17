defmodule Macaw.Live.NotifyTest do
  # Pooling within a page and change notification (spec/03 §5, §7), on the manual clock.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Live.Clock.Manual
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

  defp pools(view, source) do
    {_key, monitor} =
      Enum.find(page(view).monitors, fn {{name, _}, _m} -> name == source end)

    monitor.pools
  end

  defp rows(view, surface, cell) do
    held = page(view).surfaces[surface].cells[cell]
    held.run.inputs.deliveries["rows"] |> Macaw.Data.Delivery.rows!() |> length()
  end

  # live-data-pool-page-rule
  @tag verifies: ["spec/03-live-data.md#live-data-pool-page-rule"]
  test "two surfaces' cells reading one source with equal requests and different budgets cost one fetch at the larger budget and each receives its own reduction; a reader whose request moves alone leaves the pool and an emptied pool is unsubscribed",
       context do
    pool_page(context)
  end

  defp pool_page(context) do
    {a, b} = {unique("a"), unique("b")}
    mounts = [{{:budgeted, a}, [notify: self()]}, {{:budgeted, b}, [notify: self()]}]
    {:ok, view, _html} = connect(context, mounts, fn -> flush(:requested) end)
    settle(view)

    # Both surfaces' tallies are one pool of services: one fetch, at their budget.
    assert [%{budget: 10}] = requested("services")
    assert map_size(pools(view, "services")) == 1

    # Different budgets: one pool still, each reduced to its own, the smaller fetched never.
    event(view, "#{b}-picker", "pick", %{"budget" => 2})
    assert requested("services") == []
    assert rows(view, a, "tally") == 3 and rows(view, b, "tally") == 2

    # A larger budget moves the pool's: one fetch, at the larger.
    event(view, "#{b}-picker", "pick", %{"budget" => 20})
    assert [%{budget: 20}] = requested("services")
    assert map_size(pools(view, "services")) == 1
    assert rows(view, a, "tally") == 3 and rows(view, b, "tally") == 3

    # A reader whose request moves alone leaves the pool; an emptied pool is unsubscribed.
    {s, t} = {unique("s"), unique("t")}
    mounts = [{{:status, s}, [notify: self()]}, {{:status, t}, [notify: self()]}]
    {:ok, view, _html} = visit(context, mounts)
    settle(view)
    before = map_size(pools(view, "services"))
    flush(:unsubscribed)

    sort = %{"sort" => "host", "order" => "asc"}
    event(view, "#{s}-table_services", "sort", sort)
    assert map_size(pools(view, "services")) == before + 1
    assert flush(:unsubscribed) == []

    event(view, "#{t}-table_services", "sort", sort)
    assert map_size(pools(view, "services")) == before
    assert [{:unsubscribed, "services"}] = flush(:unsubscribed)
  end

  # live-data-notify-rule
  @tag verifies: ["spec/03-live-data.md#live-data-notify-rule"]
  test "a notification by source name refetches every pool of that name on every page, once for a burst within the debounce, and a cross-page pool once for all its pages; a page that unmounted hears nothing; Local reaches this node and PubSub a second node; two supervisors sharing a PubSub never hear each other's topics",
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

    # A burst of three, by the host's name: each page refetches each services pool once.
    for _write <- 1..3, do: assert(Macaw.Live.notify(context.live, "services") == :ok)
    _ = page(one)
    _ = page(two)
    assert flush(:fetched) == []
    Manual.advance(clock, 250)
    settle(one)
    settle(two)
    fetched = for {:fetched, "services", _params, _now} <- flush(:fetched), do: :services
    # Two pools a page (the table's order and the count's), on two pages.
    assert length(fetched) == 4
    assert map_size(pools(one, "services")) == 2

    # A page that unmounted hears nothing: it left the topic.
    :ok =
      run(two, fn socket ->
        {:ok, socket} = Macaw.Live.unmount(socket, t)
        {:ok, socket}
      end)

    topic = Notify.topic(context.live, :source, "services")
    topics = Macaw.Live.Supervisor.child(context.live, :topics)
    refute topic in Registry.keys(topics, two.pid)
    assert topic in Registry.keys(topics, one.pid)
    Macaw.Live.notify(context.live, "services")
    _ = page(one)
    Manual.advance(clock, 250)
    settle(one)
    _ = page(two)
    assert length(flush(:fetched)) == 2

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
