defmodule Macaw.Live.Test.Total do
  @moduledoc """
  Totality: a public function answers every input with a value, never a raise
  (spec/00 §3: errors are values, nothing raises on input).

  The call runs in a process of its own, monitored, so a raise is observed as the
  process's exit reason rather than caught: the suite uses no `try`. `answer/2` says how
  the call ended; `assert_total/2` fails with the arguments and the exception.
  """

  import ExUnit.Assertions

  @doc """
  How `apply(fun, args)` ended: `{:value, result}`, or `{:raised, exception}` with the
  exception (or exit reason) it ended with.
  """
  @spec answer(function(), [term()]) :: {:value, term()} | {:raised, term()}
  def answer(fun, args) when is_function(fun) and is_list(args) do
    parent = self()
    tag = make_ref()

    {pid, monitor} =
      spawn_monitor(fn -> send(parent, {tag, apply(fun, args)}) end)

    receive do
      {^tag, result} ->
        receive do: ({:DOWN, ^monitor, :process, ^pid, _} -> :ok)
        {:value, result}

      {:DOWN, ^monitor, :process, ^pid, {reason, stack}} when is_list(stack) ->
        {:raised, Exception.normalize(:error, reason, stack)}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:raised, reason}
    end
  end

  @doc "Asserts `apply(fun, args)` answers a value, and returns it."
  @spec assert_total(function(), [term()]) :: term()
  def assert_total(fun, args) do
    case answer(fun, args) do
      {:value, result} ->
        result

      {:raised, raised} ->
        flunk("#{inspect(fun)} raised on #{inspect(args, limit: 8)}: #{inspect(raised)}")
    end
  end

  @doc """
  Asserts a value is an error answer with faults: `{:error, faults}` where `faults` is a
  non-empty list (or a single fault).
  """
  @spec assert_error(term()) :: term()
  def assert_error({:error, faults} = answer) when faults != [] and faults != nil, do: answer
  def assert_error(other), do: flunk("expected {:error, faults}, got #{inspect(other)}")
end
