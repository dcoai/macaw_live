defmodule Macaw.Live.Mounted do
  @moduledoc """
  The render-stable part of a mounted surface, in the socket's assigns as `@macaw`
  (spec/01 §3): what a template reads.

  `surfaces` maps each mounted surface's name to `%{chrome: %{open:, close:}, cells:}`: its
  chrome (`Macaw.Surface.chrome/2`) and its cells in reading order, each
  `%{instance:, classes:, init:}`, `init` the cell's first proved render (its module, kind,
  assigns, sequence and drawn outcome). It changes only when a surface is mounted,
  remounted or unmounted; every later change reaches a cell's component directly
  (`Phoenix.LiveView.send_update/3`), so an event never re-renders the surface's chrome or
  touches a cell it doesn't affect.
  """

  defstruct surfaces: %{}

  @typedoc "One cell as the template places it."
  @type cell :: %{instance: String.t(), classes: String.t(), init: map()}

  @typedoc "The render-stable surfaces, by name."
  @type t :: %__MODULE__{
          surfaces: %{
            String.t() => %{chrome: Macaw.Surface.chrome(), cells: [cell()]}
          }
        }
end
