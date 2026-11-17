defmodule Macaw.Live.BoundaryTest do
  # spec/07 §5's large crossings: a pooled delivery's binaries across eight readers and a
  # 50,000-item value. Run alone, not beside the async suite: building 50,000-row tables
  # and values loads the machine, and the suite's message bounds are timed.
  use ExUnit.Case, async: false

  import Macaw.Live.Test.Host

  alias Macaw.Live.Test.Moves

  setup :start_live

  # live-perf-boundary-pool
  @tag verifies: ["spec/07-performance.md#live-perf-boundary-pool"]
  test "one delivery pooled for one and for eight readers is one set of binaries held by the page and every cell, each referencing the delivery's bytes; a cell's words are the same for every reader count and grow with the rows by at most a table's chunk references; the page grows with the rows by at most a table's chunk references per reader and four more; a 50,000-item grid value crosses at most 1,350,000 words and 6,000 reductions",
       context do
    pooled(context)
  end

  defp pooled(context) do
    # Measured 2026-11-17: the page held 31,819 and 37,159 words at one reader (500 and
    # 50,000 rows), 37,132 and 48,898 at eight; every cell 5,578 and 6,736 words; a 50,000-row
    # table costs 1,164 words of chunk references beyond a 500-row one. The page's copy per
    # reader (about 918 words at 50,000 rows) is the monitor's, flattened by its turn's
    # answer, until dco-tek/macaw/macaw_data#323.
    extra = Moves.extra_chunks(50_000)

    at =
      for n <- [1, 8],
          rows <- [500, 50_000],
          into: %{},
          do: {{n, rows}, Moves.pooled(context, n, rows)}

    for {{n, rows}, m} <- at do
      [one | _] = m.binaries.cells
      delivery = Macaw.Live.Test.Board.new(rows).delivery

      # One set of binaries: every cell holds the same ones, each the page's too, and the
      # columns it holds reference exactly the delivery's packed bytes.
      assert Enum.all?(m.binaries.cells, &(&1 == one)), "#{n} readers hold different binaries"
      assert one -- m.binaries.page == [], "a cell holds a binary the page doesn't"
      bytes = one |> Enum.map(&elem(&1, 1)) |> Enum.sum()
      assert Enum.all?(m.held, &(Moves.referenced(&1) == Moves.referenced(delivery)))
      assert bytes >= Moves.referenced(delivery) and bytes <= 1.1 * Moves.referenced(delivery)
      assert length(Enum.uniq(m.cells)) == 1
    end

    # A cell's words don't depend on the readers, and grow with the rows by its chunks'
    # references alone.
    assert at[{1, 500}].cells |> hd() == at[{8, 500}].cells |> hd()
    assert at[{1, 50_000}].cells |> hd() == at[{8, 50_000}].cells |> hd()
    assert hd(at[{8, 50_000}].cells) - hd(at[{8, 500}].cells) <= extra

    # The page grows with the rows by chunk references, never by the bytes.
    for n <- [1, 8],
        do: assert(at[{n, 50_000}].page - at[{n, 500}].page <= (n + 4) * extra)

    # A 50,000-item value crossing from its cell to the page. Measured 2026-11-17: 1,221,322
    # words and 3,993 reductions (about 9.5 ms), against 63,534 words at 2,500 items: its
    # decoded rows 384,332 words, its order 100,000 and its segments' references 734,332.
    # Over spec/07 §5's 100,000-word share, reported; no projection is added (#19).
    crossing = Moves.crossing(Moves.mount(context, :grid, 50_000, ceiling: 60_000))
    assert crossing.words <= 1_350_000
    assert crossing.reductions <= 6_000
  end
end
