defmodule Macaw.Live.CrashTest do
  # A contained cell's crash, restart, heap limit and liveness bound (spec/02 §5–§7), all on
  # the manual clock: a backoff, a timeout and a restart are timers a test fires by
  # advancing it, never a sleep.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host
  import ExUnit.CaptureLog

  alias Macaw.Live.Cell
  alias Macaw.Live.Cell.Backoff
  alias Macaw.Live.Clock.Manual
  alias Macaw.Live.Test.Fixtures

  setup :start_live

  doctest Macaw.Live.Cell.Backoff
  doctest Macaw.Live.Cell

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  defp mw(instance, name, value) do
    %{"mw" => JSON.encode!(%{"instance" => instance, "name" => name, "value" => value})}
  end

  # A pick that sets the contained surface's states, its cells' batches answered.
  defp pick(view, s, label, mode) do
    render_hook(view, "mw-event", mw("#{s}-picker", "pick", %{"label" => label, "mode" => mode}))
    settle(view)
  end

  # The view asked until `fun` holds of the cell, each ask a round trip, never a sleep.
  defp await(view, instance, fun), do: await(view, instance, fun, 100_000)

  defp await(_view, instance, _fun, 0), do: flunk("#{instance} never reached the state awaited")

  defp await(view, instance, fun, n) do
    cell = cell(view, instance)

    if fun.(cell) do
      settle(view)
      cell
    else
      :erlang.yield()
      await(view, instance, fun, n - 1)
    end
  end

  defp crashed(view, instance, restarts),
    do: await(view, instance, &(&1.pid == nil and &1.restarts == restarts and &1.drawn != :ok))

  # The delay of the cell's armed restart, from the clock's present.
  defp restart_in(context, instance) do
    now = Macaw.Live.Clock.monotonic_ms({Manual, context.clock})

    [due] =
      for {due, _pid, {:macaw_live, :restart, ^instance, _token}} <- Manual.pending(context.clock),
          do: due

    due - now
  end

  defp armed?(context, kind, instance) do
    Enum.any?(
      Manual.pending(context.clock),
      &match?({_due, _pid, {:macaw_live, ^kind, ^instance, _}}, &1)
    )
  end

  # live-cells-crash
  @tag verifies: ["spec/02-contained-cells.md#live-cells-crash"]
  test "a component raising in a transition, a render and through its heap limit is drawn crashed at once with its reason, the page and other cells unaffected; it restarts after 100, 200, 400 ms and so on to 10 s, back to 100 ms after 30 s alive, all on the manual clock; the restarted cell starts from init with the latest inputs and replaces the notice with its first proved value",
       context do
    crash(context)
  end

  defp crash(context) do
    capture_log(fn ->
      s = unique("c")
      tally = "#{s}-tally"
      {:ok, view, _html} = visit(context, [{{:contained, s}, [max_heap: 300_000]}])
      settle(view)
      notice = Macaw.Component.Drawn.render(:crashed, nil) |> Phoenix.HTML.safe_to_string()

      # A raise in a transition: drawn crashed at once, the page and its other cells on.
      pick(view, s, "Hello", "raise")
      cell = crashed(view, tally, 0)
      assert cell.drawn == {:crashed, {:raised, ArgumentError}}
      assert render(view) =~ ~s(id="#{tally}">#{notice}</div>)
      assert render(view) =~ "Other: 4 rows" and Process.alive?(view.pid)

      # Its restarts: each starts from init with the latest inputs, which raise again.
      delays =
        for n <- 1..9 do
          delay = restart_in(context, tally)
          Manual.advance(context.clock, delay)
          crashed(view, tally, n)
          delay
        end

      assert delays == [100, 200, 400, 800, 1_600, 3_200, 6_400, 10_000, 10_000]
      assert Macaw.Live.info(ask(view, & &1)).surfaces[s].cells["tally"].restarts == 9

      # The latest inputs no longer raise: the restart draws its first proved value.
      pick(view, s, "Back", "ok")
      assert render(view) =~ ~s(id="#{tally}">#{notice}</div>)
      Manual.advance(context.clock, restart_in(context, tally))
      cell = await(view, tally, &(&1.drawn == :ok))
      assert render(view) =~ "<p>Back: 3 rows at "
      assert Enum.count(cell.assigns.value.log, &(&1 == :init)) == 1
      assert {:bound, "label", "Back"} in cell.assigns.value.log
      assert {:bound, "mode", "ok"} in cell.assigns.value.log

      # 30 s alive: the next crash waits 100 ms again.
      Manual.advance(context.clock, 30_000)
      pick(view, s, "Back", "raise")
      crashed(view, tally, 10)
      assert restart_in(context, tally) == 100

      # A raise in the render, and the heap limit, each drawn crashed with its reason.
      pick(view, s, "Back", "render")
      Manual.advance(context.clock, restart_in(context, tally))
      cell = crashed(view, tally, 11)
      assert cell.drawn == {:crashed, {:raised, ArgumentError}}

      pick(view, s, "Back", "grow")
      Manual.advance(context.clock, restart_in(context, tally))
      cell = crashed(view, tally, 12)
      assert cell.drawn == {:crashed, :killed}
      assert render(view) =~ "Other: 4 rows" and Process.alive?(view.pid)
      refute inspect(page(view), limit: :infinity) =~ "secret"
    end)
  end

  # live-cells-backoff
  @tag verifies: ["spec/02-contained-cells.md#live-cells-backoff"]
  test "Backoff.crashed/2 answers 100 ms doubling to a cap of 10 s, and 100 ms again when the cell had lived 30 s, for generated sequences of lifetimes" do
    backoff_property()
  end

  defp backoff_property do
    lifetime = one_of([integer(0..29_999), integer(30_000..120_000)])

    check all(lifetimes <- list_of(lifetime, max_length: 20)) do
      {delays, _backoff} =
        Enum.map_reduce(lifetimes, Backoff.new(), fn alive, backoff ->
          Backoff.crashed(backoff, alive)
        end)

      # Each delay doubles the one before while the cell dies young, from 100 ms, to 10 s.
      Enum.zip([nil | delays], Enum.zip(lifetimes, delays))
      |> Enum.each(fn {previous, {alive, delay}} ->
        cond do
          alive >= 30_000 or previous == nil -> assert delay == 100
          true -> assert delay == min(previous * 2, 10_000)
        end
      end)
    end
  end

  # live-cells-heap-rule
  @tag verifies: ["spec/02-contained-cells.md#live-cells-heap-rule"]
  test "limit/3 answers the floor plus 4,096 words a row, a nil budget read at the ceiling, capped by max_heap, for generated budgets and ceilings; a cell holding more than its limit is killed and drawn crashed with :killed while a cell beside it draws on; a raised limit is set at once and a lowered one at the next start; a delivery's packed columns are not counted",
       context do
    heap(context)
  end

  defp heap(context) do
    check all(
            budgets <- list_of(one_of([constant(nil), integer(0..20_000)]), max_length: 4),
            ceiling <- integer(1..10_000),
            max_heap <- integer(1..40_000_000)
          ) do
      rows = budgets |> Enum.map(&min(&1 || ceiling, ceiling)) |> Enum.sum()
      assert Cell.limit(budgets, ceiling, max_heap) == min(max_heap, 1_000_000 + 4_096 * rows)
    end

    capture_log(fn ->
      s = unique("h")
      {:ok, view, _html} = visit(context, [{{:contained, s}, [max_heap: 300_000]}])
      settle(view)
      pick(view, s, "Hello", "grow")
      cell = await(view, "#{s}-tally", &(&1.pid == nil))
      assert cell.drawn == {:crashed, :killed}
      assert render(view) =~ "Other: 4 rows"
      pick(view, s, "Hello", "ok")
    end)

    budgets(context)
    packed(context)
  end

  # A budget that moves derives the limit again: raised at once, lowered at the next start.
  defp budgets(context) do
    s = unique("g")
    tally = "#{s}-tally"
    {:ok, view, _html} = visit(context, [{{:budgeted, s}, []}])
    settle(view)
    limit = fn pid -> elem(Process.info(pid, :max_heap_size), 1).size end
    pid = cell_pid(view, tally)
    assert limit.(pid) == 1_000_000 + 4_096 * 10

    rebudget = fn budget ->
      render_hook(view, "mw-event", mw("#{s}-picker", "pick", %{"budget" => budget}))
      settle(view)

      :ok =
        run(view, fn socket ->
          {:ok, socket} = Macaw.Live.put_sources(socket, s, Fixtures.sources())
          {:ok, socket}
        end)

      settle(view)
    end

    rebudget.(500)
    _ = :sys.get_state(pid)
    assert limit.(pid) == 1_000_000 + 4_096 * 500

    rebudget.(5)
    _ = :sys.get_state(pid)
    assert limit.(pid) == 1_000_000 + 4_096 * 500

    capture_log(fn ->
      Process.exit(pid, :kill)
      await(view, tally, &(&1.pid == nil))
      Manual.advance(context.clock, restart_in(context, tally))
      cell = await(view, tally, &(is_pid(&1.pid) and &1.drawn == :ok))
      assert limit.(cell.pid) == 1_000_000 + 4_096 * 5
    end)
  end

  # A delivery's packed columns are the page's binaries, referenced: a cell limited far
  # below their bytes holds them and draws.
  defp packed(context) do
    {:ok, validated} =
      Macaw.Surface.validate(Fixtures.surface(:pieces), Fixtures.registry(), Fixtures.sources())

    {:ok, state} = Macaw.State.new(validated)

    fetched =
      Macaw.Surface.fetch(validated,
        sources: Fixtures.sources(),
        ceiling: 1_000,
        now: Fixtures.now(),
        state: state
      )

    renv = [now: Fixtures.now(), state: state, mode: :live, values: %{"pieces" => nil}]
    {:ok, spec} = Macaw.Surface.cell(validated, "pieces", fetched, renv)
    inputs = Macaw.Live.Page.Contained.inputs(validated, state, spec, fetched["pieces"])

    {:ok, table} = Macaw.Data.Table.new([{"v", :number, Enum.map(1..300_000, &(&1 * 1.0))}])
    {:ok, big} = Macaw.Data.Delivery.new(table, types: %{"v" => :number})
    limit = 200_000
    bytes = table |> Macaw.Data.Table.chunks() |> :erlang.term_to_binary() |> byte_size()
    assert bytes > limit * 8

    args = %{
      page: self(),
      instance: spec.instance,
      module: spec.module,
      kind: spec.kind,
      settings: validated.cells["pieces"].settings,
      context: spec.assigns.context,
      batch: %{Macaw.Live.Page.Contained.first(inputs) | deliveries: %{"rows" => big}},
      limit: limit
    }

    {:ok, pid} =
      DynamicSupervisor.start_child(
        Macaw.Live.Supervisor.child(context.live, :cells),
        {Cell, args}
      )

    instance = spec.instance
    assert_receive {:macaw_live, :proved, ^instance, 1, {:value, _assigns}}, 5_000
    assert Process.alive?(pid)
  end

  # live-cells-liveness-rule
  @tag verifies: ["spec/02-contained-cells.md#live-cells-liveness-rule"]
  test "a transition that never returns is killed after cell_timeout on the manual clock, drawn crashed with :hung and restarted with its backoff; an answer before the timeout cancels it",
       context do
    liveness(context)
  end

  defp liveness(context) do
    s = unique("l")
    tally = "#{s}-tally"
    {:ok, view, _html} = visit(context, [{{:contained, s}, [cell_timeout: 5_000]}])
    settle(view)

    # An answer before the timeout cancels it.
    pick(view, s, "Quick", "ok")
    refute armed?(context, :timeout, tally)

    # A transition that never returns: killed at the bound, drawn crashed with :hung.
    render_hook(
      view,
      "mw-event",
      mw("#{s}-picker", "pick", %{"label" => "Quick", "mode" => "hang"})
    )

    settle_turns(view)
    assert armed?(context, :timeout, tally)
    Manual.advance(context.clock, 4_999)
    assert is_pid(cell(view, tally).pid)
    Manual.advance(context.clock, 1)
    cell = await(view, tally, &(&1.pid == nil))
    assert cell.drawn == {:crashed, :hung}
    assert render(view) =~ "Other: 4 rows"

    # Restarted with its backoff, from the latest inputs.
    render_hook(
      view,
      "mw-event",
      mw("#{s}-picker", "pick", %{"label" => "Again", "mode" => "ok"})
    )

    settle_turns(view)
    assert restart_in(context, tally) == 100
    Manual.advance(context.clock, 100)
    cell = await(view, tally, &(&1.drawn == :ok))
    assert cell.restarts == 1
    assert render(view) =~ "<p>Again: 3 rows at "
    refute armed?(context, :timeout, tally)
  end
end
