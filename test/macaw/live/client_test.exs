defmodule Macaw.Live.ClientTest do
  # The client (spec/05): the live module and the generated hooks module, read as text
  # where no Node runs (§1's gap), and the markup the runtime renders for the hooks.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Live.Hooks
  alias Macaw.Live.Test.{Fixtures, JsText, Moves, Total}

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
    assert Enum.take(JsText.top_calls(source), 3) == ["bus", "findAnnouncer", "liveElement"]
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

  # A host's call run in the view: its answer, the socket it answers kept.
  defp call(view, fun) do
    run(view, fn socket ->
      case fun.(socket) do
        {:ok, socket} -> {:ok, socket}
        {:error, faults} -> {{:error, faults}, socket}
      end
    end)
  end

  # live-client-announcer-rule
  @tag verifies: ["spec/05-client.md#live-client-announcer-rule"]
  test "a page with two surfaces and a standalone chart has exactly one region of each politeness; a server announcement of a declared name is queued and written, an undeclared one refused on the server with a fault; requests of one name waiting merge; a region is written at most once per 500 ms",
       context do
    announcer(context)
  end

  defp announcer(context) do
    live = JsText.code(JsText.live())
    client = JsText.code(JsText.client())

    # Two surfaces render no region: the live module makes the page's two at load, through
    # the client module, which a standalone chart's hook finds rather than makes again.
    {:ok, view, _html} = visit(context, [{{:hooked, "one"}, []}, {{:hooked, "two"}, []}])
    refute render(view) =~ "mw-announcer"
    assert Enum.count(JsText.top_calls(live), &(&1 == "findAnnouncer")) == 1
    refute live =~ ~r/createElement\("div"\)[^}]*aria-live/

    assert client =~
             ~r/export function findAnnouncer\(\) \{\s*const found = regions\(\);\s*if \(found !== null\) return found;/

    assert client =~ ~s(polite: 'mw-announcer-polite')
    assert client =~ ~s(assertive: 'mw-announcer-assertive')

    # A declared name is pushed for the live module to dispatch on the instance's element;
    # an undeclared one is refused here, with nothing pushed.
    assert call(view, &Macaw.Live.announce(&1, "one-cards", name: "count", text: "3 cards")) ==
             :ok

    assert_push_event(view, "mw:announce", %{
      instance: "one-cards",
      name: "count",
      text: "3 cards",
      politeness: :polite
    })

    assert call(view, &Macaw.Live.announce(&1, "one-cards", name: "hover", text: "x")) ==
             {:error, [{[:name], {:undeclared, "hover"}}]}

    assert call(view, &Macaw.Live.announce(&1, "one-atlas", %{name: "count", text: " "})) ==
             {:error, [{[:name], {:undeclared, "count"}}, {[:text], :empty}]}

    assert call(view, &Macaw.Live.announce(&1, "nowhere", name: "count", text: "x")) ==
             {:error, [{[:instance], {:unknown, "nowhere"}}]}

    # The runtime's own element declares page and error.
    assert Macaw.Live.Client.live_id() == "mw-live"

    assert call(
             view,
             &Macaw.Live.announce(&1, "mw-live",
               name: "error",
               text: "2 errors",
               politeness: :assertive
             )
           ) ==
             :ok

    assert_push_event(view, "mw:announce", %{
      instance: "mw-live",
      name: "error",
      politeness: :assertive
    })

    refute_push_event(view, "mw:announce", %{name: "hover"})

    for {instance, attrs, fault} <- [
          {"one-cards", "count", {[:attrs], {:type, :keyword}}},
          {:one, [name: "count"], {[:instance], {:type, :string}}}
        ],
        do: assert(call(view, &Macaw.Live.announce(&1, instance, attrs)) == {:error, [fault]})

    unmounted = %Phoenix.LiveView.Socket{}

    assert Macaw.Live.announce(unmounted, "one-cards", []) ==
             {:error, [{[:socket], {:type, :socket}}]}

    assert Macaw.Live.announce(nil, "one-cards", []) == {:error, [{[:socket], {:type, :socket}}]}

    # The live module dispatches through the client module's announce, so the queue is
    # that module's one: a waiting request of one name takes the newer text in its place,
    # and each region is written at most once per 500 ms.
    assert live =~ ~r/announce\(el, request\)/
    refute live =~ "setTimeout"
    assert client =~ "const INTERVAL_MS = 500;"

    assert client =~
             ~r/const waiting = queue\.find\(\(r\) => r\.name === request\.name\);\s*if \(waiting\) waiting\.text = request\.text;/

    assert client =~ ~r/if \(timers\[politeness\] !== null\) return;/

    assert client =~
             ~r/timers\[politeness\] = setTimeout\(\(\) => \{\s*timers\[politeness\] = null;\s*pump\(politeness\);\s*\}, INTERVAL_MS\);/

    # Neutral and print have no live regions: the runtime is not there.
    {:ok, neutral} =
      Macaw.Surface.show(Fixtures.surface(:hooked),
        registry: Fixtures.registry(),
        mode: :neutral,
        ceiling: 1_000,
        sources: Fixtures.sources(),
        now: Fixtures.now()
      )

    refute Phoenix.HTML.safe_to_string(neutral) =~ "mw-announcer"
  end

  # live-client-focus-rule
  @tag verifies: ["spec/05-client.md#live-client-focus-rule"]
  test "a data pulse that re-keys a focused item's entry leaves focus on the element of the same id; a live navigation focuses the new h1 and announces the title, except with focus inside a persistent region, where it stays; focus/2 moves focus to the element named and a missing id moves nothing; a system update never moves focus",
       context do
    focus(context)
  end

  defp focus(context) do
    live = JsText.code(JsText.live())

    # Across a patch: the focused element's id is recorded before it and focused again
    # after it only when focus fell to the body, so a deliberate move is never undone.
    assert live =~ "export const dom = Object.freeze({ onPatchStart, onPatchEnd });"

    assert live =~
             ~r/function onPatchStart\(\) \{\s*const active = document\.activeElement;\s*focusedId = active && active !== document\.body && active\.id \? active\.id : null;/

    assert live =~
             ~r/if \(id === null \|\| \(active && active !== document\.body\)\) return;\s*const el = document\.getElementById\(id\);\s*if \(el !== null\) el\.focus\(\);/

    # A data pulse that re-keys the grid's entries keeps every item's id, and pushes no focus.
    board = Moves.mount(context, :grid, 480)
    before = render(board.view)
    _ = Moves.snapshot(board, %{}, [-1 | Enum.to_list(0..479)])
    after_move = render(board.view)

    for id <- ["g5", "g200", board.instance],
        do: assert(before =~ ~s(id="#{id}") and after_move =~ ~s(id="#{id}"))

    refute_push_event(board.view, "mw:focus", %{})

    # A live navigation: the new page's h1, focusable, unless focus is inside a persistent
    # region; the title announced on the runtime's own element.
    assert live =~ ~S|window.addEventListener("phx:page-loading-stop", navigated);|
    assert "watchNavigation" in JsText.top_calls(live)
    assert live =~ ~S{if (!detail || detail.kind !== "redirect") return;}
    assert live =~ ~s(const PERSISTENT = "[data-mw-persistent]";)
    assert live =~ ~r/if \(!kept\) \{\s*const heading = document\.querySelector\("h1"\);/

    assert live =~
             ~S|if (!heading.hasAttribute("tabindex")) heading.setAttribute("tabindex", "-1");|

    assert live =~
             ~s|announce(liveElement(), { name: "page", text: document.title, politeness: "polite" })|

    # focus/2 pushes the id; the live module focuses its element, and nothing for a missing one.
    {:ok, view, _html} = visit(context, [{:hooked, []}])
    assert call(view, &Macaw.Live.focus(&1, "hooked-cards-hook")) == :ok
    assert_push_event(view, "mw:focus", %{id: "hooked-cards-hook"})

    assert live =~
             ~s|const el = typeof pushed.id === "string" ? document.getElementById(pushed.id) : null;\n  if (el !== null) el.focus();|

    for bad <- ["", nil, :id],
        do:
          assert(call(view, &Macaw.Live.focus(&1, bad)) == {:error, [{[:id], {:type, :string}}]})

    assert Macaw.Live.focus(%Phoenix.LiveView.Socket{}, "x") ==
             {:error, [{[:socket], {:type, :socket}}]}

    # A system update moves nothing: the only focus the server pushes is focus/2's.
    assert Regex.scan(~r/push_event\(socket, "mw:focus"/, File.read!("lib/macaw/live/client.ex"))
           |> length() == 1
  end
end
