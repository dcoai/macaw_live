defmodule Macaw.Live.Surface do
  @moduledoc """
  The function component a template renders a mounted surface with (spec/01 §3.1), as
  `Macaw.Live.surface/1`:

      <Macaw.Live.surface macaw={@macaw} name="status" />

  It renders one wrapper, `<div id="mw-live-<surface>" phx-hook="MacawSurface"
  data-mw-live>`, the runtime's only addition to the surface's markup (spec/00 §2), around
  the surface's chrome (`Macaw.Surface.chrome/2`) and one `Macaw.Live.CellComponent` per
  cell in reading order, so the markup inside the wrapper is `Macaw.Surface.render/3`'s by
  construction. The wrapper carries the `MacawSurface` hook, which measures the cells and
  keeps focus (spec/05 §1). Connected, it also names the page's binary stream,
  `data-mw-channel` (its topic) and `data-mw-channel-token`, which the hook joins once per
  page (spec/05 §9.3).

  A name the `%Macaw.Live.Mounted{}` doesn't hold renders nothing: a template naming a
  surface it never mounted is the host's bug.
  """

  use Phoenix.Component

  attr(:macaw, Macaw.Live.Mounted, required: true, doc: "the `@macaw` assign mount/3 set")
  attr(:name, :string, required: true, doc: "a mounted surface's name")

  @doc "The surface `name` of `macaw`, rendered."
  @spec render(map()) :: Phoenix.LiveView.Rendered.t()
  def render(assigns) do
    assigns = assign(assigns, :entry, Map.get(assigns.macaw.surfaces, assigns.name))

    ~H"""
    <div :if={@entry} id={"mw-live-" <> @name} phx-hook="MacawSurface" data-mw-live data-mw-channel={@macaw.stream && @macaw.stream.topic} data-mw-channel-token={@macaw.stream && @macaw.stream.token}>{@entry.chrome.open}<.live_component :for={cell <- @entry.cells} module={Macaw.Live.CellComponent} id={cell.instance} classes={cell.classes} init={cell.init} />{@entry.chrome.close}</div>
    """
  end
end
