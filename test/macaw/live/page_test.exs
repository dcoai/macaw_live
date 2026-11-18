defmodule Macaw.Live.PageTest do
  # Pages, regions and containers (spec/01 §8): a page mounted with
  # `Macaw.Live.mount_page/3`, its main region's surfaces in its process, its persistent
  # region in its own, and a container's panes computing eagerly and rendering lazily.
  # Every wait is on a message or a state asked again after a yield, never a sleep.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Live.Clock.Manual
  alias Macaw.Live.Page
  alias Macaw.Live.Test.Work
  alias Macaw.Live.Test.Paned

  setup :start_live

  defp visit_page(context, key, overrides \\ []) do
    overrides = Keyword.put_new(overrides, :clock, {Manual, context.clock})
    session = %{"live" => context.live, "page" => {key, overrides}, "test" => self()}
    visit_with(session, "/page")
  end

  defp mw(instance, name, value),
    do: %{"mw" => JSON.encode!(%{"instance" => instance, "name" => name, "value" => value})}

  defp open(view, pane) do
    render_hook(view, "mw-event", mw("home-views", "open", %{"open" => pane}))
    settle(view)
  end

  defp region(view) do
    _html = render(view)
    find_live_child(view, "mw-region-sidebar")
  end

  defp region_page(region), do: Macaw.Live.Page.get(:sys.get_state(region.pid).socket)

  # Measured 2026-11-18 and pinned, counted (`Macaw.Live.Test.Work.gate/1`) on the handler's
  # path: opening the logs pane (three cells, one contained) costs the runtime 15,100
  # reductions, its readers joined and its turn awaited, its cells' proofs set up, the
  # contained cell started and the container's update sent; the cells' own renders in their
  # proofs, the turn's fetch and LiveView's diff are other work.
  @open 30_000

  # test: live-proc-page-mount
  @tag verifies: ["spec/01-processes.md#live-proc-page-mount"]
  test "a page mounts each region's surfaces in its process, a persistent region in its own; a cycle across surfaces is refused naming its members; a closed pane's surface computes what another surface reads and starts no cell until it opens, and its state survives closing",
       context do
    # Its body is a function of its own: a fun in a test this long names an atom too long.
    page_mount(context)
  end

  defp page_mount(context) do
    {:ok, view, _html} = visit_page(context, :home)
    settle(view)

    # Main's surface and its panes in the page's process; the sidebar in the region's.
    page = page(view)
    assert Enum.sort(Map.keys(page.surfaces)) == ["home", "logs_pane", "overview_pane"]
    r = region(view)
    until(fn -> Map.keys(region_page(r).surfaces) == ["side_note"] end)
    assert r.pid != view.pid
    assert render(r) =~ "kept"

    # A cycle across two surfaces is refused at mount, naming both.
    {page_doc, env} = Paned.mount(:cycle, context.live, clock: {Manual, context.clock})

    assert {:error, faults} =
             Macaw.Live.mount_page(%Phoenix.LiveView.Socket{}, page_doc, env)

    assert [{_path, {:cycle, nodes}}] = faults
    named = for {_kind, surface, _name} <- nodes, uniq: true, do: surface
    assert Enum.sort(named) == ["loop_a", "loop_b"]

    # The logs pane is closed: its state is held and its export reaches home's mirror,
    # but it has no cell, no reader and no contained process, and nothing of it renders.
    info = Macaw.Live.info(ask(view, & &1))
    assert info.surfaces["overview_pane"].shown
    refute info.surfaces["logs_pane"].shown
    assert info.surfaces["logs_pane"].cells == %{}
    assert info.surfaces["logs_pane"].state["level"] == "warn"
    assert info.surfaces["home"].state["noted"] == "warn"
    refute Enum.any?(Map.keys(page.instances), &String.starts_with?(&1, "logs_pane-"))
    refute Enum.any?(Map.keys(page.readers), &String.starts_with?(&1, "logs_pane-"))
    html = render(view)
    assert html =~ "Overview here"
    refute html =~ ~s(id="logs_pane-shown_level")

    # A closed pane computes: an event on its state moves the export another surface reads.
    {:ok, event} =
      Macaw.State.event(
        page.surfaces["logs_pane"].validated,
        %{
          "mw" =>
            JSON.encode!(%{
              "instance" => "logs_pane-picker_level",
              "name" => "pick",
              "value" => %{"v" => "info"}
            })
        },
        Macaw.Live.Test.Fixtures.now()
      )

    :ok =
      run(view, fn socket ->
        {:ok, socket} = Macaw.Live.apply(socket, "logs_pane", event)
        {:ok, socket}
      end)

    settle(view)
    assert Macaw.Live.info(ask(view, & &1)).surfaces["home"].state["noted"] == "info"
    assert render(view) =~ ~r/id="home-shown_noted"[^>]*>.*info/s
    assert page(view).surfaces["logs_pane"].cells == %{}

    # Opening it is a view change: its cells render then and its contained cell starts;
    # the pane it replaces stops rendering. Its cost is the open's own work, counted on the
    # handler's path over the page's socket in a process of its own, so nothing else the
    # page process handles is counted.
    params = mw("home-views", "open", %{"open" => "logs"})
    socket = ask(view, & &1)
    {spent, {:halt, _socket}} = Work.gate(fn -> Page.handle_event("mw-event", params, socket) end)
    assert spent <= @open
    render_hook(view, "mw-event", params)
    settle(view)
    until(fn -> page(view).surfaces["logs_pane"].cells["tally"].drawn == :ok end)

    page = page(view)
    assert page.surfaces["home"].state.values["views.open"] == "logs"
    tally = page.surfaces["logs_pane"].cells["tally"].pid
    assert is_pid(tally)
    assert page.surfaces["overview_pane"].cells == %{}
    html = render(view)
    assert html =~ ~r/id="logs_pane-shown_level"[^>]*>.*info/s
    refute html =~ "Overview here"

    # Its cells take events as any surface's, and closing it keeps its state.
    render_hook(view, "mw-event", mw("logs_pane-picker_level", "pick", %{"v" => "error"}))
    settle(view)
    assert render(view) =~ ~r/id="logs_pane-shown_level"[^>]*>.*error/s
    ref = Process.monitor(tally)
    open(view, "overview")
    assert_receive {:DOWN, ^ref, :process, ^tally, _reason}
    info = Macaw.Live.info(ask(view, & &1))
    refute info.surfaces["logs_pane"].shown
    assert info.surfaces["logs_pane"].cells == %{}
    assert info.surfaces["logs_pane"].state["level"] == "error"
    assert render(view) =~ "Overview here"

    # Opened again, it renders the state it kept.
    open(view, "logs")
    assert render(view) =~ ~r/id="logs_pane-shown_level"[^>]*>.*error/s
  end

  # test: live-proc-page-socketless
  @tag verifies: ["spec/01-processes.md#live-proc-page-socketless"]
  test "before the socket connects, a surface mirroring another's export renders the export's value, and the restored value when persistence restores the exported state",
       context do
    # Its body is a function of its own: a fun in a test this long names an atom too long.
    socketless_mirrors(context)
  end

  defp socketless_mirrors(context) do
    # home's `noted` mirrors the closed logs_pane's export `level`, initially "warn".
    assert noted(static_page(context, [])) == "warn"

    # The viewer's carrier restores `level` at mount: the mirror shows the restored value.
    restored = [
      level: :viewer,
      viewer_id: "v1",
      viewer_persistence: [
        module: Macaw.State.Persistence.Session,
        carrier: %{"logs_pane" => %{"level" => "error"}}
      ]
    ]

    assert noted(static_page(context, restored)) == "error"

    # A value the export's state refuses is not restored, and the mirror keeps the initial.
    refused =
      put_in(restored, [:viewer_persistence, :carrier], %{"logs_pane" => %{"level" => 7}})

    assert noted(static_page(context, refused)) == "warn"
  end

  # The HTTP request's first render of the page, before any socket connects.
  defp static_page(context, overrides) do
    overrides = [clock: {Manual, context.clock}] ++ overrides
    session = %{"live" => context.live, "page" => {:home, overrides}, "test" => self()}
    Macaw.Live.Test.Pages.static(session, "/page")
  end

  # The text the label `home-shown_noted` renders.
  defp noted(html) do
    [_before, rest] = String.split(html, ~s(id="home-shown_noted"), parts: 2)
    [_match, text] = Regex.run(~r/^[^>]*><p>([^<]*)<\/p>/, rest)
    text
  end
end
