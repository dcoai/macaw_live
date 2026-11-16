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
            params_done: false,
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
          params_done: boolean(),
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
  # halts, whatever it carries; every other event continues to the host's own clauses.
  # Routed by the instance the payload names, read at the page's now; an instance this page
  # doesn't hold, a payload that can't be read and an event the state refuses are dropped,
  # changing nothing (the payload is the viewer's).
  @spec handle_event(String.t(), term(), Phoenix.LiveView.Socket.t()) ::
          {:halt, Phoenix.LiveView.Socket.t()} | {:cont, Phoenix.LiveView.Socket.t()}
  def handle_event("mw-event", params, socket) do
    page = get(socket)

    with {:ok, instance} <- Macaw.State.instance(params),
         {:ok, {surface, _cell}} <- Map.fetch(page.instances, instance),
         held = Map.fetch!(page.surfaces, surface),
         now = Macaw.Live.Clock.now(held.env[:clock]),
         {:ok, event} <- Macaw.State.event(held.validated, params, now),
         {:ok, socket} <- apply_event(socket, surface, event, now) do
      {:halt, socket}
    else
      _dropped -> {:halt, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:cont, socket}

  @doc false
  # The runtime's `:handle_info` hook: a turn's answer and its end are the runtime's and
  # halt; everything else, the messages it hands the host among them, continues.
  @spec handle_info(term(), Phoenix.LiveView.Socket.t()) ::
          {:halt, Phoenix.LiveView.Socket.t()} | {:cont, Phoenix.LiveView.Socket.t()}
  def handle_info({ref, fetched}, socket) when is_reference(ref) do
    case get(socket) do
      %__MODULE__{turn: %{ref: ^ref}} ->
        Process.demonitor(ref, [:flush])
        {:halt, answered(socket, fetched)}

      _other ->
        {:cont, socket}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, socket) do
    case get(socket) do
      # A turn that crashed: the cells keep what they drew, and what waited is asked next.
      %__MODULE__{turn: %{ref: ^ref}} = page ->
        {:halt, next_turn(put(socket, %{page | turn: nil}), page.turn.waiting)}

      _other ->
        {:cont, socket}
    end
  end

  def handle_info(_message, socket), do: {:cont, socket}

  @doc false
  # The runtime's `:handle_params` hook, attached when a surface persists in the URL: the
  # params a visit arrived with are kept, as persistence writes into them, and each
  # surface persisted in the URL restores its state from them. Before the socket connects
  # the restored cells are the mount's first render; after, a change is a pulse.
  @spec handle_params(map(), String.t(), Phoenix.LiveView.Socket.t()) ::
          {:cont, Phoenix.LiveView.Socket.t()}
  def handle_params(params, _uri, socket) do
    page = %{get(socket) | params: params}
    socket = put(socket, page)

    socket =
      Enum.reduce(page.surfaces, socket, fn {name, held}, socket ->
        if Keyword.get(held.env[:persistence] || [], :module) == Macaw.State.Persistence.Url,
          do: restored(socket, name, held, params),
          else: socket
      end)

    {:cont, put(socket, %{get(socket) | params_done: true})}
  end

  defp restored(socket, name, held, params) do
    {:ok, state, _dropped} = Macaw.State.restore(held.state, Macaw.State.Persistence.Url, params)

    changed =
      for {key, value} <- state.values, Map.get(held.state.values, key) != value, do: key

    case changed do
      [] ->
        socket

      changed ->
        page = get(socket)

        socket =
          put(socket, %{page | surfaces: Map.put(page.surfaces, name, %{held | state: state})})

        pulse(socket, name, Enum.sort(changed), Macaw.Live.Clock.now(held.env[:clock]))
    end
  end

  # Whether the page has rendered to a connected client, so a change goes to a cell's
  # component by send_update/3. Before it, a change is part of the first render: fetched in
  # the call and written into the mounted surface. LiveView runs mount, then handle_params,
  # then the first render, so a page restoring from the URL is live after its first params.
  defp live?(socket) do
    page = get(socket)

    Phoenix.LiveView.connected?(socket) and
      (page.params_done or :handle_params not in page.hooks)
  end

  @doc false
  # An event applied to a mounted surface by §5's path from its step 3 (spec/01 §5): the
  # state's change, persisted, and its pulse. `{:ok, socket}`, or the state's faults with
  # nothing changed. A change of nothing stops here: nothing is fetched, rendered or sent.
  @spec apply_event(Phoenix.LiveView.Socket.t(), String.t(), Macaw.Data.Event.t(), DateTime.t()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | {:error, [Macaw.Layers.Fault.t(), ...]}
  def apply_event(socket, surface, event, now) do
    page = get(socket)
    held = Map.fetch!(page.surfaces, surface)

    # The scopes this process holds: a :shared state is its owner's (spec/04 §4,
    # dco-tek/macaw/macaw_live#6), applied there and carried back as an edge.
    case Macaw.State.apply(held.state, event, scopes: [:surface]) do
      {:ok, _state, []} ->
        {:ok, socket}

      {:ok, state, changed} ->
        held = %{held | state: state}
        socket = put(socket, %{page | surfaces: Map.put(page.surfaces, surface, held)})
        {:ok, socket |> persisted(surface, held) |> pulse(surface, changed, now)}

      {:error, faults} ->
        {:error, faults}
    end
  end

  # The changed state written to the host's persistence (spec/01 §5 step 4): the URL through
  # push_patch to the host's path, a session handed to the host, which alone can write it.
  defp persisted(socket, surface, held) do
    case held.env[:persistence] do
      nil ->
        socket

      persistence ->
        case Keyword.fetch!(persistence, :module) do
          Macaw.State.Persistence.Url ->
            params =
              Macaw.State.persist(held.state, Macaw.State.Persistence.Url, get(socket).params)

            Phoenix.LiveView.push_patch(socket, to: Keyword.fetch!(persistence, :to).(params))

          Macaw.State.Persistence.None ->
            socket

          module ->
            send(
              self(),
              {:macaw_live, :session, surface, Macaw.State.persist(held.state, module, %{})}
            )

            socket
        end
    end
  end

  @doc false
  # A pulse on a surface's changed states (spec/01 §5 step 6), run at once, with no
  # debounce: the cells whose bound settings changed and whose slots didn't render now;
  # the slots whose requests moved are asked in a turn, and their cells render when the
  # answer arrives, once each.
  @spec pulse(Phoenix.LiveView.Socket.t(), String.t(), [String.t()], DateTime.t()) ::
          Phoenix.LiveView.Socket.t()
  def pulse(socket, surface, changed, now) do
    page = %{get(socket) | now: now}
    socket = put(socket, page)
    held = Map.fetch!(page.surfaces, surface)
    affected = Macaw.State.affected(held.state, changed)
    fetching = affected.fetch |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    socket
    |> rendered(surface, affected.render -- fetching, %{})
    |> ask(surface, fetching)
  end

  @doc false
  # The named cells of a surface rendered at the page's now with their deliveries as held,
  # `fetched` replacing those just answered, each proved, and each whose outcome moved sent
  # to its component with the next sequence, in reading order (spec/01 §3.2, §5).
  @spec rendered(Phoenix.LiveView.Socket.t(), String.t(), [String.t()], map()) ::
          Phoenix.LiveView.Socket.t()
  def rendered(socket, _surface, [], _fetched), do: socket

  def rendered(socket, surface, names, fetched) do
    page = get(socket)
    held = Map.fetch!(page.surfaces, surface)
    names = Enum.filter(held.order, &(&1 in names))

    fetched =
      held.cells
      |> Map.new(fn {name, cell} ->
        {name, %{deliveries: cell.assigns.deliveries, drawn: cell.assigns.drawn}}
      end)
      |> Map.merge(fetched)

    case proved(held, fetched, names, page.now) do
      {:ok, cells} ->
        connected? = live?(socket)

        {cells, socket} =
          Enum.map_reduce(cells, socket, &updated(&1, &2, held, surface, connected?))

        held = %{held | cells: Map.merge(held.cells, Map.new(cells, &{&1.name, &1}))}
        put(socket, %{page | surfaces: Map.put(page.surfaces, surface, held)})

      {:error, _faults} ->
        socket
    end
  end

  # A cell's new outcome reaches its component only when it moved: connected, by
  # send_update/3 with the next sequence; before the socket connects, as the mounted
  # surface's init, which the first render reads.
  defp updated(cell, socket, held, surface, connected?) do
    old = Map.fetch!(held.cells, cell.name)

    cond do
      cell.assigns == old.assigns and cell.drawn == old.drawn ->
        {old, socket}

      connected? ->
        cell = %{cell | seq: old.seq + 1}

        Phoenix.LiveView.send_update(Macaw.Live.CellComponent,
          id: cell.instance,
          update: %{
            module: cell.module,
            kind: cell.kind,
            assigns: cell.assigns,
            seq: cell.seq,
            drawn: cell.drawn
          }
        )

        {cell, socket}

      true ->
        {cell, remounted(socket, surface, cell)}
    end
  end

  defp remounted(socket, surface, cell) do
    mounted = socket.assigns.macaw
    entry = Map.fetch!(mounted.surfaces, surface)

    cells =
      Enum.map(entry.cells, fn
        %{instance: instance} = placed when instance == cell.instance ->
          %{
            placed
            | init: %{
                module: cell.module,
                kind: cell.kind,
                assigns: cell.assigns,
                seq: cell.seq,
                drawn: cell.drawn
              }
          }

        placed ->
          placed
      end)

    Phoenix.Component.assign(socket, :macaw, %{
      mounted
      | surfaces: Map.put(mounted.surfaces, surface, %{entry | cells: cells})
    })
  end

  # The named cells' slots asked in a turn off the page's process (spec/03 §2.1): one turn
  # at a time; while one runs, what more is asked waits and is asked once in the turn after.
  @doc false
  @spec ask(Phoenix.LiveView.Socket.t(), String.t(), [String.t()]) :: Phoenix.LiveView.Socket.t()
  def ask(socket, _surface, []), do: socket

  def ask(socket, surface, names) do
    page = get(socket)
    names = MapSet.new(names)

    case page.turn do
      nil ->
        if live?(socket),
          do: start_turn(socket, surface, names),
          else: fetched_now(socket, surface, names)

      turn ->
        waiting = Map.update(turn.waiting, surface, names, &MapSet.union(&1, names))
        put(socket, %{page | turn: %{turn | waiting: waiting}})
    end
  end

  # Before the socket connects, what the first render shows is fetched in the request,
  # as the mount fetched, and rendered into the mounted surface (spec/01 §2 step 4).
  defp fetched_now(socket, surface, names) do
    {validated, env} = fetching(get(socket), surface, names)
    fetched = Macaw.Surface.fetch(validated, env)
    rendered(socket, surface, MapSet.to_list(names), fetched)
  end

  # The fetch of the named cells alone, as fetch/2 fetches them, at the page's now.
  defp fetching(page, surface, names) do
    held = Map.fetch!(page.surfaces, surface)
    now = page.now || held.now
    order = Enum.filter(held.order, &MapSet.member?(names, &1))
    {%{held.validated | order: order}, fetch_env(held.env, held.state, now)}
  end

  defp start_turn(socket, surface, names) do
    page = get(socket)
    held = Map.fetch!(page.surfaces, surface)
    {validated, env} = fetching(page, surface, names)

    task =
      Task.Supervisor.async_nolink(tasks(held.env), fn -> Macaw.Surface.fetch(validated, env) end)

    put(socket, %{
      page
      | turn: %{ref: task.ref, pid: task.pid, surface: surface, cells: names, waiting: %{}}
    })
  end

  # A turn's answer: its cells render with their new deliveries, but for a cell asked
  # again since, which renders once, with both, after the turn that follows.
  defp answered(socket, fetched) do
    page = get(socket)
    %{surface: surface, cells: cells, waiting: waiting} = page.turn
    socket = put(socket, %{page | turn: nil})
    again = Map.get(waiting, surface, MapSet.new())

    socket =
      if Map.has_key?(page.surfaces, surface) do
        now = MapSet.difference(cells, again)
        rendered(socket, surface, MapSet.to_list(now), Map.take(fetched, MapSet.to_list(now)))
      else
        socket
      end

    next_turn(socket, waiting)
  end

  defp next_turn(socket, waiting) do
    page = get(socket)

    case Enum.find(waiting, fn {surface, _names} -> Map.has_key?(page.surfaces, surface) end) do
      nil ->
        socket

      {surface, names} ->
        rest = Map.delete(waiting, surface)
        socket = start_turn(socket, surface, names)
        page = get(socket)
        put(socket, %{page | turn: %{page.turn | waiting: rest}})
    end
  end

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
