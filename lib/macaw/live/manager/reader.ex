defmodule Macaw.Live.Manager.Reader do
  @moduledoc """
  A reader of a source manager's table (spec/03 §2): a reader's window read from what the
  manager published, in the reader's own process, **never calling the manager**, so a
  manager busy with a write never holds a read.

  `read/3` looks the manager up in the supervisor's `Registry`, takes the published object
  of its index, held slots and status, and, when the reader's window lies in the held
  slots, reads it with `Macaw.Data.Source.Manager.read/3` over a lookup of the table. A
  version the index names and the table no longer holds (the manager superseded it
  meanwhile) is read again from the index published since, up to three times. It answers
  `{status, delivery}`, the delivery finished for the request (window, box, region,
  latest, order, budget and reducer) once for every reader asking it
  (`Macaw.Live.Manager.Finished`), or `{status, nil}` for a window not held, `status`
  then `:loading` unless the source is down.

  `read/4` reads it through a visitor's overlay (macaw spec/13 §3.4): the source's rows
  with that visitor's removed rows retracted and added rows appended, packed.
  """

  alias Macaw.Data.{Delivery, Table}
  alias Macaw.Data.Source.{Finish, Ranges, Request, Subscriptions}
  alias Macaw.Data.Source.Manager, as: Value
  alias Macaw.Data.Source.Manager.Index
  alias Macaw.Live.Manager
  alias Macaw.Live.Manager.Finished

  @tries 3

  @doc """
  The window `request` asks of the manager of `key`: `{status, delivery}`, `{status, nil}`
  for a window it doesn't hold (no manager running, nothing published, or slots not read
  yet), or `{{:down, {:finish, faults}}, nil}` for a request finishing refuses.
  """
  @spec read(atom(), Manager.key(), Request.t()) ::
          {Manager.status(), Macaw.Data.Delivery.t() | nil}
  def read(live, key, %Request{} = request) do
    case Manager.lookup(live, key) do
      {:ok, _pid, table} -> read_table(table, request, @tries)
      :error -> {:loading, nil}
    end
  end

  @typedoc """
  A visitor's overlay of the source a reader reads (macaw spec/13 §3.4): the overlay, the
  host's policy's `filters:` and the description the reader's slot reads the source by.
  """
  @type overlay :: %{
          overlay: Macaw.Overlay.t(),
          filters: map(),
          description: Macaw.Data.Source.Description.t()
        }

  @doc """
  The window `request` asks, read through a visitor's `overlay` (macaw spec/13 §3.4): as
  `read/3` reads it with `nil`, else the visitor's view of it, packed and columnar.

    * **Asked for as many more rows as the visitor removed,** so a budget the window is
      cut to still holds as many once they are retracted; the window read is the one
      every reader asking it shares (`Macaw.Live.Manager.Finished`), the overlay applied
      over it in the caller's process alone, since it is this visitor's.
    * **Overlaid by macaw** (`Macaw.Overlay.read/4`): each removed row retracted by its
      identity's bytes in the column's buffers, never decoding the source's rows, and each
      added row the request's params select appended as a chunk of its own.
    * **Finished again as one:** the overlaid delivery is finished for the request by the
      slot's description honoring nothing but its params, so the window, the order and
      the budget apply to the visitor's rows and the source's alike, as `fetch/2` finishes
      it (macaw spec/06 §3.5).

  A window not held is `{status, nil}`, as `read/3` answers it; a table the overlay can't
  take, a delivery that didn't pack, or a finish that refuses it is `{{:invalid, faults},
  nil}`, the reader drawn `invalid`.
  """
  @spec read(atom(), Manager.key(), Request.t(), overlay() | nil) ::
          {Manager.status() | {:invalid, list()}, Delivery.t() | nil}
  def read(live, key, %Request{} = request, nil), do: read(live, key, request)

  def read(live, key, %Request{} = request, %{overlay: overlay} = change) do
    case read(live, key, asked(request, overlay)) do
      {status, %Delivery{rows: %Table{} = table} = delivery} ->
        case overlaid(delivery, table, request, change) do
          {:ok, finished} -> {status, finished}
          {:error, faults} -> {{:invalid, faults}, nil}
        end

      {_status, %Delivery{}} ->
        {{:invalid, [{[:overlay], {:type, :table}}]}, nil}

      {status, nil} ->
        {status, nil}
    end
  end

  defp asked(%Request{budget: budget} = request, overlay) when is_integer(budget),
    do: %{request | budget: budget + map_size(overlay.removed)}

  defp asked(request, _overlay), do: request

  defp overlaid(delivery, table, request, %{overlay: o, filters: f, description: description}) do
    with {:ok, table} <- Macaw.Overlay.read(o, table, f, request.params) do
      delivery = %{delivery | rows: table, served: %{delivery.served | ordered: nil}}
      Finish.finish(delivery, %{description | supports: []}, request)
    end
  end

  @doc """
  The published index of the manager of `key` and its status: `{:ok, index, status}`, or
  `:error` before anything is published or with no manager running.
  """
  @spec index(atom(), Manager.key()) :: {:ok, Index.t(), Manager.status()} | :error
  def index(live, key) do
    with {:ok, _pid, table} <- Manager.lookup(live, key),
         [{:index, %Index{} = index, _held, status, _served}] <- :ets.lookup(table, :index) do
      {:ok, index, status}
    else
      _none -> :error
    end
  end

  @doc """
  The status the manager of `key` published: `:loading` with none running.
  """
  @spec status(atom(), Manager.key()) :: Manager.status()
  def status(live, key) do
    with {:ok, _pid, table} <- Manager.lookup(live, key),
         [{:index, _index, _held, status, _served}] <- :ets.lookup(table, :index) do
      status
    else
      _none -> :loading
    end
  end

  defp read_table(table, _request, 0), do: {status_of(table), nil}

  defp read_table(table, request, tries) do
    case :ets.lookup(table, :index) do
      [{:index, %Index{schema: schema} = index, held, status, served}] when schema != nil ->
        if covered?(index, held, request.window) do
          finished = Finished.key(index, served, request)
          compute = fn -> Value.read(index, &lookup(table, &1), request) end

          case Finished.once(table, finished, compute) do
            {:ok, delivery} -> {status, said(delivery, served)}
            {:error, {:missing, _id, _seq}} -> read_table(table, request, tries - 1)
            {:error, :nothing_published} -> {unheld(status), nil}
            {:error, faults} -> {{:down, {:finish, faults}}, nil}
          end
        else
          {unheld(status), nil}
        end

      [{:index, _index, _held, status, _served}] ->
        {unheld(status), nil}

      [] ->
        {:loading, nil}
    end
  end

  defp status_of(table) do
    case :ets.lookup(table, :index) do
      [{:index, _index, _held, status, _served}] -> unheld(status)
      [] -> :loading
    end
  end

  # What the source said of its answer that the held chunks don't carry (macaw_data#412):
  # its cap, a reduction of its own where the reader made none, and its params.
  defp said(delivery, served) when map_size(served) == 0, do: delivery

  defp said(%{served: s} = delivery, served) do
    s = if Map.get(served, :capped), do: %{s | capped: true}, else: s
    s = if Map.has_key?(served, :params), do: %{s | params: served.params}, else: s

    s =
      case {s.reduced_by, Map.get(served, :reduced_by)} do
        {nil, by} when by != nil -> %{s | reduced_by: by}
        _kept -> s
      end

    %{delivery | served: s}
  end

  defp lookup(table, key) do
    case :ets.lookup(table, key) do
      [{^key, view}] -> view
      [] -> nil
    end
  end

  # Whether the slots a window touches all lie in the held slots.
  defp covered?(%Index{axis: axis}, held, window) when axis != nil,
    do: Ranges.covers?(held, Subscriptions.slots_of(axis, window, :outer))

  defp covered?(_index, _held, _window), do: false

  # A window not held is loading, unless the source is down.
  defp unheld({:down, _reason} = down), do: down
  defp unheld(_status), do: :loading
end
