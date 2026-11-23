defmodule Macaw.Live.Renders.Memory do
  @moduledoc """
  The render memo's default (spec/01 §3.4): an ETS table its process owns, started under
  the host's `Macaw.Live.Supervisor` as `<live>.Renders`, so the table is the
  supervisor's. It holds at most `entries:` renders (10,000) and `bytes:` bytes of markup
  (256 MiB), dropping the oldest past either; a render larger than `bytes:` is never
  held. Reads go to the table directly and send nothing; writes go through the process.
  The markup is held as the binaries the proof wrote, so a read copies their references.

  The oldest is dropped, not the least recently read: a render is keyed by its inputs'
  versions, so a change leaves the old keys unread and they age out first, and a read
  costs no message.

  **Its rows are indexed by scope and viewer** (`rows/3`): each row it holds under a row
  key (`Macaw.Live.Renders.row_key/4`) is also in an ordered table by the digest of its
  scope and viewer and its version, so the rows of one scope are read by a range of that
  table, never a scan of the memo. Dropping the row drops its index entry.
  """

  @behaviour Macaw.Live.Renders

  use GenServer

  @doc "Its child spec: `name:` (required, the table's name too), `entries:` and `bytes:`."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts),
    do: %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}

  @doc """
  Starts the memo: `name:`, an atom, required; `entries:` (10,000) and `bytes:`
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

  @impl Macaw.Live.Renders
  def get(arg, key) do
    case :ets.lookup(Keyword.fetch!(arg, :name), key) do
      [{_key, placed, _seq}] -> {:ok, placed}
      [] -> :miss
    end
  end

  @impl Macaw.Live.Renders
  def rows(arg, scope, viewer) do
    [{_meta, index}] = :ets.lookup(Keyword.fetch!(arg, :name), __MODULE__)
    :ets.select(index, [{{{digest(scope, viewer), :"$1"}, :"$2"}, [], [{{:"$1", :"$2"}}]}])
  end

  @impl Macaw.Live.Renders
  def put(arg, key, placed),
    do: GenServer.cast(Keyword.fetch!(arg, :name), {:put, key, placed})

  @impl GenServer
  def init({name, entries, bytes}) do
    :ets.new(name, [:named_table, :set, :protected, read_concurrency: true])
    # The insertion order, `{seq, key, bytes}`, oldest first.
    order = :ets.new(:order, [:ordered_set, :private])
    # The rows by scope and viewer, `{{digest, version}, html}`, found by the
    # table's meta entry, the module's name, which no render's key is.
    index = :ets.new(:rows, [:ordered_set, :protected, read_concurrency: true])
    :ets.insert(name, {__MODULE__, index})

    {:ok,
     %{name: name, order: order, index: index, entries: entries, bytes: bytes, seq: 0, held: 0}}
  end

  @impl GenServer
  def handle_cast({:put, key, placed}, state) do
    state = drop(state, key)
    bytes = Macaw.Live.Renders.bytes(placed)

    if bytes > state.bytes do
      {:noreply, state}
    else
      :ets.insert(state.name, {key, placed, state.seq})
      :ets.insert(state.order, {state.seq, key, bytes})
      index(state, key, placed)
      state = %{state | seq: state.seq + 1, held: state.held + bytes}
      {:noreply, evict(state)}
    end
  end

  # A key's entry removed, if it holds one.
  defp drop(state, key) do
    case :ets.lookup(state.name, key) do
      [{_key, _placed, seq}] ->
        [{^seq, ^key, bytes}] = :ets.lookup(state.order, seq)
        :ets.delete(state.name, key)
        :ets.delete(state.order, seq)
        unindex(state, key)
        %{state | held: state.held - bytes}

      [] ->
        state
    end
  end

  # A row's index entry, by its scope and viewer's hash, then theirs and its version.
  defp index(state, {:row, scope, _key, version, viewer}, {:safe, html}),
    do: :ets.insert(state.index, {index_key(scope, version, viewer), html})

  defp index(_state, _key, _placed), do: true

  defp unindex(state, {:row, scope, _key, version, viewer}),
    do: :ets.delete(state.index, index_key(scope, version, viewer))

  defp unindex(_state, _key), do: true

  defp index_key(scope, version, viewer), do: {digest(scope, viewer), version}

  # A scope and viewer as one key: the SHA-256 of their deterministic external form, so
  # equal terms share it and no two others do, and a read finds a scope's rows by it alone.
  defp digest(scope, viewer),
    do: :crypto.hash(:sha256, :erlang.term_to_binary({scope, viewer}, [:deterministic]))

  # The oldest dropped while over either bound, the meta entry not counted.
  defp evict(state) do
    if :ets.info(state.name, :size) - 1 > state.entries or state.held > state.bytes do
      [{_seq, key, _bytes}] = :ets.lookup(state.order, :ets.first(state.order))
      evict(drop(state, key))
    else
      state
    end
  end
end
