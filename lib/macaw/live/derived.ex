defmodule Macaw.Live.Derived do
  @moduledoc """
  A surface's derived sources run once per host (spec/03 §3.1, dco-tek/macaw/macaw#108 "A
  derived source is a managed source"): a process holding one `Macaw.Data.Derived.Engine`
  for every page that mounts a surface with the same derived sources over the same inputs.

  - **Keyed** (`key/4`) by the digest of the engine's definitions (its derived sources,
    the sources they may read, its functions, debounce and bounds) and the key of each
    input's source manager (`Macaw.Data.Manager.key/4`), so a viewer-dependent input
    makes the engine its viewer's. Started under `<live>.Owners` by the first page that
    finds none (`ensure/3`), registered in the supervisor's `Registry` with its table,
    and lingering `linger:` (5,000 ms) after the last page leaves, as a manager does.
  - **Its inputs are managed:** it subscribes each source its engine reads, whole, to that
    source's manager as a reader of its own, and reads each from the manager's table
    (`Macaw.Data.Manager.Reader.read/3`), so an input read by pages and by the engine is
    one holding and one finish.
  - **A writer only, its work in turns.** A manager's message that an input changed arms
    a read `debounce:` later, so changes within it are one pulse; the read, the engine's
    `push/4` and its due pulse (`run/2`) are one turn of its own under `<live>.Tasks`,
    given a copy of the engine and answering the engine, bounded by `timeout:`, a turn
    asked meanwhile run once after. A pulse due later is armed for when it is due.
  - **Its outputs are sources:** each output's last good delivery and status is
    published in its table, and read by its output's manager through
    `Macaw.Live.Derived.Source`, an entry that names this process's key and the output's
    path, so its digest never moves. An output whose delivery or status moved is
    announced on its name's topic (spec/03 §7), once; an unchanged answer announces
    nothing, so it marks no reader.

  A page holding a surface with derived sources joins it at mount (`join/2`) and leaves at
  unmount, and is watched while it holds it.
  """

  use GenServer, restart: :transient

  alias Macaw.Data.Delivery
  alias Macaw.Data.Derived.Engine
  alias Macaw.Data.Source.Request
  alias Macaw.Data.{Clock, Manager}
  alias Macaw.Data.Manager.Reader
  alias Macaw.Live.{Edge, Notify, Owners}

  @linger 5_000

  @typedoc """
  A derived process's key: `{:derived, digest, inputs}`, the digest of its engine's
  definitions and each input's manager key by source name.
  """
  @type key :: {:derived, String.t(), [{String.t(), Manager.key()}]}

  @doc """
  The key of the process running `engine` over `inputs`, each source name it reads with
  its manager's key.
  """
  @spec key(Engine.t(), [{String.t(), Manager.key()}]) :: key()
  def key(%Engine{} = engine, inputs) when is_list(inputs),
    do: {:derived, definition(engine), Enum.sort(inputs)}

  # What defines an engine, never what it holds or compiled: its derived sources, the
  # sources they may read, its host functions, debounce and bounds.
  defp definition(engine) do
    engine
    |> Map.from_struct()
    |> Map.take([:derived, :sources, :functions, :debounce, :run_opts, :idle_after, :operations])
    |> Owners.digest()
  end

  @doc """
  The process of `key` under `live`, started when none runs: `{:ok, pid}`, the one started
  first when two race, or `{:error, reason}`. `opts`: `engine:`, `inputs:` (by source
  name, `{manager key, the manager's ensure options}`), `viewer:`, the first page's
  `clock:`, `timeout:` and `debounce:`, and `linger:`.
  """
  @spec ensure(atom(), key(), keyword()) :: {:ok, pid()} | {:error, term()}
  def ensure(live, key, opts), do: ensure(live, key, opts, 3)

  defp ensure(_live, _key, _opts, 0), do: {:error, :unregistered}

  defp ensure(live, key, opts, tries) do
    case lookup(live, key) do
      {:ok, pid, _table} ->
        {:ok, pid}

      :error ->
        child = {__MODULE__, [live: live, key: key] ++ opts}

        case DynamicSupervisor.start_child(Macaw.Live.Supervisor.child(live, :owners), child) do
          {:ok, pid} ->
            {:ok, pid}

          :ignore ->
            case lookup(live, key) do
              {:ok, pid, _table} -> {:ok, pid}
              :error -> ensure(live, key, opts, tries - 1)
            end

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @doc "The process of `key` and its table: `{:ok, pid, table}`, or `:error`."
  @spec lookup(atom(), key()) :: {:ok, pid(), :ets.tid()} | :error
  def lookup(live, key) do
    case Registry.lookup(Macaw.Live.Supervisor.child(live, :registry), key) do
      [{pid, table}] -> {:ok, pid, table}
      [] -> :error
    end
  end

  @doc """
  The output at `path` as the process of `key` last published it: `{:ok, delivery,
  status}`, its last good delivery (`nil` for none) and the derived source's status, or
  `:loading` before it published one or with none running. Never calls the process.
  """
  @spec output(atom(), key(), [String.t()]) :: {:ok, Delivery.t() | nil, term()} | :loading
  def output(live, key, path) do
    with {:ok, _pid, table} <- lookup(live, key),
         [{^path, delivery, status}] <- :ets.lookup(table, path) do
      {:ok, delivery, status}
    else
      _none -> :loading
    end
  end

  @doc "`page` joined: watched while it holds the surface. `:ok`, never waiting."
  @spec join(pid(), pid()) :: :ok
  def join(derived, page) when is_pid(derived) and is_pid(page) do
    send(derived, {:macaw_live, :join, page})
    :ok
  end

  @doc "`page` left. `:ok`, never waiting."
  @spec leave(pid(), pid()) :: :ok
  def leave(derived, page) when is_pid(derived) and is_pid(page) do
    send(derived, {:macaw_live, :leave, page})
    :ok
  end

  @doc """
  The process's present state: its key, engine (`Engine.runs/1`, `Engine.status/1` and
  `Engine.faults/1` read it), inputs' managers, pages, turn running and whether a read or
  a pulse is armed. `{:ok, info}`, or `{:error, reason}`.
  """
  @spec info(pid(), timeout()) :: {:ok, map()} | {:error, term()}
  def info(derived, timeout \\ 5_000) when is_pid(derived),
    do: Edge.call(derived, :info, timeout)

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  # -- the process ------------------------------------------------------------------------

  @impl true
  def init(opts) do
    live = Keyword.fetch!(opts, :live)
    key = Keyword.fetch!(opts, :key)
    heir = Process.whereis(Macaw.Live.Supervisor.child(live, :tables))
    heir = if is_pid(heir), do: {:heir, heir, nil}, else: {:heir, :none}
    table = :ets.new(:macaw_live_derived, [:set, :protected, {:read_concurrency, true}, heir])

    case Registry.register(Macaw.Live.Supervisor.child(live, :registry), key, table) do
      {:ok, _owner} ->
        # Its inputs' managers are started under the same `Owners` as this process, so
        # they are subscribed once its start has returned.
        {:ok, started(live, key, table, opts),
         {:continue, {:inputs, Keyword.fetch!(opts, :inputs)}}}

      {:error, {:already_registered, _pid}} ->
        :ets.delete(table)
        :ignore
    end
  end

  defp started(live, key, table, opts) do
    engine = Keyword.fetch!(opts, :engine)

    state = %{
      live: live,
      key: key,
      table: table,
      engine: engine,
      viewer: Keyword.get(opts, :viewer),
      clock: Keyword.get(opts, :clock, {Macaw.Data.Clock.System, nil}),
      timeout: Keyword.get(opts, :timeout, 5_000),
      debounce: Keyword.get(opts, :debounce, engine.debounce),
      linger: Keyword.get(opts, :linger, @linger),
      inputs: %{},
      changed: MapSet.new(),
      published: %{},
      pages: %{},
      turn: nil,
      again: false,
      timers: %{}
    }

    lingering(state)
  end

  @impl true
  def handle_continue({:inputs, inputs}, state) do
    state =
      Enum.reduce(inputs, state, fn {source, {manager_key, manager_opts}}, state ->
        subscribed(state, source, manager_key, manager_opts)
      end)

    {:noreply, state}
  end

  # An input subscribed whole to its source's manager, as a reader of this process.
  defp subscribed(state, source, manager_key, manager_opts) do
    case Manager.ensure(managers(state.live), manager_key, manager_opts) do
      {:ok, pid} ->
        :ok = Manager.subscribe(pid, {self(), {:input, source}}, nil, nil)
        input = %{key: manager_key, opts: manager_opts, pid: pid, ref: Process.monitor(pid)}
        %{state | inputs: Map.put(state.inputs, source, input)}

      {:error, _reason} ->
        state
    end
  end

  @impl true
  # An input's manager published a change of its window, or its status moved.
  def handle_info({:macaw_data, :source, manager_key, _readers}, state) do
    case Enum.find(state.inputs, fn {_source, input} -> input.key == manager_key end) do
      {source, _input} -> {:noreply, asked(%{state | changed: MapSet.put(state.changed, source)})}
      nil -> {:noreply, state}
    end
  end

  def handle_info({:macaw_live, :join, page}, state) do
    pages = Map.put_new_lazy(state.pages, page, fn -> Process.monitor(page) end)
    {:noreply, unlinger(%{state | pages: pages})}
  end

  def handle_info({:macaw_live, :leave, page}, state) do
    case Map.pop(state.pages, page) do
      {nil, _pages} ->
        {:noreply, state}

      {ref, pages} ->
        Process.demonitor(ref, [:flush])
        {:noreply, lingering(%{state | pages: pages})}
    end
  end

  def handle_info({:macaw_live, :call, request, from}, state) do
    {reply, state} = called(request, state)
    _ = Edge.reply(from, reply)
    {:noreply, state}
  end

  def handle_info({:macaw_live, :timer, kind, token}, state) do
    case Map.fetch(state.timers, kind) do
      {:ok, {_timer, ^token}} ->
        state = %{state | timers: Map.delete(state.timers, kind)}

        case kind do
          :linger when state.pages == %{} -> {:stop, :normal, state}
          :linger -> {:noreply, state}
          :step -> {:noreply, step(state)}
        end

      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:macaw_live, :turn_timeout, token}, %{turn: %{token: token} = turn} = state) do
    Process.demonitor(turn.ref, [:flush])
    Process.exit(turn.pid, :kill)
    {:noreply, ended(state)}
  end

  def handle_info({ref, answer}, %{turn: %{ref: ref}} = state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, state |> took(answer) |> ended()}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{turn: %{ref: ref}} = state),
    do: {:noreply, ended(state)}

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case Enum.find(state.inputs, fn {_source, input} -> input.ref == ref end) do
      {source, input} ->
        # Its manager ended: subscribed again to the one restarted, the input read again.
        state = %{state | inputs: Map.delete(state.inputs, source)}
        state = subscribed(state, source, input.key, input.opts)
        {:noreply, asked(%{state | changed: MapSet.put(state.changed, source)})}

      nil ->
        pages = Map.reject(state.pages, fn {page, _ref} -> page == pid end)
        {:noreply, lingering(%{state | pages: pages})}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    for {source, %{pid: pid}} <- state.inputs,
        do: Manager.unsubscribe(pid, {self(), {:input, source}})

    :ok
  end

  defp called(:info, state) do
    {{:ok,
      %{
        key: state.key,
        engine: state.engine,
        inputs: Map.new(state.inputs, fn {source, input} -> {source, input.pid} end),
        pages: Map.keys(state.pages),
        turns: if(state.turn, do: [state.turn.pid], else: []),
        armed: Map.has_key?(state.timers, :step),
        changed: MapSet.to_list(state.changed)
      }}, state}
  end

  defp called(_request, state), do: {{:error, :unknown_call}, state}

  # -- pulses -----------------------------------------------------------------------------

  # A change of an input: a step armed `debounce:` from the first, so changes within it
  # are one pulse; while a turn runs, one step after it.
  defp asked(%{turn: nil} = state) do
    if Map.has_key?(state.timers, :step), do: state, else: arm(state, :step, state.debounce)
  end

  defp asked(state), do: %{state | again: true}

  # The changed inputs read from their managers' tables, shown to the engine and its due
  # pulse run, all in a turn given a copy of the engine, bounded by `timeout:` armed
  # before the work begins (macaw_live#37).
  defp step(%{turn: nil} = state) do
    live = state.live
    engine = state.engine
    reads = for source <- state.changed, input = state.inputs[source], do: {source, input.key}
    now = Clock.now(state.clock)
    ms = Clock.monotonic_ms(state.clock)
    viewer = state.viewer
    token = make_ref()

    timer =
      Clock.send_after(state.clock, self(), {:macaw_live, :turn_timeout, token}, state.timeout)

    tasks = Macaw.Live.Supervisor.child(live, :tasks)

    task =
      Task.Supervisor.async_nolink(tasks, fn -> pulse(live, engine, reads, now, viewer, ms) end)

    turn = %{ref: task.ref, pid: task.pid, token: token, timer: timer}
    %{state | turn: turn, changed: MapSet.new()}
  end

  defp step(state), do: %{state | again: true}

  # A turn's work: each changed input read whole, then the engine shown them and its due
  # pulse run. `{:ok, engine}`.
  defp pulse(live, engine, reads, now, viewer, ms) do
    {deliveries, schemas} =
      Enum.reduce(reads, {%{}, %{}}, fn {source, manager_key}, {deliveries, schemas} ->
        with {_status, %Delivery{} = delivery} <-
               Reader.read(managers(live), manager_key, Request.new!(now: now, viewer: viewer)),
             {:ok, index, _status} <- Reader.index(managers(live), manager_key) do
          {Map.put(deliveries, source, delivery), Map.put(schemas, source, index.schema)}
        else
          _not_held -> {deliveries, schemas}
        end
      end)

    engine = if deliveries == %{}, do: engine, else: Engine.push(engine, deliveries, schemas, ms)

    # The step came `debounce` after the first change it reads, so the pulse those changes
    # made due has waited its debounce already: it runs now, once with all of them.
    at = if reads != [] and Engine.due(engine) != nil, do: max(ms, Engine.due(engine)), else: ms
    {:ok, Engine.run(engine, at)}
  end

  # A turn's answer: the engine kept, its outputs published, a pulse due later armed.
  defp took(state, {:ok, %Engine{} = engine}), do: published(%{state | engine: engine})
  defp took(state, _answer), do: state

  # A turn ended, answered or not: its bound disarmed, a step asked meanwhile run, a pulse
  # due later armed.
  defp ended(%{turn: turn} = state) do
    Clock.cancel(state.clock, turn.timer)
    state = %{state | turn: nil}

    cond do
      state.again ->
        step(%{state | again: false})

      due = Engine.due(state.engine) ->
        arm(state, :step, max(due - Clock.monotonic_ms(state.clock), 0))

      true ->
        state
    end
  end

  # Each output whose delivery or status moved put in the table and announced on its
  # name's topic (spec/03 §7), once; one unchanged announces nothing.
  defp published(state) do
    status = Engine.status(state.engine)
    outputs = Engine.outputs(state.engine)
    paths = Enum.uniq(Map.keys(outputs) ++ Map.keys(status))

    Enum.reduce(paths, state, fn path, state ->
      now = {Map.get(outputs, path), Map.get(status, path, :live)}

      case Map.fetch(state.published, path) do
        {:ok, {before, before_status}} ->
          if Macaw.Live.Data.same_delivery?(elem(now, 0), before) and
               before_status == elem(now, 1),
             do: state,
             else: put(state, path, now)

        :error ->
          put(state, path, now)
      end
    end)
  end

  defp put(state, [name] = path, {delivery, status}) do
    true = :ets.insert(state.table, {path, delivery, status})
    topic = Notify.topic(state.live, :source, name)
    _ = Notify.broadcast(state.live, topic, {:macaw_data, :changed, name, :all})
    %{state | published: Map.put(state.published, path, {delivery, status})}
  end

  defp put(state, path, {delivery, status}) do
    true = :ets.insert(state.table, {path, delivery, status})
    %{state | published: Map.put(state.published, path, {delivery, status})}
  end

  # -- lifetime and timers --------------------------------------------------------------

  defp lingering(%{pages: pages} = state) when pages == %{},
    do:
      if(Map.has_key?(state.timers, :linger), do: state, else: arm(state, :linger, state.linger))

  defp lingering(state), do: unlinger(state)

  defp unlinger(state) do
    case Map.pop(state.timers, :linger) do
      {{timer, _token}, timers} ->
        Clock.cancel(state.clock, timer)
        %{state | timers: timers}

      {nil, _timers} ->
        state
    end
  end

  defp arm(state, kind, ms) do
    token = make_ref()
    timer = Clock.send_after(state.clock, self(), {:macaw_live, :timer, kind, token}, ms)
    %{state | timers: Map.put(state.timers, kind, {timer, token})}
  end

  # The supervisor's source managers, macaw_data's (spec/03 §2, #137).
  defp managers(live), do: Macaw.Live.Supervisor.child(live, :managers)
end
