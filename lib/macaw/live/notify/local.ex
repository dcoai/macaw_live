defmodule Macaw.Live.Notify.Local do
  @moduledoc """
  The default notification transport (spec/03 §7): this node only, through a `Registry`
  of duplicate keys, the supervisor's `<live>.Topics`, its argument. A process subscribed
  twice to one topic hears it once.
  """

  @behaviour Macaw.Live.Notify

  @impl true
  def subscribe(registry, topic) do
    if topic in Registry.keys(registry, self()) do
      :ok
    else
      case Registry.register(registry, topic, nil) do
        {:ok, _owner} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @impl true
  def unsubscribe(registry, topic), do: Registry.unregister(registry, topic)

  @impl true
  def broadcast(registry, topic, message) do
    Registry.dispatch(registry, topic, fn entries ->
      for {pid, _value} <- entries, do: send(pid, message)
    end)
  end
end
