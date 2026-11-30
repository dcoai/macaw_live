defmodule Macaw.Live.Reader do
  @moduledoc """
  macaw's `Macaw.Surface.Reader` over the host's source managers (spec/03 §9, macaw#443):
  how a socketless render (`Macaw.Surface.fetch/2`), `Macaw.Surface.legal/2` and
  `Macaw.Page.check/3` read a source from the manager that holds it, so a request reads a
  source once and the connected mount after it finds the manager warm.

  A host gives it as `manager: Macaw.Live.reader(live, sources)` in each env;
  macaw_live's own socketless render passes it. Its argument is this struct: the
  supervisor's name, the host's `sources:`, the names of the sources that declare
  themselves `viewer_independent` (any other is read per viewer), and the bound of its
  wait, `timeout:`.

    * `window/3` reads the request's window from the source's manager (`key/4`'s), started
      when none runs: a window it holds already is read at once; otherwise the caller
      subscribes it, waits up to `timeout:` for the manager to say it is held, reads it,
      and unsubscribes. `{:ok, delivery}`, finished for the request; `:loading` for a
      window not held in time; `{:error, reason}` for a source down, unknown or refused.
    * `distinct/4` reads the whole source the same way and answers the field's distinct
      present values, each spelled as `Macaw.Surface.Reader.spelled/1` spells it.

  Both run in the caller and never call a manager: they read its table
  (`Macaw.Data.Manager.Reader`).
  """

  @behaviour Macaw.Surface.Reader

  alias Macaw.Data.{Delivery, Table}
  alias Macaw.Data.Source.Request
  alias Macaw.Data.Manager
  alias Macaw.Data.Manager.Reader, as: Read

  defstruct [:live, sources: %{}, independent: MapSet.new(), timeout: 5_000, env: []]

  @type t :: %__MODULE__{
          live: atom(),
          sources: map(),
          independent: MapSet.t(),
          timeout: non_neg_integer(),
          env: keyword()
        }

  @doc """
  A reader over the managers of the supervisor `live`, for the host's `sources:`. `opts`:
  `independent:` the names of the sources declaring themselves `viewer_independent`;
  `timeout:` (5,000 ms) the bound of each wait; `clock:`, `tick:` and `stale_after:`, the
  settings a manager it starts takes.
  """
  @spec new(atom(), map(), keyword()) :: t()
  def new(live, sources, opts \\ []) when is_atom(live) and is_map(sources) do
    %__MODULE__{
      live: live,
      sources: sources,
      independent: MapSet.new(Keyword.get(opts, :independent, [])),
      timeout: Keyword.get(opts, :timeout, 5_000),
      env: Keyword.take(opts, [:clock, :tick, :stale_after])
    }
  end

  @impl true
  def window(%__MODULE__{} = reader, source, %Request{} = request) do
    with {:ok, key, entry} <- key(reader, source, request) do
      case Read.read(managers(reader), key, request) do
        {{:down, reason}, _delivery} -> released(reader, key, {:error, reason})
        {_status, %Delivery{} = delivery} -> released(reader, key, {:ok, delivery})
        {_status, nil} -> waited(reader, key, entry, source, request)
      end
    end
  end

  # A window answered: a prefetch's subscription of it left, so the caller holds none.
  defp released(reader, key, answer) do
    case Manager.lookup(managers(reader), key) do
      {:ok, pid, _table} -> Manager.unsubscribe(pid, {self(), {__MODULE__, key}})
      :error -> :ok
    end

    answer
  end

  # The supervisor's source managers, macaw_data's (spec/03 §2, #137).
  defp managers(reader), do: Macaw.Live.Supervisor.child(reader.live, :managers)

  @impl true
  def distinct(%__MODULE__{} = reader, source, field, %Request{} = request) do
    whole = %{request | window: nil, box: nil, region: nil, order: [], budget: nil, reduce: nil}

    case window(reader, source, whole) do
      {:ok, %Delivery{rows: %Table{} = table}} -> {:ok, values(table, field)}
      {:ok, %Delivery{}} -> {:ok, MapSet.new()}
      :loading -> {:error, :loading}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The managers of `readers`, `Macaw.Surface.readers/2`'s, subscribed at once, so a render
  reading them one after another waits for the slowest, not their sum: `:ok`.
  """
  @spec prefetch(t(), [map()]) :: :ok
  def prefetch(%__MODULE__{} = reader, readers) do
    readers
    |> Enum.flat_map(fn
      %{reader: {:source, name, request}} ->
        case key(reader, name, request) do
          {:ok, key, entry} -> [{key, entry, name, request}]
          {:error, _unknown} -> []
        end

      _other ->
        []
    end)
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.each(fn {key, entry, name, request} ->
      subscribed(reader, key, entry, name, request)
    end)
  end

  # The manager's key of a source the host gives: `{:ok, key, entry}`.
  defp key(reader, source, request) do
    case Map.fetch(reader.sources, source) do
      {:ok, entry} ->
        independent? = MapSet.member?(reader.independent, source)
        {:ok, Manager.key(source, entry, request, independent?), entry}

      :error ->
        {:error, {:unknown_source, source}}
    end
  end

  # The window subscribed, waited for within the bound, read and unsubscribed. A manager
  # that ends meanwhile is subscribed again, restarted, within what is left of the bound.
  defp waited(reader, key, entry, source, request) do
    deadline = System.monotonic_time(:millisecond) + reader.timeout
    waited(reader, key, entry, source, request, deadline)
  end

  defp waited(reader, key, entry, source, request, deadline) do
    case subscribed(reader, key, entry, source, request) do
      {:ok, pid, name} ->
        watch = Process.monitor(pid)
        left = max(deadline - System.monotonic_time(:millisecond), 0)

        ended? =
          receive do
            {:macaw_data, :source, ^key, %{^name => _status}} -> false
            {:DOWN, ^watch, :process, ^pid, _reason} -> true
          after
            left -> false
          end

        Process.demonitor(watch, [:flush])

        if ended? and System.monotonic_time(:millisecond) < deadline do
          waited(reader, key, entry, source, request, deadline)
        else
          answer =
            case Read.read(managers(reader), key, request) do
              {{:down, reason}, _delivery} -> {:error, reason}
              {_status, %Delivery{} = delivery} -> {:ok, delivery}
              {_status, nil} -> :loading
            end

          Manager.unsubscribe(pid, {self(), name})
          answer
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp subscribed(reader, key, entry, source, request) do
    opts =
      [
        entry: entry,
        params: request.params,
        as_of: request.as_of,
        viewer: request.viewer,
        timeout: reader.timeout
      ] ++ reader.env

    name = {__MODULE__, key}

    case Manager.ensure(managers(reader), key, opts) do
      {:ok, pid} ->
        :ok = Manager.subscribe(pid, {self(), name}, request.window, request.budget)
        {:ok, pid, name}

      {:error, reason} ->
        {:error, {:manager, reason, source}}
    end
  end

  # A column's distinct present values, spelled; a column the table names by atom found by
  # its string as well.
  defp values(table, field) do
    name = Enum.find(Table.names(table), &(to_string(&1) == to_string(field)))

    if name do
      table
      |> Macaw.Data.Source.Manager.Distinct.values(name)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new(&Macaw.Surface.Reader.spelled/1)
    else
      MapSet.new()
    end
  end
end
