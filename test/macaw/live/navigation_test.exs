defmodule Macaw.Live.NavigationTest do
  # Navigation (spec/01 §9): a `navigate` action's step handed to the host's navigation
  # behavior after its event's state changes are rendered, `Macaw.Live.Navigation.Message`
  # by default, and `Macaw.Live.Navigation.follow/3` answering whether it is live. Every
  # wait is on a message, never a sleep.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Live.Clock.Manual
  alias Macaw.Live.Page
  alias Macaw.Live.Test.Work

  setup :start_live

  defp visit_page(context, key, overrides \\ []) do
    overrides = Keyword.put_new(overrides, :clock, {Manual, context.clock})
    session = %{"live" => context.live, "page" => {key, overrides}, "test" => self()}
    visit_with(session, "/page")
  end

  defp mw(cell, value) do
    mw =
      JSON.encode!(%{"instance" => "home-" <> cell, "name" => "pick", "value" => %{"v" => value}})

    %{"mw" => mw}
  end

  defp pick(view, cell, value), do: render_hook(view, "mw-event", mw(cell, value))

  # Measured 2026-11-18 and pinned, each counted (`Macaw.Live.Test.Work.gate/1`) in a process
  # of its own: a pick that selects and navigates costs the runtime 4,240 reductions on the
  # handler's path to the step sent (the event read and applied, its pulse and update,
  # `Macaw.Page.steps/2` and the message), and the host's `follow/3` of it 260, the target
  # looked up, its params checked (`Macaw.Page.href/2`) and its validated plan compared.
  # It cost 31,470 when it validated the target for its plan: 31,200 of them
  # `Macaw.Page.validate/3`, the target's four surfaces 22,250, its template stack 3,700
  # and its graph, exports and fills the rest (macaw_live#57).
  @step 8_000
  @follow 600

  # test: live-proc-navigate
  @tag verifies: ["spec/01-processes.md#live-proc-navigate"]
  test "a navigate action's step reaches the host's handle_info as {:macaw_live, :navigate, target, params} after the set actions of the same event are rendered; a behavior answering faults leaves the page and reports them",
       context do
    # Its body is a function of its own: a fun in a test this long names an atom too long.
    navigate(context)
  end

  defp navigate(context) do
    {:ok, view, _html} = visit_page(context, :home)
    settle(view)
    region = find_live_child(view, "mw-region-sidebar")

    # The step reaches the host's handle_info after the selection it makes is rendered:
    # the update the set action sent is ahead of it in the page's mailbox, so the client
    # holds the selection when the host takes the step. The step is a message the page
    # sends itself while it handles the pick, so it is handled, and the host has told the
    # test, before the page answers settle/1's ask: the test waits on the page, never a
    # receive's timeout.
    pick(view, "picker", "db")
    settle(view)
    assert_received {:navigated, "twin", %{"service" => "db"}}
    assert render(view) =~ ~r/id="home-shown_focus"[^>]*>.*db/s

    # The pick's own work, counted on the handler's path over the page's socket in a
    # process of its own: nothing else the page process handles (its region's joins and
    # edges, a turn's tail) is counted.
    socket = ask(view, & &1)
    params = mw("picker", "db2")
    {spent, {:halt, _socket}} = Work.gate(fn -> Page.handle_event("mw-event", params, socket) end)
    assert spent <= @step

    # The same plan is a live navigation, another a full load; the URL is the target's.
    socket = ask(view, & &1)

    {spent, follow} =
      Work.gate(fn -> Macaw.Live.Navigation.follow(socket, "twin", %{"service" => "db"}) end)

    assert follow == {:ok, %{href: "/twin/db", live: true}}
    assert spent <= @follow

    pick(view, "away", "api")
    settle(view)
    assert_received {:navigated, "detail", %{"service" => "api"}}

    assert Macaw.Live.Navigation.follow(socket, "detail", %{"service" => "api"}) ==
             {:ok, %{href: "/detail/api", live: false}}

    assert Macaw.Live.Navigation.follow(socket, "home", %{}) ==
             {:ok, %{href: "/home", live: true}}

    assert Macaw.Live.Navigation.follow(socket, "nowhere", %{}) ==
             {:error, [{[:target], {:unknown_page, "nowhere"}}]}

    assert {:error, [{[:params, "service"], _reason} | _]} =
             Macaw.Live.Navigation.follow(socket, "twin", %{})

    # The page took no step of its own: it is where it was, its region the same process.
    assert Process.alive?(view.pid) and Process.alive?(region.pid)
    assert Macaw.Live.info(ask(view, & &1)).surfaces["home"].navigation == []

    # A behavior answering faults leaves the page where it is and reports them.
    {:ok, view, _html} =
      visit_page(context, :home, navigation: {Macaw.Live.Test.Refusing, :closed})

    settle(view)
    pick(view, "picker", "api")
    settle(view)
    refute_received {:navigated, _target, _params}
    assert render(view) =~ ~r/id="home-shown_focus"[^>]*>.*api/s
    info = Macaw.Live.info(ask(view, & &1))
    assert info.surfaces["home"].navigation == [{[:navigate, "twin"], :closed}]
    assert info.surfaces["home"].state["focus"] == "api"
  end

  # test: live-proc-navigate-once
  @tag verifies: ["spec/01-processes.md#live-proc-navigate-once"]
  test "follow/3 to a target of one surface and to one of forty costs the same pinned reductions, its params' check and a lookup, never a validation; validate_pages/1 answers each page validated or every page's faults at once by its name, and a mount's pages: that aren't its answer are refused",
       context do
    # Its body is a function of its own: a fun in a test this long names an atom too long.
    navigate_once(context)
  end

  defp navigate_once(context) do
    # The host validated its targets once, `wide` among them at one surface and at forty;
    # each follow is counted on its own path over the page's socket.
    spent =
      for n <- [1, 40] do
        {:ok, view, _html} = visit_page(context, :home, wide: n)
        settle(view)
        socket = ask(view, & &1)
        params = %{"service" => "db"}

        {spent, followed} =
          Work.gate(fn -> Macaw.Live.Navigation.follow(socket, "wide", params) end)

        assert followed == {:ok, %{href: "/wide/db", live: false}}
        assert spent <= @follow
        spent
      end

    [one, forty] = spent
    assert forty <= one * 1.01

    # Each page validated, by its name, or every page's faults at once.
    paned = Macaw.Live.Test.Paned
    surfaces = paned.surfaces()
    sources = Macaw.Live.Test.Fixtures.sources()
    registry = Macaw.Live.Test.Regions.registry()
    twin = paned.page(:twin)
    detail = paned.page(:detail)
    env = [pages: %{"twin" => twin, "detail" => detail}, surfaces: surfaces, sources: sources]

    assert {:ok, %{"twin" => %Macaw.Page.Validated{page: ^twin}, "detail" => validated}} =
             Macaw.Live.validate_pages([registry: registry] ++ env)

    assert validated.page == detail

    assert {:ok, ^validated} =
             Macaw.Page.validate(
               detail,
               registry,
               Keyword.put(env, :pages, %{"twin" => twin, "detail" => detail})
             )

    # Surfaces missing: both pages' faults at once, each at its name.
    assert {:error, faults} =
             Macaw.Live.validate_pages(
               registry: registry,
               pages: %{"twin" => twin, "detail" => detail},
               surfaces: Map.delete(surfaces, "side_note"),
               sources: sources
             )

    assert Enum.any?(faults, &match?({[:pages, "detail" | _], _reason}, &1))
    assert Enum.any?(faults, &match?({[:pages, "twin" | _], _reason}, &1))

    assert Macaw.Live.validate_pages(:nope) == {:error, [{[], {:type, :keyword}}]}

    assert Macaw.Live.validate_pages(pages: [], registry: :nope, other: 1) ==
             {:error,
              [
                {[:other], :unknown_key},
                {[:pages], {:type, :map}},
                {[:registry], {:type, :registry}},
                {[:sources], :required},
                {[:surfaces], :required}
              ]}

    # A mount's pages: that aren't validate_pages/1's answer are refused, nothing kept.
    {page, mount_env} = paned.mount(:home, context.live, clock: {Manual, context.clock})

    assert {:error, [{[:pages, "twin"], {:type, :validated_page}}]} =
             Macaw.Live.mount_page(
               %Phoenix.LiveView.Socket{},
               page,
               Keyword.put(mount_env, :pages, %{"twin" => twin})
             )

    assert {:error, [{[:pages, "twin"], {:type, :validated_page}}]} =
             Macaw.Live.mount_page(
               %Phoenix.LiveView.Socket{},
               page,
               Keyword.put(mount_env, :pages, %{"twin" => validated})
             )

    assert {:error, [{[:pages], {:type, :map}}]} =
             Macaw.Live.mount_page(
               %Phoenix.LiveView.Socket{},
               page,
               Keyword.put(mount_env, :pages, [])
             )
  end
end
