defmodule Macaw.Live.TicksTest do
  # Ticks and server work (spec/02 §2.1, §8), on the manual clock: a tick is a timer a test
  # fires by advancing it, never a sleep.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Live.Clock.Manual
  alias Macaw.Live.Test.{Fixtures, Reports, Rows}

  setup :start_live

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  defp mw(instance, name, value) do
    %{"mw" => JSON.encode!(%{"instance" => instance, "name" => name, "value" => value})}
  end

  defp now_ms(context), do: Macaw.Live.Clock.monotonic_ms({Manual, context.clock})

  # The delay of the instance's armed tick from the clock's present, or nil for none.
  defp tick_in(context, instance) do
    case for {due, _pid, {:macaw_live, :tick, ^instance, _}} <- Manual.pending(context.clock),
             do: due do
      [due] -> due - now_ms(context)
      [] -> nil
    end
  end

  defp advance(view, context, ms) do
    Manual.advance(context.clock, ms)
    settle(view)
  end

  defp put_rows(view, s, source, rows) do
    sources = Map.put(Fixtures.sources(), source, {%Rows{rows: rows, name: source}, nil})

    :ok =
      run(view, fn socket ->
        {:ok, socket} = Macaw.Live.put_sources(socket, s, sources)
        {:ok, socket}
      end)
  end

  # live-cells-ticks-rule
  @tag verifies: ["spec/02-contained-cells.md#live-cells-ticks-rule"]
  test "a test value declaring a 50 ms interval is ticked at 50 ms steps of the manual clock with the page's ms, stops when it answers nil and starts again after a delivery; an interval under 16 ms ticks at 16; a value slower than its interval gets one pending tick, never a queue; a component without the callbacks is never ticked; a socketless render never ticks",
       context do
    ticks(context)
  end

  defp ticks(context) do
    s = unique("t")
    ticker = "#{s}-ticker"

    # A socketless render never ticks: the value its transitions reached.
    assert static(context, [{{:ticking, s}, []}]) =~ ~s(id="#{ticker}"><p>0 ticks</p>)

    {:ok, view, _html} = visit(context, [{{:ticking, s}, []}])
    settle(view)
    assert tick_in(context, ticker) == 50

    # Ticked at 50 ms steps with the page's ms, three times, then it answers nil.
    for _step <- 1..3, do: advance(view, context, 50)
    value = cell(view, ticker).assigns.value
    assert value.ticks == [50, 100, 150]
    assert tick_in(context, ticker) == nil
    assert render(view) =~ "<p>3 ticks</p>"

    # Each batch gives the value the page's ms as its clock first.
    assert value.clock == 150

    # Nothing more is ticked while it wants none; a delivery starts it again.
    advance(view, context, 500)
    assert cell(view, ticker).assigns.value.ticks == [50, 100, 150]
    put_rows(view, s, "services", Rows.rows(5))
    settle(view)
    assert tick_in(context, ticker) == 50
    advance(view, context, 50)
    assert List.last(cell(view, ticker).assigns.value.ticks) == now_ms(context)

    # An interval under 16 ms ticks at 16.
    render_hook(view, "mw-event", mw("#{s}-picker", "pick", %{"interval" => 5}))
    settle(view)
    assert tick_in(context, ticker) == 16

    # A component without the callbacks is never ticked, its answers carry no interval.
    assert tick_in(context, "#{s}-tally") == nil
    refute Map.has_key?(cell(view, "#{s}-tally").assigns.value, :ticks)

    slower(context)
  end

  # A value slower than its interval: while a batch is in flight its due tick waits as
  # one pending tick, never a queue.
  defp slower(context) do
    s = unique("w")
    ticker = "#{s}-ticker"
    {:ok, view, _html} = visit(context, [{{:ticking, s}, []}])
    settle(view)
    assert tick_in(context, ticker) == 50
    due = now_ms(context) + 50

    # A delivery held in the cell past several of the value's intervals.
    keeper = Reports.gatekeeper(ticker)
    put_rows(view, s, "services", Rows.rows(6))
    settle_turns(view)
    assert_receive {:waiting, ^ticker, cell}, 5_000

    for _interval <- 1..5, do: Manual.advance(context.clock, 50)
    _ = :sys.get_state(view.pid)
    held = cell(view, ticker)
    assert held.run.inflight == 2
    assert held.pending.tick == due
    assert tick_in(context, ticker) == nil

    # Released: the one pending tick rides the next batch, then the pace resumes.
    Reports.ungate(keeper)
    send(cell, :go)
    settle(view)
    value = cell(view, ticker).assigns.value
    assert value.ticks == [due]
    assert Enum.count(value.log, &match?({:tick, _}, &1)) == 1
    assert tick_in(context, ticker) == 50
  end

  @tag verifies: ["spec/02-contained-cells.md#live-cells-ticks-rule"]
  test "a request reaches the value after the batch's other inputs and before its tick, and its answer is pushed to the hook as mw:answer",
       context do
    requests(context)
  end

  defp requests(context) do
    s = unique("q")
    ticker = "#{s}-ticker"
    {:ok, view, _html} = visit(context, [{{:ticking, s}, []}])
    settle(view)

    :ok =
      run(view, fn socket ->
        {:ok, Macaw.Live.Page.request(socket, ticker, "echo", %{"key" => "ArrowLeft"})}
      end)

    settle(view)
    assert_push_event(view, "mw:answer", %{instance: ^ticker, name: "echo", answer: answer})
    assert answer == %{"payload" => %{"key" => "ArrowLeft"}, "ticks" => 0}
    assert List.last(cell(view, ticker).assigns.value.log) == :echo

    # A request and a tick waiting for one batch: the request first, after the delivery.
    keeper = Reports.gatekeeper(ticker)
    put_rows(view, s, "services", Rows.rows(6))
    settle_turns(view)
    assert_receive {:waiting, ^ticker, cell}, 5_000
    Manual.advance(context.clock, 50)

    :ok =
      run(view, fn socket ->
        {:ok, Macaw.Live.Page.request(socket, ticker, "echo", 1)}
      end)

    Reports.ungate(keeper)
    send(cell, :go)
    settle(view)
    log = cell(view, ticker).assigns.value.log
    assert Enum.take(log, -3) |> Enum.map(&elem_or/1) == [:delivery, :echo, :tick]

    # A pure cell takes no request.
    :ok =
      run(view, fn socket -> {:ok, Macaw.Live.Page.request(socket, "#{s}-picker", "echo", 1)} end)

    settle(view)
  end

  defp elem_or({kind, _ms}), do: kind
  defp elem_or(kind), do: kind

  # live-cells-work-rule
  @tag verifies: ["spec/02-contained-cells.md#live-cells-work-rule"]
  test "a test component whose transition takes many reductions computes in its cell while the page answers an event on another cell; a warm value carries its state across deliveries; a cell's transitions never run in the page's process",
       context do
    work(context)
  end

  defp work(context) do
    s = unique("k")
    warm = "#{s}-warm"
    {:ok, view, _html} = visit(context, [{{:warm, s}, []}])
    settle(view)
    first = cell(view, warm)
    assert first.assigns.value.layouts == 1
    cell_pid = first.pid
    Reports.listen(warm)
    keeper = Reports.gatekeeper(warm)

    # A new delivery's layout runs in the cell, held there, while the page answers.
    put_rows(
      view,
      s,
      "services",
      Fixtures.rows() ++ [%{"t" => Fixtures.now(), "v" => 9.0, "host" => "d"}]
    )

    settle_turns(view)
    assert_receive {:transitioned, ^warm, :delivery, ^cell_pid}, 5_000
    assert_receive {:waiting, ^warm, ^cell_pid}, 5_000
    refute cell_pid == view.pid

    render_hook(view, "mw-event", mw("#{s}-picker", "pick", %{"label" => "Answered"}))
    _ = :sys.get_state(view.pid)
    assert render(view) =~ "<p>Answered</p>"

    {:reductions, before} = Process.info(cell_pid, :reductions)
    Reports.ungate(keeper)
    send(cell_pid, :go)
    settle(view)
    {:reductions, later} = Process.info(cell_pid, :reductions)
    assert later - before > 100_000

    # The warm value carried its positions: each row moved on from where it settled, a
    # new row from nothing.
    value = cell(view, warm).assigns.value
    assert value.layouts == 2
    settle = fn start, v -> Enum.reduce(1..3, start, fn _step, p -> p + (v - p) / 2 end) end

    for row <- Fixtures.rows() do
      carried = settle.(first.assigns.value.positions[row["host"]], row["v"])
      assert value.positions[row["host"]] == carried
      refute carried == settle.(0.0, row["v"])
    end

    assert value.positions["d"] == settle.(0.0, 9.0)
    assert render(view) =~ "<p>4 placed</p>"
  end
end
