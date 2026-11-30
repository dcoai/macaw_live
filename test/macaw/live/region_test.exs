defmodule Macaw.Live.RegionTest do
  # Persistent regions, exports across processes and no cycles (spec/04 §2, §3, §6, §7):
  # a visit of pages mounted with `Macaw.Live.mount_page/3` sharing a `Macaw.Live.Region`
  # over one transport, a navigation replacing the page while the region stays. Every
  # wait is on a message or a state asked again after a yield, never a sleep.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Data.Clock.Manual
  alias Macaw.Live.Test.Regions
  alias Macaw.Page.Graph

  setup :start_live

  # The visit of `pages`, each `{n, {key, overrides}}`, every mount on the test's clock;
  # with `inline: true` the page renders the region itself.
  defp regions(context, pages, opts \\ []) do
    pages =
      Map.new(pages, fn {n, {key, overrides}} ->
        {n, {key, Keyword.put_new(overrides, :clock, {Manual, context.clock})}}
      end)

    session = %{"live" => context.live, "pages" => pages, "inline" => opts[:inline] == true}
    visit_with(session, "/regions")
  end

  # The page shown, `page-<n>`, and the region beside it.
  defp shown(parent, n) do
    _html = render(parent)
    {find_live_child(parent, "page-#{n}"), find_live_child(parent, "mw-region-sidebar")}
  end

  # The region's page value, read from its process's state (the region answers no ask).
  defp held(view), do: Macaw.Live.Page.get(:sys.get_state(view.pid, :infinity).socket)

  defp values(view, s, :region), do: held(view).surfaces[s].state.values
  defp values(view, s, :page), do: page(view).surfaces[s].state.values

  defp mw(instance, value),
    do: %{"mw" => JSON.encode!(%{"instance" => instance, "name" => "pick", "value" => value})}

  defp pick(view, s, state, value) do
    render_hook(view, "mw-event", mw("#{s}-picker_#{state}", %{"v" => value}))
    :ok
  end

  # The region holding `surfaces`, joined to `page`'s exports and the page to its.
  defp joined(page, region, surfaces \\ ["side"]) do
    until(fn ->
      r = held(region)

      Map.keys(r.surfaces) == surfaces and match?(%{pid: pid} when pid == page.pid, r.place.page) and
        Enum.all?(r.place.sources, fn {_h, e} -> e.pid != nil and not e.joining end) and
        Enum.all?(page(page).place.sources, fn {_h, e} -> e.pid != nil and not e.joining end)
    end)
  end

  # test: live-edges-where-rule
  @tag verifies: [
         "spec/04-cross-process.md#live-edges-where-rule",
         "spec/04-cross-process.md#live-edges-regions"
       ]
  test "for a page with a persistent region reading page state and an export, and the page reading the region's export, each crossing binding has exactly one edge and each in-process binding none",
       context do
    # Its body is a function of its own: a fun in a test this long names an atom too long.
    where(context)
  end

  defp where(context) do
    # The page's own template renders the region, as a host's does.
    {:ok, parent, _html} = regions(context, [{1, {:one, []}}], inline: true)
    _html = render(parent)
    p = find_live_child(parent, "page-1")
    _html = render(p)
    r = find_live_child(p, "mw-region-sidebar")
    joined(p, r)

    page = page(p)
    region = held(r)
    graph = page.place.graph
    crossing = Graph.crossing(graph)
    mirrors = for %{via: :mirror} = e <- crossing, do: e

    # The crossing bindings, as macaw's graph marks them: the region's mirror of the page's
    # export, the page's of the region's, and the region's cells reading :page state.
    into_region = %{
      from: {:export, "health", "service"},
      to: {:state, "side", "service"},
      via: :mirror,
      crosses: {:page, {:region, "sidebar"}}
    }

    into_page = %{
      from: {:export, "side", "shown"},
      to: {:state, "health", "noted"},
      via: :mirror,
      crosses: {{:region, "sidebar"}, :page}
    }

    assert Enum.sort(mirrors) == Enum.sort([into_region, into_page])

    paged =
      for %{from: {:state, "side", "zoom"}, crosses: {:page, {:region, "sidebar"}}} = e <-
            crossing,
          do: e

    assert paged != []

    # Each crossing export binding is one edge, its owner's, holding that export alone;
    # each reader joined it once.
    assert Map.keys(page.place.owner.values) == [{"health", "service"}]
    assert Map.keys(region.place.owner.values) == [{"side", "shown"}]
    assert Map.keys(region.place.sources) == [:page]
    assert region.place.sources[:page].edges == [into_region]
    assert Map.keys(page.place.sources) == [{:region, "sidebar"}]
    assert page.place.sources[{:region, "sidebar"}].edges == [into_page]
    assert Map.keys(page.place.readers) == [r.pid]
    assert Map.keys(region.place.readers) == [p.pid]

    # The :page state the region reads is one edge, the page's, joined by its one surface.
    assert {:page, page.place.transport} == page.scopes.owner.edge.key
    assert Map.has_key?(Macaw.Live.Page.info(region).edges, page.scopes.owner.edge.key)
    assert Map.keys(page.scopes.readers) == [r.pid]
    assert page.scopes.readers[r.pid].surfaces == ["side"]

    # An in-process binding has none: echo mirrors health's export in the page's own
    # process, so no edge carries it, and the export it reads is carried to the region
    # alone.
    direct = %{
      from: {:export, "health", "service"},
      to: {:state, "echo", "service"},
      via: :mirror,
      crosses: nil
    }

    assert direct in graph.edges
    refute direct in crossing

    carried =
      Enum.flat_map([page, region], &Enum.flat_map(&1.place.sources, fn {_h, e} -> e.edges end))

    assert Enum.sort(carried) == Enum.sort(mirrors)
    assert Enum.all?(graph.edges -- crossing, &(&1 not in carried))

    # Read directly: echo takes the export at once, the region by its one edge.
    seq = page.place.owner.seq
    pick(p, "health", "filter", "db")
    assert values(p, "echo", :page)["service"] == "db"
    until(fn -> values(r, "side", :region)["service"] == "db" end)
    assert page(p).place.owner.seq == seq + 1
  end

  # test: live-edges-regions-rule
  @tag verifies: ["spec/04-cross-process.md#live-edges-regions-rule"]
  test "a persistent region's contained cell keeps its process and value across a live navigation, its mirrors rejoining the new page and taking its page state; a region refilled differently loses its region state and keeps session state; a region and its page find each other by transport and nothing else",
       context do
    # Its body is a function of its own: a fun in a test this long names an atom too long.
    navigated(context)
  end

  defp navigated(context) do
    {:ok, parent, _html} =
      regions(context, [
        {1, {:one, []}},
        {2, {:two, []}},
        {3, {:three, []}},
        {4, {:one, []}}
      ])

    {p1, r} = shown(parent, 1)
    joined(p1, r)

    # A region and its page find each other by transport and nothing else: each is
    # registered by it, and the region's session holds only its name and the supervisor's.
    transport = ask(p1, & &1.transport_pid)
    registry = Macaw.Live.Supervisor.child(context.live, :registry)
    assert [{p1_pid, _}] = Registry.lookup(registry, {:page, transport})
    assert p1_pid == p1.pid
    assert [{r_pid, _}] = Registry.lookup(registry, {:region, transport, "sidebar"})
    assert r_pid == r.pid
    assert held(r).place.transport == transport

    # The region's own state of each scope, and the page's :page state it reads.
    until(fn -> held(r).surfaces["side"].cells["tally"].drawn == :ok end)
    tally = held(r).surfaces["side"].cells["tally"]
    pick(r, "side", "pick", "p1")
    pick(r, "side", "note", "n1")
    pick(r, "side", "menu", "open")
    pick(p1, "health", "zoom", "near")
    pick(p1, "health", "filter", "db")

    until(fn ->
      v = values(r, "side", :region)
      v["menu"] == "open" and v["zoom"] == "near" and v["service"] == "db"
    end)

    until(fn -> values(p1, "health", :page)["noted"] == "p1" end)

    # A live navigation: the old page ends, the next registers and tells the region, which
    # joins its edges: its :page state the next page's, its own untouched.
    old = watch(p1.pid)
    send(parent.pid, {:navigate, 2})
    {p2, ^r} = shown(parent, 2)
    await({:DOWN, ^old, :process, _pid, _reason})
    joined(p2, r)
    until(fn -> values(r, "side", :region)["zoom"] == "far" end)

    side = held(r).surfaces["side"]
    assert side.cells["tally"].pid == tally.pid
    assert Process.alive?(tally.pid)
    assert Enum.count(side.cells["tally"].assigns.value.log, &(&1 == :init)) == 1
    assert side.state.values["pick"] == "p1"
    assert side.state.values["note"] == "n1"
    assert side.state.values["menu"] == "open"
    assert Macaw.State.identity(side.state, "zoom") == {:ok, {:page, "/two", "zoom"}}
    assert Macaw.State.identity(side.state, "pick") == {:ok, {:region, "sidebar", "pick"}}

    # Its mirrors rejoined the new page: its export now, and its next change.
    until(fn -> values(r, "side", :region)["service"] == "all" end)
    pick(p2, "health", "filter", "api")
    until(fn -> values(r, "side", :region)["service"] == "api" end)
    # And the new page mirrors the region's export at once.
    assert values(p2, "health", :page)["noted"] == "p1"

    # A refill: the next page fills the region differently, so side goes and notes comes.
    before = side.state
    send(parent.pid, {:navigate, 3})
    {p3, ^r} = shown(parent, 3)
    until(fn -> Map.keys(held(r).surfaces) == ["notes"] and held(r).place.page.pid == p3.pid end)
    refute Process.alive?(tally.pid)

    # Side returns: its :region and :surface state gone with the content, its :session state
    # kept by the visit, as `follow/3` of its old state keeps them.
    send(parent.pid, {:navigate, 4})
    {p4, ^r} = shown(parent, 4)
    joined(p4, r)
    returned = held(r).surfaces["side"].state
    region = held(r).place.region
    assert %Macaw.Region{name: "sidebar", persistent: true} = region

    {:ok, followed, _changed} =
      Macaw.State.follow(before, Macaw.Region.kept(region, :refill), %{page: "/one"})

    assert returned.values["pick"] == "none"
    assert returned.values["note"] == "none"
    assert returned.values["menu"] == "open"

    assert Map.take(returned.values, ["pick", "note", "menu"]) ==
             Map.take(followed.values, ["pick", "note", "menu"])
  end

  # test: live-edges-exports-rule
  @tag verifies: ["spec/04-cross-process.md#live-edges-exports-rule"]
  test "a region's surface reading a page surface's export updates when the export changes and not when an internal state does; renaming the internal state behind the export changes no edge",
       context do
    exported(context)
  end

  defp exported(context) do
    {:ok, parent, _html} = regions(context, [{1, {:one, []}}])
    {p, r} = shown(parent, 1)
    joined(p, r)

    # The export changes: the region's mirror follows, one publication.
    pick(p, "health", "filter", "db")
    until(fn -> values(r, "side", :region)["service"] == "db" end)
    seq = page(p).place.owner.seq
    mirrored = held(r).place.sources[:page].mirror.seq
    assert mirrored == seq

    # An internal state changes: nothing is published and nothing reaches the region.
    1 = :erlang.trace(r.pid, true, [:receive])
    pick(p, "health", "internal", "y")
    assert values(p, "health", :page)["internal"] == "y"
    assert page(p).place.owner.seq == seq
    pick(p, "health", "filter", "api")
    next = seq + 1
    key = {:exports, page(p).place.transport, :page}
    await({:trace, _, :receive, {:macaw_live, :edge, ^key, ^next, values}})
    assert values == %{{"health", "service"} => "api"}
    :erlang.trace(r.pid, false, [:receive])
    refute_received {:trace, _, :receive, {:macaw_live, :edge, ^key, ^seq, _values}}
    until(fn -> values(r, "side", :region)["service"] == "api" end)

    # Renaming the internal state behind the export changes no edge: the graph's crossing
    # bindings, and the edges the runtime opens for them, are the same.
    {one, one_surfaces} = Regions.page(:one)
    {renamed, renamed_surfaces} = Regions.page(:renamed)
    env = [sources: Macaw.Live.Test.Fixtures.sources()]

    {:ok, a} = Macaw.Page.validate(one, Regions.registry(), [surfaces: one_surfaces] ++ env)

    {:ok, b} =
      Macaw.Page.validate(renamed, Regions.registry(), [surfaces: renamed_surfaces] ++ env)

    assert Graph.crossing(a.graph) == Graph.crossing(b.graph)

    {:ok, parent2, _html} = regions(context, [{1, {:renamed, []}}])
    {p2, r2} = shown(parent2, 1)
    joined(p2, r2)
    assert Map.keys(page(p2).place.owner.values) == Map.keys(page(p).place.owner.values)
    assert held(r2).place.sources[:page].edges == held(r).place.sources[:page].edges
    pick(p2, "health", "flt", "db")
    until(fn -> values(r2, "side", :region)["service"] == "db" end)
  end

  # test: live-edges-acyclic-rule
  @tag verifies: ["spec/04-cross-process.md#live-edges-acyclic-rule"]
  test "a page whose bindings would form a cycle through a persistent region is refused at mount naming the cycle; for generated event sequences across a page, a region and a shared owner, every publication is caused by an event or a fetch and none by another publication of the same node",
       context do
    acyclic(context)
  end

  defp acyclic(context) do
    # Refused at mount, the cycle named in full from its least node, at its first mirror.
    {:ok, parent, _html} = regions(context, [{1, {:cycle, []}}])
    {p, r} = shown(parent, 1)

    assert ask(p, & &1.assigns.faults) == [
             {[:regions, "sidebar", 0, :state, "x", :from],
              {:cycle,
               [
                 {:export, "loop_a", "out"},
                 {:state, "loop_b", "x"},
                 {:export, "loop_b", "out"},
                 {:state, "loop_a", "x"},
                 {:export, "loop_a", "out"}
               ]}}
           ]

    # Nothing was started for it: no page registered, and the region holds no content.
    transport = ask(p, & &1.transport_pid)
    registry = Macaw.Live.Supervisor.child(context.live, :registry)
    assert Registry.lookup(registry, {:page, transport}) == []
    assert held(r).surfaces == %{}

    published(context)
  end

  # Over generated sequences of events on the page, the region and a shared owner, each
  # edge publishes exactly once per event that changed its node, so no publication was
  # caused by another; and every mirror ends equal to its owner.
  defp published(context) do
    # Up to twenty runs of twelve events at one instant are past the default event budget
    # (spec/01 §5.1), which would drop the later ones; the page and its region take this
    # mount's, which sets none.
    {:ok, parent, _html} = regions(context, [{1, {:wall, [event_budget: :unlimited]}}])
    {p, r} = shown(parent, 1)
    joined(p, r, ["side", "wall"])
    shared = Macaw.Live.Shared.key(held(r).surfaces["wall"].validated, nil)

    event =
      one_of([
        tuple({constant(:filter), member_of(~w(a b c))}),
        tuple({constant(:internal), member_of(~w(a b c))}),
        tuple({constant(:pick), member_of(~w(a b c))}),
        tuple({constant(:wall), member_of(~w(x y z))})
      ])

    check all(events <- list_of(event, max_length: 12), max_runs: 20) do
      page0 = page(p).place.owner.seq
      region0 = held(r).place.owner.seq
      shared0 = held(r).mirrors[shared].mirror.seq

      start = %{
        filter: values(p, "health", :page)["filter"],
        pick: values(r, "side", :region)["pick"],
        wall: values(r, "wall", :region)["pick"]
      }

      {last, changes} =
        Enum.reduce(events, {start, %{filter: 0, pick: 0, wall: 0}}, fn {kind, v}, {last, n} ->
          :ok = send_event(p, r, kind, v)

          case kind do
            :internal -> {last, n}
            kind when :erlang.map_get(kind, last) == v -> {last, n}
            kind -> {Map.put(last, kind, v), Map.update!(n, kind, &(&1 + 1))}
          end
        end)

      until(fn ->
        values(r, "side", :region)["service"] == last.filter and
          values(p, "health", :page)["noted"] == last.pick and
          values(r, "wall", :region)["pick"] == last.wall
      end)

      assert page(p).place.owner.seq - page0 == changes.filter
      assert held(r).place.owner.seq - region0 == changes.pick
      assert held(r).mirrors[shared].mirror.seq - shared0 == changes.wall
      assert held(r).place.sources[:page].mirror.seq == page(p).place.owner.seq
      assert page(p).place.sources[{:region, "sidebar"}].mirror.seq == held(r).place.owner.seq
    end
  end

  defp send_event(p, _r, :filter, v), do: pick(p, "health", "filter", v)
  defp send_event(p, _r, :internal, v), do: pick(p, "health", "internal", v)
  defp send_event(_p, r, :pick, v), do: pick(r, "side", "pick", v)

  defp send_event(_p, r, :wall, v) do
    render_hook(r, "mw-event", mw("wall-picker", %{"pick" => v, "note" => v}))
    :ok
  end

  # The cost of a page event (spec/07 §6's counting, the reductions of one process over one
  # event, no test polling inside a count). Measured 2026-11-18, the median of seven, stable
  # within 1% across runs: the page's handling of an event changing only an internal state,
  # from the hook to its reply, 1,600 reductions, and the region receives nothing; of one
  # changing the export the region mirrors, 6,600, the in-process mirror's put and pulse
  # (echo) and the one publication among them; and the region's landing of it, its
  # mirror's put, its pulse, its labels' updates and its contained cell's batch, 8,750,
  # one `:sys.get_state/2` round trip included. Measured again 2026-11-23 over #74's
  # managers and macaw 1cc6d83: the internal event 1,991. Its state declares no
  # `values_from`, so after the first event the page asks `Macaw.Surface.legal/3` nothing
  # for it (spec/01 §5.2); asking it every event cost about 300 more (2,282), which this
  # bound refuses.
  @internal_event 2_200
  @export_event 9_000
  @landing 12_000

  test "a page event changing an export a region mirrors costs its pinned reductions, and one changing none costs the region nothing",
       context do
    {:ok, parent, _html} = regions(context, [{1, {:one, []}}])
    {p, r} = shown(parent, 1)
    joined(p, r)
    reductions = fn pid -> elem(Process.info(pid, :reductions), 1) end

    costs =
      for i <- 1..7 do
        # Both settled, the region's contained cell's batch answered and taken among it: an
        # answer landing late was a message the region received in the next window, its
        # first batch's in the quiet one and a landing's in the next landing (#91).
        settle(p)
        settle_held(r.pid)

        # An internal event: the page's whole handling is its reply, and it sends the region
        # nothing: no message crosses, so the region does no work for it.
        1 = :erlang.trace(r.pid, true, [:receive])
        p0 = reductions.(p.pid)
        pick(p, "health", "internal", "i#{i}")
        internal = reductions.(p.pid) - p0
        :erlang.trace(r.pid, false, [:receive])
        quiet = received(r.pid)

        # An export's event: the region held over the reply, so its landing is counted apart,
        # with the one `:sys.get_state/2` that says it has landed.
        :ok = :sys.suspend(r.pid, :infinity)
        p1 = reductions.(p.pid)
        pick(p, "health", "filter", "f#{i}")
        export = reductions.(p.pid) - p1
        r1 = reductions.(r.pid)
        :ok = :sys.resume(r.pid, :infinity)
        _ = :sys.get_state(r.pid, :infinity)
        landing = reductions.(r.pid) - r1
        assert values(r, "side", :region)["service"] == "f#{i}"
        %{internal: internal, quiet: quiet, export: export, landing: landing}
      end

    median = fn key -> costs |> Enum.map(& &1[key]) |> Enum.sort() |> Enum.at(3) end
    assert Enum.all?(costs, &(&1.quiet == []))
    assert median.(:internal) <= @internal_event
    assert median.(:export) <= @export_event
    assert median.(:landing) <= @landing
  end

  test "a region's contained cell answering its batch after the region's own round trip is a message the region receives later, so its cost windows open only once settle_held/1 has the answer taken (the pinned-reductions test's quiet region, under load, #91)",
       context do
    {:ok, parent, _html} = regions(context, [{1, {:one, []}}])
    {p, r} = shown(parent, 1)
    joined(p, r)
    settle(p)
    settle_held(r.pid)
    tally = held(r).surfaces["side"].cells["tally"].pid

    # The cell held still: an export's landing sends it a batch, and the region's own round
    # trip, the old wait, answers with the batch still in flight.
    :ok = :sys.suspend(tally, :infinity)
    pick(p, "health", "filter", "late")
    _ = :sys.get_state(r.pid, :infinity)
    assert held(r).surfaces["side"].cells["tally"].run.inflight != nil

    # Its answer lands in whatever window the test opens next.
    1 = :erlang.trace(r.pid, true, [:receive])
    :ok = :sys.resume(tally, :infinity)
    await({:trace, _pid, :receive, {:macaw_live, :proved, "side-tally", _seq, _result}})
    :erlang.trace(r.pid, false, [:receive])
    _ = received(r.pid)

    # settle_held/1 waits for it taken: the next window is quiet.
    :ok = :sys.suspend(tally, :infinity)
    pick(p, "health", "filter", "settled")
    :ok = :sys.resume(tally, :infinity)
    settle(p)
    settle_held(r.pid)
    assert held(r).surfaces["side"].cells["tally"].run.inflight == nil
    1 = :erlang.trace(r.pid, true, [:receive])
    pick(p, "health", "internal", "quiet")
    :erlang.trace(r.pid, false, [:receive])
    assert received(r.pid) == []
  end

  # The messages the traced process received, every trace message delivered first
  # (`:erlang.trace_delivered/1`).
  defp received(pid) do
    ref = :erlang.trace_delivered(pid)

    receive do
      {:trace_delivered, ^pid, ^ref} -> traced(pid)
    end
  end

  defp traced(pid) do
    receive do
      {:trace, ^pid, :receive, message} -> [message | traced(pid)]
    after
      0 -> []
    end
  end
end
