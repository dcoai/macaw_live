defmodule Macaw.Live.Pulse do
  @moduledoc """
  The page's pulse (spec/03 §3): a change reaches the cells in ranked pulses, as the core's
  page DAG carries it ([macaw spec/03 §6](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-dag)).
  Adapted from visualize's `Visualize.Board.Server` pulse timer: the marks waiting, when the
  pulse is due, and its stages in rank order, over the core's values.

  **What marks a pulse, and when it is due:**

  | Mark | Due |
  |---|---|
  | a visitor's or the host's event that changed state | at once |
  | a push, a notification, a poll or retry due, a sliding window's tick | `debounce:` ms after the first such mark, `0` at once |
  | a derived source's pulse | when its engine says it is due |

  A pulse takes every mark waiting when it runs, whatever made it due, so marks within a
  debounce, from any number of sources, are one pulse.

  **The stages, in rank order,** each node at most once:

  1. **State** (rank 0): the changed names, from an event; `Macaw.State.affected/2` names
     the slots to ask and the cells whose bound settings changed.
  2. **Requests:** each reader whose request moved is asked of its monitor, and each
     source with something due is ticked in a turn (`Macaw.Live.Turn`).
  3. **Deliveries:** when a turn answers, each reader's delivery is compared with the one
     its cell holds: an equal one marks nothing.
  4. **Derived sources:** `Macaw.Data.Derived.Engine` is shown the changed deliveries
     (`Engine.push/4`) and its due pulse runs in a turn; an unchanged answer marks no reader.
  5. **Publish:** each node another process reads, on its edge (spec/04).
  6. **Cells** (last): every cell with a changed setting or delivery, once, with all of
     them, when none of its monitors' turns still runs: a cell whose slots were asked
     renders with its settings and its data together, never its new settings over its old
     rows. A cell whose proved assigns equal its component's sends nothing.

  **State changes only at events:** no stage after the first writes state, so a pulse can
  never mark a state and no loop is possible.

  Its value, in the page's `pulse`: the marks waiting, the monotonic ms the pulse is due
  at, and its timer.
  """

  alias Macaw.Data.Derived.Engine
  alias Macaw.Data.Monitor
  alias Macaw.Live.{Clock, Data, Page, Turn}

  defstruct marks: %{}, due: nil, timer: nil, token: nil

  @typedoc """
  A data mark: a monitor to tick (`{:tick, key}`), its sliding readers to move
  (`{:slide, key}`), its pools to fetch again (`{:refetch, key}`), a cross-page pool's
  delivery to hand its readers' cells (`{:pool, key}`, spec/03 §6).
  """
  @type mark :: {:tick | :slide | :refetch, Data.key()} | {:pool, Macaw.Live.Pool.key()}

  @type t :: %__MODULE__{
          marks: %{mark() => true},
          due: integer() | nil,
          timer: reference() | nil,
          token: reference() | nil
        }

  # -- the value ------------------------------------------------------------------------

  @doc """
  A pulse with `mark` waiting at the monotonic `ms`, `debounce` the page's: `{pulse, :now}`
  when it is due at once, `{pulse, {:arm, ms}}` when the first mark makes it due after the
  debounce, and `{pulse, :armed}` when a pulse is due already.

      iex> {pulse, {:arm, 250}} = Macaw.Live.Pulse.mark(%Macaw.Live.Pulse{}, {:tick, :a}, 0, 250)
      iex> {pulse, :armed} = Macaw.Live.Pulse.mark(pulse, {:tick, :b}, 100, 250)
      iex> Map.keys(pulse.marks) |> Enum.sort()
      [{:tick, :a}, {:tick, :b}]
      iex> elem(Macaw.Live.Pulse.mark(%Macaw.Live.Pulse{}, {:tick, :a}, 0, 0), 1)
      :now
  """
  @spec mark(t(), mark(), integer(), non_neg_integer()) ::
          {t(), :now | :armed | {:arm, integer()}}
  def mark(%__MODULE__{} = pulse, mark, ms, debounce) do
    pulse = %{pulse | marks: Map.put(pulse.marks, mark, true)}

    cond do
      debounce == 0 -> {pulse, :now}
      pulse.due != nil -> {pulse, :armed}
      true -> {%{pulse | due: ms + debounce}, {:arm, ms + debounce}}
    end
  end

  @doc """
  The marks a pulse takes when it runs, and the pulse emptied: `{marks, pulse}`, every mark
  waiting whatever made it due.

      iex> {pulse, _} = Macaw.Live.Pulse.mark(%Macaw.Live.Pulse{}, {:tick, :a}, 0, 250)
      iex> {marks, pulse} = Macaw.Live.Pulse.take(pulse)
      iex> {marks, pulse.due}
      {[{:tick, :a}], nil}
  """
  @spec take(t()) :: {[mark()], t()}
  def take(%__MODULE__{} = pulse),
    do: {pulse.marks |> Map.keys() |> Enum.sort(), %__MODULE__{}}

  # -- stage 1: an event ----------------------------------------------------------------

  @doc false
  # A pulse on a surface's changed states (spec/01 §5 step 6, spec/03 §3 stage 1), run at
  # once: the cells whose bound settings changed and whose slots didn't render now; the
  # slots whose requests moved are asked (stage 2), and their cells render when every turn
  # they wait on has answered, once each.
  @spec event(Phoenix.LiveView.Socket.t(), String.t(), [String.t()], DateTime.t()) ::
          Phoenix.LiveView.Socket.t()
  def event(socket, surface, changed, now) do
    page = %{Page.get(socket) | now: now}
    held = Map.fetch!(page.surfaces, surface)
    affected = Macaw.State.affected(held.state, changed)

    # The panes the containers it renders show opened and the rest closed first, so each
    # container renders with them (spec/01 §8); a closed pane's cells are rendered and
    # asked by neither.
    socket = socket |> Page.put(page) |> Macaw.Live.Page.Panes.reconcile(surface, affected.render)
    fetching = affected.fetch |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    socket
    |> Page.rendered(surface, affected.render -- fetching, %{})
    |> ask(surface, fetching)
    |> Macaw.Live.Page.Edges.carry(surface, changed, now)
  end

  # -- data marks -----------------------------------------------------------------------

  @doc false
  # A data mark (spec/03 §3): the pulse run at once with `debounce: 0`, else armed on the
  # page's clock `debounce:` after the first mark.
  @spec mark(Phoenix.LiveView.Socket.t(), mark()) :: Phoenix.LiveView.Socket.t()
  def mark(socket, mark) do
    page = Page.get(socket)
    clock = Keyword.fetch!(page.config, :clock)
    ms = Clock.monotonic_ms(clock)

    case mark(page.pulse || %__MODULE__{}, mark, ms, Keyword.fetch!(page.config, :debounce)) do
      {pulse, :now} ->
        socket |> Page.put(%{page | pulse: pulse}) |> run()

      {pulse, :armed} ->
        Page.put(socket, %{page | pulse: pulse})

      {pulse, {:arm, due}} ->
        token = make_ref()
        timer = Clock.send_after(clock, self(), {:macaw_live, :pulse, token}, due - ms)
        Page.put(socket, %{page | pulse: %{pulse | timer: timer, token: token}})
    end
  end

  @doc false
  # The pulse's timer fired: it runs, with every mark waiting; a timer it no longer armed
  # is ignored.
  @spec fired(Phoenix.LiveView.Socket.t(), reference()) :: Phoenix.LiveView.Socket.t()
  def fired(socket, token) do
    case Page.get(socket) do
      %{pulse: %__MODULE__{token: ^token}} -> run(socket)
      _other -> socket
    end
  end

  # The pulse runs (stage 2): its now read once, then each marked monitor's sliding readers
  # moved to it, its pools refetched where a notification asked, and each ticked in a turn.
  defp run(socket) do
    page = Page.get(socket)
    {marks, pulse} = take(page.pulse || %__MODULE__{})
    clock = Keyword.fetch!(page.config, :clock)
    socket = Page.put(socket, %{page | pulse: pulse, now: Clock.now(clock)})

    socket =
      Enum.reduce(marks, socket, fn
        {:slide, key}, socket -> slid(socket, key)
        {:refetch, key}, socket -> refetched(socket, key)
        {:tick, _key}, socket -> socket
        {:pool, key}, socket -> pool_delivered(socket, key)
      end)

    page = Page.get(socket)
    keys = for {kind, key} <- marks, kind in [:tick, :refetch], uniq: true, do: key
    socket = Page.put(socket, Enum.reduce(keys, page, &tick_due(&2, &1)))
    if Enum.any?(marks, &match?({:pool, _key}, &1)), do: ready(socket), else: socket
  end

  # A cross-page pool's delivery (spec/03 §6): each cell reading it marked, handed its
  # entry in stage 6 when it moved.
  defp pool_delivered(socket, key) do
    page = Page.get(socket)

    waiting =
      Enum.reduce(Macaw.Live.Page.Pools.cells(page, key), page.waiting, fn at, waiting ->
        Map.put_new(waiting, at, :delivered)
      end)

    Page.put(socket, %{page | waiting: waiting})
  end

  defp tick_due(page, key) do
    if Map.has_key?(page.monitors, key), do: tick(page, key), else: page
  end

  defp refetched(socket, key) do
    page = Page.get(socket)

    case Map.fetch(page.monitors, key) do
      {:ok, monitor} ->
        page = %{page | monitors: Map.put(page.monitors, key, Monitor.refetch(monitor))}
        Page.put(socket, Turn.edit(page, key, &{:ok, Monitor.refetch(&1)}))

      :error ->
        socket
    end
  end

  # A monitor's sliding readers recomputed at the pulse's now (spec/03 §2).
  defp slid(socket, key) do
    page = Page.get(socket)

    page
    |> Data.cells(key)
    |> Enum.filter(fn {surface, cell} ->
      cell != :derived and
        Enum.any?(Map.get(Map.fetch!(page.surfaces, surface).readers, cell, []), &Data.sliding?/1)
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.reduce(socket, fn {surface, cells}, socket -> moved(socket, surface, cells) end)
  end

  # -- stage 2: requests ----------------------------------------------------------------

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
    page = Page.get(socket)
    held = Map.fetch!(page.surfaces, surface)
    # A closed pane's cells aren't built, so none of them is asked (spec/01 §8).
    names = Enum.filter(names, &Map.has_key?(held.cells, &1))

    cond do
      names == [] ->
        socket

      held.env[:mode] == :live ->
        socket |> moved(surface, names) |> waiting(surface, names, :asked) |> ready()

      true ->
        fetched_now(socket, surface, MapSet.new(names))
    end
  end

  # Before the socket connects, what the first render shows is fetched in the request,
  # as the mount fetched, and rendered into the mounted surface (spec/01 §2 step 4).
  defp fetched_now(socket, surface, names) do
    {validated, env} = fetching(Page.get(socket), surface, names)
    fetched = Macaw.Surface.fetch(validated, env)
    Page.rendered(socket, surface, MapSet.to_list(names), fetched)
  end

  # The fetch of the named cells alone, as fetch/2 fetches them, at the page's now.
  defp fetching(page, surface, names) do
    held = Map.fetch!(page.surfaces, surface)
    now = page.now || held.now
    order = Enum.filter(held.order, &MapSet.member?(names, &1))
    {%{held.validated | order: order}, Page.fetch_env(held.env, held.state, now)}
  end

  # The named cells' readers at the page's now, moved in the monitors, and each moved
  # monitor ticked; a moved budget raises a contained cell's heap limit (spec/03 §10).
  defp moved(socket, surface, names) do
    page = Page.get(socket)
    held = Map.fetch!(page.surfaces, surface)
    names = MapSet.new(names)
    {validated, env} = fetching(page, surface, names)

    case Macaw.Surface.readers(validated, env) do
      {:ok, readers} ->
        fresh = readers |> Enum.map(&Data.sized(held, &1)) |> Data.by_cell()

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
          if Page.live?(socket) do
            Enum.reduce(keys, page, &tick(&2, &1))
          else
            deadline = Turn.deadline(page, held.env[:first_wait])
            page = Enum.reduce(keys, page, &tick(&2, &1))
            page = Turn.await(page, MapSet.to_list(keys), deadline)
            Enum.reduce(keys, page, &schedule(&2, &1))
          end

        socket |> Page.put(page) |> Page.limits(surface, MapSet.to_list(names))

      {:error, _faults} ->
        socket
    end
  end

  defp waiting(socket, surface, names, why) do
    page = Page.get(socket)
    waiting = for cell <- names, into: page.waiting, do: {{surface, cell}, why}
    Page.put(socket, %{page | waiting: waiting})
  end

  @doc false
  # A monitor ticked in a turn at the page's ms and its pulse's now (spec/03 §2): started at
  # once when none runs, else once after the one that does.
  @spec tick(Page.t(), term()) :: Page.t()
  def tick(page, {:derived, surface} = key) do
    clock = Keyword.fetch!(page.config, :clock)
    ms = Clock.monotonic_ms(clock)
    page = unarm_derived(page, surface)
    Turn.ask(page, key, &Engine.run(&1, ms), page.config)
  end

  def tick(page, key) do
    clock = Keyword.fetch!(page.config, :clock)
    ms = Clock.monotonic_ms(clock)
    now = page.now

    work = fn monitor ->
      {:ok, monitor} = Monitor.tick(monitor, now: ms, at: now)
      monitor
    end

    Turn.ask(page, key, work, page.config)
  end

  # -- stage 3: deliveries --------------------------------------------------------------

  @doc false
  # A turn's answer (spec/03 §2.1, §3 stage 3): taken, then handed on; `:error` for a
  # reference no turn holds.
  @spec answered(Phoenix.LiveView.Socket.t(), reference(), term()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | :error
  def answered(socket, ref, answer) do
    with %Page{} = page <- Page.get(socket),
         {:ok, %{key: key}} <- Turn.by_ref(page, ref),
         gap = gap?(page, key),
         {:ok, page, turn} <- Turn.answered(page, ref, answer) do
      {:ok, socket |> Page.put(page) |> turned(turn, gap)}
    else
      _other -> :error
    end
  end

  @doc false
  # A turn's liveness bound passed (spec/03 §2.1).
  @spec timed_out(Phoenix.LiveView.Socket.t(), term(), reference()) ::
          Phoenix.LiveView.Socket.t()
  def timed_out(socket, key, token) do
    with %Page{} = page <- Page.get(socket),
         {:ok, page, turn} <- Turn.timeout(page, key, token) do
      socket |> Page.put(page) |> stopped(turn)
    else
      _other -> socket
    end
  end

  @doc false
  # A turn's process ended without an answer: `{:ok, socket}`, or `:error` for a monitor
  # reference no turn holds.
  @spec down(Phoenix.LiveView.Socket.t(), reference()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | :error
  def down(socket, ref) do
    with %Page{} = page <- Page.get(socket),
         {:ok, page, turn} <- Turn.down(page, ref) do
      {:ok, socket |> Page.put(page) |> stopped(turn)}
    else
      _other -> :error
    end
  end

  # A turn answered: a tick asked meanwhile started, the monitor's next due tick armed,
  # and its readers' cells handed what changed.
  defp turned(socket, %{key: {:derived, surface}} = turn, _gap) do
    page = Page.get(socket)
    page = if turn.again, do: tick(page, turn.key), else: page
    socket |> Page.put(page) |> derived_answered(surface)
  end

  # A gap the drain just found is fetched at the tick after, once.
  defp turned(socket, turn, gap_before) do
    page = early(Page.get(socket))
    key = turn.key
    found = gap?(page, key) and not gap_before
    page = if turn.again or found, do: tick(page, key), else: page
    page = schedule(page, key)
    socket |> Page.put(page) |> delivered(key)
  end

  # A turn killed or crashed: the page keeps its value, its readers without a delivery
  # stay `loading`, and a monitor ticks again at its next due time, `tick:` from now at the
  # latest (spec/03 §2.1).
  defp stopped(socket, %{key: {:derived, _surface} = key} = turn) do
    page = Page.get(socket)
    Page.put(socket, if(turn.again, do: tick(page, key), else: page))
  end

  defp stopped(socket, turn) do
    page = Page.get(socket)
    key = turn.key
    page = if turn.again, do: tick(page, key), else: retry(page, key)
    socket |> Page.put(page) |> delivered(key)
  end

  # Each cell reading a monitor's readers marked, handed its entry once none of its
  # monitors' turns runs; a surface's engine reading it is shown its delivery (stage 4).
  defp delivered(socket, key) do
    page = Page.get(socket)
    {engines, cells} = Enum.split_with(Data.cells(page, key), &match?({_s, :derived}, &1))

    marked =
      Enum.reduce(cells, page.waiting, fn at, waiting -> Map.put_new(waiting, at, :delivered) end)

    socket = Page.put(socket, %{page | waiting: marked})
    socket = Enum.reduce(engines, socket, fn {surface, :derived}, s -> shown(s, surface) end)
    ready(socket)
  end

  @doc false
  # Every waiting cell none of whose monitors' turns runs (stage 6), in one pass per
  # surface, each cell once: one whose slots were asked renders with its settings and its
  # data together; one handed a delivery renders only when its entry moved, so an equal
  # delivery marks nothing (stage 3).
  @spec ready(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def ready(socket) do
    page = Page.get(socket)

    {ready, waiting} =
      Enum.split_with(page.waiting, fn {{surface, cell}, _why} ->
        case Map.fetch(page.surfaces, surface) do
          {:ok, held} -> not Enum.any?(waits_on(held, surface, cell), &Turn.running?(page, &1))
          :error -> true
        end
      end)

    socket = Page.put(socket, %{page | waiting: Map.new(waiting)})

    ready
    |> Enum.filter(fn {{surface, _cell}, _why} -> Map.has_key?(page.surfaces, surface) end)
    |> Enum.group_by(fn {{surface, _cell}, _why} -> surface end)
    |> Enum.reduce(socket, fn {surface, cells}, socket ->
      held = Map.fetch!(Page.get(socket).surfaces, surface)

      entries =
        for {{_surface, cell}, why} <- cells,
            entry = Data.entry(Page.get(socket), held, cell),
            why == :asked or not Data.same?(entry, Page.held_entry(Map.fetch!(held.cells, cell))),
            into: %{},
            do: {cell, entry}

      Page.rendered(socket, surface, Map.keys(entries), entries)
    end)
  end

  # The turns a cell waits on: its monitors', and its surface's engine's when it reads a
  # derived source the engine runs.
  defp waits_on(held, surface, cell) do
    readers = Map.get(held.readers, cell, [])

    engine =
      if Enum.any?(readers, &Data.engined?(held, &1)),
        do: [{:derived, surface}],
        else: []

    Data.keys(held, cell) ++ engine
  end

  # -- stage 4: derived sources ---------------------------------------------------------

  defp shown(socket, surface), do: Page.put(socket, shown_engine(Page.get(socket), surface))

  @doc false
  # A surface's engine shown its sources' deliveries (`Engine.push/4`), and its pulse armed
  # on the clock when it becomes due.
  @spec shown_engine(Page.t(), String.t()) :: Page.t()
  def shown_engine(page, surface) do
    case Map.fetch(page.derived, surface) do
      {:ok, %{engine: engine} = derived} ->
        held = Map.fetch!(page.surfaces, surface)
        {deliveries, schemas} = engine_inputs(page, held, surface, engine)
        clock = Keyword.fetch!(page.config, :clock)
        ms = Clock.monotonic_ms(clock)
        engine = Engine.push(engine, deliveries, schemas, ms)
        page = %{page | derived: Map.put(page.derived, surface, %{derived | engine: engine})}

        page =
          Turn.edit(page, {:derived, surface}, &{:ok, Engine.push(&1, deliveries, schemas, ms)})

        arm_derived(page, surface, Engine.due(engine), ms)

      :error ->
        page
    end
  end

  defp engine_inputs(page, held, surface, engine) do
    for source <- Engine.sources_read(engine),
        entry = Map.get(held.env[:sources], source),
        {:ok, monitor} <- [Map.fetch(page.monitors, Data.key(source, entry))],
        delivery = Map.get(Monitor.deliveries(monitor), Data.engine_reader(surface, source)),
        delivery != nil,
        reduce: {%{}, %{}} do
      {deliveries, schemas} ->
        schemas =
          case monitor.sources[source] do
            %{description: %{schema: schema}} -> Map.put(schemas, source, schema)
            _undescribed -> schemas
          end

        {Map.put(deliveries, source, delivery), schemas}
    end
  end

  defp arm_derived(page, _surface, nil, _ms), do: page

  defp arm_derived(page, surface, due, ms) do
    case Map.fetch!(page.derived, surface) do
      %{timer: {^due, _timer, _token}} ->
        page

      derived ->
        page = unarm_derived(page, surface)
        clock = Keyword.fetch!(page.config, :clock)
        token = make_ref()
        message = {:macaw_live, :derived, surface, token}
        timer = Clock.send_after(clock, self(), message, max(due - ms, 0))
        derived = %{derived | timer: {due, timer, token}}
        %{page | derived: Map.put(page.derived, surface, derived)}
    end
  end

  defp unarm_derived(page, surface) do
    case Map.fetch(page.derived, surface) do
      {:ok, %{timer: {_due, timer, _token}} = derived} ->
        Clock.cancel(Keyword.fetch!(page.config, :clock), timer)
        %{page | derived: Map.put(page.derived, surface, %{derived | timer: nil})}

      _other ->
        page
    end
  end

  @doc false
  # A surface's derived pulse came due: run in a turn beside the page (spec/03 §2.1), once
  # no turn of a source it reads still runs, so sources changing in one pulse are shown
  # to it together and it runs once with all of them; the last of them to answer arms it
  # again.
  @spec derived_due(Phoenix.LiveView.Socket.t(), String.t(), reference()) ::
          Phoenix.LiveView.Socket.t()
  def derived_due(socket, surface, token) do
    page = Page.get(socket)

    case Map.fetch(page.derived, surface) do
      {:ok, %{timer: {_due, _timer, ^token}, engine: engine} = derived} ->
        page = %{page | derived: Map.put(page.derived, surface, %{derived | timer: nil})}
        held = Map.fetch!(page.surfaces, surface)

        inputs =
          for source <- Engine.sources_read(engine),
              do: Data.key(source, Map.get(held.env[:sources], source))

        if Enum.any?(inputs, &Turn.running?(page, &1)),
          do: Page.put(socket, page),
          else: Page.put(socket, tick(page, {:derived, surface}))

      _other ->
        socket
    end
  end

  # The engine answered: each derived source whose output or state moved marks the cells
  # reading it; an unchanged answer marks none. A pulse made due again is armed.
  defp derived_answered(socket, surface) do
    page = Page.get(socket)

    case Map.fetch(page.derived, surface) do
      {:ok, %{engine: engine} = derived} ->
        moved =
          for {[name] = path, output} <- Engine.outputs(engine),
              not Data.same_delivery?(output, Map.get(derived.outputs, path)),
              into: MapSet.new(),
              do: name

        status = Engine.status(engine)

        moved =
          Enum.reduce(status, moved, fn {[name] = path, state}, moved ->
            if Map.get(derived.status, path) == state, do: moved, else: MapSet.put(moved, name)
          end)

        derived = %{derived | outputs: Engine.outputs(engine), status: status}
        page = %{page | derived: Map.put(page.derived, surface, derived)}
        clock = Keyword.fetch!(page.config, :clock)
        page = arm_derived(page, surface, Engine.due(engine), Clock.monotonic_ms(clock))
        held = Map.fetch!(page.surfaces, surface)

        cells =
          for {cell, readers} <- held.readers,
              Enum.any?(readers, &derived_reader?(&1, moved)),
              do: cell

        socket |> Page.put(page) |> waiting(surface, cells, :delivered) |> ready()

      :error ->
        socket
    end
  end

  defp derived_reader?(%{reader: {:derived, name, _request}}, moved),
    do: MapSet.member?(moved, name)

  defp derived_reader?(_reader, _moved), do: false

  # -- pushes and due ticks -------------------------------------------------------------

  @doc false
  # A push from a source a monitor subscribed (spec/03 §4): handed to the monitor, and kept
  # for the one a running turn answers, marking a data pulse that drains it once. A push of
  # a subscription a running turn made is kept until that turn answers; one of no
  # subscription the page holds, an unmounted surface's among them, is dropped.
  @spec push(Phoenix.LiveView.Socket.t(), tuple()) :: Phoenix.LiveView.Socket.t()
  def push(socket, {:macaw_source, ref, _message} = message) do
    page = Page.get(socket)

    case Enum.find(page.monitors, fn {_key, monitor} -> Map.has_key?(monitor.refs, ref) end) do
      {key, monitor} ->
        socket |> Page.put(pushed(page, key, monitor, message)) |> mark({:tick, key})

      nil when page.turn != %{} ->
        Page.put(socket, %{page | early: page.early ++ [message]})

      nil ->
        socket
    end
  end

  # A push handed to its monitor, and kept for the monitor a running turn answers.
  defp pushed(page, key, monitor, message) do
    case Monitor.handle_message(monitor, message) do
      {:ok, monitor} ->
        page = %{page | monitors: Map.put(page.monitors, key, monitor)}
        Turn.edit(page, key, &Monitor.handle_message(&1, message))

      :ignore ->
        page
    end
  end

  @doc false
  # A notification of a source's change by its host name (spec/03 §7): each monitor of that
  # name marks a pulse that refetches every pool of it, so a burst within the debounce
  # costs one refetch.
  @spec notified(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def notified(socket, name) do
    page = Page.get(socket)
    keys = for {{^name, _digest} = key, _monitor} <- page.monitors, do: key
    Enum.reduce(keys, socket, &mark(&2, {:refetch, &1}))
  end

  @doc false
  # The page subscribed to the change notifications of each source name its monitors read,
  # and unsubscribed from those no monitor reads any more (spec/03 §7).
  @spec topics(Page.t()) :: Page.t()
  def topics(%Page{config: []} = page), do: page

  def topics(page) do
    live = Keyword.fetch!(page.config, :live)
    wanted = for {{name, _digest}, _monitor} <- page.monitors, into: MapSet.new(), do: name

    for name <- MapSet.difference(wanted, page.topics),
        do: Macaw.Live.Notify.subscribe(live, Macaw.Live.Notify.topic(live, :source, name))

    for name <- MapSet.difference(page.topics, wanted),
        do: Macaw.Live.Notify.unsubscribe(live, Macaw.Live.Notify.topic(live, :source, name))

    %{page | topics: wanted}
  end

  @doc false
  # The pushes kept while a turn ran, handed to the monitors that now hold their
  # subscriptions; kept still while another turn runs, dropped once none does.
  @spec early(Page.t()) :: Page.t()
  def early(%Page{early: []} = page), do: page

  def early(%Page{early: messages} = page) do
    Enum.reduce(messages, %{page | early: []}, fn {:macaw_source, ref, _m} = message, page ->
      case Enum.find(page.monitors, fn {_key, monitor} -> Map.has_key?(monitor.refs, ref) end) do
        {key, monitor} -> pushed(page, key, monitor, message)
        nil when page.turn != %{} -> %{page | early: page.early ++ [message]}
        nil -> page
      end
    end)
  end

  # Whether a monitor's drain found a gap or a resolution it must fetch a snapshot for
  # (`Push.refetch/1`): the tick after fetches it, once (spec/03 §4).
  defp gap?(page, key) do
    case Map.fetch(page.monitors, key) do
      {:ok, monitor} ->
        Enum.any?(monitor.pools, fn {_k, pool} ->
          pool.push != nil and Macaw.Data.Source.Push.refetch(pool.push) != nil
        end)

      :error ->
        false
    end
  end

  @doc false
  # A monitor's tick came due (spec/03 §2): a poll, a retry, a sliding window, marking a
  # data pulse; a timer it no longer armed is ignored.
  @spec due(Phoenix.LiveView.Socket.t(), Data.key(), reference()) :: Phoenix.LiveView.Socket.t()
  def due(socket, key, token) do
    case Page.get(socket) do
      %Page{due: %{^key => {_ms, _timer, ^token}}} = page ->
        socket = Page.put(socket, %{page | due: Map.delete(page.due, key)})

        if sliding?(page, key),
          do: socket |> mark({:slide, key}) |> mark({:tick, key}),
          else: mark(socket, {:tick, key})

      _other ->
        socket
    end
  end

  @doc false
  # The monitor's next due tick armed on the clock, replacing the one armed (spec/03 §2): a
  # monitor with nothing due arms nothing, and one whose turn runs is armed when it answers.
  @spec schedule(Page.t(), Data.key()) :: Page.t()
  def schedule(page, key) do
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

  @doc false
  # Every armed tick whose monitor the page no longer holds, canceled.
  @spec unscheduled(Page.t()) :: Page.t()
  def unscheduled(page) do
    page.due
    |> Map.keys()
    |> Enum.reject(&Map.has_key?(page.monitors, &1))
    |> Enum.reduce(page, &unarm(&2, &1))
  end

  defp sliding?(page, key) do
    Enum.any?(page.readers, fn
      {_name, {surface, cell, slot, ^key}} when cell != :derived ->
        held = Map.fetch!(page.surfaces, surface)
        Enum.any?(Map.get(held.readers, cell, []), &(&1.slot == slot and Data.sliding?(&1)))

      _other ->
        false
    end)
  end

  @doc false
  # A mounted surface's readers recomputed for its new sources (spec/01 §6, put_sources/3):
  # each moved reader moved in the monitors and its monitor ticked.
  @spec resourced(Phoenix.LiveView.Socket.t(), String.t(), map(), [map()]) ::
          Phoenix.LiveView.Socket.t()
  def resourced(socket, surface, old_held, readers) do
    page = Page.get(socket)
    held = Map.fetch!(page.surfaces, surface)
    fresh = Data.by_cell(readers)
    new_held = %{held | readers: fresh}

    if held.env[:mode] == :live do
      {page, keys} =
        Enum.reduce(held.order, {page, MapSet.new()}, fn cell, {page, keys} ->
          if Map.get(old_held.readers, cell, []) == Map.get(fresh, cell, []) and
               Data.keys(old_held, cell) == Data.keys(new_held, cell) do
            {page, keys}
          else
            page = Data.leave(page, surface, old_held, [cell])
            {page, moved} = Data.join(page, surface, new_held, [cell])
            {page, MapSet.union(keys, moved)}
          end
        end)

      page = %{page | surfaces: Map.put(page.surfaces, surface, new_held)}
      page = page |> unscheduled() |> topics()
      Page.put(socket, Enum.reduce(keys, page, &tick(&2, &1)))
    else
      Page.put(socket, %{page | surfaces: Map.put(page.surfaces, surface, new_held)})
    end
  end
end
