defmodule Macaw.Live.Visit do
  @moduledoc """
  The holder of a visit's `:session` state across live navigation (spec/04 §5): one per
  transport, the LiveView socket every page of a browser tab's visit shares. New.

    * **It is registered by its transport's pid** in the supervisor's `Registry`, as
      `{:visit, transport_pid}`, and started under `<live>.Owners` by the first page of the
      transport that mounts a surface declaring `:session` state (`ensure/3`); racing pages
      take the one started first. **It ends with the transport,** which it monitors.
    * **Its instance** (`Macaw.State.new/2`'s `instances: %{session: …}`) is a token it
      makes at its start, so no two visits' values meet under one identity.
    * **Pages join its edge** with their surfaces' states (`join/4`), each registered
      (`Macaw.Live.Scopes.register/3`) and put the visit's values before its first render.
      A live navigation ends the old page and joins the new one to the same visit, so a
      `:session` value written on one page is read on the next.
    * **A page's event** is applied by the page to the scopes it holds and sent here
      (`apply/3`, a cast); the visit applies it with `scopes: [:session]` in arrival order,
      puts the change into every other surface's state it holds, and publishes it to every
      joined page directly, `{:macaw_live, :edge, {:session, transport_pid}, seq, values}`.
      No page applies a `:session` write itself.
    * **Restored at its start and written after each change** through the host's
      persistence (`persistence:`, `[module: module, carrier: carrier]`): a surface's
      `:session` values are restored from the carrier when the surface first joins
      (`Macaw.Live.Scopes.restore/4`), and every change writes that surface's `:session`
      values into it (`Macaw.Live.Scopes.persist/4`). The carrier `store/3` answers is the
      one the next write takes, and `info/1` gives it.
    * **A visitor's changes to a source's rows are held here** (macaw spec/13 §3, #94):
      each surface's overlay of each source its `add` and `remove` actions change, at
      `:session` scope under `{:overlay, source}` (`Macaw.Live.Scopes.held/2`). An `add`,
      a `remove` and a `reset: :all` are applied here as a `:session` write is, and the
      overlay published to every joined page, which applies it to its reads; so a
      visit's changes survive its live navigations and end with it. An overlay its host's
      policy holds `held: :session` is written and restored through the host's
      persistence too; one held `:visit`, the default, only lives here.
    * **Faults** of an event (a value its declaration refuses, a row its policy refuses)
      change nothing and are reported in `info/1`.
    * **A crashed visit** is restarted by `Owners` and restores from the carrier it was
      started with; its pages' mirrors rejoin and take its values whole.
  """

  use GenServer, restart: :transient

  alias Macaw.Live.{Edge, Scopes}

  @typedoc "A visit's edge key: `{:session, transport_pid}`."
  @type key :: {:session, pid()}

  @doc "The edge key of a transport's visit."
  @spec key(pid()) :: key()
  def key(transport) when is_pid(transport), do: {:session, transport}

  @doc """
  The visit of `transport` under the supervisor `live`, started when none runs: `{:ok,
  pid}`, the one started first when two pages race, or `{:error, reason}`. `opts`:
  `persistence:`, `nil` or `[module: module, carrier: carrier]`.
  """
  @spec ensure(atom(), pid(), keyword()) :: {:ok, pid()} | {:error, term()}
  def ensure(live, transport, opts \\ []) when is_pid(transport) and is_list(opts) do
    case whereis(live, transport) do
      pid when is_pid(pid) ->
        {:ok, pid}

      nil ->
        child = {__MODULE__, [live: live, transport: transport] ++ opts}

        case DynamicSupervisor.start_child(Macaw.Live.Supervisor.child(live, :owners), child) do
          {:ok, pid} -> {:ok, pid}
          :ignore -> found(live, transport)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp found(live, transport) do
    case whereis(live, transport) do
      pid when is_pid(pid) -> {:ok, pid}
      nil -> {:error, :unregistered}
    end
  end

  @doc "The visit of `transport` under the supervisor `live`, or `nil` when none runs."
  @spec whereis(atom(), pid()) :: pid() | nil
  def whereis(live, transport) when is_pid(transport) do
    case Registry.lookup(Macaw.Live.Supervisor.child(live, :registry), {:visit, transport}) do
      [{pid, _value}] -> pid
      [] -> nil
    end
  end

  @doc """
  A page `pid` joins the visit for its surface's state: `{:ok, %{id: id, seq: seq, values:
  values}}`, the visit's instance and every current `:session` value by name, or `{:error,
  reason}` (`{:down, reason}`, `:timeout`, as `Macaw.Live.Edge.join/3` answers). The visit
  registers the state, restoring its `:session` values from the carrier the first time
  the surface joins, and monitors the page.
  """
  @spec join(pid(), String.t(), Macaw.State.t(), pid()) :: {:ok, map()} | {:error, term()}
  def join(visit, surface, %Macaw.State{} = state, pid) when is_pid(visit) and is_pid(pid),
    do: Edge.call(visit, {:join, surface, state, pid}, 5_000)

  @doc """
  A page's event sent to the visit, which applies it with `scopes: [:session]` to the
  surface's state in arrival order: `:ok`, never waiting. `legal` is the legal values the
  page read for it, as `Macaw.Live.Scopes.forward/5` takes them.
  """
  @spec apply(pid(), String.t(), Macaw.Data.Event.t(), map()) :: :ok
  def apply(visit, surface, %Macaw.Data.Event{} = event, legal \\ %{}) when is_pid(visit),
    do: Scopes.forward(visit, :session, surface, event, legal)

  @doc "A page leaves the visit: `:ok`, never waiting."
  @spec leave(pid(), pid()) :: :ok
  def leave(visit, pid) when is_pid(visit) and is_pid(pid),
    do: Scopes.leave(visit, :session, pid)

  @doc """
  The visit's present state: its key, instance, sequence, `:session` values by name (each
  overlay it holds among them, under `{:overlay, source}`), the
  pages joined, the surfaces registered, the faults of the events it refused in arrival
  order and its persistence's carrier. `{:ok, info}`, or `{:error, reason}`.
  """
  @spec info(pid()) :: {:ok, map()} | {:error, term()}
  def info(visit) when is_pid(visit), do: Edge.call(visit, :info, 5_000)

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  # -- the process ------------------------------------------------------------------------

  @impl true
  def init(opts) do
    live = Keyword.fetch!(opts, :live)
    transport = Keyword.fetch!(opts, :transport)
    registry = Macaw.Live.Supervisor.child(live, :registry)

    case Registry.register(registry, {:visit, transport}, nil) do
      {:ok, _owner} ->
        {:ok,
         %{
           key: key(transport),
           id: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false),
           transport: Process.monitor(transport),
           owner: Scopes.new(:session, key(transport)),
           persistence: Keyword.get(opts, :persistence),
           restored: MapSet.new(),
           pages: %{},
           faults: []
         }}

      {:error, {:already_registered, _pid}} ->
        :ignore
    end
  end

  @impl true
  def handle_info({:macaw_live, :call, request, from}, state) do
    {answer, state} = called(request, state)
    :ok = Edge.reply(from, answer)
    {:noreply, state}
  end

  # A page's event: applied to its surface's :session state in arrival order, put into
  # every other surface's, published and persisted; its faults change nothing.
  def handle_info({:macaw_live, :apply, :session, surface, event, legal}, state) do
    case Scopes.apply(state.owner, surface, event, legal) do
      {:ok, owner, _values, nil} ->
        {:noreply, %{state | owner: owner}}

      {:ok, owner, values, publication} ->
        state = %{state | owner: owner}
        :ok = published(state, publication)
        {:noreply, persisted(state, values)}

      {:error, faults} ->
        {:noreply, %{state | faults: state.faults ++ [faults]}}
    end
  end

  def handle_info({:macaw_live, :leave, :session, page}, state), do: {:noreply, left(state, page)}

  # The transport ended: the visit with it.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{transport: ref} = state),
    do: {:stop, :normal, state}

  def handle_info({:DOWN, _ref, :process, page, _reason}, state),
    do: {:noreply, left(state, page)}

  def handle_info(_message, state), do: {:noreply, state}

  defp called({:join, surface, %Macaw.State{} = held, page}, state) do
    {held, state} = restored(state, surface, held)
    {owner, _held, publication} = Scopes.register(state.owner, surface, held)
    state = %{state | owner: owner}
    :ok = published(state, publication)

    pages =
      if Map.has_key?(state.pages, page),
        do: state.pages,
        else: Map.put(state.pages, page, Process.monitor(page))

    {:ok, seq, values} = Edge.current(owner.edge)
    {{:ok, %{id: state.id, seq: seq, values: values}}, %{state | pages: pages}}
  end

  defp called(:info, state) do
    {:ok, seq, values} = Edge.current(state.owner.edge)

    {{:ok,
      %{
        key: state.key,
        id: state.id,
        seq: seq,
        values: values,
        pages: map_size(state.pages),
        surfaces: state.owner.states |> Map.keys() |> Enum.sort(),
        faults: state.faults,
        carrier: carrier(state.persistence)
      }}, state}
  end

  defp called(_request, state), do: {{:error, :unknown_call}, state}

  # A surface's :session values restored from the carrier the first time it joins
  # (spec/04 §5); a value the visit already holds wins, as the visit's is the newer.
  defp restored(%{persistence: nil} = state, _surface, held), do: {held, state}

  defp restored(state, surface, held) do
    if MapSet.member?(state.restored, surface) do
      {held, state}
    else
      module = Keyword.fetch!(state.persistence, :module)
      {held, _dropped} = Scopes.restore(held, [:session], module, carrier(state.persistence))
      {held, %{state | restored: MapSet.put(state.restored, surface)}}
    end
  end

  # A publication sent to every joined page directly (spec/04 §1, the transport within one
  # browser page).
  defp published(_state, nil), do: :ok

  defp published(state, publication) do
    Enum.each(state.pages, fn {page, _ref} -> send(page, publication) end)
  end

  # Each surface holding a changed name writes its :session values through the host's
  # persistence, the answered carrier kept for the next write.
  defp persisted(%{persistence: nil} = state, _values), do: state

  defp persisted(state, values) do
    module = Keyword.fetch!(state.persistence, :module)

    carrier =
      Enum.reduce(state.owner.states, carrier(state.persistence), fn {_surface, held}, carrier ->
        if Scopes.scoped(held, :session, values) == %{},
          do: carrier,
          else: Scopes.persist(held, [:session], module, carrier)
      end)

    %{state | persistence: Keyword.put(state.persistence, :carrier, carrier)}
  end

  defp carrier(nil), do: nil
  defp carrier(persistence), do: Keyword.get(persistence, :carrier)

  defp left(state, page) do
    case Map.pop(state.pages, page) do
      {nil, _pages} ->
        state

      {ref, pages} ->
        Process.demonitor(ref, [:flush])
        %{state | pages: pages}
    end
  end
end
