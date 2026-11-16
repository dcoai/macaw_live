defmodule Macaw.Live.Test.Gate do
  @moduledoc false
  # Where a gated source's fetches wait (Macaw.Live.Test.Rows' `gate:`): open, every fetch
  # goes at once; held, each waits until released and the gate tells its owner, so a test
  # holds a turn open on a message, never a sleep.
  use GenServer

  def start_link(owner), do: GenServer.start_link(__MODULE__, owner)
  def hold(gate), do: GenServer.call(gate, :hold)
  def release(gate), do: GenServer.call(gate, :release)

  @impl true
  def init(owner), do: {:ok, %{owner: owner, held?: false, waiting: []}}

  @impl true
  def handle_call(:hold, _from, state), do: {:reply, :ok, %{state | held?: true}}

  def handle_call(:release, _from, state) do
    Enum.each(state.waiting, &send(&1, :go))
    {:reply, :ok, %{state | held?: false, waiting: []}}
  end

  @impl true
  def handle_info({:fetching, name, pid}, %{held?: true} = state) do
    send(state.owner, {:held, name})
    {:noreply, %{state | waiting: [pid | state.waiting]}}
  end

  def handle_info({:fetching, _name, pid}, state) do
    send(pid, :go)
    {:noreply, state}
  end
end
