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
  def put(arg, key, placed),
    do: GenServer.cast(Keyword.fetch!(arg, :name), {:put, key, placed})

  @impl GenServer
  def init({name, entries, bytes}) do
    :ets.new(name, [:named_table, :set, :protected, read_concurrency: true])
    # The insertion order, `{seq, key, bytes}`, oldest first.
    order = :ets.new(:order, [:ordered_set, :private])
    {:ok, %{name: name, order: order, entries: entries, bytes: bytes, seq: 0, held: 0}}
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
        %{state | held: state.held - bytes}

      [] ->
        state
    end
  end

  # The oldest dropped while over either bound.
  defp evict(state) do
    if :ets.info(state.name, :size) > state.entries or state.held > state.bytes do
      [{_seq, key, _bytes}] = :ets.lookup(state.order, :ets.first(state.order))
      evict(drop(state, key))
    else
      state
    end
  end
end
