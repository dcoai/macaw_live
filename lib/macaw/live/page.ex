defmodule Macaw.Live.Page do
  @moduledoc """
  The runtime's value a page process holds (spec/01 §4.1), in the socket's private data
  (`Phoenix.LiveView.put_private/3`), never an assign, so a change to it renders nothing by
  itself. Its loop is visualize's `Visualize.Board.Server`'s, adapted; its state is
  replaced by `Macaw.State` (spec/08).

  | Field | Holds |
  |---|---|
  | `surfaces` | by name: the validated surface, its `Macaw.State`, its env, its readers, and per cell its last proved assigns, its pending inputs, its process and restarts |
  | `monitors` | one `Macaw.Data.Monitor` per source the page reads (spec/03 §2) |
  | `derived` | the page's `Macaw.Data.Derived.Engine`, when any derived source is declared (spec/03 §3) |
  | `mirrors` | the values of other processes' nodes this page reads, each with its sequence (spec/04 §1) |
  | `turn` | the running turn, its waiting marks, or `nil` (spec/03 §2.1) |
  | `pulse` | the marks waiting for the next pulse and its timer (spec/03 §3) |
  | `instances` | each mounted cell's instance id to its surface and cell |
  | `now` | the instant of the last pulse (spec/01 §7) |

  **It holds no copy of a value another place holds:** a state's values are its
  `Macaw.State`'s, a delivery is its monitor's or, once proved, its cell's assigns'.
  """

  defstruct surfaces: %{},
            monitors: %{},
            derived: nil,
            mirrors: %{},
            turn: nil,
            pulse: nil,
            instances: %{},
            now: nil,
            params: %{},
            hooks: []

  @typedoc """
  A cell as the page holds it: its name, instance, module, kind and classes, the assigns it
  last rendered (proved, or tried and failed), the outcome of that proof, the sequence its
  component last took, and for a contained cell its process and restarts.
  """
  @type cell :: %{
          name: String.t(),
          instance: String.t(),
          module: module(),
          kind: atom(),
          classes: String.t(),
          assigns: map(),
          drawn: :ok | {:crashed, term()},
          seq: non_neg_integer(),
          pending: term(),
          pid: pid() | nil,
          restarts: non_neg_integer()
        }

  @typedoc "One mounted surface as the page holds it."
  @type surface :: %{
          validated: Macaw.Surface.Validated.t(),
          state: Macaw.State.t(),
          env: keyword(),
          readers: [map()],
          order: [String.t()],
          cells: %{String.t() => cell()}
        }

  @type t :: %__MODULE__{
          surfaces: %{String.t() => surface()},
          monitors: map(),
          derived: term(),
          mirrors: map(),
          turn: term(),
          pulse: term(),
          instances: %{String.t() => {String.t(), String.t()}},
          now: DateTime.t() | nil,
          params: map(),
          hooks: [atom()]
        }

  @key :macaw_live

  @doc false
  # The page a socket holds, or `nil` for one the runtime never mounted.
  @spec get(Phoenix.LiveView.Socket.t()) :: t() | nil
  def get(%Phoenix.LiveView.Socket{private: private}), do: Map.get(private, @key)

  @doc false
  @spec put(Phoenix.LiveView.Socket.t(), t()) :: Phoenix.LiveView.Socket.t()
  def put(socket, %__MODULE__{} = page), do: Phoenix.LiveView.put_private(socket, @key, page)

  @doc false
  # A surface added under its name, its cells' instances indexed.
  @spec put_surface(t(), String.t(), surface()) :: t()
  def put_surface(%__MODULE__{} = page, name, surface) do
    instances =
      for {cell, %{instance: instance}} <- surface.cells,
          into: page.instances,
          do: {instance, {name, cell}}

    %{page | surfaces: Map.put(page.surfaces, name, surface), instances: instances}
  end

  @doc false
  # A surface removed, with its instances.
  @spec drop_surface(t(), String.t()) :: t()
  def drop_surface(%__MODULE__{} = page, name) do
    instances = for {i, {s, _c} = at} <- page.instances, s != name, into: %{}, do: {i, at}
    %{page | surfaces: Map.delete(page.surfaces, name), instances: instances}
  end

  @doc false
  # A surface fetched once with `Macaw.Surface.fetch/2` at `now`, its readers and chrome,
  # and every cell built and proved (spec/01 §2 step 4, §3.3): `{:ok, surface, chrome}`.
  @spec build(Macaw.Surface.Validated.t(), Macaw.State.t(), keyword(), DateTime.t()) ::
          {:ok, map(), Macaw.Surface.chrome()} | {:error, [Macaw.Layers.Fault.t(), ...]}
  def build(validated, state, env, now) do
    fetch_env = fetch_env(env, state, now)

    with {:ok, readers} <- Macaw.Surface.readers(validated, fetch_env),
         {:ok, chrome} <- Macaw.Surface.chrome(validated, render_env(env, state, now)) do
      fetched = Macaw.Surface.fetch(validated, fetch_env)

      held = %{
        validated: validated,
        state: state,
        env: env,
        readers: readers,
        order: validated.order,
        cells: %{},
        now: now
      }

      with {:ok, cells} <- proved(held, fetched, validated.order, now) do
        {:ok, %{held | cells: Map.new(cells, &{&1.name, &1})}, chrome}
      end
    end
  end

  @doc false
  # What fetch/2 and readers/2 read of a mounted surface's env.
  @spec fetch_env(keyword(), Macaw.State.t(), DateTime.t()) :: keyword()
  def fetch_env(env, state, now) do
    env
    |> Keyword.take([:sources, :ceiling, :viewer, :width, :row_height, :timeout])
    |> Keyword.merge(now: now, state: state)
  end

  @doc false
  # What cells/3 and chrome/2 read: the mode the socket gave, and links only without one.
  @spec render_env(keyword(), Macaw.State.t(), DateTime.t()) :: keyword()
  def render_env(env, state, now) do
    rendered =
      env
      |> Keyword.take([:theme, :heading_level, :width, :row_height, :mode])
      |> Keyword.merge(now: now, state: state)

    if env[:mode] == :socketless and env[:links],
      do: Keyword.put(rendered, :links, env[:links]),
      else: rendered
  end

  @doc false
  # The named cells of a held surface built from `fetched` at `now` and proved, each in a
  # process of its own and several at once (spec/01 §3.3): `{:ok, [cell]}` in the order
  # named, each with its proved assigns or its crash. The page's process builds only what
  # runs no component code: a contained cell's value is built in its proof, as render/3
  # builds it, by its transitions over `fetched` (spec/02 builds it in the cell's process).
  # A cell whose assigns equal the ones it last tried keeps its outcome and is not proved
  # again (spec/01 §3.3: the same assigns would fail the same way).
  @spec proved(map(), map(), [String.t()], DateTime.t()) ::
          {:ok, [cell()]} | {:error, [Macaw.Layers.Fault.t(), ...]}
  def proved(held, fetched, names, now) do
    renv = render_env(held.env, held.state, now)
    validated = held.validated
    contained = for name <- names, contained?(validated, name), into: %{}, do: {name, nil}

    with {:ok, specs} <-
           Macaw.Surface.cells(validated, fetched, Keyword.put(renv, :values, contained)) do
      wanted = MapSet.new(names)
      specs = Enum.filter(specs, &MapSet.member?(wanted, &1.name))

      {tried, untried} =
        Enum.split_with(specs, fn spec ->
          case Map.fetch(held.cells, spec.name) do
            {:ok, cell} -> cell.assigns == spec.assigns and not Map.has_key?(contained, spec.name)
            :error -> false
          end
        end)

      outcomes =
        untried
        |> Enum.map(fn spec ->
          {spec.name, thunk(spec, Map.has_key?(contained, spec.name), validated, fetched, renv),
           proof_opts(held, spec.name)}
        end)
        |> Macaw.Live.Proof.many(tasks(held.env))
        |> Map.new()

      cells =
        Enum.map(specs, fn spec ->
          if spec in tried,
            do: Map.fetch!(held.cells, spec.name),
            else: outcome(held, spec, Map.fetch!(outcomes, spec.name))
        end)

      {:ok, cells}
    end
  end

  defp contained?(validated, name),
    do: Map.fetch!(validated.cells, name).declarations.isolation == :contained

  # A pure cell's proof renders its assigns; a contained cell's builds its value by
  # render/3's path and renders it, answering the assigns it rendered.
  defp thunk(spec, false, _validated, _fetched, _renv) do
    fn ->
      spec.module.render(spec.kind, spec.assigns) |> Phoenix.HTML.Safe.to_iodata()
      spec.assigns
    end
  end

  defp thunk(spec, true, validated, fetched, renv) do
    fn ->
      {:ok, specs} = Macaw.Surface.cells(validated, fetched, renv)
      built = Enum.find(specs, &(&1.name == spec.name))
      built.module.render(built.kind, built.assigns) |> Phoenix.HTML.Safe.to_iodata()
      built.assigns
    end
  end

  defp outcome(held, spec, outcome) do
    {assigns, drawn} =
      case outcome do
        {:ok, assigns} -> {assigns, :ok}
        {:crashed, reason} -> {spec.assigns, {:crashed, reason}}
      end

    previous = Map.get(held.cells, spec.name)

    %{
      name: spec.name,
      instance: spec.instance,
      module: spec.module,
      kind: spec.kind,
      classes: spec.classes,
      assigns: assigns,
      drawn: drawn,
      seq: if(previous, do: previous.seq, else: 0),
      pending: nil,
      pid: nil,
      restarts: 0
    }
  end

  defp tasks(env), do: Macaw.Live.Supervisor.child(Keyword.fetch!(env, :live), :tasks)

  # A cell's proof bounds: the env's, its heap the derivation over its slots' budgets
  # (spec/02 §6).
  defp proof_opts(held, name) do
    env = held.env
    budgets = for %{cell: ^name} = reader <- held.readers, do: budget(reader)

    [
      timeout: env[:render_timeout],
      reductions: env[:render_reductions],
      heap: Macaw.Live.Proof.limit(budgets, env[:ceiling], env[:max_heap])
    ]
  end

  defp budget(%{reader: {kind, _name, request}}) when kind in [:source, :derived],
    do: request.budget

  defp budget(_reader), do: 0

  @doc false
  # The runtime's `:handle_event` hook (spec/01 §5): `"mw-event"` is the runtime's and
  # halts; every other event continues to the host's own clauses.
  @spec handle_event(String.t(), term(), Phoenix.LiveView.Socket.t()) ::
          {:halt, Phoenix.LiveView.Socket.t()} | {:cont, Phoenix.LiveView.Socket.t()}
  def handle_event("mw-event", _params, socket), do: {:halt, socket}
  def handle_event(_event, _params, socket), do: {:cont, socket}

  @doc false
  # The runtime's `:handle_info` hook: its own messages halt, everything else continues.
  @spec handle_info(term(), Phoenix.LiveView.Socket.t()) ::
          {:halt, Phoenix.LiveView.Socket.t()} | {:cont, Phoenix.LiveView.Socket.t()}
  def handle_info(_message, socket), do: {:cont, socket}

  @doc false
  # The runtime's `:handle_params` hook, attached when a surface persists in the URL.
  @spec handle_params(map(), String.t(), Phoenix.LiveView.Socket.t()) ::
          {:cont, Phoenix.LiveView.Socket.t()}
  def handle_params(_params, _uri, socket), do: {:cont, socket}

  @doc false
  # The runtime's present state (spec/01 §6): per surface its state values, per cell its
  # drawn state, crash reason, process, restarts and last sequence; the monitors' statuses
  # by reader; the turn's state; the edges' sequences.
  @spec info(t()) :: map()
  def info(%__MODULE__{} = page) do
    %{
      now: page.now,
      surfaces:
        Map.new(page.surfaces, fn {name, surface} ->
          {name,
           %{
             state: Macaw.State.values(surface.state),
             cells:
               Map.new(surface.cells, fn {cell, held} ->
                 {cell,
                  %{
                    instance: held.instance,
                    drawn: drawn(held),
                    reason: reason(held.drawn),
                    pid: held.pid,
                    restarts: held.restarts,
                    seq: held.seq
                  }}
               end)
           }}
        end),
      monitors: Map.new(page.monitors, fn {source, monitor} -> {source, monitor} end),
      turn: turn(page.turn),
      edges: Map.new(page.mirrors, fn {node, %{seq: seq}} -> {node, seq} end)
    }
  end

  defp drawn(%{drawn: {:crashed, _reason}}), do: :crashed
  defp drawn(%{assigns: %{drawn: drawn}}), do: drawn

  defp reason({:crashed, reason}), do: reason
  defp reason(:ok), do: nil

  defp turn(nil), do: :idle
  defp turn(%{cells: cells, waiting: waiting}), do: %{running: cells, waiting: waiting}
end
