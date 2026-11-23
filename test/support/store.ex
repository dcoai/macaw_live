defmodule Macaw.Live.Test.Store do
  @moduledoc false
  # An asset store that needs a process (spec/01 §1, spec/06 §2.1): an Agent under the
  # name the supervisor gives it, unbounded, so a test shows a store of the host's own.
  use Agent

  def start_link(opts), do: Agent.start_link(fn -> %{} end, name: Keyword.fetch!(opts, :name))

  def put(arg, key, value),
    do: Agent.update(Keyword.fetch!(arg, :name), &Map.put_new(&1, key, value), :infinity)

  def fetch(arg, key), do: Agent.get(Keyword.fetch!(arg, :name), &Map.fetch(&1, key), :infinity)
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

defmodule Macaw.Live.Test.CountedRenders do
  @moduledoc false
  # The memory render memo (spec/01 §3.4), each put counted in `counts:`, a `:counters`
  # reference of two: index 1 a keyed render's rows, index 2 every other render. So a test
  # counts the rows written, a put being a row a proof wrote rather than took as held.
  alias Macaw.Live.Renders.Memory

  def child_spec(arg), do: Memory.child_spec(arg)

  def get(arg, key), do: Memory.get(arg, key)

  def put(arg, key, placed) do
    :counters.add(Keyword.fetch!(arg, :counts), index(key), 1)
    Memory.put(arg, key, placed)
  end

  defp index({:row, _scope, _key, _version, _viewer}), do: 1
  defp index(_cell), do: 2

  # The rows put, and the other renders put, so far.
  def counted(counts), do: {:counters.get(counts, 1), :counters.get(counts, 2)}
end
