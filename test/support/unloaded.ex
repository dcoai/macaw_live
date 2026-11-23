defmodule Macaw.Live.Test.Unloaded do
  @moduledoc false
  # A module of the application that nothing calls: LoadedTest unloads it and shows a
  # supervisor's start loads it again, so no proof's first call of a module waits on the
  # code server (spec/01 §3.3, macaw_live#116).
  def loaded?, do: true
end
