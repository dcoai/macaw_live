defmodule Macaw.Live.PoolTest do
  # Sources shared across pages through their managers (spec/03 §6), on the manual clock: a
  # manager's linger is a timer a test fires by advancing it, and every wait is a round
  # trip, never a sleep.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Data.{Delivery, Event}
  alias Macaw.Live.Clock.Manual
  alias Macaw.Live.{Manager, Page}

  setup :start_live

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  defp flush(tag) do
    receive do
      message when elem(message, 0) == tag -> [message | flush(tag)]
    after
      0 -> []
    end
  end

  defp apply_event(view, surface, value) do
    {:ok, event} =
      Event.new(
        name: "pick",
        instance: "#{surface}-picker",
        value: value,
        initiator: :system,
        time: Macaw.Live.Test.Fixtures.now()
      )

    :ok =
      run(view, fn socket ->
        {:ok, socket} = Macaw.Live.apply(socket, surface, event)
        {:ok, socket}
      end)
  end

  defp unmount(view, surface) do
    :ok =
      run(view, fn socket ->
        {:ok, socket} = Macaw.Live.unmount(socket, surface)
        {:ok, socket}
      end)
  end

  # The rows a cell's slot is handed, as the page holds them.
  defp rows(view, surface, cell) do
    ask(view, fn socket ->
      page = Page.get(socket)
      entry = Macaw.Live.Data.entry(page, page.surfaces[surface], cell)

      case entry.deliveries["rows"] do
        nil -> nil
        delivery -> length(Delivery.rows!(delivered(delivery)))
      end
    end)
  end

  # The one manager the view's page reads of `source`, its pid; `nil` while the page still
  # names one that has ended (a crashed manager, its `:DOWN` not yet taken).
  defp manager(view, source) do
    case managers(view, source) do
      [{pid, _info}] -> pid
      _ended -> nil
    end
  end

  defp requested(name) do
    for {:requested, ^name, request} <- flush(:requested), do: request
  end

  # test: live-data-pool-pages-rule
  @tag verifies: ["spec/03-live-data.md#live-data-pool-pages-rule"]
  test "two pages reading one viewer-independent source subscribe to one manager, which reads it once with the anonymous viewer, each page reducing its own window to its own budget; a viewer-dependent source has a manager per viewer; sliding windows at different nows share one manager; a crashed manager is subscribed again; it lingers after the last reader leaves and then unsubscribes",
       context do
    # Its body is a function of its own: a fun in a test this long names an atom too long.
    pool_pages(context)
  end

  defp pool_pages(context) do
    s = unique("p")
    {:ok, a, _html} = visit(context, [{{:independent, s}, [notify: self(), viewer: "alice"]}])
    {:ok, b, _html} = visit(context, [{{:independent, s}, [notify: self(), viewer: "bob"]}])
    settle(a)
    settle(b)

    # Page b reads at a larger budget: one manager for both, each reduced to its own, and
    # nothing read for the budget.
    flush(:requested)
    apply_event(b, s, %{"budget" => 3})
    until(fn -> rows(a, s, "tally") == 2 and rows(b, s, "tally") == 3 end)
    shared = manager(a, "shared")
    assert manager(b, "shared") == shared
    {:ok, info} = Manager.info(shared, :infinity)
    assert map_size(info.readers) == 2
    assert requested("shared") == []

    # A change of the shared source costs one read for both pages, with the anonymous
    # viewer and no budget; each page reduces it to its own.
    # Waited on through the managers' turns, never a receive's 100 ms (macaw_live#48).
    :ok = Macaw.Live.notify(context.live, "shared")
    settle(a)
    settle(b)
    assert [%{viewer: nil, budget: nil}] = requested("shared")
    assert rows(a, s, "tally") == 2 and rows(b, s, "tally") == 3

    # A viewer-dependent source has a manager per viewer, each reading with its own.
    assert manager(a, "services") != manager(b, "services")
    :ok = Macaw.Live.notify(context.live, "services")
    clock = context.clock
    settle(a)
    settle(b)
    viewers = "services" |> requested() |> Enum.map(& &1.viewer) |> Enum.sort()
    assert viewers == ["alice", "bob"]

    # Sliding windows at different nows share one manager: its key holds no window.
    apply_event(a, s, %{"window" => %{last: 60}, "budget" => 2})
    Manual.advance(clock, 400)
    apply_event(b, s, %{"window" => %{last: 60}, "budget" => 3})
    settle(a)
    settle(b)
    assert manager(a, "shared") == manager(b, "shared")
    until(fn -> rows(a, s, "tally") == 2 and rows(b, s, "tally") == 3 end)

    # A crashed manager is restarted by Owners and subscribed again; its readers'
    # deliveries come back.
    crashed = manager(a, "shared")
    ref = Process.monitor(crashed)
    Process.exit(crashed, :kill)
    assert_receive {:DOWN, ^ref, :process, _pid, :killed}

    until(fn ->
      manager(a, "shared") not in [nil, crashed] and manager(b, "shared") not in [nil, crashed]
    end)

    restarted = manager(a, "shared")
    assert Process.alive?(restarted) and manager(b, "shared") == restarted
    settle(a)
    settle(b)
    assert rows(a, s, "tally") == 2 and rows(b, s, "tally") == 3

    # The manager lingers 5,000 ms after its last reader leaves, then stops and
    # unsubscribes.
    flush(:unsubscribed)
    watch = Process.monitor(restarted)
    for view <- [a, b], do: unmount(view, s)

    until(fn ->
      match?({:ok, %{readers: r}} when r == %{}, Manager.info(restarted, :infinity))
    end)

    Manual.advance(clock, 4_999)
    assert {:ok, _info} = Manager.info(restarted, :infinity)
    Manual.advance(clock, 1)
    assert_receive {:DOWN, ^watch, :process, ^restarted, :normal}
    assert_receive {:unsubscribed, "shared"}
  end

  test "a reader its page leaves at unmount leaves its manager, the page watching it no more",
       context do
    s = unique("u")
    {:ok, view, _html} = visit(context, [{{:independent, s}, [notify: self()]}])
    settle(view)
    pid = manager(view, "shared")

    unmount(view, s)
    assert page(view).sources == %{} and page(view).readers == %{}
    until(fn -> match?({:ok, %{readers: r}} when r == %{}, Manager.info(pid, :infinity)) end)
    assert render(view) =~ "<main>"
  end
end
