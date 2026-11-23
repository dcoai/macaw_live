defmodule Macaw.Live.Proof do
  @moduledoc """
  A cell's render, proved in a process of its own before the page renders it (spec/01
  §3.3). Adapted from visualize's drawing process (`Visualize.Components.Chart`, D-206,
  D-216): generic, its outcome a value, with no message text.

  **No component's render runs first in the page's process.** A render is a pure function
  of its assigns (macaw_component spec/02 §7), so assigns that rendered whole in one
  process render in another; the page renders exactly the assigns that were proved, and a
  component's raise, loop or runaway heap takes down only its proof.

  **The markup proved is the markup placed** (spec/01 §3.3): a proof answers what it
  rendered, `t:placed/0`, and the page places it without rendering the component again.
  A proof is `Macaw.Data.Bounded.run/2` of `render/3`, under a timeout and a reduction
  cap, its process's heap limited with `kill: true`. A failed proof answers
  `{:crashed, reason}`:

    * `{:raised, module}`, the exception's module, never its message, which may hold data
      (`:throw` for a throw and `:exit` for an exit, which have none);
    * `:killed`, its heap limit;
    * `:hung`, past its timeout;
    * `{:reductions, spent}`, past its reduction cap.
  """

  alias Macaw.Data.Bounded
  require Macaw.Live.Keyed, as: Keyed
  alias Phoenix.LiveView.Rendered

  @typedoc """
  What a proof rendered, as the page places it (`render/3`): a safe value written out to
  one binary, a keyed render (`Macaw.Live.Keyed`, such as macaw's built-in table answers)
  each part written out to a binary of its own, or the `%Phoenix.LiveView.Rendered{}` a HEEx render
  answered, proved whole.
  """
  @type placed :: {:safe, binary()} | Keyed.t() | Rendered.t()

  @typedoc "Why a proof failed."
  @type reason ::
          {:raised, module() | :throw | :exit} | :killed | :hung | {:reductions, pos_integer()}

  @doc """
  A pure cell's render proved (spec/01 §3.3): `{:ok, placed}`, what it rendered as
  `render/3` answers it, or `{:crashed, reason}`. `opts`: `timeout:` (ms, `1_000`),
  `reductions:` (`50_000_000`) and `heap:` (the process's heap limit in words, none by
  default).
  """
  @spec pure(module(), atom(), map(), keyword()) :: {:ok, placed()} | {:crashed, reason()}
  def pure(module, kind, assigns, opts \\ [])
      when is_atom(module) and is_atom(kind) and is_map(assigns),
      do: run(fn -> render(module, kind, assigns) end, opts)

  @doc """
  A component's render, whole, as the page places it (spec/01 §3.3). It is the proof's
  work, run in the proof's process; whatever it raises fails the proof.

    * **A safe value** is written out (`Phoenix.HTML.Safe.to_iodata/1`) to one binary,
      `{:safe, binary}`, which the page places whole: the proof's answer and the
      component's update copy its reference, never the markup.
    * **A keyed render** (`Macaw.Live.Keyed`, the shape macaw's built-in table answers,
      macaw#434) is answered as the struct, its head, gaps and tail and each row's markup written out
      to a binary of its own, so the page places the rows by key (a one-row change sends
      that row) and copies each part's reference, never its markup.
    * **A `%Phoenix.LiveView.Rendered{}`** (a HEEx render) is written out whole, which
      proves it, and answered as it is, so LiveView's change tracking is kept: placed, it
      evaluates in the page only what that tracking finds changed (a keyed comprehension
      its changed entries, an entry whose variables equal those it last sent not at all),
      the same assigns' expressions, which rendered whole here.

  `opts`: `rows: {live, viewer}` writes a keyed render's rows through the supervisor
  `live`'s render memo (`Macaw.Live.Renders.written/3`), each row it holds taken as held.
  `held: {kept, memo}` hands the render the rows its page holds as macaw_component's
  `held` assign (spec/01 §3.4, macaw#465): `kept`, the rows the page kept beside the cell
  (`Macaw.Live.Keyed.kept/2`) or `nil`, merged into, when `memo` is `{live, scope,
  viewer}`, the rows the memo holds under that scope (`Macaw.Live.Renders.held/3`), read
  here, in the proof's process. A render that isn't keyed ignores them.
  """
  @spec render(module(), atom(), map(), keyword()) :: placed()
  def render(module, kind, assigns, opts \\ [])
      when is_atom(module) and is_atom(kind) and is_map(assigns) and is_list(opts) do
    case module.render(kind, handed(assigns, Keyword.get(opts, :held))) do
      %Rendered{} = rendered ->
        _proved = Phoenix.HTML.Safe.to_iodata(rendered)
        rendered

      keyed when Keyed.keyed?(keyed) ->
        case Keyword.fetch(opts, :rows) do
          {:ok, {live, viewer}} -> Macaw.Live.Renders.written(live, viewer, keyed)
          :error -> Keyed.written(keyed)
        end

      html ->
        {:safe, html |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()}
    end
  end

  # The render's assigns with the rows its page holds (`render/4`'s `held:`).
  defp handed(assigns, nil), do: assigns
  defp handed(assigns, {nil, nil}), do: assigns
  defp handed(assigns, {kept, nil}), do: Map.put(assigns, :held, kept)

  defp handed(assigns, {kept, {live, scope, viewer}}),
    do:
      Map.put(
        assigns,
        :held,
        Map.merge(Macaw.Live.Renders.held(live, scope, viewer), kept || %{})
      )

  @doc """
  A contained cell's value built and its render proved before the socket connects (spec/01
  §3.3), where no cell process exists: `{:ok, value, placed}` (`render/3`'s), or
  `{:crashed, reason}`.
  One bounded process runs the value's whole path as `Macaw.Surface.render/3` builds it,
  `init/2`, every delivery in slot order, every bound value in name order (the handed
  selection last), then `size/2`, and renders it with the seven assigns. It never ticks.

  `inputs`: `settings:` (the cell's validated settings, each bound parameter at its
  default), `context:`, `deliveries:` (`%{slot => delivery}`), `bound:` (`%{name =>
  value}`, `:selection` for the handed selection), `size:` and `assigns:` (the render
  assigns `context`, `settings`, `declarations`, `drawn` and `prepared`). `opts` are `pure/4`'s.
  """
  @spec contained(module(), atom(), map(), keyword()) ::
          {:ok, term(), placed()} | {:crashed, reason()}
  def contained(module, kind, inputs, opts \\ [])
      when is_atom(module) and is_atom(kind) and is_map(inputs) do
    case run(contained_thunk(module, kind, inputs), opts) do
      {:ok, {value, placed}} -> {:ok, value, placed}
      {:crashed, reason} -> {:crashed, reason}
    end
  end

  @doc false
  # A cell's assigns with each slot's read resolved from its manager's table (spec/03
  # §2.2): the deliveries the page doesn't hold, read in the proof's process and dropped
  # with it. `{:held, assigns}`, each slot the delivery its read names; `{:unheld,
  # assigns}` when a window has moved since its read (its manager's current one rendered)
  # or is no longer held (left out, the cell drawn `loading`).
  @spec resolved(map()) :: {:held | :unheld, map()}
  def resolved(%{deliveries: reads} = assigns) do
    case Macaw.Live.Manager.Read.resolve_all(reads) do
      {deliveries, true} ->
        {:held, %{assigns | deliveries: deliveries}}

      {deliveries, false} ->
        drawn = if map_size(deliveries) < map_size(reads), do: :loading, else: assigns.drawn
        {:unheld, %{assigns | deliveries: deliveries, drawn: drawn}}
    end
  end

  def resolved(assigns), do: {:held, assigns}

  @doc false
  # A pure cell's proof over the page's assigns: its reads resolved (`resolved/1`) and its
  # render, `placed`, or `{:unheld, placed}` for a render of other rows than its reads name,
  # which no memo keeps under their key; the page's next read of the moved window proves
  # it again.
  # `opts` are `render/4`'s.
  @spec pure_thunk(module(), atom(), map(), keyword()) :: (-> placed() | {:unheld, placed()})
  def pure_thunk(module, kind, assigns, opts \\ []) do
    fn ->
      case resolved(assigns) do
        {:held, resolved} -> render(module, kind, resolved, opts)
        {:unheld, resolved} -> {:unheld, render(module, kind, resolved, opts)}
      end
    end
  end

  @doc false
  # `contained/4`'s work as a thunk, `{value, placed}`, for `many/2`.
  @spec contained_thunk(module(), atom(), map()) :: (-> {term(), placed()})
  def contained_thunk(module, kind, inputs) do
    fn ->
      value = Macaw.Component.init(module, inputs.settings, inputs.context)
      batch = %{deliveries: inputs.deliveries, bound: inputs.bound, size: inputs.size}
      {value, _held} = Macaw.Live.Cell.fold(module, value, Macaw.Live.Cell.empty(), batch)

      assigns =
        inputs.assigns
        |> Map.put(:deliveries, %{})
        |> Map.put(:value, value)

      {value, render(module, kind, assigns)}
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

  defp heap(words), do: Macaw.Live.Cell.heap(words)

  defp reason(:killed), do: :killed
  defp reason({%{__exception__: true, __struct__: module}, _stack}), do: {:raised, module}
  defp reason({{:nocatch, _value}, _stack}), do: {:raised, :throw}
  defp reason(_other), do: {:raised, :exit}
end
