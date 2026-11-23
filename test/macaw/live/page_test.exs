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

  defp region_page(region), do: Macaw.Live.Page.get(:sys.get_state(region.pid, :infinity).socket)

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
    await({:DOWN, ^ref, :process, ^tally, _reason})
    info = Macaw.Live.info(ask(view, & &1))
    refute info.surfaces["logs_pane"].shown
    assert info.surfaces["logs_pane"].cells == %{}
    assert info.surfaces["logs_pane"].state["level"] == "error"
    assert render(view) =~ "Overview here"

    # Opened again, it renders the state it kept.
    open(view, "logs")
    assert render(view) =~ ~r/id="logs_pane-shown_level"[^>]*>.*error/s
  end

  # Measured 2026-11-18 and pinned, counted (`Macaw.Live.Test.Work.gate/1`) on the handler's
  # path over the page's socket in a process of its own: a `:page` write on one of three
  # surfaces sharing it costs the page 9,821 reductions on a page of 5 surfaces and of
  # 50 alike, the event applied, its others read from the page DAG's index
  # (`Macaw.Page.Graph.sharing/2`), each put the value and its pulse run, and the value
  # published on the page's edge. A walk of the page's surfaces, as before macaw_live#62,
  # cost 10,413 on 5 surfaces and 26,591 on 50. The owner's put alone (`Macaw.Live.Scopes.put/3`)
  # into the registered states sharing it costs 934 reductions with 5 registered and with
  # 50; the walk cost 1,287 and 11,322.
  @page_write 20_000
  @owner_put 2_000

  # test: live-edges-scopes
  @tag verifies: ["spec/04-cross-process.md#live-edges-scopes"]
  test "a :page write reaches exactly the surfaces sharing it, found by the page DAG's index, at a cost on the handler's path independent of the page's surfaces",
       context do
    [small, large] = for n <- [5, 50], do: page_write(context, n)

    assert small <= @page_write
    assert large <= @page_write
    assert large <= small * 1.05
  end

  # The cost of a `:page` write on share_1 of a page of n surfaces, and the surfaces it
  # moved: exactly the three sharing `zoom`.
  defp page_write(context, n) do
    {:ok, view, _html} = visit_page(context, {:sharing, n})
    settle(view)
    before = page(view).surfaces
    params = mw("share_1-picker_zoom", "pick", %{"v" => "near"})
    socket = ask(view, & &1)
    {spent, {:halt, _socket}} = Work.gate(fn -> Page.handle_event("mw-event", params, socket) end)

    render_hook(view, "mw-event", params)
    settle(view)
    held = page(view).surfaces
    moved = for {name, h} <- held, h.state.values != before[name].state.values, do: name
    assert Enum.sort(moved) == ["share_1", "share_2", "share_3"]
    assert Enum.map(moved, &held[&1].state.values["zoom"]) == ["near", "near", "near"]
    assert held["share_4"].state.values["other"] == "all"
    if n == 5, do: loose_write(context, view)
    spent
  end

  # A surface `mount/3` mounts beside the page's, which its DAG doesn't hold, declaring
  # `zoom` at `:page`: a write on a DAG surface reaches it, and its own write reaches the
  # DAG's sharers.
  defp loose_write(context, view) do
    [loose] = Paned.sharing(4) |> Enum.take(1) |> Enum.map(&%{&1 | name: "loose"})
    {_page, env} = Paned.mount({:sharing, 5}, context.live, clock: {Manual, context.clock})
    env = Keyword.drop(env, [:surfaces, :pages])

    :ok =
      run(view, fn socket ->
        {:ok, socket} = Macaw.Live.mount(socket, loose, env)
        {:ok, socket}
      end)

    settle(view)
    assert page(view).surfaces["loose"].state.values["zoom"] == "near"

    render_hook(view, "mw-event", mw("share_2-picker_zoom", "pick", %{"v" => "far"}))
    settle(view)
    zooms = fn -> for s <- ~w(loose share_1 share_2 share_3), do: zoom(view, s) end
    assert zooms.() == ~w(far far far far)

    render_hook(view, "mw-event", mw("loose-picker_zoom", "pick", %{"v" => "wide"}))
    settle(view)
    assert zooms.() == ~w(wide wide wide wide)
  end

  defp zoom(view, surface), do: page(view).surfaces[surface].state.values["zoom"]

  # test: live-edges-scopes
  @tag verifies: ["spec/04-cross-process.md#live-edges-scopes"]
  test "the page's :page owner puts a write into exactly the registered states sharing it, by the page DAG's index, and into a registered state the DAG doesn't hold; its cost is independent of the states registered",
       context do
    [small, large] =
      for n <- [5, 50] do
        {:ok, view, _html} = visit_page(context, {:sharing, n})
        settle(view)
        page = page(view)
        graph = page.place.graph
        states = Map.new(page.surfaces, fn {name, held} -> {name, held.state} end)

        # Every surface's state registered but the writer's, and share_2's again under a
        # name the DAG doesn't hold.
        owner =
          states
          |> Map.delete("share_1")
          |> Map.put("loose", states["share_2"])
          |> Enum.reduce(Macaw.Live.Scopes.new(:page, :key, graph: graph), fn {name, state},
                                                                              owner ->
            {owner, _state, _publication} = Macaw.Live.Scopes.register(owner, name, state)
            owner
          end)

        assert MapSet.to_list(owner.unindexed) == ["loose"]
        values = %{"zoom" => "far"}

        {spent, {owner, publication}} =
          Work.gate(fn -> Macaw.Live.Scopes.put(owner, values, "share_1") end)

        assert {:macaw_live, :edge, :key, _seq, ^values} = publication

        moved =
          for {name, state} <- owner.states,
              state.values != Map.get(states, name, states["share_2"]).values,
              do: name

        assert Enum.sort(moved) == ["loose", "share_2", "share_3"]
        assert Enum.map(Enum.sort(moved), &owner.states[&1].values["zoom"]) == ~w(far far far)
        spent
      end

    assert large <= @owner_put
    assert large <= small * 1.05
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
