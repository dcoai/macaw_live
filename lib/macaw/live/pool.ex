defmodule Macaw.Live.Pool do
  @moduledoc """
  One viewer-independent request, fetched once for every page that makes it (spec/03 §6).
  New: visualize had one board in one process.

  **A request to a source that declares itself `viewer_independent` is fetched once, with
  the anonymous viewer, for every page making it**; a source that doesn't declare it is
  never pooled across viewers. A pool is an owner of the edge protocol
  (`Macaw.Live.Edge`, spec/04 §1), its node the pooled delivery.

    * **Its key** (`key/3`) is the source's name, the digest of its source term and the
      digest of the request without its viewer, budget and reducer. A sliding window is
      keyed by its `last:` span, unresolved, so pages at slightly different nows share one
      pool; the pool resolves it at its own tick's now, which is the `now` its deliveries
      are as of. A fixed window is keyed by its range.
    * **One pool per key,** registered through the supervisor's `owners:` and started
      under `<live>.Owners`, `:transient` (`ensure/3`): a page that finds none starts it,
      and two pages racing take the one started first.
    * **Joining:** `join/4` answers `{:ok, seq, delivery | nil}`, the pool's current
      delivery. The pool monitors each joined page and fetches at the largest budget among
      them, its monitor's `budget/2` moving as pages join and leave.
    * **Delivering:** each changed delivery is broadcast once, through the notification
      behavior on the pool's topic (`topic/2`), as `{:macaw_live, :pool, key, seq,
      delivery}`, the pooled delivery at the largest budget. Each page reduces it to its
      own readers, so the pool's work doesn't grow with its readers' budgets.
    * **Sequence:** `seq` increases by one per broadcast. A page that receives one past
      the next it expects calls `current/1` and takes its answer; an older one is ignored.
    * **Lifetime:** a pool lives while a page is joined and `linger:` (5,000 ms) after the
      last leaves, then stops and unsubscribes its source, so a navigation from one page
      to the next keeps it warm.
    * **A crashed pool** is restarted by `Owners`; its pages see its `:DOWN`, join again,
      and keep their readers' last deliveries meanwhile, drawn `loading` until it answers.

  The pool holds one `Macaw.Data.Monitor` of one reader, the pooled request, and ticks it
  in a turn (`Macaw.Live.Turn`) as a page ticks its own, so a slow source never holds a
  page's join. It ticks when a page joins or its largest budget moves, on a push, on a
  change notification of its source's name (spec/03 §7), when a poll or retry is due, and
  every `tick:` while its window slides.
  """

  use GenServer, restart: :transient

  alias Macaw.Data.Monitor
  alias Macaw.Data.Source.Request
  alias Macaw.Live.{Clock, Data, Edge, Notify, Owners, Turn}

  @reader "pool"
  @turn :pool
  @linger 5_000

  @typedoc "A pool's key: the source's name, its source term's digest and its request's."
  @type key :: {String.t(), String.t(), String.t()}

  @doc """
  The key of a pool (spec/03 §6): the source's name, the digest of its entry in the host's
  `sources:` and the digest of the request without its viewer, budget and reducer, a
  sliding window (one ending at the request's now) by its span in milliseconds.
  """
  @spec key(String.t(), term(), Request.t()) :: key()
  def key(name, entry, %Request{} = request) when is_binary(name),
    do: {name, Owners.digest(entry), Owners.digest(asked(request))}

  defp asked(request) do
    ask = request |> Data.ask() |> Map.drop([:viewer, :budget, :reduce])

    case last(request) do
      nil -> ask
      ms -> Map.put(ask, :window, {:last, ms})
    end
  end

  # A sliding window's span in milliseconds, or `nil` for a request that doesn't slide.
  defp last(%Request{window: [%DateTime{} = from, %DateTime{} = to], now: %DateTime{} = now}) do
    if DateTime.compare(to, now) == :eq, do: DateTime.diff(to, from, :millisecond), else: nil
  end

  defp last(_request), do: nil

  @doc """
  The topic a pool broadcasts on, `"macaw:<live>:pool:<digest>"` (spec/03 §7).
  """
  @spec topic(atom(), key()) :: String.t()
  def topic(live, key), do: Notify.topic(live, :pool, Owners.digest(key))

  @doc """
  The pool of `key` under the supervisor `live`, started when none runs: `{:ok, pid}`, the
  one started first when two pages race, or `{:error, reason}`. `opts`: `entry:` (the
  source's entry in the host's `sources:`), `request:` (the first page's request),
  `budget:`, and the page's `clock:`, `tick:`, `timeout:` and `stale_after:`; `linger:`
  (5,000 ms).
  """
  @spec ensure(atom(), key(), keyword()) :: {:ok, pid()} | {:error, term()}
  def ensure(live, key, opts) when is_list(opts),
    do: Owners.ensure(live, {:pool, key}, {__MODULE__, [live: live, key: key] ++ opts})

  @doc """
  Joins the pool for a page's reader at its budget (`nil` for no budget): `{:ok, seq,
  delivery | nil}`, the pool's current delivery, or `{:error, reason}` for a pool that
  ended or didn't answer (`Macaw.Live.Edge.join/3`'s). Joining again moves the reader's
  budget.
  """
  @spec join(pid(), pid(), term(), pos_integer() | nil) ::
          {:ok, integer(), term()} | {:error, term()}
  def join(pool, page, reader, budget) when is_pid(pool) and is_pid(page),
    do: Edge.call(pool, {:join, page, reader, budget}, 5_000)

  @doc "A page's reader leaves the pool: `:ok`, never waiting."
  @spec leave(pid(), pid(), term()) :: :ok
  def leave(pool, page, reader) when is_pid(pool) and is_pid(page) do
    send(pool, {:macaw_live, :leave, page, reader})
    :ok
  end

  @doc """
  The pool's current delivery, for a page that missed a broadcast: `{:ok, seq, delivery |
  nil}`, or `{:error, reason}`.
  """
  @spec current(pid()) :: {:ok, integer(), term()} | {:error, term()}
  def current(pool) when is_pid(pool), do: Edge.call(pool, :current, 5_000)

  @doc """
  The pool's present state: its key, sequence, the readers joined by page, the budget it
  fetches at, its reader's status, and the broadcasts the notification behavior refused.
  `{:ok, info}`, or `{:error, reason}`.
  """
  @spec info(pid()) :: {:ok, map()} | {:error, term()}
  def info(pool) when is_pid(pool), do: Edge.call(pool, :info, 5_000)

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  # -- the process ------------------------------------------------------------------------

  @impl true
  def init(opts) do
    live = Keyword.fetch!(opts, :live)
    key = Keyword.fetch!(opts, :key)

    case Owners.register(live, {:pool, key}) do
      :no -> :ignore
      :yes -> {:ok, started(live, key, opts)}
    end
  end

  defp started(live, {name, _source, _request} = key, opts) do
    request = Keyword.fetch!(opts, :request)
    budget = Keyword.get(opts, :budget)
    ask = request |> Data.ask() |> Map.merge(%{viewer: nil, reduce: nil, budget: budget})
    tick = Keyword.get(opts, :tick, 1_000)

    {:ok, monitor} =
      Monitor.new(
        %{name => Keyword.fetch!(opts, :entry)},
        %{@reader => [source: name, ask: ask]},
        every: tick,
        stale_after: Keyword.get(opts, :stale_after),
        backoff_max: 30_000
      )

    # A notification of its source's name refetches it once for all its pages (§7).
    _ = Notify.subscribe(live, Notify.topic(live, :source, name))
    clock = Keyword.get(opts, :clock, {Macaw.Live.Clock.System, nil})

    linger(%{
      live: live,
      key: key,
      topic: topic(live, key),
      ask: Map.delete(ask, :budget),
      last: last(request),
      budget: budget,
      monitors: %{@turn => monitor},
      turn: %{},
      derived: %{},
      turned: 0,
      config: [live: live, clock: clock, timeout: Keyword.get(opts, :timeout, 5_000)],
      tick: tick,
      linger: Keyword.get(opts, :linger, @linger),
      lingering: nil,
      due: nil,
      early: [],
      members: %{},
      watches: %{},
      edge: Edge.new(key, %{"delivery" => nil}),
      ticked: false,
      refused: []
    })
  end

  @impl true
  def handle_info({:macaw_live, :call, request, from}, state) do
    {answer, state} = called(request, state)
    :ok = Edge.reply(from, answer)
    {:noreply, state}
  end

  def handle_info({:macaw_live, :leave, page, reader}, state),
    do: {:noreply, left(state, [{page, reader}])}

  # The linger passed with no page joined: the pool stops and unsubscribes its source.
  def handle_info({:macaw_live, :linger, token}, %{lingering: {token, _timer}} = state) do
    if state.members == %{} do
      :ok = Monitor.stop(Map.fetch!(state.monitors, @turn))
      {:stop, :normal, state}
    else
      {:noreply, %{state | lingering: nil}}
    end
  end

  def handle_info({:macaw_live, :linger, _token}, state), do: {:noreply, state}

  # A poll, a retry or a sliding window came due.
  def handle_info({:macaw_live, :due, token}, %{due: {_ms, _timer, token}} = state),
    do: {:noreply, tick(%{state | due: nil})}

  def handle_info({:macaw_live, :due, _token}, state), do: {:noreply, state}

  # A writer's notification of the source's name: every holding refetched, once.
  def handle_info({:macaw_live, :changed, _name}, state) do
    state = edit(state, &{:ok, Monitor.refetch(&1)})
    {:noreply, tick(state)}
  end

  # A push from the source the monitor subscribed (spec/03 §4).
  def handle_info({:macaw_source, ref, _message} = message, state) when is_reference(ref) do
    monitor = Map.fetch!(state.monitors, @turn)

    cond do
      Map.has_key?(monitor.refs, ref) -> {:noreply, state |> pushed(message) |> tick()}
      state.turn != %{} -> {:noreply, %{state | early: state.early ++ [message]}}
      true -> {:noreply, state}
    end
  end

  def handle_info({:macaw_live, :turn_timeout, @turn, token}, state) do
    case Turn.timeout(state, @turn, token) do
      {:ok, state, turn} -> {:noreply, stopped(state, turn)}
      :error -> {:noreply, state}
    end
  end

  def handle_info({ref, answer}, state) when is_reference(ref) do
    case Turn.answered(state, ref, answer) do
      {:ok, state, turn} -> {:noreply, turned(state, turn)}
      :error -> {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case Turn.down(state, ref) do
      {:ok, state, turn} ->
        {:noreply, stopped(state, turn)}

      :error ->
        gone = for {page, _reader} = member <- Map.keys(state.members), page == pid, do: member
        {:noreply, left(%{state | watches: Map.delete(state.watches, pid)}, gone)}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # -- calls --------------------------------------------------------------------------------

  defp called({:join, page, reader, budget}, state) do
    watches =
      if Map.has_key?(state.watches, page),
        do: state.watches,
        else: Map.put(state.watches, page, Process.monitor(page))

    state = %{state | members: Map.put(state.members, {page, reader}, budget), watches: watches}
    state = state |> unlinger() |> budgeted()
    state = if state.ticked, do: state, else: tick(%{state | ticked: true})
    {current_answer(state), state}
  end

  defp called(:current, state), do: {current_answer(state), state}

  defp called(:info, state) do
    monitor = Map.fetch!(state.monitors, @turn)

    readers =
      Enum.group_by(Map.keys(state.members), &elem(&1, 0), &elem(&1, 1))

    {{:ok,
      %{
        key: state.key,
        seq: state.edge.seq,
        readers: readers,
        budget: state.budget,
        status: Map.get(Monitor.status(monitor), @reader, :loading),
        refused: state.refused
      }}, state}
  end

  defp called(_request, state), do: {{:error, :unknown_call}, state}

  defp current_answer(%{edge: edge}) do
    {:ok, seq, values} = Edge.current(edge)
    {:ok, seq, Map.fetch!(values, "delivery")}
  end

  # Readers gone: a page with none left unwatched, the budget moved, and the linger armed
  # once no page is joined.
  defp left(state, []), do: state

  defp left(state, gone) do
    members = Map.drop(state.members, gone)
    pages = for {page, _reader} <- Map.keys(members), into: MapSet.new(), do: page

    watches =
      for {page, ref} <- state.watches, reduce: state.watches do
        watches ->
          if MapSet.member?(pages, page) do
            watches
          else
            Process.demonitor(ref, [:flush])
            Map.delete(watches, page)
          end
      end

    state = budgeted(%{state | members: members, watches: watches})
    if members == %{}, do: linger(state), else: state
  end

  # The largest budget among the joined readers, `nil` when any asks no budget: the
  # monitor's reader moved to it and ticked when it moved.
  defp budgeted(%{members: members} = state) when members == %{}, do: state

  defp budgeted(state) do
    budgets = Map.values(state.members)
    budget = if Enum.member?(budgets, nil), do: nil, else: Enum.max(budgets)

    if budget == state.budget do
      state
    else
      state = edit(%{state | budget: budget}, &Monitor.budget(&1, %{@reader => budget}))
      tick(state)
    end
  end

  # -- ticks --------------------------------------------------------------------------------

  # The monitor ticked in a turn at the pool's ms and now, a sliding window resolved at
  # that now first; a tick asked while one runs runs once after it.
  defp tick(state) do
    clock = Keyword.fetch!(state.config, :clock)
    ms = Clock.monotonic_ms(clock)
    now = Clock.now(clock)
    state = slid(state, now)

    work = fn monitor ->
      {:ok, monitor} = Monitor.tick(monitor, now: ms, at: now)
      monitor
    end

    Turn.ask(state, @turn, work, state.config)
  end

  defp slid(%{last: nil} = state, _now), do: state

  defp slid(state, now) do
    window = [DateTime.add(now, -state.last, :millisecond), now]
    ask = state.ask |> Map.put(:window, window) |> Map.put(:budget, state.budget)
    edit(state, &Monitor.ask(&1, %{@reader => ask}))
  end

  # A change made in the pool's monitor at once, and kept for the one a running turn
  # answers.
  defp edit(state, change) do
    case change.(Map.fetch!(state.monitors, @turn)) do
      {:ok, monitor} ->
        Turn.edit(%{state | monitors: %{@turn => monitor}}, @turn, change)

      {:error, _faults} ->
        state
    end
  end

  defp pushed(state, message), do: edit(state, &handled(&1, message))

  defp handled(monitor, message) do
    case Monitor.handle_message(monitor, message) do
      {:ok, monitor} -> {:ok, monitor}
      :ignore -> {:error, :ignored}
    end
  end

  # A turn answered: the pushes kept while it ran handed on, a tick asked meanwhile run,
  # a changed delivery broadcast, and the next due tick armed.
  defp turned(state, turn) do
    {early, state} = {state.early, %{state | early: []}}

    state =
      Enum.reduce(early, state, fn {:macaw_source, ref, _m} = message, state ->
        if Map.has_key?(Map.fetch!(state.monitors, @turn).refs, ref),
          do: pushed(state, message),
          else: state
      end)

    state = if turn.again or early != [], do: tick(state), else: state
    state |> published() |> scheduled()
  end

  defp stopped(state, turn) do
    state = if turn.again, do: tick(state), else: state
    scheduled(state)
  end

  # The pooled delivery broadcast once when it changed (the table's identity, else `===`),
  # under the next sequence; a broadcast the transport refuses is kept for `info/1`.
  defp published(state) do
    delivery = Map.get(Monitor.deliveries(Map.fetch!(state.monitors, @turn)), @reader)
    held = Map.fetch!(state.edge.values, "delivery")

    if delivery == nil or Data.same_delivery?(delivery, held) do
      state
    else
      {edge, {:macaw_live, :edge, key, seq, _changed}} =
        Edge.publish(state.edge, %{"delivery" => delivery})

      case Notify.broadcast(state.live, state.topic, {:macaw_live, :pool, key, seq, delivery}) do
        :ok -> %{state | edge: edge}
        {:error, reason} -> %{state | edge: edge, refused: state.refused ++ [{seq, reason}]}
      end
    end
  end

  # The monitor's next due tick armed on the clock: a poll, a retry, a staleness, and every
  # `tick:` while its window slides; none while a turn runs.
  defp scheduled(state) do
    state = unscheduled(state)

    if state.turn != %{} or state.members == %{} do
      state
    else
      clock = Keyword.fetch!(state.config, :clock)
      ms = Clock.monotonic_ms(clock)
      monitor = Map.fetch!(state.monitors, @turn)

      case Data.due(monitor, ms, state.tick, state.last != nil) do
        nil ->
          state

        due ->
          token = make_ref()
          timer = Clock.send_after(clock, self(), {:macaw_live, :due, token}, max(due - ms, 0))
          %{state | due: {due, timer, token}}
      end
    end
  end

  defp unscheduled(%{due: {_due, timer, _token}} = state) do
    Clock.cancel(Keyword.fetch!(state.config, :clock), timer)
    %{state | due: nil}
  end

  defp unscheduled(state), do: state

  defp linger(state) do
    state = unlinger(state)
    clock = Keyword.fetch!(state.config, :clock)
    token = make_ref()
    timer = Clock.send_after(clock, self(), {:macaw_live, :linger, token}, state.linger)
    %{state | lingering: {token, timer}}
  end

  defp unlinger(%{lingering: {_token, timer}} = state) do
    Clock.cancel(Keyword.fetch!(state.config, :clock), timer)
    %{state | lingering: nil}
  end

  defp unlinger(state), do: state
end
