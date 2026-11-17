defmodule Macaw.Live.Proof do
  @moduledoc """
  A cell's render, proved in a process of its own before the page renders it (spec/01
  §3.3). Adapted from visualize's drawing process (`Visualize.Components.Chart`, D-206,
  D-216): generic, its outcome a value, with no message text.

  **No component's render runs first in the page's process.** A render is a pure function
  of its assigns (macaw_component spec/02 §7), so assigns that rendered whole in one
  process render in another; the page renders exactly the assigns that were proved, and a
  component's raise, loop or runaway heap takes down only its proof.

  A proof is `Macaw.Data.Bounded.run/2` of the render written out to iodata
  (`Phoenix.HTML.Safe.to_iodata/1`), under a timeout and a reduction cap, its process's
  heap limited with `kill: true`. A failed proof answers `{:crashed, reason}`:

    * `{:raised, module}`, the exception's module, never its message, which may hold data
      (`:throw` for a throw and `:exit` for an exit, which have none);
    * `:killed`, its heap limit;
    * `:hung`, past its timeout;
    * `{:reductions, spent}`, past its reduction cap.
  """

  alias Macaw.Data.Bounded

  @typedoc "Why a proof failed."
  @type reason ::
          {:raised, module() | :throw | :exit} | :killed | :hung | {:reductions, pos_integer()}

  # A cell's heap limit (spec/02 §6): a floor for a value's fixed parts and 4,096 words a row.
  @floor 1_000_000
  @per_row 4_096

  @doc """
  A pure cell's render proved (spec/01 §3.3): `{:ok, iodata}`, the markup it rendered, or
  `{:crashed, reason}`. `opts`: `timeout:` (ms, `1_000`), `reductions:` (`50_000_000`) and
  `heap:` (the process's heap limit in words, none by default).
  """
  @spec pure(module(), atom(), map(), keyword()) :: {:ok, iodata()} | {:crashed, reason()}
  def pure(module, kind, assigns, opts \\ [])
      when is_atom(module) and is_atom(kind) and is_map(assigns),
      do: run(fn -> module.render(kind, assigns) |> Phoenix.HTML.Safe.to_iodata() end, opts)

  @doc """
  A contained cell's value built and its render proved before the socket connects (spec/01
  §3.3), where no cell process exists: `{:ok, value, iodata}`, or `{:crashed, reason}`.
  One bounded process runs the value's whole path as `Macaw.Surface.render/3` builds it,
  `init/2`, every delivery in slot order, every bound value in name order (the handed
  selection last), then `size/2`, and renders it with the six assigns. It never ticks.

  `inputs`: `settings:` (the cell's validated settings, each bound parameter at its
  default), `context:`, `deliveries:` (`%{slot => delivery}`), `bound:` (`%{name =>
  value}`, `:selection` for the handed selection), `size:` and `assigns:` (the render
  assigns `context`, `settings`, `declarations` and `drawn`). `opts` are `pure/4`'s.
  """
  @spec contained(module(), atom(), map(), keyword()) ::
          {:ok, term(), iodata()} | {:crashed, reason()}
  def contained(module, kind, inputs, opts \\ [])
      when is_atom(module) and is_atom(kind) and is_map(inputs) do
    case run(contained_thunk(module, kind, inputs), opts) do
      {:ok, {value, iodata}} -> {:ok, value, iodata}
      {:crashed, reason} -> {:crashed, reason}
    end
  end

  @doc false
  # `contained/4`'s work as a thunk, `{value, iodata}`, for `many/2`.
  @spec contained_thunk(module(), atom(), map()) :: (-> {term(), iodata()})
  def contained_thunk(module, kind, inputs) do
    fn ->
      value = Macaw.Component.init(module, inputs.settings, inputs.context)
      batch = %{deliveries: inputs.deliveries, bound: inputs.bound, size: inputs.size}
      {value, _held} = Macaw.Live.Cell.fold(module, value, Macaw.Live.Cell.empty(), batch)

      assigns =
        inputs.assigns
        |> Map.put(:deliveries, %{})
        |> Map.put(:value, value)

      {value, module.render(kind, assigns) |> Phoenix.HTML.Safe.to_iodata()}
    end
  end

  @doc false
  # A thunk proved as `pure/4` proves a render: `{:ok, value}` or `{:crashed, reason}`.
  @spec run((-> term()), keyword()) :: {:ok, term()} | {:crashed, reason()}
  def run(thunk, opts) do
    spawn = if opts[:heap], do: [max_heap_size: heap(opts[:heap])], else: []

    case Bounded.run(thunk,
           timeout: Keyword.get(opts, :timeout, 1_000),
           reductions: Keyword.get(opts, :reductions, 50_000_000),
           spawn: spawn
         ) do
      {:ok, value, _spent} -> {:ok, value}
      {:reductions, spent} -> {:crashed, {:reductions, spent}}
      :hung -> {:crashed, :hung}
      {:down, reason} -> {:crashed, reason(reason)}
    end
  end

  @doc false
  # Several proofs at once, each in its own task under the supervisor's task supervisor
  # (spec/01 §3.3): `[{key, outcome}]` in the order given. A task is monitored, never
  # linked, so nothing here can take the page down.
  @spec many([{term(), (-> term()), keyword()}], atom()) ::
          [{term(), {:ok, term()} | {:crashed, reason()}}]
  def many([], _tasks), do: []

  def many(thunks, tasks) do
    tasks
    |> Task.Supervisor.async_stream_nolink(
      thunks,
      fn {key, thunk, opts} -> {key, run(thunk, opts)} end,
      ordered: true,
      timeout: :infinity,
      max_concurrency: System.schedulers_online()
    )
    |> Enum.zip(thunks)
    |> Enum.map(fn
      {{:ok, answer}, _given} -> answer
      {{:exit, reason}, {key, _thunk, _opts}} -> {key, {:crashed, reason(reason)}}
    end)
  end

  @doc false
  # The heap limit of a cell whose slots ask `budgets` rows (spec/02 §6): the floor and
  # 4,096 words a row, a `nil` budget read at the ceiling, at most `max_heap`.
  @spec limit([non_neg_integer() | nil], pos_integer(), pos_integer()) :: pos_integer()
  def limit(budgets, ceiling, max_heap) do
    rows = budgets |> Enum.map(&(&1 || ceiling)) |> Enum.map(&min(&1, ceiling)) |> Enum.sum()
    min(max_heap, @floor + @per_row * rows)
  end

  defp heap(words),
    do: %{size: words, kill: true, error_logger: true, include_shared_binaries: false}

  defp reason(:killed), do: :killed
  defp reason({%{__exception__: true, __struct__: module}, _stack}), do: {:raised, module}
  defp reason({{:nocatch, _value}, _stack}), do: {:raised, :throw}
  defp reason(_other), do: {:raised, :exit}
end
