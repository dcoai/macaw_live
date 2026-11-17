defmodule Macaw.Live.Notify.PubSub do
  @moduledoc """
  A notification transport over the host's `Phoenix.PubSub` (spec/03 §7), its argument
  the PubSub's name: it reaches every node the host's PubSub does.

      {Macaw.Live.Supervisor, name: MyApp.Macaw, notify: {Macaw.Live.Notify.PubSub, MyApp.PubSub}}
  """

  @behaviour Macaw.Live.Notify

  @impl true
  def subscribe(pubsub, topic), do: Phoenix.PubSub.subscribe(pubsub, topic)

  @impl true
  def unsubscribe(pubsub, topic), do: Phoenix.PubSub.unsubscribe(pubsub, topic)

  @impl true
  def broadcast(pubsub, topic, message), do: Phoenix.PubSub.broadcast(pubsub, topic, message)
end
