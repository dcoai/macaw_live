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
  | `turn` | the running turns by monitor key, each a `Macaw.Live.Turn` (spec/03 §2.1) |
  | `pulse` | the marks waiting for the next pulse and its timer, a `Macaw.Live.Pulse` (spec/03 §3) |
  | `waiting` | the cells whose slots were asked, rendered once their monitors' turns answer (spec/03 §3) |
  | `due` | each monitor's next due tick, its monotonic ms and timer (spec/03 §2) |
  | `early` | the pushes of a subscription a running turn made, kept until it answers (spec/03 §4) |
  | `instances` | each mounted cell's instance id to its surface and cell |
  | `processes` | each contained cell process's monitor to its instance (spec/02 §5) |
  | `now` | the instant of the last pulse (spec/01 §7) |
  | `config` | the page's live settings, from its first mount: `live:`, `clock:`, `tick:`, `timeout:`, `debounce:` |
  | `turned` | the reductions its turns have spent, summed (spec/07 §0) |

  **It holds no copy of a value another place holds:** a state's values are its
  `Macaw.State`'s, a delivery is its monitor's or, once proved, its cell's assigns'.
  """

  defstruct surfaces: %{},
            monitors: %{},
            readers: %{},
            derived: %{},
            mirrors: %{},
            turn: %{},
            pulse: nil,
            waiting: %{},
            due: %{},
            early: [],
            instances: %{},
            processes: %{},
            now: nil,
            config: [],
            turned: 0,
            params: %{},
            params_done: false,
            hooks: []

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
          positions: %{String.t() => non_neg_integer()}
        }

  @type t :: %__MODULE__{
          surfaces: %{String.t() => surface()},
          monitors: %{Macaw.Live.Data.key() => Macaw.Data.Monitor.t()},
          readers: %{String.t() => {String.t(), String.t(), String.t(), Macaw.Live.Data.key()}},
          derived: map(),
          mirrors: map(),
          turn: %{term() => Macaw.Live.Turn.t()},
          pulse: term(),
          waiting: %{{String.t(), String.t()} => true},
          due: %{term() => {integer(), reference(), reference()}},
          early: [tuple()],
          instances: %{String.t() => {String.t(), String.t()}},
          processes: %{reference() => String.t()},
          now: DateTime.t() | nil,
          config: keyword(),
          turned: non_neg_integer(),
          params: map(),
          params_done: boolean(),
          hooks: [atom()]
        }

  @key :macaw_live

  alias Macaw.Live.{Clock, Data, Turn}
  alias Macaw.Live.Page.Contained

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
    page = page |> Data.leave(name, held, held.order) |> unscheduled()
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
        now: now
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
    deadline = Turn.deadline(page, held.env[:first_wait])
    page = Enum.reduce(keys, page, &tick(&2, &1))
    page = Turn.await(page, MapSet.to_list(keys), deadline)
    page = Enum.reduce(keys, page, &schedule(&2, &1))
    {page, Data.entries(page, held, held.order)}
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
        {:ok, spec} -> {:cont, {:ok, [spec | specs]}}
        {:error, faults} -> {:halt, {:error, faults}}
      end
    end)
    |> case do
      {:ok, specs} -> {:ok, Enum.reverse(specs)}
      {:error, faults} -> {:error, faults}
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

  def handle_event(_event, _params, socket), do: {:cont, socket}

  @doc false
  # The runtime's `:handle_info` hook: a turn's answer and its end are the runtime's and
  # halt; everything else, the messages it hands the host among them, continues.
  @spec handle_info(term(), Phoenix.LiveView.Socket.t()) ::
          {:halt, Phoenix.LiveView.Socket.t()} | {:cont, Phoenix.LiveView.Socket.t()}
  def handle_info({ref, answer}, socket) when is_reference(ref) do
    with %__MODULE__{} = page <- get(socket),
         {:ok, page, turn} <- Turn.answered(page, ref, answer) do
      {:halt, socket |> put(page) |> turned(turn)}
    else
      _other -> {:cont, socket}
    end
  end

  # A turn's liveness bound passed: it is killed, the page keeps the monitor it had with
  # the edits replayed, and ticks again at the next due time (spec/03 §2.1).
  def handle_info({:macaw_live, :turn_timeout, key, token}, socket) do
    with %__MODULE__{} = page <- get(socket),
         {:ok, page, turn} <- Turn.timeout(page, key, token) do
      {:halt, socket |> put(page) |> stopped(turn)}
    else
      _other -> {:halt, socket}
    end
  end

  # A monitor's tick came due (spec/03 §2): a poll, a retry, a sliding window.
  def handle_info({:macaw_live, :due, key, token}, socket) do
    case get(socket) do
      %__MODULE__{due: %{^key => {_ms, _timer, ^token}}} = page ->
        page = %{page | due: Map.delete(page.due, key)}
        {:halt, socket |> put(page) |> due(key)}

      _other ->
        {:halt, socket}
    end
  end

  # A push from a source a monitor subscribed (spec/03 §4): handed to the monitor, and kept
  # for the one a running turn answers; the monitor is ticked to drain it. A push of no
  # subscription the page holds, an unmounted surface's among them, is dropped.
  def handle_info({:macaw_source, ref, _message} = message, socket) when is_reference(ref) do
    case get(socket) do
      %__MODULE__{} = page ->
        case Enum.find(page.monitors, fn {_key, monitor} -> Map.has_key?(monitor.refs, ref) end) do
          {key, monitor} ->
            {:halt, socket |> put(pushed(page, key, monitor, message)) |> due(key)}

          # A subscription a running turn made: the page's copy holds it once it answers.
          nil when page.turn != %{} ->
            {:halt, put(socket, %{page | early: page.early ++ [message]})}

          nil ->
            {:halt, socket}
        end

      nil ->
        {:cont, socket}
    end
  end

  # The first wait's bound, passed after the mount stopped waiting.
  def handle_info({:macaw_live, :first_wait, _token}, socket), do: {:halt, socket}

  def handle_info({:DOWN, ref, :process, _pid, reason}, socket) do
    page = get(socket)

    case page && Turn.down(page, ref) do
      # A turn that crashed: the page and its monitor as they were (spec/03 §2.1).
      {:ok, page, turn} ->
        {:halt, socket |> put(page) |> stopped(turn)}

      _not_a_turn ->
        case page do
          # A contained cell's process ended (spec/02 §5).
          %__MODULE__{processes: %{^ref => instance}} ->
            page = %{page | processes: Map.delete(page.processes, ref)}
            {:halt, put(socket, with_cell(page, instance, &Contained.down(&1, reason, &2)))}

          _other ->
            {:cont, socket}
        end
    end
  end

  # A contained cell's answer to a batch (spec/02 §3).
  def handle_info({:macaw_live, :proved, instance, seq, result}, socket) do
    page = get(socket)
    {:halt, put(socket, with_cell(page, instance, &Contained.answered(&1, seq, result, &2)))}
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

  # A push handed to its monitor, and kept for the monitor a running turn answers.
  defp pushed(page, key, monitor, message) do
    case Macaw.Data.Monitor.handle_message(monitor, message) do
      {:ok, monitor} ->
        page = %{page | monitors: Map.put(page.monitors, key, monitor)}
        Turn.edit(page, key, &Macaw.Data.Monitor.handle_message(&1, message))

      :ignore ->
        page
    end
  end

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

  @doc false
  # Each contained cell's heap limit derived again from the surface's readers (spec/02 §6),
  # after its budgets moved: a raised limit set at once, a lowered one at the next start.
  @spec limits(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def limits(socket, surface) do
    held = Map.fetch!(get(socket).surfaces, surface)
    limits(socket, surface, held.order)
  end

  # The named cells' limits alone, so an event costs the cells it moves (spec/07 §6).
  defp limits(socket, surface, names) do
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
  defp held_entry(%{run: %{inputs: inputs}}),
    do: %{deliveries: inputs.deliveries, drawn: inputs.assigns.drawn}

  defp held_entry(cell), do: %{deliveries: cell.assigns.deliveries, drawn: cell.assigns.drawn}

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
  # The named cells' slots asked again (spec/03 §3 stage 2). Before the socket connects,
  # what the first render shows is fetched in the call, as the mount fetched. Connected,
  # each cell's readers are recomputed at the page's now: a reader whose request moved is
  # asked of its monitor, which ticks in a turn off the page's process (§2.1), and its cell
  # waits for the answer and renders once, with its settings and its data together; a
  # cell none of whose requests moved renders at once.
  @spec ask(Phoenix.LiveView.Socket.t(), String.t(), [String.t()]) :: Phoenix.LiveView.Socket.t()
  def ask(socket, _surface, []), do: socket

  def ask(socket, surface, names) do
    page = get(socket)
    held = Map.fetch!(page.surfaces, surface)

    if held.env[:mode] == :live,
      do: asked(socket, surface, names),
      else: fetched_now(socket, surface, MapSet.new(names))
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

  # Connected: the named cells' readers at the page's now, moved in the monitors, each
  # moved monitor ticked, and each cell waiting on its monitors' turns or rendered now.
  defp asked(socket, surface, names) do
    page = get(socket)
    held = Map.fetch!(page.surfaces, surface)
    names = MapSet.new(names)
    {validated, env} = fetching(page, surface, names)

    case Macaw.Surface.readers(validated, env) do
      {:ok, readers} ->
        fresh = Data.by_cell(readers)

        {page, keys} =
          Enum.reduce(names, {page, MapSet.new()}, fn cell, {page, keys} ->
            {page, moved} =
              Data.move(page, surface, held, Map.get(held.readers, cell, []), fresh[cell] || [])

            {page, MapSet.union(keys, moved)}
          end)

        held = %{held | readers: Map.merge(held.readers, Map.take(fresh, MapSet.to_list(names)))}
        page = %{page | surfaces: Map.put(page.surfaces, surface, held)}
        # Before the first render (a state restored from the URL), its answers are awaited
        # as the mount awaits them, so the first render shows them (spec/03 §9).
        page =
          if live?(socket) do
            Enum.reduce(keys, page, &tick(&2, &1))
          else
            deadline = Turn.deadline(page, held.env[:first_wait])
            page = Enum.reduce(keys, page, &tick(&2, &1))
            page = Turn.await(page, MapSet.to_list(keys), deadline)
            Enum.reduce(keys, page, &schedule(&2, &1))
          end

        waiting = for cell <- names, into: page.waiting, do: {{surface, cell}, :asked}
        socket = put(socket, %{page | waiting: waiting})
        socket |> limits(surface, MapSet.to_list(names)) |> ready()

      {:error, _faults} ->
        socket
    end
  end

  @doc false
  # A monitor ticked in a turn at the page's ms and its pulse's now (spec/03 §2): started at
  # once when none runs, else once after the one that does.
  @spec tick(t(), Data.key()) :: t()
  def tick(page, key) do
    clock = Keyword.fetch!(page.config, :clock)
    ms = Clock.monotonic_ms(clock)
    now = page.now

    work = fn monitor ->
      {:ok, monitor} = Macaw.Data.Monitor.tick(monitor, now: ms, at: now)
      monitor
    end

    Turn.ask(page, key, work, page.config)
  end

  # A turn answered (spec/03 §2.1, §3 stage 3): a tick asked meanwhile started, the
  # monitor's next due tick armed, and its readers' cells handed what changed.
  defp turned(socket, turn) do
    page = early(get(socket))
    key = turn.key
    page = if turn.again or pending?(page, key), do: tick(page, key), else: page
    page = schedule(page, key)
    socket |> put(page) |> delivered(key)
  end

  @doc false
  # The pushes kept while a turn ran, handed to the monitors that now hold their
  # subscriptions; kept still while another turn runs, dropped once none does.
  @spec early(t()) :: t()
  def early(%__MODULE__{early: []} = page), do: page

  def early(%__MODULE__{early: messages} = page) do
    Enum.reduce(messages, %{page | early: []}, fn {:macaw_source, ref, _m} = message, page ->
      case Enum.find(page.monitors, fn {_key, monitor} -> Map.has_key?(monitor.refs, ref) end) do
        {key, monitor} -> pushed(page, key, monitor, message)
        nil when page.turn != %{} -> %{page | early: page.early ++ [message]}
        nil -> page
      end
    end)
  end

  # Whether a monitor holds pushes not yet drained.
  defp pending?(page, key) do
    case Map.fetch(page.monitors, key) do
      {:ok, monitor} ->
        Enum.any?(monitor.pools, fn {_k, pool} ->
          pool.push != nil and Macaw.Data.Source.Push.pending?(pool.push)
        end)

      :error ->
        false
    end
  end

  # A turn killed or crashed: the page keeps its monitor, its readers without a delivery
  # stay `loading`, and the monitor ticks again at its next due time, `tick:` from now at
  # the latest (spec/03 §2.1).
  defp stopped(socket, turn) do
    page = get(socket)
    key = turn.key
    page = if turn.again, do: tick(page, key), else: retry(page, key)
    socket |> put(page) |> delivered(key)
  end

  # Each cell reading a monitor's readers: handed its entry when it changed, or when it
  # waited on the answer, once none of its monitors' turns runs (spec/03 §3).
  defp delivered(socket, key) do
    page = get(socket)

    marked =
      Enum.reduce(Data.cells(page, key), page.waiting, fn at, waiting ->
        Map.put_new(waiting, at, :delivered)
      end)

    put(socket, %{page | waiting: marked}) |> ready()
  end

  # Every waiting cell none of whose monitors' turns runs, in one pass per surface, each
  # cell once: one whose slots were asked renders with its settings and its data together;
  # one handed a delivery renders only when its entry moved, so an equal delivery marks
  # nothing (spec/03 §3 stage 3).
  defp ready(socket) do
    page = get(socket)

    {ready, waiting} =
      Enum.split_with(page.waiting, fn {{surface, cell}, _why} ->
        case Map.fetch(page.surfaces, surface) do
          {:ok, held} -> not Enum.any?(Data.keys(held, cell), &Turn.running?(page, &1))
          :error -> true
        end
      end)

    socket = put(socket, %{page | waiting: Map.new(waiting)})

    ready
    |> Enum.filter(fn {{surface, _cell}, _why} -> Map.has_key?(page.surfaces, surface) end)
    |> Enum.group_by(fn {{surface, _cell}, _why} -> surface end)
    |> Enum.reduce(socket, fn {surface, cells}, socket ->
      held = Map.fetch!(get(socket).surfaces, surface)

      entries =
        for {{_surface, cell}, why} <- cells,
            entry = Data.entry(get(socket), held, cell),
            why == :asked or not Data.same?(entry, held_entry(Map.fetch!(held.cells, cell))),
            into: %{},
            do: {cell, entry}

      rendered(socket, surface, Map.keys(entries), entries)
    end)
  end

  # A monitor's tick due: its sliding readers moved to the pulse's now, then ticked.
  defp due(socket, key) do
    page = get(socket)
    clock = Keyword.fetch!(page.config, :clock)
    socket = put(socket, %{page | now: Clock.now(clock)})
    cells = Data.cells(get(socket), key)

    sliding =
      for {surface, cell} <- cells,
          held = Map.fetch!(get(socket).surfaces, surface),
          Enum.any?(Map.get(held.readers, cell, []), &Data.sliding?/1),
          do: {surface, cell}

    socket =
      sliding
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.reduce(socket, fn {surface, cells}, socket -> asked(socket, surface, cells) end)

    page = get(socket)
    put(socket, if(Turn.running?(page, key), do: page, else: tick(page, key)))
  end

  # The monitor's next due tick armed on the clock, replacing the one armed (spec/03 §2): a
  # monitor with nothing due arms nothing, and one whose turn runs is armed when it answers.
  defp schedule(page, key) do
    case Map.fetch(page.monitors, key) do
      {:ok, _monitor} when is_map_key(page.turn, key) ->
        unarm(page, key)

      {:ok, monitor} ->
        clock = Keyword.fetch!(page.config, :clock)
        ms = Clock.monotonic_ms(clock)
        due = Data.due(monitor, ms, Keyword.fetch!(page.config, :tick), sliding?(page, key))
        arm(page, key, due, ms)

      :error ->
        unarm(page, key)
    end
  end

  # After a killed or crashed turn: the next due tick, or `tick:` from now at the latest.
  defp retry(page, key) do
    case Map.fetch(page.monitors, key) do
      {:ok, monitor} ->
        clock = Keyword.fetch!(page.config, :clock)
        ms = Clock.monotonic_ms(clock)
        tick = Keyword.fetch!(page.config, :tick)
        due = Data.due(monitor, ms, tick, sliding?(page, key))
        arm(page, key, max(due || ms + tick, ms + tick), ms)

      :error ->
        unarm(page, key)
    end
  end

  defp arm(page, key, nil, _ms), do: unarm(page, key)

  defp arm(page, key, due, ms) do
    case Map.fetch(page.due, key) do
      {:ok, {^due, _timer, _token}} ->
        page

      _other ->
        page = unarm(page, key)
        clock = Keyword.fetch!(page.config, :clock)
        token = make_ref()
        timer = Clock.send_after(clock, self(), {:macaw_live, :due, key, token}, max(due - ms, 0))
        %{page | due: Map.put(page.due, key, {due, timer, token})}
    end
  end

  defp unarm(page, key) do
    case Map.fetch(page.due, key) do
      {:ok, {_due, timer, _token}} ->
        Clock.cancel(Keyword.fetch!(page.config, :clock), timer)
        %{page | due: Map.delete(page.due, key)}

      :error ->
        page
    end
  end

  # Every armed tick whose monitor the page no longer holds, canceled.
  defp unscheduled(page) do
    page.due
    |> Map.keys()
    |> Enum.reject(&Map.has_key?(page.monitors, &1))
    |> Enum.reduce(page, &unarm(&2, &1))
  end

  defp sliding?(page, key) do
    Enum.any?(page.readers, fn
      {_name, {surface, cell, slot, ^key}} ->
        held = Map.fetch!(page.surfaces, surface)
        Enum.any?(Map.get(held.readers, cell, []), &(&1.slot == slot and Data.sliding?(&1)))

      _other ->
        false
    end)
  end

  @doc false
  # A mounted surface's readers recomputed for its new sources (spec/01 §6, put_sources/3):
  # each moved reader moved in the monitors, its cell waiting on the answer, a reader drawn
  # invalid rendered at once.
  @spec resourced(Phoenix.LiveView.Socket.t(), String.t(), map(), [map()]) ::
          Phoenix.LiveView.Socket.t()
  def resourced(socket, surface, old_held, readers) do
    page = get(socket)
    held = Map.fetch!(page.surfaces, surface)
    fresh = Data.by_cell(readers)

    if held.env[:mode] == :live do
      {page, keys} =
        Enum.reduce(held.order, {page, MapSet.new()}, fn cell, {page, keys} ->
          old = Map.get(old_held.readers, cell, [])
          new = Map.get(fresh, cell, [])
          new_held = %{held | readers: fresh}

          if old == new and
               Data.keys(old_held, cell) == Data.keys(new_held, cell) do
            {page, keys}
          else
            page = Data.leave(page, surface, old_held, [cell])
            {page, moved} = Data.join(page, surface, new_held, [cell])
            {page, MapSet.union(keys, moved)}
          end
        end)

      page = %{page | surfaces: Map.put(page.surfaces, surface, %{held | readers: fresh})}
      page = page |> unscheduled() |> then(&Enum.reduce(keys, &1, fn key, p -> tick(p, key) end))
      put(socket, page)
    else
      put(socket, %{page | surfaces: Map.put(page.surfaces, surface, %{held | readers: fresh})})
    end
  end

  @doc false
  # The runtime's present state (spec/01 §6): per surface its state values, per cell its
  # drawn state, crash reason, process, restarts and last sequence; the monitors' statuses
  # by source and reader; the turns' state; the edges' sequences.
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
      edges: Map.new(page.mirrors, fn {node, %{seq: seq}} -> {node, seq} end)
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
