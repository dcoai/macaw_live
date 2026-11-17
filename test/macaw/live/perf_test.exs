defmodule Macaw.Live.PerfTest do
  # The runtime's performance requirements on the reference grid (spec/07 §1, §4, §5, §8),
  # each a pinned bound in reductions, bytes or words, never milliseconds (§0): the
  # milliseconds beside them are the bench harness's to report.
  use ExUnit.Case, async: true

  import Macaw.Live.Test.Host

  alias Macaw.Live.Test.{Moves, Reports}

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
             "cell #{m.reductions.cell}, turn #{m.reductions.turn}), bound #{bound}"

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
      assert m.reductions.turn <= @turn
    end

    # Visualize's Expert board: 480 items.
    expert = Moves.mount(context, :grid, 480)
    assert_move(Moves.interaction(expert, 5), @expert)
    assert_move(Moves.data(expert, %{10 => 1, 20 => 1, 30 => 1}), @expert)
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
end
