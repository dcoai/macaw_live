defmodule Macaw.Live.Notify do
  @moduledoc """
  The notification transport (spec/03 §7), a behavior over an argument
  ([macaw 00 goal 3](https://github.com/dcoai/macaw/blob/main/spec/00-overview.md#overview-goals)):
  how a page hears "this source's data changed; re-read it", and how the runtime's own
  broadcasts travel.

    * `Macaw.Live.Notify.Local`, the default, reaches this node only, through the
      supervisor's `Registry` of duplicate keys (`<live>.Topics`);
    * `Macaw.Live.Notify.PubSub` takes a `Phoenix.PubSub` name and reaches every node the
      host's PubSub does.

  A host chooses it with the supervisor's `notify:` option, `{module, arg}`. **Topics are
  prefixed by the supervisor's name,** so two hosts sharing a PubSub never hear each other:
  `"macaw:<live>:source:<name>"` and `"macaw:<live>:shared:<digest>"` (`topic/3`). Each
  source manager (macaw_data's `Macaw.Data.Manager`) subscribes, when it starts, to the
  topic of its source's name (spec/03 §7); a notification is `{:macaw_data, :changed,
  name, what}` on it, `what` a change notice's (`Macaw.Live.notify/3`).
  """

  @doc "Subscribes the calling process to `topic`."
  @callback subscribe(arg :: term(), topic :: String.t()) :: :ok | {:error, term()}

  @doc "Unsubscribes the calling process from `topic`."
  @callback unsubscribe(arg :: term(), topic :: String.t()) :: :ok

  @doc "Sends `message` to every process subscribed to `topic`."
  @callback broadcast(arg :: term(), topic :: String.t(), message :: term()) ::
              :ok | {:error, term()}

  @doc """
  A topic of the supervisor `live`, by kind (`:source` or `:shared`) and name.

      iex> Macaw.Live.Notify.topic(MyApp.Macaw, :source, "services")
      "macaw:MyApp.Macaw:source:services"
  """
  @spec topic(atom(), :source | :shared, String.t()) :: String.t()
  def topic(live, kind, name)
      when is_atom(live) and kind in [:source, :shared] and is_binary(name),
      do: "macaw:#{inspect(live)}:#{kind}:#{name}"

  @doc false
  # The supervisor's transport, `{module, arg}`, the default's argument its Topics registry.
  @spec transport(atom()) :: {module(), term()}
  def transport(live) do
    case Registry.meta(Macaw.Live.Supervisor.child(live, :registry), :notify) do
      {:ok, {Macaw.Live.Notify.Local, nil}} ->
        {Macaw.Live.Notify.Local, Macaw.Live.Supervisor.child(live, :topics)}

      {:ok, {module, arg}} ->
        {module, arg}

      :error ->
        {Macaw.Live.Notify.Local, Macaw.Live.Supervisor.child(live, :topics)}
    end
  end

  @doc false
  # The calling process subscribed to `topic` through the supervisor's transport.
  @spec subscribe(atom(), String.t()) :: :ok | {:error, term()}
  def subscribe(live, topic) do
    {module, arg} = transport(live)
    module.subscribe(arg, topic)
  end

  @doc false
  # The calling process unsubscribed from `topic`.
  @spec unsubscribe(atom(), String.t()) :: :ok
  def unsubscribe(live, topic) do
    {module, arg} = transport(live)
    module.unsubscribe(arg, topic)
  end

  @doc false
  # `message` broadcast on `topic` through the supervisor's transport.
  @spec broadcast(atom(), String.t(), term()) :: :ok | {:error, term()}
  def broadcast(live, topic, message) do
    {module, arg} = transport(live)
    module.broadcast(arg, topic, message)
  end
end
