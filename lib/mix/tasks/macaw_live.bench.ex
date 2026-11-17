defmodule Mix.Tasks.MacawLive.Bench do
  @shortdoc "Runs macaw_live's benchmark scenarios and reports their costs"
  @moduledoc """
  Runs `Macaw.Live.Bench` over spec/07's scenarios (spec/07 §8) and prints, per scenario,
  the median and range of its reductions per process, the diff's bytes, the crossings'
  flat sizes, and the milliseconds of work, reported and never asserted.

      mix macaw_live.bench

  The scenarios drive the reference grid through LiveView's test client, which runs only
  in an ExUnit test, so the task runs the suite's one bench test, tagged `:bench` and
  excluded from every other run, in the test environment.
  """

  use Mix.Task

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("test", ["--only", "bench", "test/macaw/live/bench_test.exs" | args])
  end
end
