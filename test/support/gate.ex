defmodule Macaw.Live.Test.Gate do
  @moduledoc false
  # Where a gated source's fetches wait (Macaw.Live.Test.Rows' `gate:`): open, every fetch
  # goes at once; held, each waits until released and the gate tells its owner, so a test
  # holds a turn open on a message, never a sleep. With `advance: {clock, ms}`, the first
  # fetch it holds moves the manual clock `ms` ahead, so a connected mount waiting on its
  # first data (spec/03 §9) stops waiting while the test's own process waits in `live/2`.
  use GenServer

  def start_link(owner, opts \\ []), do: GenServer.start_link(__MODULE__, {owner, opts})
  def hold(gate), do: GenServer.call(gate, :hold)
  def release(gate), do: GenServer.call(gate, :release)

  @impl true
  def init({owner, opts}),
    do: {:ok, %{owner: owner, held?: false, waiting: [], advance: opts[:advance]}}

  @impl true
  def handle_call(:hold, _from, state), do: {:reply, :ok, %{state | held?: true}}

  def handle_call(:release, _from, state) do
    Enum.each(state.waiting, &send(&1, :go))
    {:reply, :ok, %{state | held?: false, waiting: []}}
  end

  @impl true
  def handle_info({:fetching, name, pid}, %{held?: true} = state) do
    send(state.owner, {:held, name})

    case state.advance do
      {clock, ms} -> Macaw.Live.Clock.Manual.advance(clock, ms)
      nil -> :ok
    end

    {:noreply, %{state | waiting: [pid | state.waiting], advance: nil}}
  end

  def handle_info({:fetching, _name, pid}, state) do
    send(pid, :go)
    {:noreply, state}
  end
end
