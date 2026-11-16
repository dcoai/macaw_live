defmodule Macaw.Live.Test.Model do
  @moduledoc """
  The extla model harness (spec/00 §3): the processes whose correctness depends on message
  order are modeled, and every ordering a model reaches is checked, not the orderings a test
  happens to try. The contained cell's batch protocol (spec/02 §3), the turn's replay
  (spec/03 §2.1) and the edge protocol (spec/04 §1) are the three models, each in `specs/`
  with the step that builds its process, and each named in `mix.exs`'s `@models` so `mix
  live.verify` checks it.

  `check/2` explores a model and answers its verdict; `assert_holds/2` fails a test with the
  shortest counterexample when an invariant breaks.
  """

  import ExUnit.Assertions

  @doc "The model checker's verdict for `spec` under `config` (`ExTLA.ModelChecker.run/2`)."
  @spec check(module(), map()) :: map()
  def check(spec, config \\ %{}) when is_atom(spec) and is_map(config),
    do: ExTLA.ModelChecker.run(spec, config)

  @doc "Asserts every invariant of `spec` holds over every ordering it reaches."
  @spec assert_holds(module(), map()) :: map()
  def assert_holds(spec, config \\ %{}) do
    result = check(spec, config)

    if result.status == :violation,
      do: flunk("#{inspect(spec)} broke an invariant:\n" <> ExTLA.Trace.format(result.violation))

    assert result.status in [:ok, :constrained]
    result
  end
end
