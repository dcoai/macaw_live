defmodule Macaw.Live.Test.Socket do
  @moduledoc false
  # The host's socket as spec/05 §9 asks a host to write it: LiveView's own channels and
  # the runtime's binary stream beside them.
  use Phoenix.LiveView.Socket

  channel("mw:*", Macaw.Live.Stream)
end
