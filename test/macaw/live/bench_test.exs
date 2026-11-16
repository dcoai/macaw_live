defmodule Macaw.Live.BenchTest do
  use ExUnit.Case, async: true

  defmodule Scenario do
    @moduledoc false
    @behaviour Macaw.Live.Bench
    def name, do: "a counted move"
    def setup, do: 3
    def measure(n), do: %{reductions: %{page: n * 10}, bytes: n, flat: %{value: n + 1}}
  end

  test "the harness settles, measures five moves, and reports reductions, bytes, flat sizes and milliseconds" do
    [result] = Macaw.Live.Bench.run([Scenario])
    assert result.runs == 5
    assert result.reductions == %{page: %{median: 30, min: 30, max: 30}}
    assert result.bytes == %{median: 3, min: 3, max: 3}
    assert result.flat == %{value: %{median: 4, min: 4, max: 4}}
    assert Enum.sort(Map.keys(result.ms)) == [:max, :median, :min]

    report = Macaw.Live.Bench.format([result])
    assert report =~ "a counted move (5 runs)"
    assert report =~ "reductions :page: 30 (30 to 30)"
    assert report =~ "ms (reported, never asserted)"
    assert Macaw.Live.Bench.format([]) == "no scenarios\n"
    assert Macaw.Live.Bench.scenarios() == []
  end
end
