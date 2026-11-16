defmodule Mix.Tasks.MacawLive.Bench do
  @shortdoc "Runs macaw_live's benchmark scenarios and reports their costs"
  @moduledoc """
  Runs `Macaw.Live.Bench` over spec/07's scenarios (spec/07 §8) and prints, per scenario,
  the median and range of its reductions per process, the diff's bytes, the crossings'
  flat sizes, and the milliseconds of work, reported and never asserted.

      mix macaw_live.bench
  """

  use Mix.Task

  @impl Mix.Task
  def run(_args) do
    Mix.Task.run("app.start")
    Mix.shell().info(Macaw.Live.Bench.format(Macaw.Live.Bench.run()))
  end
end
