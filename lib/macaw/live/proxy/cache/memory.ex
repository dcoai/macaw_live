defmodule Macaw.Live.Proxy.Cache.Memory do
  @moduledoc """
  The proxy's default cache (spec/06 §1.5): an ETS table its process owns, started under
  the host's `Macaw.Live.Supervisor` as `<live>.ProxyCache`, so the table is the
  supervisor's. It holds at most `entries:` answers (10,000) and `bytes:` bytes of bodies
  (256 MiB), dropping the least recently used past either; a body larger than `bytes:` is
  never held. Reads go to the table directly and tell the process what was used; writes
  go through the process. A stale entry is a miss, and dropped.
  """

  @behaviour Macaw.Live.Proxy.Cache

  use GenServer

  @doc "Its child spec: `name:` (required, the table's name too), `entries:` and `bytes:`."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts),
    do: %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}

  @doc """
  Starts the cache: `name:`, an atom, required; `entries:` (10,000) and `bytes:`
  (268,435,456), positive integers. `{:ok, pid}`, or `{:error, faults}`: `{[:name],
  :required}`, `{[key], {:type, :pos_integer}}`.
  """
  @spec start_link(keyword()) :: GenServer.on_start() | {:error, [Macaw.Layers.Fault.t(), ...]}
  def start_link(opts) when is_list(opts) do
    entries = Keyword.get(opts, :entries, 10_000)
    bytes = Keyword.get(opts, :bytes, 268_435_456)

    faults =
      if(is_atom(opts[:name]) and opts[:name] != nil, do: [], else: [{[:name], :required}]) ++
        for {key, value} <- [entries: entries, bytes: bytes],
            not (is_integer(value) and value > 0),
            do: {[key], {:type, :pos_integer}}

    case faults do
      [] -> GenServer.start_link(__MODULE__, {opts[:name], entries, bytes}, name: opts[:name])
      faults -> {:error, faults}
    end
  end

  @impl Macaw.Live.Proxy.Cache
  def get(arg, url, now_ms) do
    name = Keyword.fetch!(arg, :name)

    case :ets.lookup(name, url) do
      [{^url, entry}] when entry.fresh_until > now_ms ->
        GenServer.cast(name, {:used, url})
        {:ok, entry}

      [{^url, _stale}] ->
        GenServer.cast(name, {:drop, url})
        :miss

      [] ->
        :miss
    end
  end

  @impl Macaw.Live.Proxy.Cache
  def put(arg, url, %{type: type, body: body}, fresh_until_ms)
      when is_binary(body) and is_integer(fresh_until_ms) do
    entry = %{type: type, body: body, fresh_until: fresh_until_ms}
    GenServer.call(Keyword.fetch!(arg, :name), {:put, url, entry})
  end

  @impl GenServer
  def init({name, entries, bytes}) do
    :ets.new(name, [:named_table, :set, :protected, read_concurrency: true])

    {:ok,
     %{
       name: name,
       entries: entries,
       bytes: bytes,
       seq: 0,
       by_url: %{},
       order: :gb_trees.empty(),
       held: 0
     }}
  end

  @impl GenServer
  def handle_call({:put, url, entry}, _from, state) do
    state = drop(state, url)

    if byte_size(entry.body) > state.bytes do
      {:reply, :ok, state}
    else
      :ets.insert(state.name, {url, entry})
      {:reply, :ok, state |> held(url, byte_size(entry.body)) |> evict()}
    end
  end

  @impl GenServer
  def handle_cast({:used, url}, state) do
    case Map.fetch(state.by_url, url) do
      {:ok, {seq, size}} ->
        order = :gb_trees.delete(seq, state.order)
        {:noreply, held(%{state | order: order, held: state.held - size}, url, size)}

      :error ->
        {:noreply, state}
    end
  end

  def handle_cast({:drop, url}, state), do: {:noreply, drop(state, url)}

  # An entry recorded as the most recently used.
  defp held(state, url, size) do
    %{
      state
      | seq: state.seq + 1,
        by_url: Map.put(state.by_url, url, {state.seq, size}),
        order: :gb_trees.insert(state.seq, url, state.order),
        held: state.held + size
    }
  end

  defp drop(state, url) do
    case Map.pop(state.by_url, url) do
      {{seq, size}, by_url} ->
        :ets.delete(state.name, url)

        %{
          state
          | by_url: by_url,
            order: :gb_trees.delete(seq, state.order),
            held: state.held - size
        }

      {nil, _by_url} ->
        state
    end
  end

  # The least recently used dropped while over either bound.
  defp evict(state) do
    if map_size(state.by_url) > state.entries or state.held > state.bytes do
      {_seq, url} = :gb_trees.smallest(state.order)
      evict(drop(state, url))
    else
      state
    end
  end
end
