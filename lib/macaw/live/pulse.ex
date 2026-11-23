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
  | a source manager's change to a reader's window, a sliding window's tick | `debounce:` ms after the first such mark, `0` at once |
  | a source manager's answer to a reader waiting for it | at once |
  | a derived source's pulse | when its engine says it is due |

  A pulse takes every mark waiting when it runs, whatever made it due, so marks within a
  debounce, from any number of sources, are one pulse.

  **The stages, in rank order,** each node at most once:

  1. **State** (rank 0): the changed names, from an event; `Macaw.State.affected/2` names
     the slots to ask and the cells whose bound settings changed.
  2. **Requests:** each reader whose window or reads moved moves its subscription in its
     source's manager (`Macaw.Live.Manager`), and waits for its answer.
  3. **Deliveries:** when a manager answers, or tells a reader its window changed, each
     reader's window is read from what the manager published and compared with the
     delivery its cell holds: an equal one marks nothing.
  4. **Derived sources:** `Macaw.Data.Derived.Engine` is shown the changed deliveries
     (`Engine.push/4`) and its due pulse runs in a turn; an unchanged answer marks no reader.
  5. **Publish:** each node another process reads, on its edge (spec/04).
  6. **Cells** (last): every cell with a changed setting or delivery, once, with all of
     them, when none of its readers still waits for its manager: a cell whose slots were
     asked renders with its settings and its data together, never its new settings over
     its old rows. A cell whose proved assigns equal its component's sends nothing.

  **State changes only at events:** no stage after the first writes state, so a pulse can
  never mark a state and no loop is possible.

  Its value, in the page's `pulse`: the marks waiting, the monotonic ms the pulse is due
  at, and its timer.
  """

  alias Macaw.Data.Derived.Engine
  alias Macaw.Live.{Clock, Data, Page, Turn}
  alias Macaw.Live.Page.{Legal, Reads}

  defstruct marks: %{}, due: nil, timer: nil, token: nil

  @typedoc """
  A data mark: a reader whose window its manager changed (`{:read, name}`), or the page's
  sliding readers to move (`:slide`).
  """
  @type mark :: {:read, String.t()} | :slide | term()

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

      iex> {pulse, {:arm, 250}} = Macaw.Live.Pulse.mark(%Macaw.Live.Pulse{}, {:read, "a"}, 0, 250)
      iex> {pulse, :armed} = Macaw.Live.Pulse.mark(pulse, {:read, "b"}, 100, 250)
      iex> Map.keys(pulse.marks) |> Enum.sort()
      [{:read, "a"}, {:read, "b"}]
      iex> elem(Macaw.Live.Pulse.mark(%Macaw.Live.Pulse{}, {:read, "a"}, 0, 0), 1)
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

      iex> {pulse, _} = Macaw.Live.Pulse.mark(%Macaw.Live.Pulse{}, {:read, "a"}, 0, 250)
      iex> {marks, pulse} = Macaw.Live.Pulse.take(pulse)
      iex> {marks, pulse.due}
      {[{:read, "a"}], nil}
  """
  @spec take(t()) :: {[mark()], t()}
  def take(%__MODULE__{} = pulse),
    do: {pulse.marks |> Map.keys() |> Enum.sort(), %__MODULE__{}}

  # -- stage 1: an event ----------------------------------------------------------------

  @doc false
  # A pulse on a surface's changed states (spec/01 §5 step 6, spec/03 §3 stage 1), run at
  # once: the cells whose bound settings changed and whose slots didn't render now; the
  # slots whose requests moved are asked (stage 2), and their cells render when every
  # reader they wait on is answered, once each. `legal` is what the event's write check
  # read of the current legal values, which the controls it renders now are handed
  # without reading them again (spec/01 §5.3).
  @spec event(Phoenix.LiveView.Socket.t(), String.t(), [String.t()], DateTime.t(), map()) ::
          Phoenix.LiveView.Socket.t()
  def event(socket, surface, changed, now, legal \\ %{}) do
    page = %{Page.get(socket) | now: now}
    held = Map.fetch!(page.surfaces, surface)
    affected = Macaw.State.affected(held.state, changed)

    # The panes the containers it renders show opened and the rest closed first, so each
    # container renders with them (spec/01 §8); a closed pane's cells are rendered and
    # asked by neither.
    socket = socket |> Page.put(page) |> Macaw.Live.Page.Panes.reconcile(surface, affected.render)
    fetching = affected.fetch |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    # The viewer's theme changed: its sheet relinked and the surface's chrome at its class
    # (spec/06 §2.4), beside the cells its context renders again.
    socket =
      if "theme" in changed,
        do: Macaw.Live.Page.Theme.changed(socket, surface, now),
        else: socket

    socket
    |> Page.rendered(surface, affected.render -- fetching, %{}, legal)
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

  # The pulse runs: its now read once, the sliding readers moved to it, and each reader
  # whose window changed read again in its manager's read turn.
  defp run(socket) do
    page = Page.get(socket)
    {marks, pulse} = take(page.pulse || %__MODULE__{})
    clock = Keyword.fetch!(page.config, :clock)
    page = %{page | pulse: pulse, now: Clock.now(clock)}
    names = for {:read, name} <- marks, do: name
    socket = Page.put(socket, Reads.read(page, names))
    if :slide in marks, do: slid(socket), else: socket
  end

  # Each sliding reader's cell's readers recomputed at the pulse's now (spec/03 §2), its
  # window moved in its manager, and the page's next slide armed.
  defp slid(socket) do
    page = Page.get(socket)

    page
    |> Data.cells(MapSet.to_list(page.sliding))
    |> Enum.reject(&match?({_surface, :derived}, &1))
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.reduce(socket, fn {surface, cells}, socket -> moved(socket, surface, cells) end)
  end

  # -- stage 2: requests ----------------------------------------------------------------

  @doc false
  # The named cells' slots asked again (spec/03 §3 stage 2). Before the socket connects,
  # what the first render shows is fetched in the call, as the mount fetched. Connected,
  # each cell's readers are recomputed at the page's now: a reader whose window or reads
  # moved moves its subscription, and its cell waits for its manager's answer and renders
  # once, with its settings and its data together; a cell none of whose readers waits
  # renders at once.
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
    page = Page.get(socket)
    {validated, env} = fetching(page, surface, names)

    fetched =
      Macaw.Live.Page.Mount.fetch(page, Map.fetch!(page.surfaces, surface), validated, env)

    Page.rendered(socket, surface, MapSet.to_list(names), fetched)
  end

  # The fetch of the named cells alone, as fetch/2 fetches them, at the page's now.
  defp fetching(page, surface, names) do
    held = Map.fetch!(page.surfaces, surface)
    now = page.now || held.now
    order = Enum.filter(held.order, &MapSet.member?(names, &1))
    {%{held.validated | order: order}, Page.fetch_env(held.env, held.state, now)}
  end

  # The named cells' readers at the page's now, moved in their managers; a moved budget
  # raises a contained cell's heap limit (spec/03 §10).
  defp moved(socket, surface, names) do
    page = Page.get(socket)
    held = Map.fetch!(page.surfaces, surface)
    names = MapSet.new(names)
    {validated, env} = fetching(page, surface, names)

    case Macaw.Surface.readers(validated, env) do
      {:ok, readers} ->
        fresh = readers |> Enum.map(&Data.sized(held, &1)) |> Data.by_cell()
        # Before the first render, the wait's bound armed before anything subscribes.
        deadline = if Page.live?(socket), do: nil, else: deadline(page, held.env[:first_wait])

        {page, moved} =
          Enum.reduce(names, {page, MapSet.new()}, fn cell, {page, all} ->
            {page, moved} =
              Data.move(page, surface, held, Map.get(held.readers, cell, []), fresh[cell] || [])

            {page, MapSet.union(all, moved)}
          end)

        held = %{held | readers: Map.merge(held.readers, Map.take(fresh, MapSet.to_list(names)))}
        page = %{page | surfaces: Map.put(page.surfaces, surface, held)}
        # A reader that moved only in what it finishes is read again now; one its manager
        # must answer first is read when it answers.
        page = Reads.read(page, Enum.reject(moved, &MapSet.member?(page.pending, &1)))

        # Before the first render (a state restored from the URL), its answers are awaited
        # as the mount awaits them, so the first render shows them (spec/03 §9).
        page = if deadline, do: await(page, deadline), else: page

        socket |> Page.put(slides(page)) |> Page.limits(surface, MapSet.to_list(names))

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
  # The connected mount's wait for its first data (spec/03 §9): the managers' answers to
  # the page's waiting readers, and the reads they start, awaited in the caller up to `ms`
  # on the page's clock, each taken as the page takes one. What hasn't answered by then
  # answers later, to the page's `:handle_info` hook.
  @spec await(Page.t(), {reference(), reference()}) :: Page.t()
  def await(page, {token, timer}) do
    page = if waiting?(page), do: awaited(page, token), else: page
    Clock.cancel(Keyword.fetch!(page.config, :clock), timer)

    receive do
      {:macaw_live, :first_wait, ^token} -> page
    after
      0 -> page
    end
  end

  @doc false
  # The wait's bound, armed on the page's clock before its readers subscribe, so a manager
  # whose read moves the clock can't carry the bound later (macaw_live#37): `{token,
  # timer}`.
  @spec deadline(Page.t(), non_neg_integer()) :: {reference(), reference()}
  def deadline(page, ms) do
    clock = Keyword.fetch!(page.config, :clock)
    token = make_ref()
    {token, Clock.send_after(clock, self(), {:macaw_live, :first_wait, token}, ms)}
  end

  defp waiting?(page), do: MapSet.size(page.pending) > 0 or page.reading != %{}

  # A manager's answer, or one read turn's end at a time, taken until nothing waits or the
  # wait's bound passes; every other message stays for the page's hooks.
  defp awaited(page, token) do
    if waiting?(page) do
      {key, ref, bound} =
        case Enum.at(page.reading, 0) do
          {key, turn} -> {key, turn.ref, turn.token}
          nil -> {nil, nil, nil}
        end

      managers = Map.new(page.sources, fn {_key, source} -> {source.ref, true} end)

      receive do
        # A manager that ended as the page subscribed (its linger passed): subscribed again.
        {:DOWN, mref, :process, _pid, _reason} when is_map_key(managers, mref) ->
          {:ok, page, _names} = Data.down(page, mref)
          awaited(page, token)

        {:macaw_live, :source, source, statuses} when is_map_key(page.sources, source) ->
          {page, names} = Data.answered(page, source, statuses)
          awaited(Reads.read(page, names), token)

        {^ref, answer} when ref != nil ->
          {:ok, page, _names} = Reads.answered(page, ref, answer)
          awaited(page, token)

        {:DOWN, ^ref, :process, _pid, _reason} when ref != nil ->
          {:ok, page, _names} = Reads.down(page, ref)
          awaited(page, token)

        {:macaw_live, :read_timeout, ^key, ^bound} when ref != nil ->
          {:ok, page, _names} = Reads.timeout(page, key, bound)
          awaited(page, token)

        {:macaw_live, :first_wait, ^token} ->
          page
      end
    else
      page
    end
  end

  @doc false
  # A tick asked of a surface's derived sources' engine, in a turn beside the page (spec/03
  # §2.1): started at once when none runs, else once after the one that does.
  @spec tick(Page.t(), {:derived, String.t()}) :: Page.t()
  def tick(page, {:derived, surface} = key) do
    clock = Keyword.fetch!(page.config, :clock)
    ms = Clock.monotonic_ms(clock)
    page = unarm_derived(page, surface)
    Turn.ask(page, key, &Engine.run(&1, ms), page.config)
  end

  # -- stage 3: deliveries --------------------------------------------------------------

  @doc false
  # A source manager's message to the page (spec/03 §2): each named reader of the page
  # answered. A reader that waited for it is handed to its cell at once; one whose window
  # changed marks a data pulse, so changes within the debounce, from any source, are one.
  @spec answered_source(Phoenix.LiveView.Socket.t(), term(), map()) ::
          Phoenix.LiveView.Socket.t()
  def answered_source(socket, key, statuses) do
    page = Page.get(socket)

    if Map.has_key?(page.sources, key) do
      {waited, changed} = Enum.split_with(Map.keys(statuses), &MapSet.member?(page.pending, &1))
      {page, _names} = Data.answered(page, key, statuses)
      socket = Page.put(socket, Reads.read(page, waited))
      Enum.reduce(changed, socket, &mark(&2, {:read, &1}))
    else
      socket
    end
  end

  @doc false
  # A read turn's liveness bound passed: its readers keep what they held (spec/03 §2.1).
  @spec read_timed_out(Phoenix.LiveView.Socket.t(), term(), reference()) ::
          Phoenix.LiveView.Socket.t()
  def read_timed_out(socket, key, token) do
    with %Page{} = page <- Page.get(socket),
         {:ok, page, names} <- Reads.timeout(page, key, token) do
      socket |> Page.put(page) |> delivered(names)
    else
      _other -> socket
    end
  end

  @doc false
  # A watched manager ended (spec/03 §2): its readers keep their last deliveries and
  # subscribe again; `:error` for a reference no manager holds.
  @spec manager_down(Phoenix.LiveView.Socket.t(), reference()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | :error
  def manager_down(socket, ref) do
    case Page.get(socket) && Data.down(Page.get(socket), ref) do
      {:ok, page, _names} -> {:ok, Page.put(socket, page)}
      _other -> :error
    end
  end

  @doc false
  # A turn's answer (spec/03 §2.1, §3 stage 4): a surface's engine's pulse, taken, then
  # handed on; `:error` for a reference no turn holds.
  @spec answered(Phoenix.LiveView.Socket.t(), reference(), term()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | :error
  def answered(socket, ref, answer) do
    with %Page{} = page <- Page.get(socket) do
      case Turn.by_ref(page, ref) do
        {:ok, _turn} ->
          {:ok, page, turn} = Turn.answered(page, ref, answer)
          {:ok, socket |> Page.put(page) |> turned(turn)}

        :error ->
          case Reads.answered(page, ref, answer) do
            {:ok, page, names} -> {:ok, socket |> Page.put(page) |> delivered(names)}
            :error -> :error
          end
      end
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
    with %Page{} = page <- Page.get(socket) do
      case Turn.down(page, ref) do
        {:ok, page, turn} ->
          {:ok, socket |> Page.put(page) |> stopped(turn)}

        :error ->
          case Reads.down(page, ref) do
            {:ok, page, names} -> {:ok, socket |> Page.put(page) |> delivered(names)}
            :error -> :error
          end
      end
    else
      _other -> :error
    end
  end

  # An engine's pulse answered: a pulse asked meanwhile started, and the cells reading what
  # moved handed it.
  defp turned(socket, %{key: {:derived, surface}} = turn) do
    page = Page.get(socket)
    page = if turn.again, do: tick(page, turn.key), else: page
    socket |> Page.put(page) |> derived_answered(surface)
  end

  # An engine's pulse killed or crashed: the page keeps the engine it had (spec/03 §2.1).
  defp stopped(socket, %{key: {:derived, _surface} = key} = turn) do
    page = Page.get(socket)
    Page.put(socket, if(turn.again, do: tick(page, key), else: page))
  end

  # Each cell reading the named readers marked, handed its entry once none of its readers
  # waits; a surface's engine reading one is shown its delivery (stage 4). Each control
  # offering a state whose `values_from` reads one of their sources is marked too, and
  # renders with its values read anew (spec/01 §5.3).
  defp delivered(socket, []), do: socket

  defp delivered(socket, names) do
    page = Page.get(socket)
    {engines, cells} = Enum.split_with(Data.cells(page, names), &match?({_s, :derived}, &1))

    marked =
      Enum.reduce(cells, page.waiting, fn at, waiting -> Map.put_new(waiting, at, :delivered) end)

    marked =
      Enum.reduce(offering(page, names), marked, fn at, waiting ->
        Map.put(waiting, at, :offered)
      end)

    socket = Page.put(socket, %{page | waiting: marked})

    socket =
      engines
      |> Enum.uniq()
      |> Enum.reduce(socket, fn {surface, :derived}, s -> shown(s, surface) end)

    ready(socket)
  end

  @doc false
  # Every waiting cell none of whose readers still waits (stage 6), in one pass per
  # surface, each cell once: one whose slots were asked renders with its settings and its
  # data together; one handed a delivery renders only when its entry moved, so an equal
  # delivery marks nothing (stage 3).
  @spec ready(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def ready(socket) do
    page = Page.get(socket)

    {ready, waiting} =
      Enum.split_with(page.waiting, fn {{surface, cell}, _why} ->
        case Map.fetch(page.surfaces, surface) do
          {:ok, held} -> not waits?(page, held, surface, cell)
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
            why in [:asked, :offered] or
              not Data.same?(entry, Page.held_entry(Map.fetch!(held.cells, cell))),
            into: %{},
            do: {cell, entry}

      Page.rendered(socket, surface, Map.keys(entries), entries)
    end)
  end

  # The controls of the page's surfaces offering a state read from a source the named
  # readers read, `[{surface, cell}]`: none, and no source looked up, on a page whose
  # surfaces' controls offer no `values_from` state.
  defp offering(page, names) do
    case for({surface, %{validated: %{offered: [_ | _]}}} <- page.surfaces, do: surface) do
      [] ->
        []

      surfaces ->
        sources =
          for name <- names,
              {:ok, %{key: {source, _, _, _}}} <- [Map.fetch(page.readers, name)],
              uniq: true,
              do: source

        for surface <- surfaces,
            cell <- Legal.controls(Map.fetch!(page.surfaces, surface).validated, sources),
            Map.has_key?(Map.fetch!(page.surfaces, surface).cells, cell),
            do: {surface, cell}
    end
  end

  # Whether a cell still waits: a reader of it not yet answered by its manager, or its
  # surface's engine's pulse running when it reads a derived source the engine runs.
  defp waits?(page, held, surface, cell) do
    readers = Map.get(held.readers, cell, [])

    not Data.answered?(page, held, cell) or
      (Enum.any?(readers, &Data.engined?(held, &1)) and Turn.running?(page, {:derived, surface}))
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
        {deliveries, schemas} = Data.engine_inputs(page, surface, engine)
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
  # no reader of a source it reads still waits for its manager, so sources changing in one
  # pulse are shown to it together and it runs once with all of them; the last of them to
  # answer arms it again.
  @spec derived_due(Phoenix.LiveView.Socket.t(), String.t(), reference()) ::
          Phoenix.LiveView.Socket.t()
  def derived_due(socket, surface, token) do
    page = Page.get(socket)

    case Map.fetch(page.derived, surface) do
      {:ok, %{timer: {_due, _timer, ^token}, engine: engine} = derived} ->
        page = %{page | derived: Map.put(page.derived, surface, %{derived | timer: nil})}

        inputs =
          for source <- Engine.sources_read(engine), do: Data.engine_reader(surface, source)

        if Enum.any?(inputs, &MapSet.member?(page.pending, &1)),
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

  # -- sliding windows --------------------------------------------------------------------

  @doc false
  # The page's slide armed `tick:` from now while a reader reads a sliding window, so it
  # moves to the pulse's now (spec/03 §2); with none, nothing is armed.
  @spec slides(Page.t()) :: Page.t()
  def slides(%Page{config: []} = page), do: page

  def slides(page) do
    cond do
      MapSet.size(page.sliding) == 0 ->
        unslide(page)

      Map.has_key?(page.due, :slide) ->
        page

      true ->
        clock = Keyword.fetch!(page.config, :clock)
        ms = Clock.monotonic_ms(clock)
        tick = Keyword.fetch!(page.config, :tick)
        token = make_ref()
        timer = Clock.send_after(clock, self(), {:macaw_live, :slide, token}, tick)
        %{page | due: Map.put(page.due, :slide, {ms + tick, timer, token})}
    end
  end

  @doc false
  # The slide came due: a data pulse moving the sliding readers, the next one armed.
  @spec slide(Phoenix.LiveView.Socket.t(), reference()) :: Phoenix.LiveView.Socket.t()
  def slide(socket, token) do
    case Page.get(socket) do
      %Page{due: %{slide: {_ms, _timer, ^token}}} = page ->
        page = slides(%{page | due: Map.delete(page.due, :slide)})
        socket |> Page.put(page) |> mark(:slide)

      _other ->
        socket
    end
  end

  @doc false
  # The slide canceled, at an unmount that left no sliding reader.
  @spec unslide(Page.t()) :: Page.t()
  def unslide(page) do
    case Map.pop(page.due, :slide) do
      {{_ms, timer, _token}, due} ->
        Clock.cancel(Keyword.fetch!(page.config, :clock), timer)
        %{page | due: due}

      {nil, _due} ->
        page
    end
  end

  @doc false
  # A mounted surface's readers recomputed for its new sources (spec/01 §6, put_sources/3):
  # each cell whose readers or whose sources' entries moved leaves its managers and
  # subscribes to its new ones.
  @spec resourced(Phoenix.LiveView.Socket.t(), String.t(), map(), [map()]) ::
          Phoenix.LiveView.Socket.t()
  def resourced(socket, surface, old_held, readers) do
    page = Page.get(socket)
    held = Map.fetch!(page.surfaces, surface)
    fresh = Data.by_cell(readers)
    new_held = %{held | readers: fresh}

    if held.env[:mode] == :live do
      moved =
        for {name, entry} <- held.env[:sources], old_held.env[:sources][name] != entry, do: name

      gone =
        for name <- Map.keys(old_held.env[:sources]),
            not Map.has_key?(held.env[:sources], name),
            do: name

      digests = Map.drop(page.digests, for(name <- moved ++ gone, do: {surface, name}))
      page = %{page | digests: digests}

      page =
        Enum.reduce(held.order, page, fn cell, page ->
          if Map.get(old_held.readers, cell, []) == Map.get(fresh, cell, []) and
               not Enum.any?(
                 Map.get(fresh, cell, []),
                 &(Data.fetched?(&1) and Data.source(&1) in moved)
               ) do
            page
          else
            page = Data.leave(page, surface, old_held, [cell])
            {page, _waiting} = Data.join(page, surface, new_held, [cell])
            page
          end
        end)

      page = %{page | surfaces: Map.put(page.surfaces, surface, new_held)}
      Page.put(socket, slides(page))
    else
      Page.put(socket, %{page | surfaces: Map.put(page.surfaces, surface, new_held)})
    end
  end
end
