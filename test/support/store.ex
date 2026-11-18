defmodule Macaw.Live.Test.Store do
  @moduledoc false
  # An asset store that needs a process (spec/01 §1, spec/06 §2.1): an Agent under the
  # name the supervisor gives it, unbounded, so a test shows a store of the host's own.
  use Agent

  def start_link(opts), do: Agent.start_link(fn -> %{} end, name: Keyword.fetch!(opts, :name))

  def put(arg, key, value),
    do: Agent.update(Keyword.fetch!(arg, :name), &Map.put_new(&1, key, value))

  def fetch(arg, key), do: Agent.get(Keyword.fetch!(arg, :name), &Map.fetch(&1, key))
end

defmodule Macaw.Live.Test.Unstarted do
  @moduledoc false
  # An asset store, a proxy cache and a render memo that need no process and hold nothing
  # (spec/01 §1): the supervisor starts no child for any.
  def put(_arg, _key, _value), do: :ok
  def fetch(_arg, _key), do: :error
  def get(_arg, _url, _now_ms), do: :miss
  def put(_arg, _url, _entry, _fresh_until_ms), do: :ok
  def get(_arg, _key), do: :miss
end

defmodule Macaw.Live.Test.Notify do
  @moduledoc false
  # A notification behavior that delivers nothing, for the supervisor's options.
  def subscribe(_arg, _topic), do: :ok
  def unsubscribe(_arg, _topic), do: :ok
  def broadcast(_arg, _topic, _message), do: :ok
end
