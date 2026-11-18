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
  # `Macaw.Page.steps/2` and the message), and the host's `follow/3` of it 31,500, the
  # target page validated for its plan.
  @step 8_000
  @follow 60_000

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
end
