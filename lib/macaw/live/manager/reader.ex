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
  """

  alias Macaw.Data.Source.{Ranges, Request, Subscriptions}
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
