defmodule Macaw.Live.ThemeTest do
  # The page's theme follows the viewer's (spec/06 §2.4): a live `theme` write relinks the
  # theme's sheet and puts the surface at its class, with no reload; unset, nothing of the
  # markup moves. Every wait is on a message or a round trip, never a sleep.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Component.Stylesheet
  alias Macaw.Layers.Theme
  alias Macaw.Live.Assets
  alias Macaw.Live.Test.Fixtures

  setup :start_live

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  defp get(live, path) do
    :get
    |> Plug.Test.conn(path)
    |> Assets.Plug.call(Assets.Plug.init(live: live, registry: Fixtures.themed_registry()))
  end

  defp hrefs(html) do
    for [_, href] <- Regex.scan(~r/<link rel="stylesheet" href="([^"]+)"/, html), do: href
  end

  # The surface's own `div`, as the client has it.
  defp surface_class(html, s) do
    [class] =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query(~s([id="#{s}"]))
      |> LazyHTML.attribute("class")

    class
  end

  defp sheet(theme) do
    {:ok, css} = Theme.Sheet.rule(theme)
    Stylesheet.path(css)
  end

  defp choose(view, s, name) do
    params = %{
      "mw" => JSON.encode!(%{"instance" => "#{s}-theme", "name" => "theme", "value" => name})
    }

    render_hook(view, "mw-event", params)
    themed(view, [s], name)
  end

  # The theme is a preference at `:session` scope: the visit applies it and its edge
  # brings it back to every surface of the page at once, after the event's own turn, so
  # each wait is on that state, never a count of round trips (as LegalTest's :session
  # write waits); then the page's pulses settle.
  defp themed(view, surfaces, name) do
    until(fn ->
      values = page(view).surfaces
      Enum.all?(surfaces, &(values[&1].state.values["theme"] == name))
    end)

    settle(view)
  end

  defp visit_themed(context, s),
    do: visit(context, [{{:themed, s}, [themed: true]}])

  # live-assets-theme-rule
  @tag verifies: ["spec/06-assets.md#live-assets-theme-rule"]
  test(
    "a live theme write links the chosen theme's sheet in place of the default's and puts its class on the surface, with no reload, the sheet served from 'self'; unset, the links and the surface's markup are byte-identical across an event and @macaw is not assigned again",
    context,
    do: relinked(context)
  )

  defp relinked(context) do
    s = unique("themed")
    {:ok, view, html} = visit_themed(context, s)
    settle(view)
    default = sheet(Theme.default())
    house = sheet(Theme.new!(name: :house_blend))

    # Unset: the default theme's sheet, as a mount always linked it, and no theme class.
    assert default in hrefs(html)
    refute house in hrefs(html)
    assert surface_class(html, s) == "mw-surface"

    # An event that writes no theme moves nothing of the links or the surface's markup.
    macaw = ask(view, & &1.assigns.macaw)
    before = render(view)

    pick = %{"instance" => "#{s}-note", "name" => "pick", "value" => %{"v" => "calm"}}
    render_hook(view, "mw-event", %{"mw" => JSON.encode!(pick)})
    settle(view)
    assert page(view).surfaces[s].state.values["mood"] == "calm"
    assert render(view) == before
    assert ask(view, & &1.assigns.macaw) === macaw

    # The viewer chooses house_blend: its sheet replaces the default's, in place, and the
    # surface carries its class; the cells render again in its context.
    choose(view, s, "house_blend")
    live = render(view)
    assert house in hrefs(live)
    refute default in hrefs(live)

    assert Enum.find_index(hrefs(live), &(&1 == house)) ==
             Enum.find_index(hrefs(html), &(&1 == default))

    assert surface_class(live, s) == "mw-surface mw-theme-house-blend"
    assert get(context.live, house).status == 200
    assert Macaw.Live.info(ask(view, & &1)).surfaces[s].theme == []
    assert page(view).surfaces[s].cells["note"].assigns.context.theme.name == "house_blend"
  end

  # live-assets-theme-panes
  @tag verifies: ["spec/06-assets.md#live-assets-theme-panes"]
  test(
    "on a page, a live theme write puts its class on the surface that wrote it and on the pane its container shows, in the same turn; a pane shown after it opens at the theme",
    context,
    do: panes(context)
  )

  defp panes(context) do
    overrides = [clock: {Macaw.Data.Clock.Manual, context.clock}]
    session = %{"live" => context.live, "page" => {:themed, overrides}, "test" => self()}
    {:ok, view, html} = visit_with(session, "/page")
    settle(view)
    assert surface_class(html, "themed_home") == "mw-surface"
    assert surface_class(html, "overview_pane") == "mw-surface"

    params = %{
      "mw" =>
        JSON.encode!(%{
          "instance" => "themed_home-theme",
          "name" => "theme",
          "value" => "house_blend"
        })
    }

    render_hook(view, "mw-event", params)
    themed(view, ["themed_home", "overview_pane"], "house_blend")
    live = render(view)
    assert surface_class(live, "themed_home") == "mw-surface mw-theme-house-blend"
    assert surface_class(live, "overview_pane") == "mw-surface mw-theme-house-blend"
    assert Macaw.Live.info(ask(view, & &1)).surfaces["overview_pane"].theme == []

    # The tabs open the logs pane: it is built at the viewer's theme.
    tabs = %{
      "mw" =>
        JSON.encode!(%{
          "instance" => "themed_home-views",
          "name" => "open",
          "value" => %{"open" => "logs"}
        })
    }

    render_hook(view, "mw-event", tabs)
    settle(view)
    assert surface_class(render(view), "logs_pane") == "mw-surface mw-theme-house-blend"
  end

  # live-assets-theme-unknown
  @tag verifies: ["spec/06-assets.md#live-assets-theme-unknown"]
  test(
    "a theme the registry doesn't hold keeps the default sheet and no class, macaw's unknown_theme fault reported in info/1; choosing a theme it holds then clears it",
    context,
    do: unknown(context)
  )

  defp unknown(context) do
    s = unique("unknown")
    {:ok, view, html} = visit_themed(context, s)
    settle(view)
    default = sheet(Theme.default())

    # The write is the visit's to apply (`:session`): with the visit held, the page's own
    # turn settles and the theme is still unset, so a wait on the page alone races the
    # edge (the stress run's failure); released, the edge brings it.
    %{pid: visit} = page(view).scopes.visit
    :ok = :sys.suspend(visit, :infinity)

    params = %{
      "mw" => JSON.encode!(%{"instance" => "#{s}-theme", "name" => "theme", "value" => "nope"})
    }

    render_hook(view, "mw-event", params)
    settle(view)
    assert page(view).surfaces[s].state.values["theme"] == nil
    :ok = :sys.resume(visit, :infinity)
    themed(view, [s], "nope")
    assert page(view).surfaces[s].state.values["theme"] == "nope"
    live = render(view)
    assert hrefs(live) == hrefs(html)
    assert surface_class(live, s) == "mw-surface"

    assert Macaw.Live.info(ask(view, & &1)).surfaces[s].theme ==
             [{[:state, "theme"], {:unknown_theme, "nope"}}]

    assert default in hrefs(live)

    choose(view, s, "house_blend")
    assert Macaw.Live.info(ask(view, & &1)).surfaces[s].theme == []
    assert surface_class(render(view), s) == "mw-surface mw-theme-house-blend"
  end
end
