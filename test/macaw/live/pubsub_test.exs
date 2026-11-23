defmodule Macaw.Live.PubSubTest do
  # The PubSub transport across two nodes (spec/03 §7). Not async: it starts this node's
  # distribution, which every test then shares.
  use ExUnit.Case, async: false

  alias Macaw.Live.Notify
  alias Macaw.Live.Test.Listener

  @pubsub Macaw.Live.PubSubTest.PubSub

  setup do
    start_supervised!({Phoenix.PubSub, name: @pubsub})

    one = :"Elixir.Macaw.Live.PubSubTest.L#{System.unique_integer([:positive])}"
    two = :"Elixir.Macaw.Live.PubSubTest.L#{System.unique_integer([:positive])}"

    for live <- [one, two] do
      start_supervised!(
        {Macaw.Live.Supervisor, name: live, notify: {Notify.PubSub, @pubsub}},
        id: live
      )
    end

    %{one: one, two: two}
  end

  defp distributed do
    # Names unique on the host, not only in this VM: epmd holds each name once per host,
    # so two suites at once (ci/stress.exs runs six) sharing a fixed name had all but one
    # fail to start distribution (macaw_live#37). The OS pid tells this suite's apart.
    unless Node.alive?() do
      {:ok, _pid} =
        :net_kernel.start(:"macaw_live_test_#{System.pid()}", %{name_domain: :shortnames})
    end

    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
    name = :"macaw_peer_#{System.pid()}_#{System.unique_integer([:positive])}"
    {:ok, peer, node} = :peer.start_link(%{name: name, args: paths})
    {:ok, _apps} = :erpc.call(node, Application, :ensure_all_started, [:phoenix_pubsub])
    _host = :erpc.call(node, Listener, :host, [@pubsub, self()])
    assert_receive {:hosting, ^node}, 5_000
    {peer, node}
  end

  # live-data-notify-rule
  @tag verifies: ["spec/03-live-data.md#live-data-notify-rule"]
  test "PubSub carries a notification to a second node, and two supervisors sharing a PubSub never hear each other's topics",
       %{one: one, two: two} do
    {peer, node} = distributed()
    topic = Notify.topic(one, :source, "services")
    _listener = :erpc.call(node, Listener, :start, [@pubsub, topic, self()])
    assert_receive {:listening, ^node}, 5_000

    assert Macaw.Live.notify(one, "services") == :ok
    assert_receive {:heard, ^node, {:macaw_live, :changed, "services", :all}}, 5_000

    # The other supervisor's topic of the same name is another topic.
    assert Notify.subscribe(two, Notify.topic(two, :source, "services")) == :ok
    assert Macaw.Live.notify(one, "services") == :ok
    refute_receive {:macaw_live, :changed, "services", :all}, 100
    assert Macaw.Live.notify(two, "services") == :ok
    assert_receive {:macaw_live, :changed, "services", :all}, 5_000
    :peer.stop(peer)
  end
end
