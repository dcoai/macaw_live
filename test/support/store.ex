defmodule Macaw.Live.Test.Store do
  @moduledoc false
  # An asset store that needs a process (spec/01 §1, spec/06 §2): an Agent under the name
  # the supervisor gives it, so the supervisor's sixth child is shown without the default
  # store, which arrives with the assets (dco-tek/macaw/macaw_live#5).
  use Agent

  def start_link(opts), do: Agent.start_link(fn -> %{} end, name: Keyword.fetch!(opts, :name))
end

defmodule Macaw.Live.Test.Notify do
  @moduledoc false
  # A notification behavior that delivers nothing, for the supervisor's options.
  def subscribe(_arg, _topic), do: :ok
  def unsubscribe(_arg, _topic), do: :ok
  def broadcast(_arg, _topic, _message), do: :ok
end
