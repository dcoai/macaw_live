defmodule Macaw.Live.DataTest do
  # A connected page's live data (spec/03 §1, §2, §2.1): its readers from readers/2, one
  # monitor per source, and the turns that tick them off the page's process, all on the
  # manual clock: a first wait, a turn's timeout and a poll are timers a test fires by
  # advancing it, never a sleep.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host
  import ExUnit.CaptureLog

  alias Macaw.Data.Monitor
  alias Macaw.Live.{Data, Page}
  alias Macaw.Live.Clock.Manual
  alias Macaw.Live.Test.{Fixtures, Gate, Rows}
  alias Macaw.Surface

  setup :start_live

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  defp mw(instance, name, value) do
    %{"mw" => JSON.encode!(%{"instance" => instance, "name" => name, "value" => value})}
  end

  defp event(view, instance, name, value) do
    render_hook(view, "mw-event", mw(instance, name, value))
    _ = :sys.get_state(view.pid)
    :ok
  end

  # Every message of `pattern`'s shape now in the mailbox, taken.
  defp flush(tag) do
    receive do
      message when elem(message, 0) == tag -> [message | flush(tag)]
    after
      0 -> []
    end
  end

  # What each source was asked, as fetch/2 asks it at the page's state and now.
  defp socketless_requests(held, now) do
    sources = Fixtures.sources(notify: self())
    env = Page.fetch_env(Keyword.put(held.env, :sources, sources), held.state, now)
    _ = Surface.fetch(held.validated, env)
    flush(:requested) |> Enum.map(&elem(&1, 2)) |> Enum.sort()
  end

  # Each fetched reader asked of its monitor as readers/2 builds it; a state reader and an
  # invalid one asked of none.
  defp assert_readers(page, held) do
    {:ok, readers} =
      Surface.readers(held.validated, Page.fetch_env(held.env, held.state, page.now))

    assert Enum.flat_map(held.order, &Map.get(held.readers, &1, [])) == readers

    for reader <- readers do
      name = Data.reader_name(held, reader)

      case reader.reader do
        {kind, _source, request} when kind in [:source, :derived] ->
          monitor = Map.fetch!(page.monitors, Data.key_of(held, reader))
          assert monitor.readers[name].ask == Data.ask(request)

        _state_or_invalid ->
          refute Enum.any?(page.monitors, fn {_key, m} -> Map.has_key?(m.readers, name) end)
      end
    end
  end

  # live-data-readers-rule
  @tag verifies: ["spec/03-live-data.md#live-data-readers-rule"]
  test "for every fixture surface, state and size, the readers' requests equal the requests fetch/2 sends, bound values resolved, orders resolved and budgets clamped; a state-bound slot is never fetched; an invalid reader is drawn invalid and asks nothing",
       context do
    readers(context)
  end

  defp readers(context) do
    for fixture <- [:status, :contained, :budgeted, :stated], width <- [480, 1200, 2400] do
      s = unique("r")
      mounts = [{{fixture, s}, [notify: self(), width: width]}]
      {:ok, view, _html} = connect(context, mounts, fn -> flush(:requested) end)
      settle(view)
      page = page(view)
      held = page.surfaces[s]
      live = flush(:requested) |> Enum.map(&elem(&1, 2)) |> Enum.sort()
      assert live == socketless_requests(held, page.now)
      assert_readers(page, held)
    end

    # A state moved: the requests it moves are asked again, and equal fetch/2's at it.
    s = unique("r")
    {:ok, view, _html} = visit(context, [{{:status, s}, [notify: self(), ceiling: 2]}])
    settle(view)
    flush(:requested)
    event(view, "#{s}-label", "pick", %{"label" => "moved", "agg" => "max"})
    settle(view)
    page = page(view)
    held = page.surfaces[s]
    assert_readers(page, held)
    [request] = flush(:requested) |> Enum.map(&elem(&1, 2))
    assert request.params == %{"agg" => "max"} and request.budget == 2

    # A budget past the ceiling is clamped, and its delivery says the runtime reduced it.
    s = unique("r")
    {:ok, view, _html} = visit(context, [{{:budgeted, s}, [ceiling: 2]}])
    settle(view)
    held = page(view).surfaces[s]
    assert [%{clamped: true, reader: {:source, "services", %{budget: 2}}}] = held.readers["tally"]
    delivery = held.cells["tally"].run.inputs.deliveries["rows"]
    assert delivery.served.reduced_by == :runtime

    # A slot bound to a state is delivered from it, never fetched.
    s = unique("r")
    {:ok, view, _html} = visit(context, [{{:stated, s}, [notify: self()]}])
    settle(view)
    flush(:requested)
    event(view, "#{s}-picker", "pick", %{"label" => "Moved"})
    settle(view)
    assert flush(:requested) == []
    stated = page(view).surfaces[s].cells["stated"]
    assert Macaw.Data.Delivery.rows!(stated.assigns.deliveries["rows"]) == [%{"label" => "Moved"}]

    # A budget the component refuses: the reader is invalid, drawn so, and asks nothing.
    s = unique("r")
    {:ok, view, _html} = visit(context, [{{:budgeted, s}, [notify: self()]}])
    settle(view)
    flush(:requested)
    event(view, "#{s}-picker", "pick", %{"budget" => 0})
    settle(view)
    page = page(view)
    held = page.surfaces[s]
    assert [%{reader: {:invalid, _faults}}] = held.readers["tally"]
    assert held.cells["tally"].run.inputs.assigns.drawn == :invalid
    assert flush(:requested) == []
    assert_readers(page, held)
  end

  # live-data-monitor-rule
  @tag verifies: ["spec/03-live-data.md#live-data-monitor-rule"]
  test "a page with two sources holds two monitors, each subscribed by the page; a source that hangs leaves the other source's readers delivered; a monitor with nothing due is not ticked; a polled source is ticked every tick: on the manual clock and a pushing one only on pushes and moves",
       context do
    monitors(context)
  end

  defp monitors(context) do
    clock = context.clock
    {:ok, gate} = Gate.start_link(self(), advance: {clock, 1_000})
    s = unique("m")
    # A data pulse at once (spec/03 §3's debounce is the pulses' to test).
    mounts = [{{:status, s}, [notify: self(), gate: gate, debounce: 0]}]
    {:ok, view, html} = connect(context, mounts, fn -> Gate.hold(gate) end)

    # Two sources, two monitors, each subscribed by the page's process.
    page = page(view)
    assert map_size(page.monitors) == 2
    pid = view.pid
    assert_received {:subscribed, "services", ^pid, _ref}
    assert_received {:subscribed, "metrics", ^pid, _ref}

    # Metrics hangs past the first wait: the services readers are delivered, the metrics
    # one loading.
    assert_received {:held, "metrics"}
    assert html =~ "Loading"
    until(view, fn page -> page.surfaces[s].cells["count_services"].assigns.drawn == :live end)
    assert render(view) =~ "Services: 3 rows"
    assert page(view).surfaces[s].cells["count_metrics"].assigns.drawn == :loading
    Gate.release(gate)
    settle(view)
    assert render(view) =~ "Metrics: 4 rows"

    # Pushing sources with nothing due: ten minutes of the clock tick nothing.
    flush(:fetched)
    Manual.advance(clock, 600_000)
    _ = page(view)
    assert flush(:fetched) == []
    refute Enum.any?(Manual.pending(clock), &match?({_, ^pid, {:macaw_live, :due, _, _}}, &1))

    # A move asks the pushing source again; a push ticks its monitor.
    event(view, "#{s}-label", "pick", %{"label" => "x", "agg" => "max"})
    settle(view)
    assert [{:fetched, "metrics", %{"agg" => "max"}, _now}] = flush(:fetched)

    {_key, monitor} = Enum.find(page(view).monitors, fn {{name, _}, _m} -> name == "services" end)
    # The count's pool: its request has no order, the table's sorts.
    {ref, _pool} = Enum.find(monitor.refs, fn {_ref, {_source, ask}} -> ask.order == [] end)
    rows = [%{"t" => Fixtures.now(), "v" => 9.0, "host" => "d"}]

    {:ok, increment} =
      Macaw.Data.Delivery.new(rows,
        types: %{"t" => :time, "v" => :number, "host" => :category}
      )

    send(pid, Macaw.Data.Source.Push.increment_message(ref, 1, increment))
    settle(view)
    assert render(view) =~ "Services: 4 rows"
    assert flush(:fetched) == []

    # A polled source is ticked every `tick:` on the manual clock, and only then.
    s = unique("m")

    {:ok, view, _html} =
      visit(context, [{{:status, s}, [notify: self(), push: false, debounce: 0]}])

    settle(view)
    flush(:fetched)

    for _poll <- 1..3 do
      Manual.advance(clock, 999)
      _ = page(view)
      assert flush(:fetched) == []
      Manual.advance(clock, 1)
      settle(view)
      # Each pool once: the table's sorted request and the count's of services, and metrics.
      assert length(flush(:fetched)) == 3
    end
  end

  # live-data-turns-rule
  @tag verifies: ["spec/03-live-data.md#live-data-turns-rule"]
  test "while a turn ticks a 50,000-row source the page answers an event and info/1 at once; pushes, asks and budgets made during the turn are applied in order to the monitor it answers, and a tick asked meanwhile runs once after it; a turn past timeout is killed, its readers without a delivery drawn loading, and the next due tick runs; a crashing turn leaves the page running; the copy in and out is independent of the rows held",
       context do
    turns(context)
  end

  defp turns(context) do
    clock = context.clock
    s = unique("t")
    {:ok, gate} = Gate.start_link(self())

    {:ok, view, _html} =
      visit(context, [
        {{:status, s}, [notify: self(), gate: gate, metrics: 50_000, debounce: 0]}
      ])

    settle(view)
    assert render(view) =~ "Metrics: 1000 rows"
    pid = view.pid
    assert_received {:subscribed, "metrics", ^pid, ref}
    flush(:fetched)

    # A turn held on the 50,000-row source: the page answers an event and info/1 at once.
    Gate.hold(gate)
    event(view, "#{s}-label", "pick", %{"label" => "one", "agg" => "max"})
    assert_receive {:held, "metrics"}
    event(view, "#{s}-label", "pick", %{"label" => "two", "agg" => "mean"})
    assert render(view) =~ "<p>two</p>"

    assert %{turn: %{running: %{"metrics" => %{again: true}}}} =
             Macaw.Live.info(page_socket(view))

    # A push, then two more asks, while it runs: kept in order for the monitor it answers.
    {:ok, increment} =
      Macaw.Data.Delivery.new([%{"t" => Fixtures.now(), "v" => 0.5, "host" => "z"}],
        types: %{"t" => :time, "v" => :number, "host" => :category}
      )

    send(pid, Macaw.Data.Source.Push.increment_message(ref, 1, increment))
    event(view, "#{s}-label", "pick", %{"label" => "three", "agg" => "max"})
    [turn] = Map.values(page(view).turn)
    assert length(turn.edits) == 3

    Gate.release(gate)
    settle(view)
    # The held tick, then the one asked meanwhile, once.
    assert [
             {:fetched, "metrics", %{"agg" => "max"}, _},
             {:fetched, "metrics", %{"agg" => "max"}, _}
           ] =
             flush(:fetched)

    page = page(view)
    {_key, monitor} = Enum.find(page.monitors, fn {{name, _}, _m} -> name == "metrics" end)
    assert monitor.readers["#{s}-count_metrics/rows"].ask.params == %{"agg" => "max"}
    assert render(view) =~ "<p>three</p>"

    # A turn past its timeout is killed; its reader without a delivery stays loading, and
    # the next due tick runs.
    {:ok, gate} = Gate.start_link(self(), advance: {clock, 1_000})
    s = unique("t")

    mounts = [{{:status, s}, [gate: gate, debounce: 0]}]
    {:ok, view, _html} = connect(context, mounts, fn -> Gate.hold(gate) end)

    assert_received {:held, "metrics"}
    assert page(view).surfaces[s].cells["count_metrics"].assigns.drawn == :loading
    Manual.advance(clock, 4_000)
    page = page(view)
    refute Enum.any?(page.turn, fn {{name, _}, _turn} -> name == "metrics" end)
    assert page.surfaces[s].cells["count_metrics"].assigns.drawn == :loading
    Manual.advance(clock, 1_000)
    assert_receive {:held, "metrics"}
    Gate.release(gate)
    settle(view)
    assert render(view) =~ "Metrics: 4 rows"

    # A turn whose work crashes leaves the page running and its monitor as it was.
    capture_log(fn ->
      s = unique("t")
      {:ok, view, html} = visit(context, [{{:status, s}, [fail: :raise]}])
      settle(view)
      assert Process.alive?(view.pid)
      assert html =~ "Services: 3 rows"
      assert page(view).surfaces[s].cells["count_metrics"].assigns.drawn == :loading
    end)

    # The copies into and out of a turn cost the monitor's structure, never its rows: its
    # chunks' references, held in its holding, its finished answer and its reductions.
    # Measured 2026-11-17: 2,532 words for 500 rows, 8,217 for 50,000 (seven chunks of 191).
    {small, _} = ticked(500)
    {large, chunks} = ticked(50_000)
    assert large <= 1.1 * (small + chunks)
  end

  defp page_socket(view), do: ask(view, & &1)

  @tag verifies: ["spec/03-live-data.md#live-data-turns-rule"]
  test "the turn's replay model holds over every ordering, and breaks when the kept edits are dropped or a killed turn's answer is left in the mailbox" do
    assert Macaw.Live.Test.Model.assert_holds(Macaw.Live.Specs.Turn).status == :ok

    dropped = Macaw.Live.Test.Model.check(Macaw.Live.Specs.Turn, %{constants: %{replay: false}})
    assert dropped.status == :violation
    assert ExTLA.Trace.format(dropped.violation) =~ "every_edit_held"

    left = Macaw.Live.Test.Model.check(Macaw.Live.Specs.Turn, %{constants: %{flush: false}})
    assert left.status == :violation
    assert ExTLA.Trace.format(left.violation) =~ "never_stale"
  end

  # Round trips to the view until `ok?` holds of its page, never a sleep.
  defp until(view, ok?, n \\ 100_000) do
    cond do
      ok?.(page(view)) -> :ok
      n == 0 -> flunk("never held")
      true -> until(view, ok?, n - 1)
    end
  end

  # A monitor over a source of `n` packed rows ticked: its flat size, the words a turn
  # copies each way, and the words its extra chunks' references add.
  defp ticked(n) do
    source = Macaw.Live.Test.Board.new(n)

    {:ok, monitor} =
      Monitor.new(%{"board" => {source, nil}}, %{
        "r" => [source: "board", ask: [budget: 1_000]]
      })

    {:ok, monitor} = Monitor.tick(monitor, now: 0, at: Fixtures.now())
    [pool] = Map.values(monitor.pools)
    table = Macaw.Data.Source.Push.held(pool.push).rows
    chunks = Macaw.Data.Table.chunks(table)
    extra = (length(chunks) - 1) * :erts_debug.flat_size(hd(chunks)) * 5
    {:erts_debug.flat_size(monitor), extra}
  end

  doctest Macaw.Live.Data

  test "a reader's ask is its request's fields but now and subscription" do
    request = Macaw.Data.Source.Request.new!(params: %{"a" => 1}, budget: 5, now: Fixtures.now())
    ask = Data.ask(request)
    refute Map.has_key?(ask, :now) or Map.has_key?(ask, :subscription)
    assert ask.budget == 5 and ask.params == %{"a" => 1}
    _ = Rows
  end
end
