defmodule Macaw.Live.BenchTest do
  use ExUnit.Case, async: true

  alias Macaw.Live.Bench

  defmodule Scenario do
    @moduledoc false
    @behaviour Macaw.Live.Bench
    def name, do: "a counted move"
    def setup, do: 3
    def measure(n), do: %{reductions: %{page: n * 10}, bytes: n, flat: %{value: n + 1}}
  end

  test "the harness settles, measures five moves, and reports reductions, bytes, flat sizes and milliseconds" do
    [result] = Bench.run([Scenario])
    assert result.runs == 5
    assert result.reductions == %{page: %{median: 30, min: 30, max: 30}}
    assert result.bytes == %{median: 3, min: 3, max: 3}
    assert result.flat == %{value: %{median: 4, min: 4, max: 4}}
    assert Enum.sort(Map.keys(result.ms)) == [:max, :median, :min]

    report = Bench.format([result])
    assert report =~ "a counted move (5 runs)"
    assert report =~ "reductions :page: 30 (30 to 30)"
    assert report =~ "ms (reported, never asserted)"
    assert Bench.format([]) == "no scenarios\n"
  end

  # live-perf-harness-rule
  @tag verifies: ["spec/07-performance.md#live-perf-harness-rule"]
  test "the bench task runs every scenario of this file and reports reductions, milliseconds, bytes and flat sizes for each; every bound of this file is asserted by a test in reductions, bytes or words and none in milliseconds" do
    harness()
  end

  defp harness do
    # The scenarios of spec/07 §1, §2, §4, §5, §6, §7, §10, §11 and §12, each reporting what its section
    # bounds.
    scenarios = Bench.scenarios()
    assert length(scenarios) == 12
    results = Bench.run(scenarios, runs: 1)
    names = Enum.map(results, & &1.name)

    for section <- [
          "07 §1",
          "07 §2",
          "07 §4",
          "07 §5",
          "07 §6",
          "07 §7",
          "07 §10",
          "07 §11",
          "07 §12"
        ],
        do: assert(Enum.any?(names, &(&1 =~ section)))

    for result <- results do
      assert Enum.sort(Map.keys(result.ms)) == [:max, :median, :min]
      assert result.reductions != %{} or result.flat != %{}
    end

    moves = Enum.filter(results, &(&1.name =~ ~r/§(1|4) /))

    for result <- results,
        result.name =~ ~r/§2|§6/,
        do: assert(Map.has_key?(result.reductions, :page) and result.bytes.max > 0)

    assert Enum.all?(
             moves,
             &(Map.keys(&1.reductions) |> Enum.sort() == [:cell, :manager, :page, :turn])
           )

    assert Enum.all?(moves, &(&1.bytes.max > 0 and Map.has_key?(&1.flat, :value)))
    report = Bench.format(results)
    for name <- names, do: assert(report =~ name)

    # The bounds are pinned in reductions, bytes and words: no test of spec/07 reads a
    # millisecond.
    for file <- ["test/macaw/live/perf_test.exs", "test/macaw/live/bench_test.exs"] do
      for line <- File.read!(file) |> String.split("\n"),
          line =~ ~r/^\s*assert/,
          do: refute(line =~ ~r/\bms\b[^\n]*(<=|>=|<|>)|millisecond/)
    end
  end

  # `mix macaw_live.bench`: every scenario measured five times after a settling run, its
  # report printed. Excluded from the suite; the task runs it alone.
  @tag :bench
  test "the bench run" do
    IO.puts(Bench.format(Bench.run(Bench.scenarios())))
  end
end
