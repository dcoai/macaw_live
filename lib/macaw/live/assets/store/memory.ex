defmodule Macaw.Live.Assets.Store.Memory do
  @moduledoc """
  The default asset store (spec/06 §2.1): an ETS table its process owns, started under the
  host's `Macaw.Live.Supervisor` as `<live>.Assets`, so the table is the supervisor's and
  never an application's. Copied from visualize's `Visualize.Sheets` (D-297), its table
  now named by the supervisor and its bound an argument.

  It holds at most `limit:` entries (4,096 by default), stylesheets and proxy routes
  together; past that the oldest registered is dropped, and the next mount that declares
  it registers it again. Reads go to the table directly, writes through the process.
  A sheet is per node with this store: a node that hasn't registered one answers `404`
  for it until one of its pages renders it.
  """

  @behaviour Macaw.Live.Assets.Store

  use GenServer

  @limit 4_096

  @doc "Its child spec: `name:` (required, the table's name too) and `limit:`."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}
  end

  @doc """
  Starts the store: `name:`, an atom, required; `limit:`, a positive integer, 4,096 unless
  given. `{:ok, pid}`, or `{:error, faults}`: `{[:name], :required}`, `{[:limit], {:type,
  :pos_integer}}`.
  """
  @spec start_link(keyword()) :: GenServer.on_start() | {:error, [Macaw.Layers.Fault.t(), ...]}
  def start_link(opts) when is_list(opts) do
    limit = Keyword.get(opts, :limit, @limit)

    faults =
      if(is_atom(opts[:name]) and opts[:name] != nil, do: [], else: [{[:name], :required}]) ++
        if is_integer(limit) and limit > 0, do: [], else: [{[:limit], {:type, :pos_integer}}]

    case faults do
      [] -> GenServer.start_link(__MODULE__, {opts[:name], limit}, name: opts[:name])
      faults -> {:error, faults}
    end
  end

  @impl Macaw.Live.Assets.Store
  def put(arg, key, value) do
    name = Keyword.fetch!(arg, :name)

    if :ets.member(name, key),
      do: :ok,
      else: GenServer.call(name, {:put, key, value})
  end

  @impl Macaw.Live.Assets.Store
  def fetch(arg, key) do
    case :ets.lookup(Keyword.fetch!(arg, :name), key) do
      [{^key, value, _seq}] -> {:ok, value}
      [] -> :error
    end
  end

  @impl GenServer
  def init({name, limit}) do
    :ets.new(name, [:named_table, :set, :protected, read_concurrency: true])
    {:ok, %{name: name, limit: limit, seq: 0, order: :queue.new(), size: 0}}
  end

  @impl GenServer
  def handle_call({:put, key, value}, _from, state) do
    if :ets.member(state.name, key) do
      {:reply, :ok, state}
    else
      :ets.insert(state.name, {key, value, state.seq})

      state = %{
        state
        | seq: state.seq + 1,
          order: :queue.in(key, state.order),
          size: state.size + 1
      }

      {:reply, :ok, evict(state)}
    end
  end

  # The oldest registered dropped while the store holds more than its limit.
  defp evict(%{size: size, limit: limit} = state) when size <= limit, do: state

  defp evict(state) do
    {{:value, oldest}, order} = :queue.out(state.order)
    :ets.delete(state.name, oldest)
    evict(%{state | order: order, size: state.size - 1})
  end
end
