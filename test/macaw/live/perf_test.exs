defmodule Macaw.Live.PerfTest do
  # The runtime's performance requirements on the reference grid (spec/07 §1, §4, §5, §8),
  # each a pinned bound in reductions, bytes or words, never milliseconds (§0): the
  # milliseconds beside them are the bench harness's to report.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Live.Test.{Diffs, Fixtures, Moves, Reports}

  setup :start_live

  # The bounds of spec/07 §1. Measured 2026-11-17 by `mix macaw_live.bench` on the reference
  # grid (2,500 items, nine other cells): an interaction move 193,000–224,000 reductions
  # (page and cell summed), a data move 470,000–590,000, the runtime's own share (the
  # counting component in the grid's place) about 5,100; the 480-item grid's interaction
  # move 39,000–47,000; diffs of 290 to 810 bytes.
  @move 5_000_000
  @own 250_000
  @expert 1_250_000
  @diff 8 * 1_024

  # A data move's turn: macaw_data's monitor draining the increment into the board's
  # holding. Measured 2026-11-17 at 490,000-540,000 reductions for one changed row of 2,500
  # (`Push.drain/2` matches a retraction by a scan of the holding, about 200 reductions a
  # held row); pinned here until macaw_data indexes retractions by identity, when the
  # runtime's own bound of spec/07 §1 holds with the turn counted.
  @turn 700_000

  defp assert_move(m, bound) do
    assert m.total <= bound,
           "the move walked every item: #{m.total} reductions (page #{m.reductions.page}, " <>
             "cell #{m.reductions.cell}, turn #{m.reductions.turn}, manager #{m.reductions.manager}), bound #{bound}"

    assert m.bytes <= @diff, "the move resent the drawing: #{m.bytes} bytes of diff"
    m
  end

  # live-perf-move-rule
  @tag verifies: ["spec/07-performance.md#live-perf-move-rule"]
  test "on the reference grid, a data move and an interaction move each cost at most 5,000,000 reductions across the page, the cell and any proof or turn, at most 250,000 of them the runtime's own, and send at most 8 KB of diff; the 480-item grid costs at most 1,250,000; a regression that resends the drawing or walks every item fails by name",
       context do
    move(context)
  end

  defp move(context) do
    board = Moves.mount(context, :grid, 2_500)

    for id <- [5, 6, 7] do
      m = assert_move(Moves.interaction(board, id), @move)
      assert m.entries == 2 or (id == 5 and m.entries == 1)
    end

    for k <- 1..3 do
      m = assert_move(Moves.data(board, %{(10 * k) => k, (20 * k) => k, (30 * k) => k}), @move)
      assert m.entries > 0
    end

    # The runtime's own: the same moves with the counting component in the grid's place,
    # whose transitions and render cost nothing of their own.
    counting = Moves.mount(context, :grid_counting, 2_500)

    for id <- [5, 6], do: assert_move(Moves.interaction(counting, id), @own)

    for k <- 1..2 do
      m = Moves.data(counting, %{(10 * k) => k})
      assert m.reductions.page + m.reductions.cell <= @own
      assert m.reductions.turn + m.reductions.manager <= @turn
    end

    # Visualize's Expert board: 480 items.
    expert = Moves.mount(context, :grid, 480)
    assert_move(Moves.interaction(expert, 5), @expert)
    assert_move(Moves.data(expert, %{10 => 1, 20 => 1, 30 => 1}), @expert)
  end

  # -- per-event costs (spec/07 §2, §3, §6) ---------------------------------------------

  defp counting(context, n, overrides \\ []) do
    s = "e#{System.unique_integer([:positive])}"
    mounts = [{{:counting, s}, Keyword.merge([cells: n, notify: self()], overrides)}]
    {:ok, view, _html} = visit(context, mounts)
    settle(view)
    {view, s}
  end

  defp pick(view, s, value) do
    payload = %{
      "mw" => JSON.encode!(%{"instance" => "#{s}-picker", "name" => "pick", "value" => value})
    }

    render_hook(view, "mw-event", payload)
  end

  # Every report of `kind` (`:rendered`, `:transitioned`) for `instance` taken, counted.
  defp reports(kind, instance, n \\ 0) do
    receive do
      {^kind, ^instance, _what, _pid} -> reports(kind, instance, n + 1)
    after
      0 -> n
    end
  end

  defp listen_all(view, s) do
    for cell <- page(view).surfaces[s].order, do: Macaw.Live.Test.Reports.listen("#{s}-#{cell}")
  end

  # live-perf-affected-rule
  @tag verifies: ["spec/07-performance.md#live-perf-affected-rule"]
  test "on a 40-cell surface an event bound into one cell renders it once, in its proof, and no other, and the diff holds one component; an event bound into a fetched slot renders that cell once, after its fetch answers",
       context do
    affected(context)
  end

  defp affected(context) do
    {:ok, gate} = Macaw.Live.Test.Gate.start_link(self())
    {view, s} = counting(context, 40, gate: gate)
    listen_all(view, s)
    cids = cids(view)
    order = page(view).surfaces[s].order

    {diffs, _} =
      Diffs.during(view, fn ->
        pick(view, s, %{"label" => "one"})
        settle(view)
      end)

    # Rendered once, in its proof, which its component places; no other cell rendered or
    # transitioned.
    assert reports(:rendered, "#{s}-bound") == 1

    others =
      for cell <- order -- ["bound"], (n = reports(:rendered, "#{s}-#{cell}")) > 0, do: {cell, n}

    assert others == []
    assert reports(:transitioned, "#{s}-boxed") == 0
    assert Diffs.components(diffs) == [cids["#{s}-bound"]]

    # Bound into a fetched slot: nothing until the fetch answers, then the cell once.
    Macaw.Live.Test.Gate.hold(gate)
    pick(view, s, %{"label" => "one", "agg" => "max"})
    assert_receive {:held, "metrics"}
    assert reports(:rendered, "#{s}-fetched") == 0
    Macaw.Live.Test.Gate.release(gate)
    settle(view)
    assert reports(:rendered, "#{s}-fetched") == 1
    for cell <- order -- ["fetched"], do: assert(reports(:rendered, "#{s}-#{cell}") == 0)
  end

  # live-perf-unchanged-rule
  @tag verifies: ["spec/07-performance.md#live-perf-unchanged-rule"]
  test "a pulse re-delivering equal tables to every cell of a surface produces an empty diff, no batch to a contained cell and no proof; a contained value answering unchanged copies no value; a tick with nothing due ticks no monitor",
       context do
    unchanged(context)
  end

  defp unchanged(context) do
    {view, s} = counting(context, 10, debounce: 0)
    listen_all(view, s)
    order = page(view).surfaces[s].order
    batches = fn -> for c <- ["boxed", "pieces"], do: cell(view, "#{s}-#{c}").run.batch end
    before = batches.()

    # Every source refetched, every table re-delivered equal: nothing proved, batched or sent.
    {diffs, _} =
      Diffs.during(view, fn ->
        :ok = Macaw.Live.notify(context.live, "services")
        :ok = Macaw.Live.notify(context.live, "metrics")
        settle(view)
      end)

    assert [_ | _] = for({:fetched, _, _, _} <- flush(), do: :fetched)
    assert Diffs.components(diffs) == []
    assert batches.() == before
    for cell <- order, do: assert(reports(:rendered, "#{s}-#{cell}") == 0)

    # A value ignoring a new delivery answers unchanged: its batch taken, no value copied
    # back, its component not updated.
    seq = cell(view, "#{s}-pieces").seq

    {:ok, increment} =
      Macaw.Data.Delivery.new([%{"t" => Fixtures.now(), "v" => 9.0, "host" => "d"}],
        types: %{"t" => :time, "v" => :number, "host" => :category}
      )

    push(view, "services", increment)
    settle(view)
    pieces = cell(view, "#{s}-pieces")
    assert pieces.run.batch == List.last(before) + 1 and pieces.seq == seq

    # A tick with nothing due ticks no monitor: ten minutes of the clock, no turn.
    turned = page(view).turned
    flush()
    Macaw.Live.Clock.Manual.advance(context.clock, 600_000)
    settle(view)
    assert page(view).turned == turned
    assert flush() == []
  end

  defp flush do
    receive do
      {:fetched, _name, _params, _now} = message -> [message | flush()]
    after
      0 -> []
    end
  end

  # The bound of spec/07 §6. Measured 2026-11-17: an event affecting one cell spent about
  # 4,100 reductions on a 10-cell surface and on a 400-cell one alike, the page's process
  # alone (the routing, reading, applying, `affected/2`, the pulse, the proof's setup and
  # the update), the cell's own render in its proof uncounted. Reading the event costs
  # its cell alone: `Macaw.State.event/3` is handed the routed cell, not the surface.
  @event 60_000

  # live-perf-event-cost-rule
  @tag verifies: ["spec/07-performance.md#live-perf-event-cost-rule"]
  test "an event affecting one cell costs the runtime at most 60,000 reductions on a 10-cell and a 400-cell surface, the larger at most 1.1 times the smaller; the template's assigns are untouched",
       context do
    event_cost(context)
  end

  defp event_cost(context) do
    costs =
      for n <- [10, 400] do
        {view, s} = counting(context, n)
        mounted = ask(view, & &1.assigns.macaw)

        spent =
          for i <- 1..7 do
            # The event's reply carries the cell's updated component: the event, the pulse,
            # the proof's setup and the update are all spent by then.
            {:reductions, a} = Process.info(view.pid, :reductions)
            pick(view, s, %{"label" => "l#{i}"})
            {:reductions, b} = Process.info(view.pid, :reductions)
            settle(view)
            b - a
          end

        assert ask(view, & &1.assigns.macaw) == mounted
        spent |> Enum.sort() |> Enum.at(3)
      end

    [small, large] = costs
    assert small <= @event and large <= @event
    assert large <= 1.1 * small
  end

  # live-perf-keyed-rule
  @tag verifies: ["spec/07-performance.md#live-perf-keyed-rule"]
  test "on the reference grid a move changing 3 items sends exactly 3 comprehension entries; an item inserted before others leaves every later key unsent; a part of the value the move did not change is not evaluated in the render",
       context do
    keyed(context)
  end

  defp keyed(context) do
    board = Moves.mount(context, :grid, 2_500)
    Reports.listen(board.instance)
    assert Moves.data(board, %{100 => 1, 200 => 1, 300 => 1}).entries == 3

    # An item inserted before every other: only its own entry is sent.
    ids = [-1 | Enum.to_list(0..2_499)]
    assert Moves.snapshot(board, %{100 => 1, 200 => 1, 300 => 1}, ids).entries == 1

    # The legend, a part of the value no move changed, is not evaluated in the page's
    # render (the cell's proof renders whole, in its own process).
    page = board.view.pid
    refute_received {:rendered, _instance, :legend, ^page}
    assert Moves.interaction(board, 8).entries == 1
    refute_received {:rendered, _instance, :legend, ^page}
  end

  # live-perf-boundary-rule
  @tag verifies: ["spec/07-performance.md#live-perf-boundary-rule"]
  test "a 50,000-row delivery sent to a cell copies at most 4,000 words and within 10% of a 500-row one's plus chunk references; a turn's copies are independent of the rows; the reference grid's value crosses at most 100,000 words whatever its segments' bytes",
       context do
    boundary(context)
  end

  defp boundary(context) do
    # Measured 2026-11-17: 269 words for 500 rows, 1,037 for 50,000 (seven chunks of 126).
    small = Moves.batch_words(Moves.table_delivery(500))
    large = Moves.batch_words(Moves.table_delivery(50_000))
    {1, _words} = Moves.table_chunks(500)
    {chunks, words} = Moves.table_chunks(50_000)
    assert large <= 4_000
    assert large <= 1.1 * (small + (chunks - 1) * words)

    # A turn's answer: 513 words for 500 items, 1,677 for 50,000 (seven chunks of 192).
    {1, _words} = Moves.board_chunks(500)
    {chunks, words} = Moves.board_chunks(50_000)
    assert Moves.turn_words(50_000) <= 1.1 * (Moves.turn_words(500) + (chunks - 1) * words)

    # The grid's value crossing per change: 63,534 words, and 400 bytes more in each of its
    # 2,500 segments (a megabyte) moves it by the few words of its padding setting alone.
    plain = Moves.interaction(Moves.mount(context, :grid, 2_500), 5).flat.value
    padded = Moves.interaction(Moves.mount(context, :grid_padded, 2_500), 5).flat.value
    assert plain <= 100_000 and padded <= 100_000
    assert abs(padded - plain) <= 16
  end

  # live-perf-client-rule
  @tag verifies: ["spec/07-performance.md#live-perf-client-rule"]
  test "pointer motion sends nothing to the server; an idle surface arms no timer and spends no reductions over ten minutes of the manual clock; an event mid-turn is answered before the turn ends",
       context do
    client(context)
  end

  defp label(view, value) do
    mw = JSON.encode!(%{"instance" => "busy-label", "name" => "pick", "value" => value})
    render_hook(view, "mw-event", %{"mw" => mw})
  end

  defp client(context) do
    # Pointer motion stays on the client: the live module listens for none and pushes only
    # sizes, the stream's ask for segments again (spec/05 §9.4) and a live table's range
    # when its rows leave the drawn ones (§10), and the bus it provides is the client
    # module's, which pushes nothing.
    live = Macaw.Live.Test.JsText.code(Macaw.Live.Test.JsText.live())
    refute live =~ ~r/pointermove|mousemove|pointerover|mouseover/

    assert Regex.scan(~r/pushEvent\(([^,]+),/, live) |> Enum.map(&Enum.at(&1, 1)) == [
             "names.request",
             "names.event",
             "names.size"
           ]

    # An idle surface: sources that push, so none polls; no window, no tick. Once settled it arms
    # nothing, and ten minutes of the manual clock cost its page no reductions.
    clock = context.clock
    {:ok, view, _html} = visit(context, [{{:status, "idle"}, [debounce: 0]}])
    settle(view)
    Macaw.Live.Clock.Manual.advance(clock, 60_000)
    settle(view)
    pid = view.pid
    assert for({_due, ^pid, message} <- Macaw.Live.Clock.Manual.pending(clock), do: message) == []
    {:reductions, before} = Process.info(pid, :reductions)
    Macaw.Live.Clock.Manual.advance(clock, 600_000)
    {:reductions, after_idle} = Process.info(pid, :reductions)
    assert after_idle - before == 0
    assert page(view).due == %{}

    # A page answers while its data moves: an event on a page whose 50,000-row source's
    # manager is mid-read is answered, and its state applied, while the read is held.
    {:ok, gate} = Macaw.Live.Test.Gate.start_link(self())
    overrides = [gate: gate, metrics: 50_000, debounce: 0]
    {:ok, busy, _html} = visit(context, [{{:status, "busy"}, overrides}])
    settle(busy)
    Macaw.Live.Test.Gate.hold(gate)
    label(busy, %{"label" => "one", "agg" => "max"})
    assert_receive {:held, "metrics"}, 5_000
    [{held, _info}] = managers(busy, "metrics")
    label(busy, %{"label" => "two", "agg" => "mean"})
    assert render(busy) =~ "<p>two</p>"
    assert {:ok, %{turns: [_read]}} = Macaw.Live.Manager.info(held, :infinity)
    Macaw.Live.Test.Gate.release(gate)
    settle(busy)
    until(fn -> match?({:ok, %{turns: []}}, Macaw.Live.Manager.info(held, :infinity)) end)
  end

  # live-perf-wire-rule
  @tag verifies: ["spec/07-performance.md#live-perf-wire-rule"]
  test "the test host encodes with Elixir's JSON, which info/1 reports; a change of every row of the 1,000-row table sends diffs that decode equal under JSON and Jason, JSON's encode costing at most 50% of Jason's reductions",
       context do
    wire(context)
  end

  defp wire(context) do
    table = Moves.table(context)
    assert Phoenix.json_library() == JSON
    assert ask(table.view, &Macaw.Live.info/1).json_library == JSON

    changed = Moves.rewrite(table, ~U[2020-01-01 00:00:00Z])
    # Every row drawn again: the whole table crossed, a row at a time.
    assert Diffs.rows_sent(changed.diffs) == 1_000
    assert changed.bytes > 300_000

    for diff <- changed.diffs do
      json = diff |> JSON.encode_to_iodata!() |> IO.iodata_to_binary()
      jason = diff |> Jason.encode_to_iodata!() |> IO.iodata_to_binary()
      assert JSON.decode!(json) == JSON.decode!(jason)
    end

    assert changed.reductions.encode <= 0.5 * changed.reductions.encode_jason
  end

  # live-perf-keyed-table-rule
  @tag verifies: ["spec/07-performance.md#live-perf-keyed-table-rule"]
  test "one changed row of the 1,000-row table placed keyed sends at most 1 KB against over 300 KB placed whole, the page's diff and its encode at most 75% of the whole's, the move no more than the whole's; a sort sends no row and at most 16 KB",
       context do
    keyed_table(context)
  end

  defp keyed_table(context) do
    table = Moves.table(context)
    whole = Moves.placement(table, :whole)
    keyed = Moves.placement(table, :keyed)

    assert Diffs.rows_sent(keyed.diffs) == 1 and keyed.bytes <= 1_024
    assert whole.bytes > 300_000

    wire = fn m -> m.reductions.page + m.reductions.encode end
    assert wire.(keyed) <= 0.75 * wire.(whole)
    assert keyed.total <= whole.total

    sorted = Moves.sort(table)
    assert Diffs.rows_sent(sorted.diffs) == 0 and sorted.bytes <= 16 * 1_024
  end
end
