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

  `shortcuts` is the page's shortcut registry as the dialog lists it (spec/05 §6): its
  `active` entries with the viewer's preference applied and the ones it turned `off`
  (`Macaw.Live.Shortcuts`). It changes when a surface is mounted or unmounted and when the
  viewer changes the preference.
  """

  defstruct surfaces: %{}, shortcuts: %{active: [Macaw.Live.Shortcuts.help()], off: []}

  @typedoc "One cell as the template places it."
  @type cell :: %{instance: String.t(), classes: String.t(), init: map()}

  @typedoc "The render-stable surfaces, by name."
  @type t :: %__MODULE__{
          surfaces: %{
            String.t() => %{chrome: Macaw.Surface.chrome(), cells: [cell()]}
          },
          shortcuts: %{
            active: [Macaw.Live.Shortcuts.entry()],
            off: [Macaw.Live.Shortcuts.entry()]
          }
        }
end
