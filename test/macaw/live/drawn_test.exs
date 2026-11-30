defmodule Macaw.Live.DrawnTest do
  # Drawn states while data moves, the first renders and budgets at the measured size
  # (spec/03 §8–§10), on the manual clock.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Data.Delivery
  alias Macaw.Data.Clock.Manual
  alias Macaw.Live.Page
  alias Macaw.Live.Test.{Diffs, Fixtures, Gate, Rows}
  alias Macaw.Surface

  setup :start_live

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  defp flush(tag) do
    receive do
      message when elem(message, 0) == tag -> [message | flush(tag)]
    after
      0 -> []
    end
  end

  defp drawn(view, surface, cell), do: page(view).surfaces[surface].cells[cell].assigns.drawn

  # An answer of a pushing source, or of a pulled one (`{:pulled, answer}`): its manager
  # holds the one as a snapshot and the other as a range replacement, and states its cap
  # and the source's reduction from the slots each held (macaw_data spec/01 §6.4.3).
  defp answer do
    told =
      one_of([
        map(integer(0..5), &{:rows, &1}),
        map(integer(1..5), &{:capped, &1}),
        map(integer(0..5), &{:stale, &1}),
        map(integer(1..5), &{:reduced, &1}),
        constant(:error)
      ])

    one_of([told, map(told, &{:pulled, &1})])
  end

  # live-data-drawn-rule
  @tag verifies: ["spec/03-live-data.md#live-data-drawn-rule"]
  test "for generated statuses and deliveries, a live cell's drawn state equals fetch/2's for the same answers; a source going down keeps the last delivery and draws down, recovering to live; a reader past stale_after draws stale; a down derived source draws its readers stale; a drawn-state change alone sends only that cell",
       context do
    drawn_states(context)
  end

  defp drawn_states(context) do
    # A capped answer and one the source reduced, pushed and pulled, each drawn as
    # fetch/2 draws it from the served facts the manager's index states, with no fact
    # carried beside it (macaw_live#134): capped.
    for told <- [{:capped, 3}, {:reduced, 3}], answer <- [told, {:pulled, told}] do
      fetched = drawn_as_fetched(context, %{"services" => answer, "metrics" => answer})
      assert fetched["count_services"] == :capped and fetched["count_metrics"] == :capped
    end

    check all(services <- answer(), metrics <- answer(), max_runs: 12) do
      drawn_as_fetched(context, %{"services" => services, "metrics" => metrics})
    end

    drawn_moves(context)
  end

  # A page of the status surface over `answers`, each cell's drawn state asserted equal to
  # fetch/2's: fetch/2's, by cell.
  defp drawn_as_fetched(context, answers) do
    s = unique("d")
    {:ok, view, _html} = visit(context, [{{:status, s}, [answers: answers]}])
    settle(view)
    held = page(view).surfaces[s]
    env = Page.fetch_env(held.env, held.state, page(view).now)
    fetched = Surface.fetch(held.validated, env)

    for cell <- held.order,
        do: assert(drawn(view, s, cell) == fetched[cell].drawn, "#{cell}: #{inspect(answers)}")

    Map.new(held.order, &{&1, fetched[&1].drawn})
  end

  defp drawn_moves(context) do
    clock = context.clock

    # A source going down keeps its last delivery and draws down, then recovers to live.
    {:ok, switch} = Agent.start_link(fn -> nil end)
    s = unique("d")
    mounts = [{{:status, s}, [switch: switch, push: false, debounce: 0]}]
    {:ok, view, _html} = visit(context, mounts)
    settle(view)
    assert drawn(view, s, "count_metrics") == :live
    Agent.update(switch, fn _ -> :error end, :infinity)
    Manual.advance(clock, 1_000)
    settle(view)
    cell = page(view).surfaces[s].cells["count_metrics"]
    assert cell.assigns.drawn == :down
    assert length(Delivery.rows!(delivered(cell.assigns.deliveries["rows"]))) == 4
    Agent.update(switch, fn _ -> nil end, :infinity)
    Manual.advance(clock, 2_000)
    settle(view)
    assert drawn(view, s, "count_metrics") == :live

    # A reader past stale_after draws stale; the drawn state's change alone sends only the
    # cells whose state changed.
    s = unique("d")
    {:ok, view, _html} = visit(context, [{{:status, s}, [stale_after: 2_000, debounce: 0]}])
    settle(view)
    cids = cids(view)

    {diffs, _} =
      Diffs.during(view, fn ->
        Manual.advance(clock, 2_001)
        settle(view)
      end)

    stale = for cell <- page(view).surfaces[s].order, drawn(view, s, cell) == :stale, do: cell
    assert "count_services" in stale and "count_metrics" in stale
    refute "label" in stale
    assert Enum.sort(Diffs.components(diffs)) == Enum.sort(for c <- stale, do: cids["#{s}-#{c}"])

    # A down derived source with a last good output draws its readers stale.
    s = unique("d")
    {:ok, view, _html} = visit(context, [{{:derived, s}, [derived: :engine, debounce: 0]}])
    settle(view)
    Manual.advance(clock, 0)
    settle(view)
    assert drawn(view, s, "both") == :live

    {:ok, rows} =
      Delivery.new(Rows.rows(4), types: %{"t" => :time, "v" => :number, "host" => :category})

    push(view, "services", rows)
    settle(view)
    Manual.advance(clock, 0)
    settle(view)
    assert drawn(view, s, "both") == :stale
  end

  # live-data-first-rule
  @tag verifies: ["spec/03-live-data.md#live-data-first-rule"]
  test "a source answering after 200 ms is drawn live socketless, read through its manager, and the connected mount after it reads that manager warm, fetching nothing; one answering after 3 s is live socketless and, its manager lingered out, loading connected until it answers; one that hangs is loading after timeout socketless and after first_wait connected, its read killed at timeout, on the manual clock",
       context do
    first(context)
  end

  # Whether a render draws the surface's metrics count with its rows.
  defp count(html, surface), do: html =~ surface and html =~ "Metrics: 4 rows"

  defp first(context) do
    clock = context.clock

    # Answering after 200 ms: live in the socketless render, read through the manager it
    # starts; the connected mount after it reads that manager, warm, and fetches nothing.
    s = unique("f")
    {:ok, gate} = Gate.start_link(self(), answer: {clock, 200})
    Gate.hold(gate)
    mounts = [{{:status, s}, [gate: gate, notify: self()]}]
    static = static(context, mounts)
    assert_received {:held, "metrics"}
    assert count(static, s)
    assert [_one] = for({:fetched, "metrics", _params, _now} <- flush(:fetched), do: :fetched)

    {:ok, view, html} = connect(context, mounts, fn -> :ok end)
    assert count(html, s)
    assert drawn(view, s, "count_metrics") == :live
    assert for({:fetched, "metrics", _params, _now} <- flush(:fetched), do: :fetched) == []

    # Answering after 3 s: live socketless; connected once its manager lingered out (5 s
    # after its last reader left), loading after the first wait, live once it answers.
    # Every manager the socketless renders warm (the connect's own GET's included) is
    # lingered out on the clock once each has armed its linger; moved before then, the
    # connected mount read one warm (#88).
    s = unique("f")
    {:ok, gate} = Gate.start_link(self(), advance: {clock, 1_000})
    running = source_managers(context.live)
    assert count(static(context, [{{:status, s}, [gate: gate]}]), s)

    {:ok, view, html} =
      connect(context, [{{:status, s}, [gate: gate]}], fn ->
        linger_out(context, source_managers(context.live) -- running)
        Gate.hold(gate)
      end)

    await({:held, "metrics"})
    refute count(html, s)
    assert drawn(view, s, "count_metrics") == :loading
    Manual.advance(clock, 2_000)
    Gate.release(gate)
    settle(view)
    assert count(render(view), s)

    # Hanging: loading after `timeout:` socketless (the reader's bound, in the request) and
    # after `first_wait:` connected, its read killed at `timeout:` on the clock.
    s = unique("f")
    {:ok, gate} = Gate.start_link(self(), advance: {clock, 50})
    Gate.hold(gate)
    overrides = [gate: gate, timeout: 100, first_wait: 50]
    running = source_managers(context.live)
    static = static(context, [{{:status, s}, overrides}])
    assert static =~ "mw-drawn-loading"
    refute count(static, s)
    flush(:held)

    # A new gate is a new manager, which the connect's own GET warms with the gate open:
    # it is lingered out with the first render's (#117).
    {:ok, gate} = Gate.start_link(self(), advance: {clock, 50})
    overrides = [gate: gate, timeout: 100, first_wait: 50]

    {:ok, view, html} =
      connect(context, [{{:status, s}, overrides}], fn ->
        linger_out(context, source_managers(context.live) -- running)
        Gate.hold(gate)
      end)

    assert html =~ "mw-drawn-loading"
    assert drawn(view, s, "count_metrics") == :loading
    [{pid, %{turns: [_read]}}] = managers(view, "metrics")
    Manual.advance(clock, 50)
    until(fn -> match?({:ok, %{turns: []}}, Macaw.Data.Manager.info(pid, :infinity)) end)
    settle(view)
    assert drawn(view, s, "count_metrics") == :loading
  end

  # live-data-budgets-rule
  @tag verifies: ["spec/03-live-data.md#live-data-budgets-rule"]
  test "a cell measured wider asks a larger budget, read from the window its manager holds whole whether its source honors budgets or not, fetching nothing; a narrower one reduces without fetching; every budget stays within the ceiling; a moved budget raises the contained cell's heap limit at once",
       context do
    budgets(context)
  end

  defp measure(view, instance, size) do
    :ok = run(view, fn socket -> {:ok, Macaw.Live.Page.measured(socket, instance, size)} end)
    settle(view)
  end

  defp tallied(view, s, cell) do
    cell = page(view).surfaces[s].cells[cell]
    {length(cell.assigns.value.rows), cell.run.limit}
  end

  defp budgets(context) do
    s = unique("b")
    overrides = [notify: self(), metrics: 3_000, ceiling: 2_000]
    {:ok, view, _html} = visit(context, [{{:sized, s}, overrides}])
    settle(view)
    # The declared size: the stack's 1,200 px at half a row a pixel.
    {600, limit} = tallied(view, s, "honors")
    {600, _limit} = tallied(view, s, "finishes")
    flush(:requested)

    # Measured wider: a larger budget, read from the window its manager holds whole, a
    # source that honors budgets or one that doesn't; nothing fetched.
    measure(view, "#{s}-honors", {2_400, 64})
    assert for({:requested, "metrics", r} <- flush(:requested), do: r) == []
    {1_200, raised} = tallied(view, s, "honors")
    # The heap limit raised at once, its process kept.
    assert raised > limit

    measure(view, "#{s}-finishes", {2_400, 64})
    assert for({:requested, "plain", r} <- flush(:requested), do: r) == []
    {1_200, _limit} = tallied(view, s, "finishes")

    # Narrower: reduced from what is held, nothing fetched.
    measure(view, "#{s}-honors", {600, 64})
    assert flush(:requested) == []
    {300, _limit} = tallied(view, s, "honors")

    # Past the ceiling: clamped to it, and the delivery says the runtime reduced it.
    measure(view, "#{s}-finishes", {100_000, 64})
    held = page(view).surfaces[s]

    assert [%{clamped: true, reader: {:source, "plain", %{budget: 2_000}}}] =
             held.readers["finishes"]

    {2_000, _limit} = tallied(view, s, "finishes")
    delivery = delivered(held.cells["finishes"].run.inputs.deliveries["rows"])
    assert delivery.served.reduced_by == :runtime

    for {_cell, readers} <- held.readers,
        %{reader: {:source, _, request}} <- readers,
        do: assert(request.budget <= 2_000)

    _ = Fixtures
  end
end
