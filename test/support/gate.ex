defmodule Macaw.Live.Test.Gate do
  @moduledoc false
  # Where a gated source's fetches wait (Macaw.Live.Test.Rows' `gate:`): open, every fetch
  # goes at once; held, each waits until released and the gate tells its owner, so a test
  # holds a turn open on a message, never a sleep. With `advance: {clock, ms}`, the first
  # fetch it holds moves the manual clock `ms` ahead, so a connected mount waiting on its
  # first data (spec/03 §9) stops waiting while the test's own process waits in `live/2`.
  use GenServer

  def start_link(owner, opts \\ []), do: GenServer.start_link(__MODULE__, {owner, opts})
  def hold(gate), do: GenServer.call(gate, :hold, :infinity)
  def release(gate), do: GenServer.call(gate, :release, :infinity)

  @impl true
  def init({owner, opts}),
    do:
      {:ok,
       %{owner: owner, held?: false, waiting: [], advance: opts[:advance], answer: opts[:answer]}}

  @impl true
  def handle_call(:hold, _from, state), do: {:reply, :ok, %{state | held?: true}}

  def handle_call(:release, _from, state) do
    Enum.each(state.waiting, &send(&1, :go))
    {:reply, :ok, %{state | held?: false, waiting: []}}
  end

  @impl true
  # With `answer: {clock, ms}`, a held fetch answers after `ms` of the manual clock: the
  # clock moved, then the fetch let go.
  def handle_info({:fetching, name, pid}, %{held?: true, answer: {clock, ms}} = state) do
    send(state.owner, {:held, name})
    Macaw.Data.Clock.Manual.advance(clock, ms)
    send(pid, :go)
    {:noreply, %{state | answer: nil}}
  end

  def handle_info({:fetching, name, pid}, %{held?: true} = state) do
    send(state.owner, {:held, name})

    case state.advance do
      {clock, ms} -> Macaw.Data.Clock.Manual.advance(clock, ms)
      nil -> :ok
    end

    {:noreply, %{state | waiting: [pid | state.waiting], advance: nil}}
  end

  def handle_info({:fetching, _name, pid}, state) do
    send(pid, :go)
    {:noreply, state}
  end
end

defmodule Macaw.Live.Test.Listener do
  @moduledoc false
  # A process on any node that subscribes to a PubSub topic and forwards what it hears, so
  # a test shows a notification crossing to a second node (spec/03 §7).
  def start(pubsub, topic, reply_to), do: spawn(__MODULE__, :listen, [pubsub, topic, reply_to])

  # A PubSub started on this node by a process that outlives the call that started it.
  def host(pubsub, reply_to) do
    spawn(fn ->
      {:ok, _pid} = Phoenix.PubSub.Supervisor.start_link(name: pubsub)
      send(reply_to, {:hosting, node()})
      receive do: (:stop -> :ok)
    end)
  end

  def listen(pubsub, topic, reply_to) do
    :ok = Phoenix.PubSub.subscribe(pubsub, topic)
    send(reply_to, {:listening, node()})

    receive do
      message -> send(reply_to, {:heard, node(), message})
    end
  end
end
