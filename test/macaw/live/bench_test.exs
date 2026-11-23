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

  # Each scenario run and reported in a test of its own, below, so ExUnit runs them at
  # once and each bears its own scenario's work alone. One test running all twelve, one
  # after another, was a serial chain of 7.5 s and 250,000,000 reductions alone (the §5
  # boundary's 50,000-item grid 4.6 s of it), which a loaded host stretched past ExUnit's
  # 60 s in 46 of 54 stressed runs (macaw_live#109). The claim's test above shows each
  # scenario has its test here; these carry no tag of their own, since a generated name is
  # one id to the spec's scan.
  for scenario <- Bench.scenarios() do
    @scenario scenario
    test "the bench task runs #{scenario.name()} and reports reductions, milliseconds, bytes and flat sizes for it" do
      reported(@scenario)
    end
  end

  # One scenario run by the harness and its report read.
  defp reported(scenario) do
    [result] = Bench.run([scenario], runs: 1)
    assert result.name == scenario.name()
    assert Enum.sort(Map.keys(result.ms)) == [:max, :median, :min]
    assert result.reductions != %{} or result.flat != %{}

    if result.name =~ ~r/§2|§6/,
      do: assert(Map.has_key?(result.reductions, :page) and result.bytes.max > 0)

    if result.name =~ ~r/§(1|4) / do
      assert Map.keys(result.reductions) |> Enum.sort() == [:cell, :manager, :page, :turn]
      assert result.bytes.max > 0 and Map.has_key?(result.flat, :value)
    end

    assert Bench.format([result]) =~ result.name
  end

  defp harness do
    # The scenarios of spec/07 §1, §2, §4, §5, §6, §7, §10, §11 and §12, each reporting what its section
    # bounds, each run by a test of its own (`reported/1`).
    scenarios = Bench.scenarios()
    assert length(scenarios) == 12
    names = Enum.map(scenarios, & &1.name())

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

    tests = for {name, _arity} <- __MODULE__.__info__(:functions), do: Atom.to_string(name)

    for name <- names,
        do: assert(Enum.any?(tests, &(&1 =~ "the bench task runs #{name} and reports")))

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
