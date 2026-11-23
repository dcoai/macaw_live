defmodule Macaw.Live.Page do
  @moduledoc """
  The runtime's value a page process holds (spec/01 §4.1), in the socket's private data
  (`Phoenix.LiveView.put_private/3`), never an assign, so a change to it renders nothing by
  itself. Its loop is visualize's `Visualize.Board.Server`'s, adapted; its state is
  replaced by `Macaw.State` (spec/08).

  | Field | Holds |
  |---|---|
  | `surfaces` | by name: the validated surface, its `Macaw.State`, its env, its readers, and per cell its last proved assigns, its pending inputs, its process and restarts |
  | `sources` | by key, each source manager its readers subscribe to: its process, its monitor and the page's readers of it (spec/03 §2) |
  | `readers` | each managed reader's name to its surface, cell and slot, its manager's key, and its window and budget (spec/03 §1) |
  | `pending` | the readers subscribed or moved whose manager hasn't answered yet (spec/03 §3) |
  | `refused` | the readers whose window their manager refused, each drawn `down` (spec/03 §8) |
  | `sliding` | the readers of a sliding window, moved every `tick:` (spec/03 §2) |
  | `digests` | each surface's sources' entries digested once, by surface and name, for their managers' keys |
  | `reads` | each managed reader's last read of its window, its status and delivery (spec/03 §2.1) |
  | `reading` | the read turns running, by manager key (Page.Reads, spec/03 §2.1) |
  | `derived` | by surface, its `Macaw.Data.Derived.Engine`, when it declares derived sources (spec/03 §3) |
  | `mirrors` | the values of other processes' nodes this page reads, each with its sequence (spec/04 §1) |
  | `scopes` | the scopes past `:surface` and `:shared` (spec/04 §5): the visit joined for `:session`, the page's `:page` owner and its readers, and each surface's `:viewer` carrier |
  | `place` | for a page `Macaw.Live.mount_page/3` mounted or a persistent region, its place in the page DAG across processes: its holder, the graph, its exports edge and its readers, and the exports edges it reads (spec/04 §2, §3, §6) |
  | `turn` | the running derived pulses by surface, each a `Macaw.Live.Turn` (spec/03 §2.1) |
  | `pulse` | the marks waiting for the next pulse and its timer, a `Macaw.Live.Pulse` (spec/03 §3) |
  | `waiting` | the cells whose slots were asked or changed, rendered once none of their readers waits for its manager (spec/03 §3) |
  | `due` | the page's next slide of its sliding readers, its monotonic ms and timer (spec/03 §2) |
  | `instances` | each mounted cell's instance id to its surface and cell |
  | `processes` | each contained cell process's monitor to its instance (spec/02 §5) |
  | `now` | the instant of the last pulse (spec/01 §7) |
  | `config` | the page's live settings, from its first mount: `live:`, `clock:`, `tick:`, `timeout:`, `debounce:` |
  | `turned` | the reductions its turns have spent, summed (spec/07 §0) |
  | `shortcuts` | the shortcuts each mounted instance declares, the page's registry built from them and the viewer's `shortcuts` preference (spec/05 §6) |
  | `stream` | a connected page's binary stream: its topic and token, and the joined channel's pid and monitor, or nil before it connects (spec/05 §9) |
  | `navigation` | by surface, the faults of the last navigation step of one of its cells that its behavior or `Macaw.Page.steps/2` refused, gone once one succeeds (spec/01 §9) |
  | `themes` | by surface, the faults of the last relink of its theme sheet after its `theme` changed, gone once one succeeds (spec/06 §2.4) |
  | `budget` | its visit's event budget, a `Macaw.Live.Visit.Budget` built from its `event_budget:` at its first client event; `nil` before it or for `:unlimited` (spec/01 §5.1) |

  **It holds no copy of a value another place holds:** a state's values are its
  `Macaw.State`'s, a source's chunks its manager's, a delivery, once proved, its cell's
  assigns'.

  This module holds the value and the runtime's LiveView hooks, routing each message to
  its concern: a surface's mount (Page.Mount), its cells built, proved and rendered
  (Page.Render), the runtime's events (Page.Events), its contained cells (Page.Contained),
  its `:shared` owners (Page.Mirrors), its scopes past `:surface`
  (Page.Scopes) and its place in the page DAG across processes (Page.Edges).
  """

  defstruct surfaces: %{},
            sources: %{},
            readers: %{},
            pending: MapSet.new(),
            refused: %{},
            sliding: MapSet.new(),
            digests: %{},
            reads: %{},
            reading: %{},
            derived: %{},
            mirrors: %{},
            scopes: Macaw.Live.Page.Scopes.new(),
            place: nil,
            turn: %{},
            pulse: nil,
            waiting: %{},
            due: %{},
            instances: %{},
            processes: %{},
            now: nil,
            config: [],
            turned: 0,
            params: %{},
            params_done: false,
            hooks: [],
            shortcuts: %{declared: %{}, registry: nil, preference: %{}},
            stream: nil,
            navigation: %{},
            themes: %{},
            budget: nil

  @typedoc """
  A cell as the page holds it: its name, instance, module, kind and classes, the assigns it
  last rendered (proved, or tried and failed), what that proof rendered (`placed`, which its
  component places; `nil` for a crash and for a connected contained cell, whose component
  renders its process's proved value), the outcome of that proof (`:loading` for a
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
          placed: Macaw.Live.Proof.placed() | nil,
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
          font: number() | nil,
          plain: MapSet.t(String.t())
        }

  @type t :: %__MODULE__{
          surfaces: %{String.t() => surface()},
          sources: %{Macaw.Live.Manager.key() => map()},
          readers: %{String.t() => map()},
          pending: MapSet.t(),
          refused: %{String.t() => Macaw.Live.Manager.status()},
          sliding: MapSet.t(),
          digests: %{{String.t(), String.t()} => String.t()},
          reads: %{
            String.t() =>
              {Macaw.Live.Manager.status(),
               Macaw.Live.Manager.Read.t() | Macaw.Data.Delivery.t() | nil}
          },
          reading: %{Macaw.Live.Manager.key() => map()},
          derived: map(),
          mirrors: map(),
          scopes: map(),
          place: map() | nil,
          turn: %{term() => Macaw.Live.Turn.t()},
          pulse: term(),
          waiting: %{{String.t(), String.t()} => true},
          due: %{term() => {integer(), reference(), reference()}},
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
            | nil,
          navigation: %{String.t() => [Macaw.Layers.Fault.t(), ...]},
          themes: %{String.t() => [Macaw.Layers.Fault.t(), ...]},
          budget: Macaw.Live.Visit.Budget.t() | nil
        }

  @key :macaw_live

  alias Macaw.Live.{Data, Pulse}
  alias Macaw.Live.Visit.Budget
  alias Macaw.Live.Page.{Contained, Edges, Events, Mirrors, Mount, Render, Scopes}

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
    page = Pulse.slides(%{page | derived: Map.delete(page.derived, name)})
    digests = for {{s, _source}, _d} = kept <- page.digests, s != name, into: %{}, do: kept
    page = %{page | digests: digests}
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
  # A surface's mount: `Macaw.Live.Page.Mount.build/5`.
  defdelegate build(page, validated, state, env, now), to: Mount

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
  # The named cells built and proved: `Macaw.Live.Page.Render.proved/5`, with the turn's
  # legal values for their controls.
  defdelegate proved(held, fetched, names, now, legal), to: Render

  @doc false
  # The runtime's `:handle_event` hook (spec/01 §5): `"mw-event"` is the runtime's and
  # halts, whatever it carries; every other event continues to the host's own clauses.
  # The runtime's own events are read by `Macaw.Live.Page.Events`, each dropped when it
  # can't be read, never a raise, and never recorded (spec/05 §6, §7).
  @spec handle_event(String.t(), term(), Phoenix.LiveView.Socket.t()) ::
          {:halt, Phoenix.LiveView.Socket.t()} | {:cont, Phoenix.LiveView.Socket.t()}
  # Each is spent from the visit's event budget first, and dropped past it (spec/01 §5.1).
  def handle_event("mw-event", params, socket),
    do: {:halt, Budget.admit(socket, &Events.event(&1, params))}

  def handle_event("mw-size", params, socket),
    do: {:halt, Budget.admit(socket, &Events.sized(&1, params))}

  def handle_event("mw-request", params, socket),
    do: {:halt, Budget.admit(socket, &Events.requested(&1, params))}

  def handle_event("mw-shortcut", params, socket),
    do: {:halt, Budget.admit(socket, &Events.shortcut(&1, params))}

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

  # A derived pulse's liveness bound passed: it is killed, the page keeps the engine it had
  # with the edits replayed (spec/03 §2.1).
  def handle_info({:macaw_live, :turn_timeout, key, token}, socket),
    do: {:halt, Pulse.timed_out(socket, key, token)}

  # A read turn's liveness bound passed: killed, its readers keeping what they held
  # (spec/03 §2.1).
  def handle_info({:macaw_live, :read_timeout, key, token}, socket),
    do: {:halt, Pulse.read_timed_out(socket, key, token)}

  # The page's sliding readers came due a move (spec/03 §2).
  def handle_info({:macaw_live, :slide, token}, socket), do: {:halt, Pulse.slide(socket, token)}

  # A source manager's answer to the page's readers, or its change to their windows
  # (spec/03 §2).
  def handle_info({:macaw_live, :source, key, statuses}, socket) when is_map(statuses) do
    case get(socket) do
      %__MODULE__{} -> {:halt, Pulse.answered_source(socket, key, statuses)}
      nil -> {:cont, socket}
    end
  end

  # The pulse's debounce passed: it runs with every mark waiting (spec/03 §3).
  def handle_info({:macaw_live, :pulse, token}, socket), do: {:halt, Pulse.fired(socket, token)}

  # A surface's derived pulse came due (spec/03 §3 stage 4).
  def handle_info({:macaw_live, :derived, surface, token}, socket),
    do: {:halt, Pulse.derived_due(socket, surface, token)}

  # The first wait's bound, passed after the mount stopped waiting.
  def handle_info({:macaw_live, :first_wait, _token}, socket), do: {:halt, socket}

  def handle_info({:DOWN, ref, :process, pid, reason}, socket) do
    page = get(socket)

    case page && Pulse.down(socket, ref) do
      # A derived pulse that crashed: the page and its engine as they were (spec/03 §2.1).
      {:ok, socket} ->
        {:halt, socket}

      _not_a_turn ->
        down(socket, page, ref, pid, reason)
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

  # A navigation step a persistent region's cell took, sent on to the page it sits on, so
  # the host reads every step in its page's `handle_info/2` (spec/01 §9); the page's own
  # continues to the host.
  def handle_info({:macaw_live, :navigate, _target, _params} = message, socket) do
    case get(socket) do
      %__MODULE__{place: %{holder: {:region, _name}, page: %{pid: pid}}} ->
        send(pid, message)
        {:halt, socket}

      _other ->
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
  def handle_info(
        {:macaw_live, :apply, {:page, _transport} = key, surface, event, legal},
        socket
      ) do
    case get(socket) do
      %__MODULE__{} -> {:halt, Scopes.applied(socket, key, surface, event, legal)}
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

  # A source manager or a `:shared` owner that ended: its readers rejoin the restarted one
  # (spec/03 §2, spec/04 §4); else a contained cell's process.
  defp down(socket, %__MODULE__{stream: %{ref: ref} = stream} = page, ref, _pid, _reason) do
    {:halt, put(socket, %{page | stream: %{stream | pid: nil, ref: nil}})}
  end

  defp down(socket, page, ref, pid, reason) do
    with %__MODULE__{} <- page,
         :error <- Pulse.manager_down(socket, ref),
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
  # A hook's request to a contained value: `Macaw.Live.Page.Events.request/4`.
  defdelegate request(socket, instance, name, payload), to: Events

  @doc false
  # The page's joined channel, or nil.
  @spec channel(t()) :: pid() | nil
  def channel(%__MODULE__{stream: %{pid: pid}}), do: pid
  def channel(_page), do: nil

  @doc false
  # The client's ask for segments: `Macaw.Live.Page.Events.resend/4`.
  defdelegate resend(socket, instance, token, keys), to: Events

  @doc false
  # A cell's measured size: `Macaw.Live.Page.Events.measured/4`.
  defdelegate measured(socket, instance, size, ratio \\ nil), to: Events

  @doc false
  # The page's root font size: `Macaw.Live.Page.Events.font/2`.
  defdelegate font(socket, px), to: Events

  @doc false
  # Each contained cell's heap limit derived again: `Macaw.Live.Page.Render.limits/2`.
  defdelegate limits(socket, surface), to: Render

  @doc false
  # The named cells' limits alone: `Macaw.Live.Page.Render.limits/3`.
  defdelegate limits(socket, surface, names), to: Render

  @doc false
  # The page with one instance's cell changed by `fun.(cell, held)`, and its process's
  # monitor indexed; an instance it no longer holds changes nothing.
  @spec with_cell(t(), String.t(), (cell(), surface() -> cell())) :: t()
  def with_cell(page, instance, fun) do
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
  # surface persisted in the URL restores its state from them
  # (`Macaw.Live.Page.Events.params/2`). Before the socket connects the restored cells are
  # the mount's first render; after, a change is a pulse.
  @spec handle_params(map(), String.t(), Phoenix.LiveView.Socket.t()) ::
          {:cont, Phoenix.LiveView.Socket.t()}
  def handle_params(params, _uri, socket), do: {:cont, Events.params(socket, params)}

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
  # An event applied to a mounted surface: `Macaw.Live.Page.Events.apply_event/4`.
  defdelegate apply_event(socket, surface, event, now), to: Events

  @doc false
  # The named cells of a surface rendered: `Macaw.Live.Page.Render.rendered/5`, `legal`
  # what the turn read of the current legal values already (`%{}`: nothing).
  defdelegate rendered(socket, surface, names, fetched, legal \\ %{}), to: Render

  @doc false
  # What a cell holds of its last fetch: `Macaw.Live.Page.Render.held_entry/1`.
  defdelegate held_entry(cell), to: Render

  @doc false
  # The runtime's present state (spec/01 §6): per surface its state values, per cell its
  # drawn state, crash reason, process, restarts and last sequence; the readers' statuses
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
             shown: not Map.get(surface, :closed, false),
             navigation: Map.get(page.navigation, name, []),
             theme: Map.get(page.themes, name, []),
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
      sources: Data.info(page),
      turn: turn(page),
      edges:
        page.mirrors
        |> Map.new(fn {node, %{seq: seq}} -> {node, seq} end)
        |> Map.merge(Scopes.info(page))
        |> Map.merge(Edges.info(page)),
      dropped:
        page
        |> Mirrors.dropped()
        |> Map.merge(Scopes.dropped(page))
        |> Map.merge(Edges.dropped(page)),
      budget: Budget.info(page)
    }
  end

  defp drawn(%{drawn: {:crashed, _reason}}), do: :crashed
  defp drawn(%{drawn: :loading}), do: :loading
  defp drawn(%{assigns: %{drawn: drawn}}), do: drawn

  defp reason({:crashed, reason}), do: reason
  defp reason(_drawn), do: nil

  # The derived pulses running, each with whether another waits after it, and the cells
  # waiting on their readers or pulses.
  defp turn(%{turn: turns, reading: reading, waiting: waiting})
       when turns == %{} and reading == %{} and waiting == %{},
       do: :idle

  defp turn(%{turn: turns, reading: reading, waiting: waiting}) do
    %{
      running:
        turns
        |> Map.new(fn {{:derived, surface}, turn} ->
          {{:derived, surface}, %{again: turn.again}}
        end)
        |> Map.merge(
          Map.new(reading, fn {{source, _, _, _}, turn} ->
            {{:read, source}, %{again: MapSet.size(turn.again) > 0}}
          end)
        ),
      waiting: waiting |> Map.keys() |> Enum.sort()
    }
  end
end
