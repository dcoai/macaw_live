defmodule Macaw.Live.Bench do
  @moduledoc """
  The benchmark harness behind the performance requirements (spec/07 §8), in the shape of
  visualize's `Visualize.Benchmark`: `run/2` measures, `format/1` reports.

  A scenario is a module with `name/0`, `setup/0` (the state each move is measured from)
  and `measure/1` (one move of the scenario, answering its measurements:
  `%{reductions: %{process => count}, bytes: diff_bytes, flat: %{crossing => words}}`).
  `run/2` runs each scenario once to settle, then five times, and reports per measurement
  the median and range, with the milliseconds of work each move took beside them.
  **Milliseconds are reported, never asserted** (macaw spec/00 §4.4): the pinned bounds
  live in the tests, in reductions, bytes and words, each beside the measurement it was set
  from.

  The scenarios join with the steps that own them (spec/07 §1–§7). They drive the
  reference grid of the suite's support (`Macaw.Live.Test.Grid`), compiled in the test
  environment, which `mix macaw_live.bench` runs in; elsewhere there are none.
  """

  @doc "The scenario's name, as the report shows it."
  @callback name() :: String.t()

  @doc "The state each move is measured from."
  @callback setup() :: term()

  @doc "One move's measurements."
  @callback measure(state :: term()) :: %{
              optional(:reductions) => %{term() => non_neg_integer()},
              optional(:bytes) => non_neg_integer(),
              optional(:flat) => %{term() => non_neg_integer()}
            }

  # The scenarios `mix macaw_live.bench` runs: each joins with the step that owns it, named
  # here, their modules in the suite's support (spec/07 §1, §2, §4, §5, §6, §7 and §10;
  # §3's costs are nothing to measure), and §11's managed series.
  @scenarios [
    Macaw.Live.Test.Scenarios.PickMove,
    Macaw.Live.Test.Scenarios.DataMove,
    Macaw.Live.Test.Scenarios.Own,
    Macaw.Live.Test.Scenarios.Expert,
    Macaw.Live.Test.Scenarios.Keyed,
    Macaw.Live.Test.Scenarios.Affected,
    Macaw.Live.Test.Scenarios.EventCost,
    Macaw.Live.Test.Scenarios.Boundary,
    Macaw.Live.Test.Scenarios.Idle,
    Macaw.Live.Test.Scenarios.Encode,
    Macaw.Live.Test.Scenarios.ManagedSeries,
    Macaw.Live.Test.Scenarios.ManagedDerived
  ]

  @runs 5

  @doc "The scenarios `mix macaw_live.bench` runs by default: those compiled here."
  @spec scenarios() :: [module()]
  def scenarios, do: Enum.filter(@scenarios, &Code.ensure_loaded?/1)

  @doc """
  Each scenario measured (spec/07 §8): a settling run, then `runs:` (five) measured moves:
  `[%{name:, runs:, reductions:, bytes:, flat:, ms:}]`, each measurement summarized as
  `%{median:, min:, max:}`.
  """
  @spec run([module()], keyword()) :: [map()]
  def run(scenarios \\ @scenarios, opts \\ []) when is_list(scenarios) do
    runs = Keyword.get(opts, :runs, @runs)

    for scenario <- scenarios do
      state = scenario.setup()
      _settle = scenario.measure(state)

      moves =
        for _run <- 1..runs do
          started = System.monotonic_time(:microsecond)
          measured = scenario.measure(state)
          Map.put(measured, :ms, (System.monotonic_time(:microsecond) - started) / 1_000)
        end

      %{
        name: scenario.name(),
        runs: runs,
        reductions: by_key(moves, :reductions),
        bytes: summary(Enum.map(moves, &Map.get(&1, :bytes, 0))),
        flat: by_key(moves, :flat),
        ms: summary(Enum.map(moves, & &1.ms))
      }
    end
  end

  @doc "The report `mix macaw_live.bench` prints: one block per scenario."
  @spec format([map()]) :: String.t()
  def format([]), do: "no scenarios\n"

  def format(results) do
    Enum.map_join(results, "\n", fn result ->
      lines =
        for({process, s} <- result.reductions, do: "  reductions #{inspect(process)}: #{line(s)}") ++
          ["  bytes: #{line(result.bytes)}"] ++
          for({crossing, s} <- result.flat, do: "  flat #{inspect(crossing)}: #{line(s)} words") ++
          ["  ms (reported, never asserted): #{line(result.ms)}"]

      Enum.join(["#{result.name} (#{result.runs} runs)" | lines], "\n") <> "\n"
    end)
  end

  defp line(%{median: median, min: min, max: max}), do: "#{median} (#{min} to #{max})"

  defp by_key(moves, key) do
    moves
    |> Enum.flat_map(&Map.to_list(Map.get(&1, key, %{})))
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {k, values} -> {k, summary(values)} end)
  end

  defp summary(values) do
    sorted = Enum.sort(values)

    %{
      median: Enum.at(sorted, div(length(sorted), 2)),
      min: List.first(sorted),
      max: List.last(sorted)
    }
  end
end
