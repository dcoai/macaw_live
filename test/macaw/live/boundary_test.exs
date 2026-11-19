defmodule Macaw.Live.BoundaryTest do
  # spec/07 §5's large crossings: one source's window read by eight readers, its chunks held
  # by its manager alone, and a 50,000-item value. Run alone, not beside the async suite:
  # building 50,000-row tables
  # and values loads the machine, and the suite's message bounds are timed.
  use ExUnit.Case, async: false

  import Macaw.Live.Test.Host

  alias Macaw.Live.Test.Moves

  setup :start_live

  # live-perf-boundary-pool
  @tag verifies: ["spec/07-performance.md#live-perf-boundary-pool"]
  test "one source's window read by one and by eight readers of a page leaves no chunk binary referenced by the page or any cell after their turns, the manager's table holding them alone; a cell's words are the same for every reader count and grow with the rows by at most its read's chunk signature; the page grows with the rows by at most the host's own source table's chunk references and two read signatures a reader; a 50,000-item grid value crosses at most 1,350,000 words and 6,000 reductions",
       context do
    pooled(context)
  end

  defp pooled(context) do
    # Measured 2026-11-19 (macaw_live#75): the page held 31,563 and 32,421 words at one
    # reader (500 and 50,000 rows), 36,302 and 38,084 at eight; every cell 5,999 and 6,131
    # words; a read 178 and 310; no chunk binary in the page or a cell. Before, with the page
    # holding each reader's delivery: 31,819 and 37,159 at one reader, 37,132 and 48,898 at
    # eight, every cell 5,578 and 6,736, the page and every cell referencing the window's
    # 1,625,000 bytes at 50,000 rows.
    extra = Moves.extra_chunks(50_000)

    at =
      for n <- [1, 8],
          rows <- [500, 50_000],
          into: %{},
          do: {{n, rows}, Moves.pooled(context, n, rows)}

    for {{n, _rows}, m} <- at do
      # The manager's chunks are binaries its table holds; neither the page nor a cell
      # references one once its turn is done (spec/03 §2.2).
      assert m.chunks != []
      assert m.binaries.page -- (m.binaries.page -- m.chunks) == [], "the page holds a chunk"

      for cell <- m.binaries.cells,
          do: assert(cell -- (cell -- m.chunks) == [], "one of #{n} cells holds a chunk")

      assert length(Enum.uniq(m.cells)) == 1
    end

    # A read's words grow with its window's chunks, never its rows' bytes.
    signature =
      :erts_debug.flat_size(hd(at[{1, 50_000}].held)) -
        :erts_debug.flat_size(hd(at[{1, 500}].held))

    assert signature < extra

    # A cell's words don't depend on the readers, and grow with the rows by its read's
    # signature alone.
    assert at[{1, 500}].cells |> hd() == at[{8, 500}].cells |> hd()
    assert at[{1, 50_000}].cells |> hd() == at[{8, 50_000}].cells |> hd()
    assert hd(at[{8, 50_000}].cells) - hd(at[{8, 500}].cells) <= signature

    # The page grows with the rows by the host's own source's chunk references (its
    # `sources:`) and each reader's read, held twice (its last read and its cell's entry).
    for n <- [1, 8],
        do: assert(at[{n, 50_000}].page - at[{n, 500}].page <= extra + 2 * n * signature)

    # A 50,000-item value crossing from its cell to the page. Measured 2026-11-17: 1,221,322
    # words and 3,993 reductions (about 9.5 ms), against 63,534 words at 2,500 items: its
    # decoded rows 384,332 words, its order 100,000 and its segments' references 734,332.
    # Over spec/07 §5's 100,000-word share, reported; no projection is added (#19).
    crossing = Moves.crossing(Moves.mount(context, :grid, 50_000, ceiling: 60_000))
    assert crossing.words <= 1_350_000
    assert crossing.reductions <= 6_000
  end
end
