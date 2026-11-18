defmodule Macaw.Live.Page do
  @moduledoc """
  The runtime's value a page process holds (spec/01 §4.1), in the socket's private data
  (`Phoenix.LiveView.put_private/3`), never an assign, so a change to it renders nothing by
  itself. Its loop is visualize's `Visualize.Board.Server`'s, adapted; its state is
  replaced by `Macaw.State` (spec/08).

  | Field | Holds |
  |---|---|
  | `surfaces` | by name: the validated surface, its `Macaw.State`, its env, its readers, and per cell its last proved assigns, its pending inputs, its process and restarts |
  | `monitors` | one `Macaw.Data.Monitor` per source the page reads, by `Macaw.Live.Data.key/2` (spec/03 §2) |
  | `readers` | each reader's name in its monitor to its surface, cell, slot and monitor (spec/03 §1) |
  | `derived` | by surface, its `Macaw.Data.Derived.Engine`, when it declares derived sources (spec/03 §3) |
  | `mirrors` | the values of other processes' nodes this page reads, each with its sequence (spec/04 §1) |
  | `scopes` | the scopes past `:surface` and `:shared` (spec/04 §5): the visit joined for `:session`, the page's `:page` owner and its readers, and each surface's `:viewer` carrier |
  | `place` | for a page `Macaw.Live.mount_page/3` mounted or a persistent region, its place in the page DAG across processes: its holder, the graph, its exports edge and its readers, and the exports edges it reads (spec/04 §2, §3, §6) |
  | `pools` | by key, each cross-page pool its readers join: the pool's process, the mirror of its delivery and its readers' budgets (spec/03 §6) |
  | `turn` | the running turns by monitor key, each a `Macaw.Live.Turn` (spec/03 §2.1) |
  | `pulse` | the marks waiting for the next pulse and its timer, a `Macaw.Live.Pulse` (spec/03 §3) |
  | `waiting` | the cells whose slots were asked, rendered once their monitors' turns answer (spec/03 §3) |
  | `due` | each monitor's next due tick, its monotonic ms and timer (spec/03 §2) |
  | `early` | the pushes of a subscription a running turn made, kept until it answers (spec/03 §4) |
  | `topics` | the source names whose change notifications the page hears (spec/03 §7) |
  | `instances` | each mounted cell's instance id to its surface and cell |
  | `processes` | each contained cell process's monitor to its instance (spec/02 §5) |
  | `now` | the instant of the last pulse (spec/01 §7) |
  | `config` | the page's live settings, from its first mount: `live:`, `clock:`, `tick:`, `timeout:`, `debounce:` |
  | `turned` | the reductions its turns have spent, summed (spec/07 §0) |
  | `shortcuts` | the shortcuts each mounted instance declares, the page's registry built from them and the viewer's `shortcuts` preference (spec/05 §6) |
  | `stream` | a connected page's binary stream: its topic and token, and the joined channel's pid and monitor, or nil before it connects (spec/05 §9) |

  **It holds no copy of a value another place holds:** a state's values are its
  `Macaw.State`'s, a delivery is its monitor's or, once proved, its cell's assigns'.
  """

  defstruct surfaces: %{},
            monitors: %{},
            readers: %{},
            derived: %{},
            mirrors: %{},
            scopes: Macaw.Live.Page.Scopes.new(),
            place: nil,
            pools: %{},
            turn: %{},
            pulse: nil,
            waiting: %{},
            due: %{},
            early: [],
            topics: MapSet.new(),
            instances: %{},
            processes: %{},
            now: nil,
            config: [],
            turned: 0,
            params: %{},
            params_done: false,
            hooks: [],
            shortcuts: %{declared: %{}, registry: nil, preference: %{}},
            stream: nil

  @typedoc """
  A cell as the page holds it: its name, instance, module, kind and classes, the assigns it
  last rendered (proved, or tried and failed), the outcome of that proof (`:loading` for a
  contained cell whose process has not answered yet), the sequence its component last took,
  and for a contained cell its pending inputs, its process, its restarts and its `run`, the
  page's side of the process (spec/02 §3).
  """
  @type cell :: %{
          name: String.t(),
          instance: String.t(),
          module: module(),
          kind: atom(),
          classes: String.t(),
          assigns: map(),
          drawn: :ok | :loading | {:crashed, term()},
          seq: non_neg_integer(),
          pending: term(),
          pid: pid() | nil,
          restarts: non_neg_integer(),
          run: map() | nil
        }

  @typedoc "One mounted surface as the page holds it."
  @type surface :: %{
          validated: Macaw.Surface.Validated.t(),
          state: Macaw.State.t(),
          env: keyword(),
          readers: %{String.t() => [Macaw.Surface.reader_entry()]},
          order: [String.t()],
          cells: %{String.t() => cell()},
          positions: %{String.t() => non_neg_integer()},
          derived: MapSet.t(),
          sizes: %{String.t() => {number(), number()}},
          ratios: %{String.t() => number()},
          font: number() | nil
        }

  @type t :: %__MODULE__{
          surfaces: %{String.t() => surface()},
          monitors: %{Macaw.Live.Data.key() => Macaw.Data.Monitor.t()},
          readers: %{String.t() => {String.t(), String.t(), String.t(), Macaw.Live.Data.key()}},
          derived: map(),
          mirrors: map(),
          scopes: map(),
          place: map() | nil,
          pools: map(),
          turn: %{term() => Macaw.Live.Turn.t()},
          pulse: term(),
          waiting: %{{String.t(), String.t()} => true},
          due: %{term() => {integer(), reference(), reference()}},
          early: [tuple()],
          topics: MapSet.t(),
          instances: %{String.t() => {String.t(), String.t()}},
          processes: %{reference() => String.t()},
          now: DateTime.t() | nil,
          config: keyword(),
          turned: non_neg_integer(),
          params: map(),
          params_done: boolean(),
          hooks: [atom()],
          shortcuts: %{
            declared: %{String.t() => [map()]},
            registry: Macaw.Live.Shortcuts.t() | nil,
            preference: Macaw.Live.Shortcuts.preference()
          },
          stream:
            %{
              topic: String.t(),
              token: String.t(),
              pid: pid() | nil,
              ref: reference() | nil
            }
            | nil
        }

  @key :macaw_live

  # The scopes the page's `persistence:` carries: `:session` and `:viewer` state go through
  # their own carriers, the visit's and the viewer's (spec/04 §5), never into a URL.
  @carried [:surface, :page, :region, :shared]

  alias Macaw.Live.{Data, Pulse, Turn}
  alias Macaw.Live.Page.{Contained, Edges, Mirrors, Pools, Scopes}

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

    processes =
      for {_cell, %{run: %{ref: ref}, instance: instance}} <- surface.cells,
          is_reference(ref),
          into: page.processes,
          do: {ref, instance}

    %{
      page
      | surfaces: Map.put(page.surfaces, name, surface),
        instances: instances,
        processes: processes
    }
  end

  @doc false
  # A surface removed, with its instances, its contained cells' processes stopped.
  @spec drop_surface(t(), String.t()) :: t()
  def drop_surface(%__MODULE__{} = page, name) do
    held = Map.fetch!(page.surfaces, name)
    Enum.each(held.cells, fn {_name, cell} -> Contained.stop(cell, held) end)
    page = page |> Mirrors.leave(name) |> Scopes.leave(name)
    page = page |> Data.leave(name, held, held.order) |> Data.leave_engine(name, held)
    page = Pulse.unscheduled(%{page | derived: Map.delete(page.derived, name)})
    page = Pulse.topics(page)
    waiting = for {{s, _c} = at, true} <- page.waiting, s != name, into: %{}, do: {at, true}
    page = %{page | waiting: waiting}
    instances = for {i, {s, _c} = at} <- page.instances, s != name, into: %{}, do: {i, at}

    processes =
      for {ref, instance} <- page.processes,
          Map.has_key?(instances, instance),
          into: %{},
          do: {ref, instance}

    %{
      page
      | surfaces: Map.delete(page.surfaces, name),
        instances: instances,
        processes: processes
    }
  end

  @doc false
  # A surface fetched once with `Macaw.Surface.fetch/2` at `now`, its readers and chrome,
  # and every cell built (spec/01 §2 step 4, §3.3): `{:ok, surface, chrome}`. Before the
  # socket connects every cell is proved; connected, each contained cell's process is
  # started with its inputs as its first batch and drawn `loading` until it answers
  # (spec/02 §1, spec/03 §9). Connected, its readers join the page's monitors, their first
  # turns run, and the mount waits up to `first_wait:` for them: what answered is built
  # with its data, what didn't is drawn `loading` and rendered when it answers.
  @spec build(t(), Macaw.Surface.Validated.t(), Macaw.State.t(), keyword(), DateTime.t()) ::
          {:ok, t(), map(), Macaw.Surface.chrome()} | {:error, [Macaw.Layers.Fault.t(), ...]}
  def build(page, validated, state, env, now) do
    fetch_env = fetch_env(env, state, now)

    with {:ok, readers} <- Macaw.Surface.readers(validated, fetch_env),
         {:ok, chrome} <- Macaw.Surface.chrome(validated, render_env(env, state, now)) do
      held = %{
        validated: validated,
        state: state,
        env: env,
        readers: Data.by_cell(readers),
        order: validated.order,
        positions: validated.order |> Enum.with_index() |> Map.new(),
        cells: %{},
        now: now,
        derived: Macaw.Live.Env.derived(env),
        sizes: %{},
        ratios: %{},
        font: nil
      }

      {page, fetched} =
        if env[:mode] == :live,
          do: first(page, held, now),
          else: {page, Macaw.Surface.fetch(validated, fetch_env)}

      with {:ok, held, chrome} <- built(held, fetched, chrome, now) do
        {:ok, page, held, chrome}
      end
    end
  end

  # A connected surface's first data (spec/03 §9): its readers in the page's monitors,
  # each monitor ticked in a turn, waited for up to `first_wait:`.
  defp first(page, held, now) do
    page = %{configured(page, held.env) | now: now}
    name = held.validated.surface.name
    # Held here already, so the page reads its readers while it waits; mount/3 puts it.
    page = %{page | surfaces: Map.put(page.surfaces, name, held)}
    {page, keys} = Data.join(page, name, held, held.order)
    {page, engine_keys} = engine(page, name, held)
    keys = MapSet.union(keys, engine_keys)
    deadline = Turn.deadline(page, held.env[:first_wait])
    page = Enum.reduce(keys, page, &Pulse.tick(&2, &1))
    page = Turn.await(page, MapSet.to_list(keys), deadline)
    page = Enum.reduce(keys, page, &Pulse.schedule(&2, &1))
    page = page |> Pulse.early() |> Pulse.shown_engine(name) |> Pulse.topics()
    {page, Data.entries(page, held, held.order)}
  end

  # A surface's derived sources' engine held by the page (spec/03 §3 stage 4), and its
  # readers of the sources it reads put in their monitors.
  defp engine(page, name, held) do
    case held.env[:derived] do
      nil ->
        {page, MapSet.new()}

      engine ->
        derived = %{
          engine: engine,
          outputs: Macaw.Data.Derived.Engine.outputs(engine),
          status: Macaw.Data.Derived.Engine.status(engine),
          timer: nil
        }

        Data.join_engine(%{page | derived: Map.put(page.derived, name, derived)}, name, held)
    end
  end

  # The page's live settings, taken from its first mount.
  defp configured(%__MODULE__{config: []} = page, env),
    do: %{page | config: Keyword.take(env, [:live, :clock, :tick, :timeout, :debounce])}

  defp configured(page, _env), do: page

  # Every cell built from its entry: before the socket connects, every cell proved;
  # connected, each contained cell's process started and the rest proved.
  defp built(held, fetched, chrome, now) do
    validated = held.validated

    {processes, rest} =
      if held.env[:mode] == :live,
        do: Enum.split_with(validated.order, &contained?(validated, &1)),
        else: {[], validated.order}

    with {:ok, proved} <- proved(held, fetched, rest, now),
         {:ok, started} <- started(held, fetched, processes, now) do
      cells = Map.new(proved ++ started, &{&1.name, &1})
      {:ok, %{held | cells: cells}, chrome}
    end
  end

  # The named contained cells of a connected mount, each with its process started on its
  # inputs and drawn `loading` until its first proved value (spec/02 §1).
  defp started(_held, _fetched, [], _now), do: {:ok, []}

  defp started(held, fetched, names, now) do
    with {:ok, specs} <- specs(held, fetched, names, now, true) do
      {:ok,
       Enum.map(specs, fn spec ->
         inputs =
           Contained.inputs(held.validated, held.state, spec, Map.fetch!(fetched, spec.name))

         cell = %{
           outcome(held, spec, {:ok, spec.assigns})
           | drawn: :loading,
             run: Contained.run(inputs)
         }

         Contained.start(cell, held, limit(held, spec.name))
       end)}
    end
  end

  # Each named cell as `Macaw.Surface.cell/4` builds it, one cell's input at that cell's
  # cost (spec/07 §6): `{:ok, [spec]}` in the order named. A contained cell is built without
  # its value (`values:`), which its proof or its process builds.
  defp specs(held, fetched, names, now, contained) do
    renv = render_env(held.env, held.state, now)
    validated = held.validated

    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, specs} ->
      env = if contained, do: Keyword.put(renv, :values, %{name => nil}), else: renv

      case Macaw.Surface.cell(validated, name, fetched, env) do
        {:ok, spec} -> {:cont, {:ok, [measured_context(held, name, spec) | specs]}}
        {:error, faults} -> {:halt, {:error, faults}}
      end
    end)
    |> case do
      {:ok, specs} -> {:ok, Enum.reverse(specs)}
      {:error, faults} -> {:error, faults}
    end
  end

  # What the client measured, in the cell's context (spec/05 §7): its size with `measured:
  # true`, the display's pixel ratio its hook reported, and the page's root font size. A
  # cell the client never measured keeps its declared size.
  defp measured_context(held, name, %{assigns: %{context: context} = assigns} = spec) do
    context =
      case Map.fetch(held.sizes, name) do
        {:ok, size} -> %{context | size: size, measured: true}
        :error -> context
      end

    context =
      case Map.fetch(held.ratios, name) do
        {:ok, ratio} -> %{context | ratio: ratio}
        :error -> context
      end

    context = if held.font, do: %{context | root_font_size: held.font}, else: context
    %{spec | assigns: %{assigns | context: context}}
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
  # runs no component code: a contained cell's value is built in its proof by
  # `Macaw.Live.Proof.contained/4`'s path, as render/3 builds it. A pure cell whose assigns
  # equal the ones it last tried keeps its outcome and is not proved again (spec/01 §3.3:
  # the same assigns would fail the same way).
  @spec proved(map(), map(), [String.t()], DateTime.t()) ::
          {:ok, [cell()]} | {:error, [Macaw.Layers.Fault.t(), ...]}
  def proved(_held, _fetched, [], _now), do: {:ok, []}

  def proved(held, fetched, names, now) do
    validated = held.validated
    {contained, pure} = Enum.split_with(names, &contained?(validated, &1))

    with {:ok, pure_specs} <- specs(held, fetched, pure, now, false),
         {:ok, contained_specs} <- specs(held, fetched, contained, now, true) do
      {tried, untried} =
        Enum.split_with(pure_specs, fn spec ->
          case Map.fetch(held.cells, spec.name) do
            {:ok, cell} -> cell.assigns == spec.assigns
            :error -> false
          end
        end)

      proofs =
        Enum.map(untried, &{&1.name, thunk(&1), proof_opts(held, &1.name)}) ++
          Enum.map(contained_specs, fn spec ->
            inputs = Contained.inputs(validated, held.state, spec, Map.fetch!(fetched, spec.name))
            {spec.name, contained_thunk(held, spec, inputs), proof_opts(held, spec.name)}
          end)

      outcomes = proofs |> Macaw.Live.Proof.many(tasks(held.env)) |> Map.new()

      built =
        Map.new(tried, &{&1.name, Map.fetch!(held.cells, &1.name)})
        |> Map.merge(
          Map.new(untried, &{&1.name, outcome(held, &1, Map.fetch!(outcomes, &1.name))})
        )
        |> Map.merge(
          Map.new(contained_specs, fn spec ->
            inputs = Contained.inputs(validated, held.state, spec, Map.fetch!(fetched, spec.name))
            cell = outcome(held, spec, Map.fetch!(outcomes, spec.name))
            {spec.name, %{cell | run: Contained.run(inputs)}}
          end)
        )

      {:ok, Enum.map(names, &Map.fetch!(built, &1))}
    end
  end

  defp contained?(validated, name),
    do: Map.fetch!(validated.cells, name).declarations.isolation == :contained

  # A pure cell's proof renders its assigns; a contained cell's builds its value by
  # render/3's path and renders it, answering the assigns it rendered.
  defp thunk(spec) do
    fn ->
      spec.module.render(spec.kind, spec.assigns) |> Phoenix.HTML.Safe.to_iodata()
      spec.assigns
    end
  end

  defp contained_thunk(held, spec, inputs) do
    work =
      Macaw.Live.Proof.contained_thunk(spec.module, spec.kind, %{
        settings: Map.fetch!(held.validated.cells, spec.name).settings,
        context: spec.assigns.context,
        deliveries: inputs.deliveries,
        bound: Contained.first(inputs).bound,
        size: inputs.size,
        assigns: inputs.assigns
      })

    fn ->
      {value, _iodata} = work.()
      Map.put(spec.assigns, :value, value)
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
      restarts: 0,
      run: nil
    }
  end

  defp tasks(env), do: Macaw.Live.Supervisor.child(Keyword.fetch!(env, :live), :tasks)

  # A cell's proof bounds: the env's, its heap the derivation over its slots' budgets
  # (spec/02 §6).
  defp proof_opts(held, name) do
    env = held.env

    [
      timeout: env[:render_timeout],
      reductions: env[:render_reductions],
      heap: limit(held, name)
    ]
  end

  # A cell's heap limit, derived from its slots' budgets (spec/02 §6).
  defp limit(held, name) do
    env = held.env
    budgets = for reader <- Map.get(held.readers, name, []), do: budget(reader)
    Macaw.Live.Cell.limit(budgets, env[:ceiling], env[:max_heap])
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

  # The runtime's own client events (spec/05 §7), read as untrusted input, each dropped
  # when it can't be read, never a raise, and never recorded.
  def handle_event("mw-size", params, socket) do
    read = Macaw.Live.Client.sizes(socket, params)
    socket = if read.font, do: font(socket, read.font), else: socket

    {:halt,
     Enum.reduce(read.sizes, socket, fn {instance, size, ratio}, socket ->
       measured(socket, instance, size, ratio)
     end)}
  end

  def handle_event("mw-request", params, socket) do
    case Macaw.Live.Client.request(socket, params) do
      {:ok, {instance, "mw:segments", %{token: token, keys: keys}}} ->
        {:halt, resend(socket, instance, token, keys)}

      {:ok, {instance, name, payload}} ->
        {:halt, request(socket, instance, name, payload)}

      :error ->
        {:halt, socket}
    end
  end

  def handle_event("mw-shortcut", params, socket) do
    page = get(socket)
    held = page.shortcuts

    with {:ok, {id, key}} <- Macaw.Live.Client.shortcut(params),
         %Macaw.Live.Shortcuts{} = registry <- held.registry,
         {:ok, preference} <- Macaw.Live.Shortcuts.change(registry, held.preference, id, key) do
      shortcuts = %{held | preference: preference}
      mounted = socket.assigns.macaw

      {:halt,
       socket
       |> put(%{page | shortcuts: shortcuts})
       |> Phoenix.Component.assign(:macaw, %{mounted | shortcuts: Macaw.Live.listed(shortcuts)})}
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
  def handle_info({ref, answer}, socket) when is_reference(ref) do
    case get(socket) && Pulse.answered(socket, ref, answer) do
      {:ok, socket} -> {:halt, socket}
      _other -> {:cont, socket}
    end
  end

  # A turn's liveness bound passed: it is killed, the page keeps the monitor it had with
  # the edits replayed, and ticks again at the next due time (spec/03 §2.1).
  def handle_info({:macaw_live, :turn_timeout, key, token}, socket),
    do: {:halt, Pulse.timed_out(socket, key, token)}

  # A monitor's tick came due (spec/03 §2): a poll, a retry, a sliding window.
  def handle_info({:macaw_live, :due, key, token}, socket),
    do: {:halt, Pulse.due(socket, key, token)}

  # The pulse's debounce passed: it runs with every mark waiting (spec/03 §3).
  def handle_info({:macaw_live, :pulse, token}, socket), do: {:halt, Pulse.fired(socket, token)}

  # A surface's derived pulse came due (spec/03 §3 stage 4).
  def handle_info({:macaw_live, :derived, surface, token}, socket),
    do: {:halt, Pulse.derived_due(socket, surface, token)}

  # A push from a source a monitor subscribed (spec/03 §4).
  def handle_info({:macaw_source, ref, _message} = message, socket) when is_reference(ref) do
    case get(socket) do
      %__MODULE__{} -> {:halt, Pulse.push(socket, message)}
      nil -> {:cont, socket}
    end
  end

  # A writer's notification that a source's data changed (spec/03 §7): every pool of it
  # refetched in a data pulse.
  def handle_info({:macaw_live, :changed, name}, socket) when is_binary(name) do
    case get(socket) do
      %__MODULE__{} -> {:halt, Pulse.notified(socket, name)}
      nil -> {:cont, socket}
    end
  end

  # The first wait's bound, passed after the mount stopped waiting.
  def handle_info({:macaw_live, :first_wait, _token}, socket), do: {:halt, socket}

  def handle_info({:DOWN, ref, :process, pid, reason}, socket) do
    page = get(socket)

    case page && Pulse.down(socket, ref) do
      # A turn that crashed: the page and its monitor as they were (spec/03 §2.1).
      {:ok, socket} ->
        {:halt, socket}

      _not_a_turn ->
        down(socket, page, ref, pid, reason)
    end
  end

  # A cross-page pool's broadcast (spec/03 §6).
  def handle_info({:macaw_live, :pool, key, seq, delivery}, socket) when is_integer(seq) do
    case get(socket) do
      %__MODULE__{} -> {:halt, Pools.received(socket, key, seq, delivery)}
      nil -> {:cont, socket}
    end
  end

  # The visit's publication (spec/04 §5), and a `:shared` owner's (spec/04 §1, §4).
  def handle_info({:macaw_live, :edge, key, seq, values}, socket)
      when is_integer(seq) and is_map(values) do
    case get(socket) do
      %__MODULE__{scopes: %{visit: %{mirror: %{key: ^key}}}} ->
        {:halt, Scopes.received(socket, seq, values)}

      # Another holder's exports (spec/04 §6), and a region's page's :page edge (§3).
      %__MODULE__{place: %{}} when elem(key, 0) == :exports ->
        {:halt, Edges.received(socket, key, seq, values)}

      %__MODULE__{scopes: %{page: %{mirror: %{key: ^key}}}} ->
        {:halt, Scopes.page_received(socket, seq, values)}

      %__MODULE__{} ->
        {:halt, Mirrors.received(socket, key, seq, values)}

      nil ->
        {:cont, socket}
    end
  end

  # A reader's call to the page (spec/04 §5): a region joining its `:page` edge.
  def handle_info({:macaw_live, :call, request, from}, socket) do
    case get(socket) do
      %__MODULE__{} ->
        {answer, socket} = Scopes.called(socket, request)
        :ok = Macaw.Live.Edge.reply(from, answer)
        {:halt, socket}

      nil ->
        {:cont, socket}
    end
  end

  # A region's `:page` write, forwarded to the page, which owns `:page` (spec/04 §5).
  def handle_info({:macaw_live, :apply, {:page, _transport} = key, surface, event}, socket) do
    case get(socket) do
      %__MODULE__{} -> {:halt, Scopes.applied(socket, key, surface, event)}
      nil -> {:cont, socket}
    end
  end

  # A reader leaving the page's `:page` edge.
  def handle_info({:macaw_live, :leave, {:page, _transport}, pid}, socket) when is_pid(pid) do
    case get(socket) do
      %__MODULE__{} -> {:halt, Scopes.left(socket, pid)}
      nil -> {:cont, socket}
    end
  end

  # The page DAG across processes (spec/04 §2, §3, §6): a reader's join of this holder's
  # exports edge and its owner's whole answer, another holder's registration, and a
  # region's ask for its content.
  def handle_info({:macaw_live, :join, {:exports, _t, _h} = key, pid}, socket) when is_pid(pid),
    do: placed(socket, &Edges.joined(&1, key, pid))

  def handle_info({:macaw_live, :whole, key, pid, seq, values}, socket) when is_pid(pid),
    do: placed(socket, &Edges.whole(&1, key, pid, seq, values))

  def handle_info({:macaw_live, :registered, holder, pid}, socket) when is_pid(pid),
    do: placed(socket, &Edges.registered(&1, holder, pid))

  def handle_info({:macaw_live, :region, name, pid}, socket) when is_pid(pid),
    do: placed(socket, &Edges.asked(&1, name, pid))

  # An owner's answer to a call that passed its deadline (`Macaw.Live.Edge`).
  def handle_info({:macaw_live, :reply, ref, _answer}, socket) when is_reference(ref),
    do: {:halt, socket}

  # A contained cell's answer to a batch (spec/02 §3), its drawing segments carried on the
  # page's stream when it is joined (spec/05 §9.3).
  def handle_info({:macaw_live, :proved, instance, seq, result}, socket) do
    page = get(socket)
    channel = channel(page)

    {:halt,
     put(socket, with_cell(page, instance, &Contained.answered(&1, seq, result, &2, channel)))}
  end

  # The page's stream joined (spec/05 §9.3): its channel monitored, replacing one joined
  # before, and every later drawing's changed segments carried on it.
  def handle_info({:macaw_live, :stream, pid}, socket) when is_pid(pid) do
    case get(socket) do
      %__MODULE__{stream: %{} = stream} = page ->
        if stream.ref, do: Process.demonitor(stream.ref, [:flush])
        stream = %{stream | pid: pid, ref: Process.monitor(pid)}
        {:halt, put(socket, %{page | stream: stream})}

      _other ->
        {:cont, socket}
    end
  end

  # A contained cell's backoff passed: it starts again (spec/02 §5).
  def handle_info({:macaw_live, :restart, instance, token}, socket) do
    page = get(socket)
    {:halt, put(socket, with_cell(page, instance, &Contained.restart(&1, token, &2)))}
  end

  # A ticking value's tick came due: it rides the cell's next batch (spec/02 §2.1).
  def handle_info({:macaw_live, :tick, instance, token}, socket) do
    page = get(socket)
    {:halt, put(socket, with_cell(page, instance, &Contained.tick(&1, token, &2)))}
  end

  # A hook's requests answered by the value: each pushed to the hook's element as
  # `"mw:answer"` (spec/05 §7), when they answer the batch in flight.
  def handle_info({:macaw_live, :answers, instance, seq, answers}, socket) do
    page = get(socket)

    current? =
      case Map.fetch(page.instances, instance) do
        {:ok, {surface, name}} ->
          Contained.current?(Map.fetch!(page.surfaces, surface).cells[name], seq)

        :error ->
          false
      end

    socket =
      if current?,
        do:
          Enum.reduce(answers, socket, fn {name, answer}, socket ->
            Phoenix.LiveView.push_event(socket, "mw:answer", %{
              instance: instance,
              name: name,
              answer: answer
            })
          end),
        else: socket

    {:halt, socket}
  end

  # A batch's liveness bound passed: the cell is killed (spec/02 §7).
  def handle_info({:macaw_live, :timeout, instance, token}, socket) do
    page = get(socket)
    {:halt, put(socket, with_cell(page, instance, &Contained.timeout(&1, token, &2)))}
  end

  def handle_info(_message, socket), do: {:cont, socket}

  defp placed(socket, fun) do
    case get(socket) do
      %__MODULE__{place: %{}} -> {:halt, fun.(socket)}
      _other -> {:cont, socket}
    end
  end

  # A pool or a `:shared` owner that ended: its readers rejoin the restarted one (spec/03
  # §6, spec/04 §4); else a contained cell's process.
  defp down(socket, %__MODULE__{stream: %{ref: ref} = stream} = page, ref, _pid, _reason) do
    {:halt, put(socket, %{page | stream: %{stream | pid: nil, ref: nil}})}
  end

  defp down(socket, page, ref, pid, reason) do
    with %__MODULE__{} <- page,
         :error <- Pools.down(socket, ref),
         :error <- Mirrors.down(socket, ref),
         :error <- Scopes.down(socket, ref, pid),
         :error <- Edges.down(socket, ref, pid) do
      down_cell(socket, page, ref, reason)
    else
      {:ok, socket} -> {:halt, socket}
      nil -> {:cont, socket}
    end
  end

  # A contained cell's process ended (spec/02 §5).
  defp down_cell(socket, %__MODULE__{processes: %{} = processes} = page, ref, reason)
       when is_map_key(processes, ref) do
    instance = Map.fetch!(processes, ref)
    page = %{page | processes: Map.delete(processes, ref)}
    {:halt, put(socket, with_cell(page, instance, &Contained.down(&1, reason, &2)))}
  end

  defp down_cell(socket, _page, _ref, _reason), do: {:cont, socket}

  @doc false
  # A hook's request to an instance's contained value (spec/05 §7): passed to its cell in
  # its next batch, after the batch's other inputs and before its tick. The page reads the
  # wire (`"mw-request"`, dco-tek/macaw/macaw_live#4) and calls this with what it took; an
  # instance it doesn't hold, or a pure one, takes nothing.
  @spec request(Phoenix.LiveView.Socket.t(), String.t(), String.t(), term()) ::
          Phoenix.LiveView.Socket.t()
  def request(socket, instance, name, payload) do
    page = get(socket)

    put(
      socket,
      with_cell(page, instance, fn
        %{run: %{}} = cell, held -> Contained.request(cell, name, payload, held)
        cell, _held -> cell
      end)
    )
  end

  # The page's joined channel, or nil.
  defp channel(%__MODULE__{stream: %{pid: pid}}), do: pid
  defp channel(_page), do: nil

  @doc false
  # The client's ask for segments of a drawing it holds only the keys of (spec/05 §9.4):
  # re-sent on the page's stream, or rendered as base64 in the cell's markup without one.
  @spec resend(Phoenix.LiveView.Socket.t(), String.t(), String.t(), [String.t()]) ::
          Phoenix.LiveView.Socket.t()
  def resend(socket, instance, token, keys) do
    page = get(socket)
    channel = channel(page)

    put(
      socket,
      with_cell(page, instance, fn cell, _held -> Contained.resend(cell, token, keys, channel) end)
    )
  end

  @doc false
  # A cell's measured size from the client (spec/03 §10, spec/05 §7), and the display's
  # pixel ratio when its hook reported one: set in the cell's context with `measured:
  # true`, its readers' budgets recomputed at it, each moved one asked of its monitor (a
  # budget-honoring source fetching again, another finished from its holding, a narrower
  # one reduced without a fetch), clamped to the ceiling, a contained cell's heap limit
  # raised at once, and the cell rendered again: a pure cell's render, a contained cell's
  # `size/2`. An instance the page doesn't hold, a size that isn't two positive numbers,
  # and a size and ratio equal to the ones it holds change nothing.
  @spec measured(Phoenix.LiveView.Socket.t(), String.t(), term(), number() | nil) ::
          Phoenix.LiveView.Socket.t()
  def measured(socket, instance, size, ratio \\ nil)

  def measured(socket, instance, {width, height} = size, ratio)
      when is_number(width) and width > 0 and is_number(height) and height > 0 do
    page = get(socket)

    with {:ok, {surface, cell}} <- Map.fetch(page.instances, instance),
         held = Map.fetch!(page.surfaces, surface),
         ratios =
           if(is_number(ratio) and ratio > 0,
             do: Map.put(held.ratios, cell, ratio),
             else: held.ratios
           ),
         true <- Map.get(held.sizes, cell) != size or ratios != held.ratios do
      held = %{held | sizes: Map.put(held.sizes, cell, size), ratios: ratios}
      socket = put(socket, %{page | surfaces: Map.put(page.surfaces, surface, held)})
      Pulse.ask(socket, surface, [cell])
    else
      _unchanged -> socket
    end
  end

  def measured(socket, _instance, _size, _ratio), do: socket

  @doc false
  # The page's root font size from the client (spec/05 §7): set in every cell's context,
  # each surface whose font it changes rendered again.
  @spec font(Phoenix.LiveView.Socket.t(), number()) :: Phoenix.LiveView.Socket.t()
  def font(socket, px) when is_number(px) and px > 0 do
    page = get(socket)

    Enum.reduce(page.surfaces, socket, fn {surface, held}, socket ->
      if held.font == px do
        socket
      else
        page = get(socket)
        held = %{Map.fetch!(page.surfaces, surface) | font: px}
        socket = put(socket, %{page | surfaces: Map.put(page.surfaces, surface, held)})
        Pulse.ask(socket, surface, held.order)
      end
    end)
  end

  @doc false
  # Each contained cell's heap limit derived again from the surface's readers (spec/02 §6),
  # after its budgets moved: a raised limit set at once, a lowered one at the next start.
  @spec limits(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def limits(socket, surface) do
    held = Map.fetch!(get(socket).surfaces, surface)
    limits(socket, surface, held.order)
  end

  # The named cells' limits alone, so an event costs the cells it moves (spec/07 §6).
  @doc false
  @spec limits(Phoenix.LiveView.Socket.t(), String.t(), [String.t()]) ::
          Phoenix.LiveView.Socket.t()
  def limits(socket, surface, names) do
    page = get(socket)
    held = Map.fetch!(page.surfaces, surface)

    cells =
      Enum.reduce(names, held.cells, fn name, cells ->
        case Map.fetch(cells, name) do
          {:ok, %{run: %{limit: limit}} = cell} when is_integer(limit) ->
            Map.put(cells, name, Contained.limit(cell, limit(held, name)))

          _other ->
            cells
        end
      end)

    put(socket, %{page | surfaces: Map.put(page.surfaces, surface, %{held | cells: cells})})
  end

  # The page with one instance's cell changed by `fun.(cell, held)`, and its process's
  # monitor indexed; an instance it no longer holds changes nothing.
  defp with_cell(page, instance, fun) do
    case Map.fetch(page.instances, instance) do
      {:ok, {surface, name}} ->
        held = Map.fetch!(page.surfaces, surface)
        cell = fun.(Map.fetch!(held.cells, name), held)
        held = %{held | cells: Map.put(held.cells, name, cell)}
        page = %{page | surfaces: Map.put(page.surfaces, surface, held)}

        case cell do
          %{run: %{ref: ref}} when is_reference(ref) ->
            %{page | processes: Map.put(page.processes, ref, instance)}

          _other ->
            page
        end

      :error ->
        page
    end
  end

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
    {state, _dropped} =
      Macaw.Live.Scopes.restore(held.state, @carried, Macaw.State.Persistence.Url, params)

    changed =
      for {key, value} <- state.values, Map.get(held.state.values, key) != value, do: key

    case changed do
      [] ->
        socket

      changed ->
        page = get(socket)

        socket =
          put(socket, %{page | surfaces: Map.put(page.surfaces, name, %{held | state: state})})

        Pulse.event(socket, name, Enum.sort(changed), Macaw.Live.Clock.now(held.env[:clock]))
    end
  end

  # Whether the page has rendered to a connected client, so a change goes to a cell's
  # component by send_update/3. Before it, a change is part of the first render: fetched in
  # the call and written into the mounted surface. LiveView runs mount, then handle_params,
  # then the first render, so a page restoring from the URL is live after its first params.
  @doc false
  @spec live?(Phoenix.LiveView.Socket.t()) :: boolean()
  def live?(socket) do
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

    # The scopes this process holds (spec/04 §5): a :shared state is its owner's (§4) and
    # a :session state the visit's, the event sent to each, applied in its arrival order
    # and carried back as an edge, so no page applies their writes itself.
    case Macaw.State.apply(held.state, event, scopes: Macaw.Live.Scopes.held(Edges.role(page))) do
      {:ok, _state, []} ->
        :ok = Mirrors.forward(page, surface, event)
        :ok = Scopes.forward(page, surface, event)
        {:ok, socket}

      {:ok, state, changed} ->
        :ok = Mirrors.forward(page, surface, event)
        :ok = Scopes.forward(page, surface, event)
        held = %{held | state: state}
        socket = put(socket, %{page | surfaces: Map.put(page.surfaces, surface, held)})

        {:ok,
         socket
         |> persisted(surface, held)
         |> Scopes.changed(surface, changed, now)
         |> Pulse.event(surface, changed, now)}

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
              Macaw.Live.Scopes.persist(
                held.state,
                @carried,
                Macaw.State.Persistence.Url,
                get(socket).params
              )

            Phoenix.LiveView.push_patch(socket, to: Keyword.fetch!(persistence, :to).(params))

          Macaw.State.Persistence.None ->
            socket

          module ->
            send(
              self(),
              {:macaw_live, :session, surface,
               Macaw.Live.Scopes.persist(held.state, @carried, module, %{})}
            )

            socket
        end
    end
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
    names = names |> Enum.uniq() |> Enum.sort_by(&Map.fetch!(held.positions, &1))

    # Only the named cells' entries are read: the rest of the surface costs nothing here
    # (spec/07 §6).
    fetched =
      Map.new(names, fn name ->
        {name, Map.get_lazy(fetched, name, fn -> held_entry(Map.fetch!(held.cells, name)) end)}
      end)

    {processes, rest} =
      if Phoenix.LiveView.connected?(socket),
        do: Enum.split_with(names, &contained?(held.validated, &1)),
        else: {[], names}

    with {:ok, cells} <- proved(held, fetched, rest, page.now),
         {:ok, specs} <- specs(held, fetched, processes, page.now, true) do
      connected? = live?(socket)

      {cells, socket} =
        Enum.map_reduce(cells, socket, &updated(&1, &2, held, surface, connected?))

      # A connected contained cell takes its new inputs as a batch (spec/02 §3).
      batched =
        Enum.map(specs, fn spec ->
          inputs =
            Contained.inputs(held.validated, held.state, spec, Map.fetch!(fetched, spec.name))

          Contained.put(Map.fetch!(held.cells, spec.name), inputs, held)
        end)

      held = %{held | cells: Map.merge(held.cells, Map.new(cells ++ batched, &{&1.name, &1}))}
      put(socket, %{page | surfaces: Map.put(page.surfaces, surface, held)})
    else
      {:error, _faults} -> socket
    end
  end

  # What a cell holds of its last fetch: a pure cell's deliveries are its assigns', a
  # contained cell's its latest inputs'.
  @doc false
  @spec held_entry(cell()) :: map()
  def held_entry(%{run: %{inputs: inputs}}),
    do: %{deliveries: inputs.deliveries, drawn: inputs.assigns.drawn}

  def held_entry(cell), do: %{deliveries: cell.assigns.deliveries, drawn: cell.assigns.drawn}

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

  @doc false
  # The runtime's present state (spec/01 §6): per surface its state values, per cell its
  # drawn state, crash reason, process, restarts and last sequence; the monitors' statuses
  # by source and reader; the turns' state; the edges' sequences, and the values each mirror dropped (spec/04 §1).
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
      monitors: Data.info(page),
      turn: turn(page),
      edges:
        page.mirrors
        |> Map.new(fn {node, %{seq: seq}} -> {node, seq} end)
        |> Map.merge(Pools.info(page))
        |> Map.merge(Scopes.info(page))
        |> Map.merge(Edges.info(page)),
      dropped:
        page
        |> Mirrors.dropped()
        |> Map.merge(Scopes.dropped(page))
        |> Map.merge(Edges.dropped(page))
    }
  end

  defp drawn(%{drawn: {:crashed, _reason}}), do: :crashed
  defp drawn(%{drawn: :loading}), do: :loading
  defp drawn(%{assigns: %{drawn: drawn}}), do: drawn

  defp reason({:crashed, reason}), do: reason
  defp reason(_drawn), do: nil

  # The turns running, each by its source's name with whether a tick waits after it, and
  # the cells waiting on them.
  defp turn(%{turn: turns, waiting: waiting}) when turns == %{} and waiting == %{}, do: :idle

  defp turn(%{turn: turns, waiting: waiting}) do
    %{
      running:
        Map.new(turns, fn
          {{:derived, surface}, turn} -> {{:derived, surface}, %{again: turn.again}}
          {{name, _digest}, turn} -> {name, %{again: turn.again}}
        end),
      waiting: waiting |> Map.keys() |> Enum.sort()
    }
  end
end
