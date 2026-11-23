defmodule Macaw.Live.ClientTest do
  # The client (spec/05): the live module and the generated hooks module, read as text
  # where no Node runs (§1's gap), and the markup the runtime renders for the hooks.
  use ExUnit.Case, async: true
  use ExUnitProperties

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
    refute live =~ ~r/\bqueue\b|INTERVAL/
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

  # JSON values as LiveView decodes a client's params into them.
  defp json do
    leaf = one_of([integer(), float(), string(:printable), boolean(), constant(nil)])

    tree(leaf, fn child ->
      one_of([
        list_of(child, max_length: 4),
        map_of(string(:alphanumeric, max_length: 6), child, max_length: 4)
      ])
    end)
  end

  # Params of each runtime event, mostly malformed: other shapes, unknown instances,
  # sizes out of range, fields of other types.
  defp params(instance) do
    entry =
      one_of([
        json(),
        fixed_list([one_of([constant(instance), string(:alphanumeric)]), json(), json()]),
        fixed_list([
          constant(instance),
          one_of([integer(-10..200_000), float()]),
          integer(-10..200_000),
          json()
        ])
      ])

    one_of([
      json(),
      fixed_map(%{"font" => json(), "sizes" => one_of([json(), list_of(entry, max_length: 4)])}),
      fixed_map(%{
        "instance" => one_of([constant(instance), json()]),
        "name" => json(),
        "payload" => json()
      }),
      fixed_map(%{"id" => json(), "key" => json()})
    ])
  end

  # live-client-wire-rule
  @tag verifies: ["spec/05-client.md#live-client-wire-rule"]
  test "mw-size from the surface hook sets each cell's measured size, recomputes its budgets and reaches a contained cell as size/2; a ratio in a hook's report is dropped while the context has none; mw-request for a declared name reaches the instance's cell and its answer is pushed as mw:answer once the request transition exists, and is dropped before; a component hook's macaw:size replaces the surface's measurement of its instance; malformed params, unknown instances and sizes out of range are dropped over generated params, never a raise; mw-shortcut changes the preference",
       context do
    wire(context)
  end

  defp wire(context) do
    live = JsText.code(JsText.live())
    s = "w#{System.unique_integer([:positive])}"
    honors = "#{s}-honors"
    {:ok, view, _html} = visit(context, [{{:sized, s}, [metrics: 3_000, ceiling: 2_000]}])
    settle(view)
    assert length(cell(view, honors).assigns.value.rows) == 600

    # mw-size: the cell's context takes the size, measured, and the root font size; its
    # budget is recomputed at it (half a row a pixel) and the contained value is given it
    # through size/2.
    render_hook(view, "mw-size", %{"font" => 18, "sizes" => [[honors, 2_400, 64]]})
    settle(view)
    held = cell(view, honors)
    assert held.assigns.context.size == {2_400, 64}
    assert held.assigns.context.measured
    assert held.assigns.context.root_font_size == 18
    assert length(held.assigns.value.rows) == 1_200
    assert {:size, {2_400, 64}} in held.assigns.value.log
    assert page(view).surfaces[s].sizes["honors"] == {2_400, 64}

    # The context carries a pixel ratio (macaw_component 0.12), so a hook's reported ratio,
    # the entry's fourth element, is taken; one that is no ratio is dropped, the size kept.
    render_hook(view, "mw-size", %{"font" => 18, "sizes" => [[honors, 2_400, 64, 2]]})
    settle(view)
    assert cell(view, honors).assigns.context.ratio == 2
    render_hook(view, "mw-size", %{"sizes" => [[honors, 1_200, 64, "3"]]})
    settle(view)
    assert cell(view, honors).assigns.context.ratio == 2
    assert cell(view, honors).assigns.context.size == {1_200, 64}

    # Out of range and unknown: dropped, nothing moved.
    for sizes <- [
          [[honors, 0, 64]],
          [[honors, 100_001, 64]],
          [["nowhere", 640, 64]],
          [[honors, "640", 64]],
          [honors]
        ] do
      render_hook(view, "mw-size", %{"sizes" => sizes})
      settle(view)
      assert cell(view, honors).assigns.context.size == {1_200, 64}
    end

    # The live module's half: one ResizeObserver over every .mw-cell child with an id, a
    # size pushed once it has held 150 ms and moved a pixel, with the root font size; a
    # component hook's macaw:size taken for its instance, which is then no longer observed.
    assert live =~ ~s|this.el.querySelectorAll(".mw-cell[id]")|
    assert live =~ "const HOLD_MS = 150;"
    assert live =~ ~r/Math\.abs\(last\[0\] - entry\[0\]\) >= 1/
    assert live =~ ~s|this.pushEvent(names.size, { font, sizes });|
    assert live =~ ~s|const SIZE_EVENT = "macaw:size";|
    assert live =~ ~s|event.target.closest("[data-mw-instance]")|
    assert live =~ ~r/if \(this\.observer !== null\) this\.observer\.unobserve\(cell\);/
    assert live =~ "if (typeof detail.ratio === \"number\") entry.push(detail.ratio);"

    assert live =~
             ~r/if \(this\.watched\.has\(cell\) \|\| this\.reported\.has\(cell\.id\)\) continue;/

    # mw-request: a declared name reaches the contained cell and its answer is pushed as
    # mw:answer (the request transition is macaw_component 0.12's); anything else is dropped.
    q = "q#{System.unique_integer([:positive])}"
    ticker = "#{q}-ticker"
    {:ok, ticking, _html} = visit(context, [{{:ticking, q}, []}])
    settle(ticking)
    request = %{"instance" => ticker, "name" => "echo", "payload" => %{"key" => "ArrowLeft"}}
    render_hook(ticking, "mw-request", request)
    settle(ticking)
    assert_push_event(ticking, "mw:answer", %{instance: ^ticker, name: "echo", answer: answer})
    assert answer == %{"payload" => %{"key" => "ArrowLeft"}, "ticks" => 0}

    big = String.duplicate("x", 8_200)

    for dropped <- [
          %{request | "name" => "undeclared"},
          %{request | "instance" => "#{q}-picker"},
          %{request | "instance" => "nowhere"},
          %{request | "payload" => big},
          %{"instance" => ticker}
        ] do
      render_hook(ticking, "mw-request", dropped)
      settle(ticking)
      refute_push_event(ticking, "mw:answer", %{})
    end

    socket = Macaw.Live.Test.Host.ask(ticking, & &1)
    assert Macaw.Live.Client.request(socket, %{request | "payload" => {:tuple}}) == :error

    assert Macaw.Live.Client.request(socket, request) ==
             {:ok, {ticker, "echo", %{"key" => "ArrowLeft"}}}

    # mw-shortcut: the viewer's preference changed, the dialog re-rendered with it; a
    # remap onto a used key, an unknown id and malformed params change nothing.
    {:ok, keyed, _html} = visit(context, [{:hooked, []}])
    render_hook(keyed, "mw-shortcut", %{"id" => "hooked-cards.next", "key" => "x"})
    assert page(keyed).shortcuts.preference == %{"hooked-cards.next" => "x"}
    assert render(keyed) =~ ~s(data-mw-shortcut="hooked-cards.next" data-mw-key="x")

    for refused <- [
          %{"id" => "hooked-cards.next", "key" => "?"},
          %{"id" => "nowhere", "key" => "y"},
          %{"id" => 3},
          %{"key" => "y"}
        ] do
      render_hook(keyed, "mw-shortcut", refused)
      assert page(keyed).shortcuts.preference == %{"hooked-cards.next" => "x"}
    end

    render_hook(keyed, "mw-shortcut", %{"id" => "hooked-cards.next"})
    assert page(keyed).shortcuts.preference == %{"hooked-cards.next" => nil}
    refute render(keyed) =~ ~s(data-mw-key="x")

    # Over generated params, every reader answers and every event is dropped or taken,
    # never a raise: the view lives on.
    check all(
            given <- params(honors),
            event <- member_of(["mw-size", "mw-request", "mw-shortcut"]),
            max_runs: 150
          ) do
      sizes = Macaw.Live.Test.Host.ask(view, &Macaw.Live.Client.sizes(&1, given))
      assert %{font: _font, sizes: list} = sizes

      assert Enum.all?(list, fn {i, {w, h}, r} ->
               i == honors and is_number(w) and w >= 1 and w <= 100_000 and is_number(h) and
                 h >= 1 and h <= 100_000 and (r == nil or (r > 0 and r <= 16))
             end)

      assert match?(
               {:ok, {^honors, _name, _payload}},
               Macaw.Live.Test.Host.ask(view, &Macaw.Live.Client.request(&1, given))
             ) or Macaw.Live.Test.Host.ask(view, &Macaw.Live.Client.request(&1, given)) == :error

      true

      assert match?({:ok, {_, _}}, Macaw.Live.Client.shortcut(given)) or
               Macaw.Live.Client.shortcut(given) == :error

      if is_map(given), do: render_hook(view, event, given)
      assert Process.alive?(view.pid)
    end
  end

  # live-client-never-rule
  @tag verifies: ["spec/05-client.md#live-client-never-rule"]
  test "over a session of hovering, brushing and resizing, the only messages to the server are mw-event, mw-size, mw-shortcut and mw-request; no file the runtime serves contains eval, new Function or a style attribute in markup; every script and import url is same-origin",
       context do
    never(context)
  end

  defp never(context) do
    live = JsText.code(JsText.live())
    client = JsText.code(JsText.client())
    {:ok, hooks} = Hooks.module(Fixtures.registry())

    # What the client sends: the live module pushes mw-size, the stream's ask for segments
    # again (mw-request, spec/05 §9.4) and a live table's range event (mw-event, §10), the
    # client module's emit and request push mw-event and mw-request, and the dialog's forms
    # send mw-shortcut. No pointer motion and no bus value is ever pushed.
    assert Regex.scan(~r/pushEvent\(([^,]+),/, live) |> Enum.map(&Enum.at(&1, 1)) == [
             "names.request",
             "names.event",
             "names.size"
           ]

    assert Regex.scan(~r/pushEvent\(([^,]+),/, client) |> Enum.map(&Enum.at(&1, 1)) == [
             "EVENT_NAME",
             "REQUEST_EVENT"
           ]

    assert client =~ "const EVENT_NAME = 'mw-event';"
    assert client =~ "const REQUEST_EVENT = 'mw-request';"
    refute live =~ ~r/pointermove|mousemove|pointerover|mouseover|wheel/

    {:ok, view, _html} = visit(context, [{:hooked, []}])
    html = render(view)

    submits =
      Regex.scan(~r/phx-(?:submit|click|change)="([^"]+)"/, html)
      |> Enum.map(&Enum.at(&1, 1))
      |> Enum.uniq()

    assert submits == ["mw-shortcut"]

    # Nothing evaluated, no inline style, nothing from another origin, in any file the
    # runtime serves or any markup it writes.
    for source <- [live, client, hooks] do
      refute source =~
               ~r/\beval\s*\(|new\s+Function\b|setAttribute\(\s*["']style|innerHTML|insertAdjacentHTML|document\.write/
    end

    refute html =~ ~r/\sstyle=|<style|<script/
    refute html =~ ~r/\son[a-z]+="/

    for source <- [live, client, hooks],
        {_names, url} <- JsText.imports(source),
        do: assert(String.starts_with?(url, "/") and not String.starts_with?(url, "//"), url)

    for url <- Regex.scan(~r/(?:src|href)="([^"]+)"/, html) |> Enum.map(&Enum.at(&1, 1)),
        do: refute(url =~ ~r{^(?:[a-z]+:)?//}i, url)
  end

  # live-client-range-rule
  @tag verifies: ["spec/05-client.md#live-client-range-rule"]
  test "a live table's gaps count the rows not drawn with no inline style, and the hook's range event moves the range; the surface hook sizes the gaps through the CSSOM, reads a scroll once a frame and once settled, and pushes range once a first when the rows leave the inner half",
       context do
    range(context)
  end

  # The rows each of a render's gaps counts, in order.
  defp gaps(html) do
    for [_, n] <-
          Regex.scan(
            ~r/<tbody class="mw-gap" data-mw-gap="(\d+)" aria-hidden="true"><\/tbody>/,
            html
          ),
        do: String.to_integer(n)
  end

  defp range(context) do
    s = "scroll#{System.unique_integer([:positive])}"
    mounts = [{{:big_table, s}, [ceiling: 5_000, row_height: 640, debounce: 0]}]
    {:ok, view, _html} = visit(context, mounts)
    settle(view)
    instance = "#{s}-table"
    held = fn -> page(view).surfaces[s].cells["table"].placed.range end

    # The markup the hook reads: two gaps counting the rows before and after the range,
    # sized by nothing in markup.
    {from, count, total} = held.()
    html = render(view)
    assert gaps(html) == [from, total - from - count]
    refute html =~ ~r/\sstyle=/

    # The hook's push as it builds it, past the rows drawn: the range moves to hold the
    # first row asked, and the gaps count the rest.
    first = from + count

    mw =
      JSON.encode!(%{"instance" => instance, "name" => "range", "value" => %{"first" => first}})

    render_hook(view, "mw-event", %{"mw" => mw})
    settle(view)
    {moved, drawn, ^total} = held.()
    assert moved > from and moved <= first and first < moved + drawn
    assert gaps(render(view)) == [moved, total - moved - drawn]

    # The hook (spec/05 §10), read as text where no browser runs (§1's gap).
    live = JsText.code(JsText.live())
    assert live =~ ~s|const GAP = "tbody.mw-gap[data-mw-gap]";|
    assert live =~ ~s|const RANGE = "range";|
    assert live =~ "const SETTLE_MS = 100;"
    # Sized through the CSSOM, never a style attribute, at the first drawn row's height.
    assert live =~ "const px = `${gapRows(gap) * height}px`;"
    assert live =~ ~r/gap\.style\.display = "block";\s*gap\.style\.height = px;/
    assert live =~ "const h = tr === null ? 0 : tr.offsetHeight;"
    assert live =~ "return h > 0 ? h : 2 * (rootFont() || 16);"
    # Every scroll, read once a frame and once settled.
    assert live =~
             ~s|document.addEventListener("scroll", this.onScroll, { capture: true, passive: true });|

    assert live =~
             ~r/this\.frame = requestAnimationFrame\(\(\) => \{\s*this\.frame = null;\s*this\.ranged\(\);/

    assert live =~
             ~r/this\.settle = setTimeout\(\(\) => \{\s*this\.settle = null;\s*this\.ranged\(\);\s*\}, SETTLE_MS\);/

    # The first visible row from the rows above the viewport, and the inner half.
    assert live =~ "Math.floor(offset / height)"
    assert live =~ "const quarter = Math.floor(count / 4);"

    assert live =~
             "(from > 0 && first < from + quarter) || (from + count < total && first + visible > from + count - quarter)"

    # The table's own event, once a first, from its cell's instance.
    assert live =~ ~s|const cell = table.closest(".mw-cell[id]");|
    assert live =~ "this.asked.get(live.instance) === first"
    assert live =~ "JSON.stringify({ instance: live.instance, name: RANGE, value: { first } })"
    assert live =~ "this.pushEvent(names.event, { mw });"
    # Sized again in every patch's frame; let go of on destroy.
    assert live =~ ~r/updated\(\) \{\s*this\.observe\(\);\s*this\.ranged\(\);/
    assert live =~ ~s|document.removeEventListener("scroll", this.onScroll, { capture: true });|
    assert live =~ "if (this.frame !== null) cancelAnimationFrame(this.frame);"
    assert live =~ "if (this.settle !== null) clearTimeout(this.settle);"
  end
end
