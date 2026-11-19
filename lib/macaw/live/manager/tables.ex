defmodule Macaw.Live.Manager.Tables do
  @moduledoc false
  # The heir of every source manager's table (spec/03 §2): a manager's ETS table names this
  # process as its heir, so when a manager ends its table passes here and is deleted
  # `grace` later, never at once. A reader that found the table just before its manager
  # ended reads it whole; no reader ever reads a deleted table, which would raise.
  #
  # One per supervisor, `<live>.Tables`.

  use GenServer

  # Long past any read: a read takes a lookup of the index and one of each chunk it needs.
  @grace 60_000

  @doc false
  def start_link(opts) do
    GenServer.start_link(__MODULE__, Keyword.get(opts, :grace, @grace),
      name: Keyword.fetch!(opts, :name)
    )
  end

  @impl true
  def init(grace), do: {:ok, %{grace: grace}}

  @impl true
  # A manager ended: its table is this process's now, deleted after the grace.
  def handle_info({:"ETS-TRANSFER", table, _from, _data}, state) do
    Process.send_after(self(), {:macaw_live, :delete, table}, state.grace)
    {:noreply, state}
  end

  def handle_info({:macaw_live, :delete, table}, state) do
    :ets.delete(table)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}
end
