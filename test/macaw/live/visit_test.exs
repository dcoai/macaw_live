defmodule Macaw.Live.VisitTest do
  # Where each scope's values live (spec/04 §5): a visit of two pages over one transport,
  # its second page's region played by the test process through the region's calls. Every
  # wait is on a message or a round trip, never a sleep.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Live.{Scopes, Visit}
  alias Macaw.Live.Edge.Mirror
  alias Macaw.Live.Test.Fixtures
  alias Macaw.Live.Test.Work
  alias Macaw.State.Persistence.Session

  doctest Macaw.Live.Scopes

  setup :start_live

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  defp mw(instance, value),
    do: %{"mw" => JSON.encode!(%{"instance" => instance, "name" => "pick", "value" => value})}

  defp pick(view, s, state, value) do
    render_hook(view, "mw-event", mw("#{s}-picker_#{state}", %{"v" => value}))
    :ok
  end

  defp state(view, s), do: page(view).surfaces[s].state

  defp values(view, s), do: state(view, s).values

  # The page shown in the visit's parent view, `page-<n>`.
  defp shown(parent, n) do
    _html = render(parent)
    find_live_child(parent, "page-#{n}")
  end

  # The visit of `pages`, each `{n, [{fixture, overrides}]}`, every mount on the test's
  # clock.
  defp visit_pages(context, pages) do
    pages =
      Map.new(pages, fn {n, mounts} ->
        {n, session(context, mounts)["mounts"]}
      end)

    visit_with(%{"live" => context.live, "pages" => pages}, "/visit")
  end

  # test: live-edges-scopes-rule
  @tag verifies: ["spec/04-cross-process.md#live-edges-scopes-rule"]
  test "a session state written on one page is read on the next page of the same visit after a live navigation; a page state written in a region reaches the page through its owner; a viewer state is restored at mount through the host's persistence; local state never reaches the server",
       context do
    # Its body is a function of its own: a fun in a test this long names an atom too long.
    scoped(context)
  end

  defp scoped(context) do
    one = unique("one")
    two = unique("two")

    first = [
      page: "/one",
      viewer_id: "v1",
      session_persistence: [module: Session, carrier: %{}],
      viewer_persistence: [module: Session, carrier: %{one => %{"unit" => "imperial"}}]
    ]

    second = [page: "/two", viewer_id: "v1", viewer_persistence: [module: Session, carrier: %{}]]

    {:ok, parent, _html} =
      visit_pages(context, [{1, [{{:scoped, one}, first}]}, {2, [{{:scoped, two}, second}]}])

    a = shown(parent, 1)

    # A viewer state is restored at mount through the host's persistence.
    assert values(a, one)["unit"] == "imperial"
    assert Macaw.State.identity(state(a, one), "unit") == {:ok, {:viewer, "v1", "unit"}}
    assert Macaw.State.identity(state(a, one), "filter") == {:ok, {:page, "/one", "filter"}}

    # One visit for the transport, its instance the state's :session one.
    transport = ask(a, & &1.transport_pid)
    visit = Visit.whereis(context.live, transport)
    {:ok, info} = Visit.info(visit)
    assert info.pages == 1 and info.values == %{"menu" => "closed"}
    assert Macaw.State.identity(state(a, one), "menu") == {:ok, {:session, info.id, "menu"}}

    # A session write is the visit's to apply: with it held, the page's own state is
    # unchanged; the visit's publication brings it back.
    :sys.suspend(visit, :infinity)
    pick(a, one, "menu", "open")
    assert values(a, one)["menu"] == "closed"
    :sys.resume(visit, :infinity)
    until(fn -> values(a, one)["menu"] == "open" end)
    {:ok, info} = Visit.info(visit)
    assert info.values == %{"menu" => "open"}
    # Written through the host's persistence: its :session values only.
    assert info.carrier == %{one => %{"menu" => "open"}}

    # A value the declaration refuses changes nothing and is reported by the visit.
    pick(a, one, "menu", "nope")
    until(fn -> match?({:ok, %{faults: [_]}}, Visit.info(visit)) end)
    assert values(a, one)["menu"] == "open"

    # A live navigation: the old page ends, the next joins the same visit over the same
    # transport and reads the session state, under another surface declaring it.
    old = watch(a.pid)
    send(parent.pid, {:navigate, 2})
    b = shown(parent, 2)
    await({:DOWN, ^old, :process, _pid, _reason})
    assert ask(b, & &1.transport_pid) == transport
    assert Visit.whereis(context.live, transport) == visit
    assert values(b, two)["menu"] == "open"
    assert values(b, two)["unit"] == "metric"
    assert render(b) =~ ">open<"

    # A page state written in a region reaches the page through its owner: the region (this
    # process) finds the page by its transport, joins its :page edge with its surface's
    # state, applies its own scopes and forwards the :page write.
    # The old page's key goes once the registry reads its end, which the new page waits on.
    until(fn -> Scopes.page(context.live, transport) == b.pid end)
    {:ok, validated} = side()
    {:ok, region} = Macaw.State.new(validated, instances: %{page: "/two", region: "sidebar"})
    {:ok, seq, values} = Scopes.join(b.pid, transport, "side", region, self())
    assert values == %{"filter" => "all"}
    mirror = Mirror.new({:page, transport}, {:ok, seq, values})

    {:ok, event} =
      Macaw.State.event(validated, mw("side-picker_filter", %{"v" => "errors"}), Fixtures.now())

    {:ok, region, []} = Macaw.State.apply(region, event, scopes: [:surface, :region])
    :ok = Scopes.forward(b.pid, {:page, transport}, "side", event)
    next = seq + 1
    await({:macaw_live, :edge, {:page, ^transport}, ^next, %{"filter" => "errors"}})
    {:applied, mirror, carried} = Mirror.take(mirror, next, %{"filter" => "errors"})
    {_mirror, region, ["filter"]} = Mirror.land(mirror, region, carried)
    assert Macaw.State.get(region, "filter") == {:ok, "errors"}
    until(fn -> values(b, two)["filter"] == "errors" end)

    # The page's own :page write is published to the region, the page's edge in sequence.
    pick(b, two, "filter", "warnings")
    after_next = next + 1

    await({:macaw_live, :edge, {:page, ^transport}, ^after_next, %{"filter" => "warnings"}})

    # A viewer write goes through the host's persistence, its :viewer values only.
    pick(b, two, "unit", "imperial")
    until(fn -> values(b, two)["unit"] == "imperial" end)
    assert page(b).scopes.carriers[two] == {Session, %{two => %{"unit" => "imperial"}}}

    # Local state never reaches the server: no state, edge, visit or carrier holds it.
    assert Macaw.State.identity(state(b, two), "hover") == {:ok, {:local, nil, "hover"}}
    assert Macaw.State.get(state(b, two), "hover") == :error
    refute Map.has_key?(values(b, two), "hover")
    {:ok, info} = Visit.info(visit)
    refute Map.has_key?(info.values, "hover")
    refute inspect(info.carrier) =~ "hover"
    refute Map.has_key?(page(b).scopes.owner.edge.values, "hover")
    refute inspect(page(b).scopes.carriers) =~ "hover"
  end

  defp side,
    do:
      Macaw.Surface.validate(
        Fixtures.surface(:scoped, "side"),
        Fixtures.registry(),
        Fixtures.sources()
      )

  # live-edges-scopes
  @tag verifies: ["spec/04-cross-process.md#live-edges-scopes"]
  test "a region leaving the page's edge is dropped from it; a page unmounting its last session surface leaves the visit; the visit ends with its transport",
       context do
    s = unique("e")
    {:ok, parent, _html} = visit_pages(context, [{1, [{{:scoped, s}, []}]}])
    a = shown(parent, 1)
    transport = ask(a, & &1.transport_pid)
    visit_pid = Visit.whereis(context.live, transport)

    # A region joins the page's edge and leaves it: the page drops its reader and state.
    {:ok, validated} = side()
    {:ok, region} = Macaw.State.new(validated, instances: %{region: "sidebar"})
    {:ok, _seq, _values} = Scopes.join(a.pid, transport, "side", region, self())
    assert Map.keys(page(a).scopes.owner.states) == ["side"]
    :ok = Scopes.leave(a.pid, {:page, transport}, self())
    until(fn -> page(a).scopes.owner.states == %{} and page(a).scopes.readers == %{} end)

    # The page unmounts its one surface holding session state: it leaves the visit.
    :ok =
      run(a, fn socket ->
        {:ok, socket} = Macaw.Live.unmount(socket, s)
        {:ok, socket}
      end)

    until(fn -> match?({:ok, %{pages: 0}}, Visit.info(visit_pid)) end)
    assert page(a).scopes.visit == nil

    visit = watch(visit_pid)
    {_ref, _topic, proxy} = parent.proxy
    assert proxy == transport
    Process.unlink(proxy)
    Process.exit(proxy, {:shutdown, :closed})
    await({:DOWN, ^visit, :process, _pid, :normal})
  end

  test "an event writing no session state sends nothing to the visit; one writing it is the visit's next message",
       context do
    s = unique("n")
    {:ok, parent, _html} = visit_pages(context, [{1, [{{:scoped, s}, []}]}])
    a = shown(parent, 1)
    visit = Visit.whereis(context.live, ask(a, & &1.transport_pid))
    1 = :erlang.trace(visit, true, [:receive])

    # A surface write, a page write and a viewer write, then a session write: the page sends
    # in order, so had any of the first three reached the visit it would come first.
    pick(a, s, "note", "n1")
    pick(a, s, "filter", "errors")
    pick(a, s, "unit", "imperial")
    pick(a, s, "menu", "open")
    await({:trace, ^visit, :receive, {:macaw_live, :apply, :session, ^s, event, %{}}})
    assert event.instance == "#{s}-picker_menu"
    until(fn -> values(a, s)["menu"] == "open" end)
    assert values(a, s)["note"] == "n1"
    :erlang.trace(visit, false, [:receive])
  end

  test "a session write of the value a page holds reaches the visit while another page's newer value is in flight, and the visit ends at the later write",
       context do
    one = unique("ra")
    two = unique("rb")

    {:ok, parent, _html} =
      visit_pages(context, [{1, [{{:scoped, one}, []}]}, {2, [{{:scoped, two}, []}]}])

    a = shown(parent, 1)
    send(parent.pid, {:also, 2})
    b = shown(parent, 2)
    visit = Visit.whereis(context.live, ask(a, & &1.transport_pid))
    assert Visit.whereis(context.live, ask(b, & &1.transport_pid)) == visit
    1 = :erlang.trace(visit, true, [:receive])

    # B's "open" is held at the visit; A, still holding "closed", writes "closed".
    :ok = :sys.suspend(visit, :infinity)
    pick(b, two, "menu", "open")
    pick(a, one, "menu", "closed")
    assert values(a, one)["menu"] == "closed" and values(b, two)["menu"] == "closed"

    # Both writes reach the visit, B's first: A's choice is never decided by its local
    # copy, which the newer value in flight has made stale.
    await({:trace, ^visit, :receive, {:macaw_live, :apply, :session, ^two, _event, %{}}})
    await({:trace, ^visit, :receive, {:macaw_live, :apply, :session, ^one, _event, %{}}})
    :erlang.trace(visit, false, [:receive])
    :ok = :sys.resume(visit, :infinity)
    {:ok, info} = Visit.info(visit)
    assert info.values["menu"] == "closed"
    until(fn -> values(a, one)["menu"] == "closed" and values(b, two)["menu"] == "closed" end)
  end

  # The cost of an event on a surface holding session state (spec/07 §6's counting, the
  # reductions of one process over one event, no test polling inside a count). Measured
  # 2026-11-18, the median of seven, stable within 2% across runs and under a loaded
  # suite: the page's handling of an event writing only surface state, from the hook to
  # its reply, its pulse and the label's update among it, 4,300 reductions, and the
  # visit's 0; of one writing session state 1,360, the page applying its own scopes
  # (nothing changes there), the check of its cell's actions and the cast; the page's
  # landing of the visit's publication, its pulse and the label's update, 3,650 (its
  # `:sys.get_state/2` round trips included, one when unloaded); and the visit's apply,
  # put, publication and write through `Session` persistence 750 (its `info/1` answer
  # and `:sys.resume/2` included). The visit is held over the session event's reply, so
  # that count is the reply's.
  @surface_event 6_000
  @session_event 2_500
  @landing 5_000
  @visit 1_100

  test "an event costs the page and the visit their pinned reductions, and a surface-only one costs the visit none",
       context do
    s = unique("k")

    {:ok, parent, _html} =
      visit_pages(context, [
        {1, [{{:scoped, s}, [session_persistence: [module: Session, carrier: %{}]]}]}
      ])

    a = shown(parent, 1)
    visit = Visit.whereis(context.live, ask(a, & &1.transport_pid))
    reductions = fn pid -> elem(Process.info(pid, :reductions), 1) end

    costs =
      for i <- 1..7 do
        settle(a)
        # A surface-only event: the reply is the page's whole handling.
        p0 = reductions.(a.pid)
        v0 = reductions.(visit)
        pick(a, s, "note", "n#{i}")
        surface = reductions.(a.pid) - p0
        quiet = reductions.(visit) - v0

        # A session event: the reply, then the visit's publication taken. The visit sends
        # it before it answers `info/1`; the page's own state, read by `:sys.get_state/2`
        # (no page call of the runtime's), says when it has landed, since two senders'
        # messages are not ordered (macaw_live#40).
        # The visit is held over the reply, so its publication can't land inside it.
        menu = if rem(i, 2) == 1, do: "open", else: "closed"
        :ok = :sys.suspend(visit, :infinity)
        p1 = reductions.(a.pid)
        v1 = reductions.(visit)
        pick(a, s, "menu", menu)
        p2 = reductions.(a.pid)
        :ok = :sys.resume(visit, :infinity)
        {:ok, _info} = Visit.info(visit)
        v2 = reductions.(visit)
        :ok = landed(a.pid, s, menu)
        p3 = reductions.(a.pid)
        %{surface: surface, quiet: quiet, session: p2 - p1, landing: p3 - p2, visit: v2 - v1}
      end

    median = fn key -> costs |> Enum.map(& &1[key]) |> Enum.sort() |> Enum.at(3) end

    assert median.(:quiet) == 0
    assert median.(:surface) <= @surface_event
    assert median.(:session) <= @session_event
    assert median.(:landing) <= @landing
    assert median.(:visit) <= @visit
  end

  # Measured 2026-11-18 and pinned, counted (`Macaw.Live.Test.Work.gate/1`) on the handler's
  # path over the page's socket in a process of its own, so nothing else the page process
  # handles is counted: an event writing session state costs the page 1,210 reductions, the
  # event read, its own scopes applied (nothing changes there), the core's answer of the
  # states its actions write (`Macaw.State.writes/2`) and the cast to the visit. Reading
  # the cell's declared actions from the state's fields, as before macaw_live#52, cost 1,225.
  @session_forward 2_500

  test "an event writing session state costs the page's handler its pinned reductions, its writes the core's answer",
       context do
    s = unique("f")
    {:ok, parent, _html} = visit_pages(context, [{1, [{{:scoped, s}, []}]}])
    a = shown(parent, 1)
    settle(a)
    socket = ask(a, & &1)
    params = mw("#{s}-picker_menu", %{"v" => "open"})

    {spent, {:halt, _socket}} =
      Work.gate(fn -> Macaw.Live.Page.handle_event("mw-event", params, socket) end)

    assert spent <= @session_forward
  end

  # The page's state holding `menu`, read from its process's state, asked again after a
  # yield until it does: never a sleep.
  defp landed(pid, s, menu) do
    %{socket: socket} = :sys.get_state(pid, :infinity)

    if Macaw.Live.Page.get(socket).surfaces[s].state.values["menu"] == menu do
      :ok
    else
      :erlang.yield()
      landed(pid, s, menu)
    end
  end

  test "before the socket connects a session value is read from the host's carrier and no visit starts",
       context do
    s = unique("c")
    carrier = %{s => %{"menu" => "open"}}
    owners = Macaw.Live.Supervisor.child(context.live, :owners)
    count = DynamicSupervisor.count_children(owners)

    html =
      static(context, [{{:scoped, s}, [session_persistence: [module: Session, carrier: carrier]]}])

    assert html =~ ">open<"
    assert DynamicSupervisor.count_children(owners) == count
  end

  test "a mount's scope keys are judged with every fault at once", context do
    s = unique("f")

    {:ok, view, _html} =
      visit(context, [
        {{:scoped, s},
         [page: "", viewer_id: 7, session_persistence: [module: Enum], viewer_persistence: :x]}
      ])

    faults = ask(view, & &1.assigns.faults)
    assert {[:page], {:type, :string}} in faults
    assert {[:viewer_id], {:type, :string}} in faults
    assert {[:session_persistence, :module], {:type, :persistence}} in faults
    assert {[:viewer_persistence], {:type, :keyword}} in faults
  end
end
