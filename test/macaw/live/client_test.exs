defmodule Macaw.Live.ClientTest do
  # The client (spec/05): the live module and the generated hooks module, read as text
  # where no Node runs (§1's gap), and the markup the runtime renders for the hooks.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Live.Hooks
  alias Macaw.Live.Test.{Fixtures, JsText, Total}

  setup :start_live

  # live-client-module-rule
  @tag verifies: ["spec/05-client.md#live-client-module-rule"]
  test "the live module is at its path, served at its url, imports only the client module, exports hooks, dom and names, and at load creates the bus, the announcer's regions and its own announcing element before any hook mounts" do
    live_module()
  end

  # live-client-hooks-rule
  @tag verifies: ["spec/05-client.md#live-client-hooks-rule"]
  test "the generated module imports each enabled package's hooks by its static url, in name order, and exports them with MacawSurface and dom; the same registry gives the same text; two hooks of one name and a hook named MacawSurface are faults; a component's hook attaches on connect after a socketless render",
       context do
    hooks_module(context)
  end

  # live-client-bus-rule
  @tag verifies: ["spec/05-client.md#live-client-bus-rule"]
  test "two components declaring one local key share a hover through the bus with no server message; a key not declared is refused by the hook that uses it; a page hook's subscription ends with the page on live navigation and a region hook's survives",
       context do
    client_bus(context)
  end

  defp live_module do
    source = JsText.live()
    assert Hooks.live_path() == "priv/static/macaw_live/live.js"
    assert Hooks.live_url() == "/macaw_live/live.js"

    # One import, of the client module, and only names it exports.
    assert [{imported, url}] = JsText.imports(source)
    assert url == Macaw.Component.Client.module_url()
    assert imported -- JsText.exports(JsText.client()) == []

    assert Enum.sort(JsText.exports(source)) == ["dom", "hooks", "names"]

    for name <- ~w(mw-event mw-size mw-shortcut mw-request mw:announce mw:focus mw:answer),
        do: assert(source =~ ~s("#{name}"))

    assert source =~ "export const names = Object.freeze("

    # At load, at the module's top level, before any hook can mount: the bus, the
    # announcer's regions, then the runtime's own announcing element.
    assert JsText.top_calls(source) == ["bus", "findAnnouncer", "liveElement"]
    assert source =~ ~s(const LIVE_ID = "mw-live";)
    assert source =~ ~s(const LIVE_ANNOUNCES = '["page","error"]';)
    assert source =~ "el.hidden = true;"
    assert source =~ ~S|el.setAttribute("data-mw-announces", LIVE_ANNOUNCES);|

    # The generated module imports the live module from its url.
    {:ok, text} = Hooks.module(Fixtures.registry())
    assert text =~ ~s(import { hooks as live, dom } from "/macaw_live/live.js";)
  end

  defp hooks_module(context) do
    registry = Macaw.Registry.new!([Macaw.Live.Test.HookedPackage])
    {:ok, text} = Hooks.module(registry)
    assert Hooks.url() == "/macaw/hooks.js"

    digest = fn path ->
      :sha256
      |> :crypto.hash(File.read!(path))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)
    end

    atlas = "test/support/hooks/atlas.js"
    cards = "test/support/hooks/cards.js"

    assert JsText.imports(text) == [
             {["hooks as live", "dom"], "/macaw_live/live.js"},
             {["Atlas"], "/macaw/static/macaw_live/#{atlas}?v=#{digest.(atlas)}"},
             {["Cards"], "/macaw/static/macaw_live/#{cards}?v=#{digest.(cards)}"}
           ]

    assert text =~ "export const hooks = { MacawSurface, Atlas, Cards };\n"
    assert text =~ "export { dom };\n"
    assert JsText.exports(text) == ["hooks", "dom"]

    # Byte-stable: the same registry, built again, packages in another order.
    again = Macaw.Registry.new!([Macaw.Live.Test.HookedPackage])
    assert Hooks.module(again) == {:ok, text}
    assert Hooks.module!(registry) == text

    # Each hook file's default export is the hook object, as macaw_component checks.
    for path <- [atlas, cards],
        do: assert(Macaw.Component.Compile.default_export?(File.read!(path)))

    clash = Macaw.Registry.new!([Macaw.Live.Test.HookedPackage, Macaw.Live.Test.ClashPackage])

    assert Hooks.module(clash) ==
             {:error, [{[], {:duplicate_hook, "Cards", ["test.cards", "test.cards2"]}}]}

    squat = Macaw.Registry.new!([Macaw.Live.Test.SquatterPackage])
    assert Hooks.module(squat) == {:error, [{[], {:reserved_hook, "MacawSurface"}}]}
    assert {:raised, %ArgumentError{message: message}} = Total.answer(&Hooks.module!/1, [squat])
    assert message =~ "MacawSurface"

    for bad <- [nil, %{}, "registry", [Macaw.Live.Test.HookedPackage]],
        do: assert(Hooks.module(bad) == {:error, [{[], {:type, :registry}}]})

    # A socketless first render carries each hook on its component's element, so LiveView
    # attaches it when the socket connects; the connected render keeps it; neutral has none.
    static = static(context, [{:hooked, []}])
    assert static =~ ~s(phx-hook="Cards")
    assert static =~ ~s(phx-hook="Atlas")
    {:ok, view, _html} = visit(context, [{:hooked, []}])
    connected = render(view)
    assert connected =~ ~s(id="hooked-cards-hook" phx-hook="Cards")
    assert connected =~ ~s(id="hooked-atlas-hook" phx-hook="Atlas")

    {:ok, neutral} =
      Macaw.Surface.show(Fixtures.surface(:hooked),
        registry: Fixtures.registry(),
        mode: :neutral,
        ceiling: 1_000,
        sources: Fixtures.sources(),
        now: Fixtures.now()
      )

    refute Phoenix.HTML.safe_to_string(neutral) =~ "phx-hook"
  end

  defp client_bus(context) do
    live = JsText.code(JsText.live())
    client = JsText.code(JsText.client())

    # Both components hand their hooks the one key they declare.
    {:ok, view, _html} = visit(context, [{:hooked, []}])
    html = render(view)

    for id <- ["hooked-cards-hook", "hooked-atlas-hook"],
        do: assert(html =~ ~r/id="#{id}"[^>]*data-mw-local="\[&quot;hover&quot;\]"/)

    # The bus is the client module's, made by the live module's call at load: the live
    # module defines no bus of its own, and nothing it does sends a bus value.
    assert "bus" in JsText.top_calls(live)
    refute live =~ "MacawBus"
    refute live =~ ~r/publish|subscribe/

    # The runtime has no handler for it: an event of any other name is the host's.
    page = page(view)
    render_hook(view, "hover", %{"value" => 1})
    assert page(view) == page

    # The client module's bus refuses a key its element's component doesn't declare, by
    # throwing where the hook uses it, in publish and in subscribe alike.
    assert client =~ ~r/publish\(el, key, value\) \{\s*refuseUndeclared\(el, key\);/
    assert client =~ ~r/subscribe\(el, key, callback\) \{\s*refuseUndeclared\(el, key\);/
    assert client =~ "declared(el, LOCAL_ATTRIBUTE).includes(key)"

    # A hook's subscription ends in its destroyed(): LiveView destroys a page's hooks when
    # live navigation leaves it, and a persistent region's hooks are never destroyed.
    for path <- ["test/support/hooks/cards.js", "test/support/hooks/atlas.js"] do
      hook = JsText.code(File.read!(path))
      assert hook =~ ~r/mounted\(\) \{\s*this\.off = bus\(\)\.subscribe\(/
      assert hook =~ ~r/destroyed\(\) \{\s*this\.off\(\);/
    end

    assert client =~ "return () => subscribers.get(key).delete(entry);"
  end
end
