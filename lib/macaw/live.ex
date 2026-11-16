defmodule Macaw.Live do
  @moduledoc """
  Macaw's LiveView runtime (spec/00): a runtime around Macaw's pure values, never a second
  state model. `Macaw.State` stays the state, `Macaw.Surface.fetch/2` and `render/3` stay
  the fetch and the render, and a contained component stays a pure value with transitions;
  `macaw_live` decides only where these run and how changes travel (spec/00 §1).

  A host adds one `Macaw.Live.Supervisor` to its tree and mounts a surface with one call in
  its LiveView's `mount/3` (spec/01 §1–§2).
  """
end
