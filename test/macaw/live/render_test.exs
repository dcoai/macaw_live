defmodule Macaw.Live.RenderTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host
  import ExUnit.CaptureLog

  require Macaw.Live.Keyed

  alias Macaw.Live.Test.{Diffs, Fixtures, Moves, Pages}
  alias Macaw.Live.{CellComponent, Page, Proof}
  alias Macaw.Surface

  setup :start_live

  # Every fixture surface, of pure cells and of contained ones.
  @fixtures [:status, :keyed, :wide, :contained, :pieces]

  defp validated(fixture) do
    {:ok, validated} =
      Surface.validate(Fixtures.surface(fixture), Fixtures.registry(), Fixtures.sources())

    validated
  end

  defp env, do: [sources: Fixtures.sources(), now: Fixtures.now(), ceiling: 1_000]

  # render/3 of a fixture, its markup as a string.
  defp rendered(fixture),
    do: fixture |> validated() |> Surface.render(env()) |> Phoenix.HTML.safe_to_string()

  # render/3's markup built from chrome/2 and cells/3 as render/3 builds it, each cell
  # rendered in a process of its own, and a cell whose render raises drawn as its crashed
  # notice, as the runtime draws it.
  defp rendered_crashing(fixture) do
    validated = validated(fixture)
    fetched = Surface.fetch(validated, env())
    {:ok, chrome} = Surface.chrome(validated, env())
    {:ok, cells} = Surface.cells(validated, fetched, env())

    inner =
      for cell <- cells do
        render = fn ->
          Phoenix.HTML.Safe.to_iodata(cell.module.render(cell.kind, cell.assigns))
        end

        # Bounded as the crash fixture's own env bounds a proof, so a loop ends.
        html =
          case Macaw.Data.Bounded.run(render,
                 timeout: 1_000,
                 reductions: 2_000_000,
                 spawn: [max_heap_size: %{size: 2_000_000, kill: true, error_logger: false}]
               ) do
            {:ok, html, _spent} ->
              html

            _crashed ->
              Phoenix.HTML.Safe.to_iodata(
                Macaw.Component.Drawn.render(:crashed, cell.assigns.context)
              )
          end

        [~s(<div class="#{cell.classes}" id="#{cell.instance}">), html, "</div>"]
      end

    IO.iodata_to_binary([elem(chrome.open, 1), inner, elem(chrome.close, 1)])
  end

  # A crash fixture with a short render timeout and a small heap, so its loop and its
  # growth end quickly; every outcome is the proof's, never a wall-clock race in the test.
  defp crash_overrides,
    do: [render_timeout: 1_000, render_reductions: 2_000_000, max_heap: 2_000_000]

  # live-proc-first-render-rule
  @tag verifies: ["spec/01-processes.md#live-proc-first-render-rule"]
  test "the first render, its wrapper and LiveView's data-phx attributes removed, equals Macaw.Surface.render/3 in socketless byte for byte for every fixture surface; connected, the mode is live; the wrapper carries the MacawSurface hook and its id",
       context do
    hint_ffe5f22c(context)
  end

  defp hint_ffe5f22c(context) do
    for fixture <- @fixtures do
      html = static(context, [{fixture, []}])
      name = Atom.to_string(fixture)
      assert Pages.wrapped?(html, name)
      assert Pages.surface(html, name) == rendered(fixture)
    end

    {:ok, view, html} = visit(context, [{:status, []}])
    assert html =~ ~s(id="mw-live-status" phx-hook="MacawSurface")
    page = page(view)
    assert page.surfaces["status"].env[:mode] == :live

    assert Enum.all?(page.surfaces["status"].cells, fn {_name, cell} ->
             cell.assigns.context.mode == :live
           end)
  end

  # live-overview-same-html
  @tag verifies: ["spec/00-overview.md#live-overview-same-html"]
  test "for every fixture surface, the first render of Macaw.Live.mount/3 with the listed additions removed equals Macaw.Surface.render/3 in :socketless at the same now, state and sources, byte for byte; a component that raises draws its crashed notice in both",
       context do
    hint_323fe45f(context)
  end

  defp hint_323fe45f(context) do
    for fixture <- @fixtures do
      assert Pages.surface(static(context, [{fixture, []}]), Atom.to_string(fixture)) ==
               rendered(fixture)
    end

    capture_log(fn ->
      html = static(context, [{:crash, crash_overrides()}])
      assert Pages.surface(html, "crash") == rendered_crashing(:crash)
    end)
  end

  # live-proc-cell-component
  @tag verifies: ["spec/01-processes.md#live-proc-cell-component"]
  test "an update to one cell's component sends only that component in the diff; an update carrying an older sequence is ignored, and a parent re-render keeps every cell's assigns; a keyed comprehension in a component's render sends only changed entries; a cell that can't be proved renders its crashed notice",
       context do
    hint_e733479a(context)
  end

  defp hint_e733479a(context) do
    {:ok, view, _html} = visit(context, [{:status, []}, {:keyed, []}])
    cids = cids(view)

    update = fn instance, change ->
      ask(view, fn socket ->
        {surface, cell} = Page.get(socket).instances[instance]
        held = Page.get(socket).surfaces[surface].cells[cell]
        # The changed assigns proved, as the page proves them, and what they rendered placed.
        changed = change.(held)
        placed = Proof.render(changed.module, changed.kind, changed.assigns)

        Phoenix.LiveView.send_update(CellComponent,
          id: instance,
          update: %{changed | placed: placed}
        )
      end)

      # The update is in the view's mailbox ahead of this round trip.
      ask(view, fn _socket -> :ok end)
      render(view)
    end

    relabel = fn label, seq ->
      fn held -> %{put_in(held.assigns.settings["label"], label) | seq: seq} end
    end

    {diffs, html} = Diffs.during(view, fn -> update.("status-label", relabel.("World", 1)) end)
    assert html =~ "<p>World</p>"
    assert Diffs.components(diffs) == [cids["status-label"]]
    refute Diffs.parent?(diffs)

    # An older sequence is ignored.
    {diffs, html} = Diffs.during(view, fn -> update.("status-label", relabel.("Stale", 1)) end)
    assert html =~ "<p>World</p>" and not (html =~ "Stale")
    assert Diffs.components(diffs) == []

    # A parent re-render passes init again, and every cell keeps what it took.
    {_diffs, html} = Diffs.during(view, fn -> render_hook(view, "host-ping", %{}) end)
    assert html =~ "<p>World</p>"

    # A keyed comprehension: one row changed of three, one entry sent.
    rows = [
      %{"t" => Fixtures.now(), "v" => 1.0, "host" => "b"},
      %{"t" => Fixtures.now(), "v" => 9.0, "host" => "c"},
      %{"t" => Fixtures.now(), "v" => 2.0, "host" => "a"}
    ]

    {:ok, delivery} =
      Macaw.Data.Delivery.new(rows, types: %{"t" => :time, "v" => :number, "host" => :category})

    {diffs, html} =
      Diffs.during(view, fn ->
        update.("keyed-keyed_services", fn held ->
          %{put_in(held.assigns.deliveries["rows"], delivery) | seq: 1}
        end)
      end)

    assert html =~ "c=9.0"
    [diff] = diffs
    assert Map.keys(diff.c) == [cids["keyed-keyed_services"]]
    assert changed_entries(diff) == 1

    # A cell that can't be proved renders its crashed notice.
    capture_log(fn ->
      {:ok, _view, html} = visit(context, [{:crash, crash_overrides()}])
      notice = Macaw.Component.Drawn.render(:crashed, nil) |> Phoenix.HTML.safe_to_string()
      assert html =~ ~s(id="crash-raises">#{notice}</div>)
    end)
  end

  # The entries a keyed comprehension's diff carries, wherever it is nested.
  defp changed_entries(%{k: keyed}) when is_map(keyed), do: map_size(Map.delete(keyed, :kc))

  defp changed_entries(%{} = diff),
    do: diff |> Map.values() |> Enum.map(&changed_entries/1) |> Enum.sum()

  defp changed_entries(_leaf), do: 0

  # A contained cell crashing leaves the page, its sibling and the pure cell running; the
  # page ending stops each cell within the one :DOWN it sends.
  defp contained_crash_scope(context) do
    capture_log(fn ->
      {:ok, view, _html} = visit(context, [{{:contained, "scope"}, []}])
      settle(view)
      tally = cell_pid(view, "scope-tally")
      other = cell_pid(view, "scope-other")
      ref = watch(tally)
      payload = %{"label" => "Hello", "mode" => "raise"}
      mw = JSON.encode!(%{"instance" => "scope-picker", "name" => "pick", "value" => payload})
      render_hook(view, "mw-event", %{"mw" => mw})
      # The crash is awaited, not timed: under the full async suite a batch can take more
      # than assert_receive's default 100 ms to reach the cell.
      assert_receive {:DOWN, ^ref, :process, ^tally, {%ArgumentError{}, _stack}}, 5_000
      settle(view)

      assert Process.alive?(view.pid) and Process.alive?(other)
      cells = page(view).surfaces["scope"].cells
      assert cells["tally"].drawn == {:crashed, {:raised, ArgumentError}}
      assert cells["other"].drawn == :ok and cells["picker"].drawn == :ok
      assert render(view) =~ "Other: 4 rows"
      refute other in elem(Process.info(view.pid, :links), 1)

      ref = watch(other)
      Process.flag(:trap_exit, true)
      Process.exit(view.pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^other, :normal}, 5_000
    end)
  end

  # live-proc-crash-scope
  @tag verifies: ["spec/01-processes.md#live-proc-crash-scope"]
  test "a contained cell, a turn and a proof each crashing leave the page and every other cell running, the crashed cell drawn crashed; the page ending stops its cells and turn within one message each; the page traps no exits and no runtime process is linked to it",
       context do
    hint_4cf26505(context)
  end

  # A read whose work crashes leaves the page and its other readers running; the page
  # ending leaves a manager's held read to its manager, which drops the page's readers at
  # its `:DOWN` (spec/03 §2, §2.1).
  defp turn_crash_scope(context) do
    capture_log(fn ->
      {:ok, view, html} = visit(context, [{{:status, "turn"}, [fail: :raise]}])
      settle(view)
      assert Process.alive?(view.pid)
      assert html =~ "Services: 3 rows"
      assert page(view).surfaces["turn"].cells["count_metrics"].assigns.drawn == :loading

      {:ok, gate} = Macaw.Live.Test.Gate.start_link(self())
      {:ok, view, _html} = visit(context, [{{:status, "held"}, [gate: gate]}])
      Macaw.Live.Test.Gate.hold(gate)
      payload = %{"label" => "x", "agg" => "max"}
      mw = JSON.encode!(%{"instance" => "held-label", "name" => "pick", "value" => payload})
      render_hook(view, "mw-event", %{"mw" => mw})
      assert_receive {:held, "metrics"}
      [{manager, %{turns: [turn]}}] = managers(view, "metrics")
      refute turn in elem(Process.info(view.pid, :links), 1)
      refute manager in elem(Process.info(view.pid, :links), 1)
      Process.flag(:trap_exit, true)
      Process.exit(view.pid, :kill)

      until(fn ->
        match?(
          {:ok, %{readers: readers}} when readers == %{},
          Macaw.Live.Manager.info(manager, :infinity)
        )
      end)

      assert Process.alive?(manager)
      Macaw.Live.Test.Gate.release(gate)
    end)
  end

  defp hint_4cf26505(context) do
    # The proof's part (spec/01 §3.3), the contained cell's (spec/02 §5) and the turn's
    # (spec/03 §2.1).
    contained_crash_scope(context)
    turn_crash_scope(context)

    capture_log(fn ->
      {:ok, view, html} = visit(context, [{:crash, crash_overrides()}])
      assert Process.alive?(view.pid)
      assert html =~ "<p>Still here</p>"
      assert html =~ "<table"

      page = page(view)
      cells = page.surfaces["crash"].cells
      assert cells["raises"].drawn == {:crashed, {:raised, ArgumentError}}
      assert cells["throws"].drawn == {:crashed, {:raised, :throw}}

      assert match?({:crashed, :hung}, cells["loops"].drawn) or
               match?({:crashed, {:reductions, _}}, cells["loops"].drawn)

      assert cells["grows"].drawn == {:crashed, :killed}
      assert cells["draws"].drawn == :ok

      # No reason carries the exception's message.
      refute inspect(page, limit: :infinity) =~ "secret"

      assert Process.info(view.pid, :trap_exit) == {:trap_exit, false}
      {:links, links} = Process.info(view.pid, :links)
      tasks = Process.whereis(Macaw.Live.Supervisor.child(context.live, :tasks))
      refute tasks in links
      assert Task.Supervisor.children(tasks) == []
    end)
  end

  # live-overview-amendments-rule
  @tag verifies: ["spec/00-overview.md#live-overview-amendments-rule"]
  test "each amended function is called through its public name, and the runtime's answers agree with the core's: readers/2 with fetch/2's requests, drawn/2 with fetch/2's states, cells/3 and chrome/2 with render/3's markup",
       context do
    hint_447d5288(context)
  end

  defp hint_447d5288(context) do
    {:ok, view, _html} = visit(context, [{:status, []}])
    page = page(view)
    held = page.surfaces["status"]
    validated = validated(:status)
    env = Keyword.put(env(), :state, held.state)
    {:ok, readers} = Surface.readers(validated, env)
    assert Enum.flat_map(held.order, &Map.get(held.readers, &1, [])) == readers

    fetched = Surface.fetch(validated, env)

    for {name, cell} <- held.cells do
      assert cell.assigns.drawn == fetched[name].drawn
      assert Map.keys(cell.assigns.deliveries) == Map.keys(fetched[name].deliveries)
    end

    for %{reader: {:source, _name, _request}, cell: cell, slot: slot} <- readers do
      {:ok, drawn} = Surface.drawn(:live, fetched[cell].deliveries[slot])
      assert drawn == held.cells[cell].assigns.drawn
    end

    assert Pages.surface(static(context, [{:status, []}]), "status") == rendered(:status)
  end

  # live-proc-mount-rule
  @tag verifies: ["spec/01-processes.md#live-proc-mount-rule"]
  test "a surface mounts with one call and renders with its function component; the host's own handle_event, handle_info and handle_params clauses still run for events and messages that aren't the runtime's; two surfaces mount in one LiveView and a third under a mounted name is {:mounted, name}",
       context do
    hint_db38a33d(context)
  end

  defp hint_db38a33d(context) do
    {:ok, view, html} = visit(context, [{:status, []}, {:wide, []}])
    assert Pages.wrapped?(html, "status") and Pages.wrapped?(html, "wide")

    html = render_hook(view, "host-ping", %{})
    assert html =~ ~s(<ul id="host-events"><li>host-ping</li></ul>)
    send(view.pid, {:host, :hello})
    assert render(view) =~ "{:host, :hello}"
    assert ask(view, & &1.assigns.host_params) == [%{}]

    # mw-event is the runtime's: the host's handle_event never sees it.
    render_click(element(view, "#status-table_services button[value=host]"))
    refute render(view) =~ "<li>mw-event</li>"

    {:ok, _view, html} = visit(context, [{:status, []}, {{:status, "status"}, []}])
    assert html =~ "{[:surface], {:mounted, &quot;status&quot;}}"
  end

  @tag verifies: ["spec/01-processes.md#live-proc-proof-rule"]
  test "a proof answers what rendered, or the crash's reason with no message" do
    assigns = fn mode ->
      %{settings: %{"mode" => mode, "label" => "x"}, context: %{instance: "p"}}
    end

    assert Proof.pure(Macaw.Live.Test.Label, :content, assigns.("ok")) ==
             {:ok, {:safe, "<p>x</p>"}}

    assert Proof.pure(Macaw.Live.Test.Label, :content, assigns.("raise")) ==
             {:crashed, {:raised, ArgumentError}}

    assert Proof.pure(Macaw.Live.Test.Label, :content, assigns.("throw")) ==
             {:crashed, {:raised, :throw}}

    assert {:crashed, {:reductions, _spent}} =
             Proof.pure(Macaw.Live.Test.Label, :content, assigns.("loop"), reductions: 100_000)

    capture_log(fn ->
      assert Proof.pure(Macaw.Live.Test.Label, :content, assigns.("grow"), heap: 100_000) ==
               {:crashed, :killed}
    end)

    assert Macaw.Live.Cell.limit([nil, 10], 100, 25_000_000) == 1_000_000 + 4_096 * 110
    assert Macaw.Live.Cell.limit([100_000], 5_000, 25_000_000) == 1_000_000 + 4_096 * 5_000
    assert Macaw.Live.Cell.limit([5_000, 5_000], 5_000, 25_000_000) == 25_000_000
  end

  # Every built-in on one surface, its containers drawing their panes' markers.
  defp builtins do
    pane = fn names ->
      for n <- names, do: %{name: n, label: String.upcase(n), surface: "p" <> n}
    end

    Surface.build!("builtins",
      cells: [
        {"macaw.table", source: "services"},
        {"macaw.status_grid",
         source: "services", fields: %{"name" => "host", "status" => "host", "detail" => "v"}},
        {"macaw.stat", source: "services", fields: %{"value" => "v"}},
        {"macaw.meter", source: "services", settings: %{"max" => 10}, fields: %{"value" => "v"}},
        {"macaw.record", source: "services", fields: %{"fields" => ["host", "v"]}},
        {"macaw.feed", source: "services", fields: %{"t" => "t", "title" => "host"}},
        {"macaw.tabs", settings: %{"label" => "Views"}, panes: pane.(~w(a b))},
        {"macaw.drawer", settings: %{"label" => "More"}, panes: pane.(~w(a))},
        {"macaw.accordion", panes: pane.(~w(a b))},
        {"macaw.split", panes: pane.(~w(a b))}
      ]
    )
  end

  defp markup(html), do: html |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()

  # The renders a test component reported for `instance` since it listened.
  defp reported(instance, n \\ 0) do
    receive do
      {:rendered, ^instance, _settings, _pid} -> reported(instance, n + 1)
    after
      0 -> n
    end
  end

  # live-proc-proof-placed
  @tag verifies: ["spec/01-processes.md#live-proc-proof-placed"]
  test "a changed pure cell renders once per change, in its proof; what the proof answers is placed with the markup rendering in the component gives, for every built-in fixture and a HEEx render with a keyed comprehension, whose diff still sends only the entries that changed; a safe render crosses from the proof and through its component's update as one referenced binary, a keyed render as its parts' binaries",
       context do
    proof_placed(context)
  end

  defp proof_placed(context) do
    # The markup placed is the markup rendering in the component gives: every built-in and
    # every fixture surface, the keyed fixture's HEEx render among them.
    surfaces = [builtins() | Enum.map(@fixtures, &Fixtures.surface/1)]

    for surface <- surfaces do
      {:ok, validated} = Surface.validate(surface, Fixtures.registry(), Fixtures.sources())
      fetched = Surface.fetch(validated, env())
      {:ok, cells} = Surface.cells(validated, fetched, env())

      for cell <- cells do
        placed = Proof.render(cell.module, cell.kind, cell.assigns)
        assert markup(placed) == markup(cell.module.render(cell.kind, cell.assigns))

        case placed do
          {:safe, html} ->
            assert is_binary(html)

          %Phoenix.LiveView.Rendered{} ->
            assert cell.module == Macaw.Live.Test.Keyed

          keyed when Macaw.Live.Keyed.keyed?(keyed) ->
            assert Enum.all?(
                     [keyed.head, keyed.gap_before, keyed.gap_after, keyed.tail],
                     &is_binary/1
                   )

            assert Enum.all?(keyed.rows, &is_binary(elem(&1, 2)))
        end
      end
    end

    # A changed pure cell renders once, in its proof, and its component places that. The
    # surface is named for this test alone: reports go by instance id, and other tests
    # mount the wide fixture under its own name.
    s = "once#{System.unique_integer([:positive])}"
    bound = "#{s}-bound"
    {:ok, view, _html} = visit(context, [{{:wide, s}, []}, {:status, []}])
    settle(view)
    Macaw.Live.Test.Reports.listen(bound)
    mw = JSON.encode!(%{"instance" => bound, "name" => "pick", "value" => %{"label" => "Once"}})
    render_hook(view, "mw-event", %{"mw" => mw})
    settle(view)
    assert render(view) =~ ~s(id="#{bound}"><p>Once</p>)
    assert reported(bound) == 1

    # A safe render crosses as one referenced binary: the proof's answer and the update
    # carry its reference, a few words whatever the markup's bytes.
    count = page(view).surfaces["status"].cells["count_services"]
    assert {:safe, html} = count.placed
    assert is_binary(html)

    {:safe, wide} =
      Proof.render(Macaw.Live.Test.Label, :content, %{
        count.assigns
        | settings: %{"label" => String.duplicate("w", 200)}
      })

    assert byte_size(wide) > 64 and :erts_debug.flat_size({:safe, wide}) <= 16

    # A keyed render crosses as its parts' binaries: its head, over 64 bytes, a reference.
    table = page(view).surfaces["status"].cells["table_services"]
    keyed? = Macaw.Live.Keyed.keyed?(table.placed)
    assert keyed?
    assert byte_size(table.placed.head) > 64 and :erts_debug.flat_size(table.placed.head) <= 8

    init = Macaw.Live.Page.Panes.init(page(view), page(view).surfaces["status"], table)
    assert init.assigns == %{} and init.placed == table.placed
  end

  # live-proc-keyed
  @tag verifies: ["spec/01-processes.md#live-proc-keyed"]
  test "a keyed render is placed by key: one changed row of the 1,000-row table sends that row alone, an append that row, a sort no row's markup, and a range move its gaps and the rows entering, never the head",
       context do
    keyed_placed(context)
    keyed_range(context)
  end

  defp keyed_placed(context) do
    table = Moves.table(context)
    rows = Moves.thousand()
    _first = Moves.push_rows(table, rows)

    changed = Moves.push_rows(table, Moves.one_changed(rows))
    assert Diffs.rows_sent(changed.diffs) == 1
    assert Enum.any?(Diffs.sent(changed.diffs), &(&1 =~ "2020-01-01T00:00:00Z"))
    refute Enum.any?(Diffs.sent(changed.diffs), &(&1 =~ "<thead"))

    last = %{"t" => Fixtures.now(), "v" => 1_001.0, "host" => "h1001"}
    appended = Moves.push_rows(table, Moves.one_changed(rows) ++ [last])
    assert Diffs.rows_sent(appended.diffs) == 1
    assert Enum.any?(Diffs.sent(appended.diffs), &(&1 =~ "h1001"))

    # A sort moves every row and draws none again.
    before = keys(table)
    sorted = Moves.sort(table)
    assert Diffs.rows_sent(sorted.diffs) == 0
    assert Enum.sort(keys(table)) == Enum.sort(before) and keys(table) != before
  end

  # A live table drawing a range of its rows (macaw#440): its range event moves the range,
  # and the diff carries the gaps and the rows entering it, never the head.
  defp keyed_range(context) do
    s = "range#{System.unique_integer([:positive])}"
    mounts = [{{:big_table, s}, [ceiling: 5_000, row_height: 640, debounce: 0]}]
    {:ok, view, _html} = visit(context, mounts)
    settle(view)
    table = %{view: view, surface: s, instance: "#{s}-table"}

    {from, count, total} = held_table(table).placed.range
    assert count < total
    before = keys(table)
    first = from + count

    mw =
      JSON.encode!(%{
        "instance" => table.instance,
        "name" => "range",
        "value" => %{"first" => first}
      })

    {diffs, _} =
      Diffs.during(view, fn -> render_hook(view, "mw-event", %{"mw" => mw}) && settle(view) end)

    entering = keys(table) -- before
    assert entering != [] and held_table(table).placed.range != {from, count, total}
    assert Diffs.rows_sent(diffs) == length(entering)
    refute Enum.any?(Diffs.sent(diffs), &(&1 =~ "<thead"))
    assert Enum.any?(Diffs.sent(diffs), &(&1 =~ "data-mw-gap="))
  end

  defp held_table(table), do: page(table.view).surfaces[table.surface].cells["table"]

  # The keys of the rows the table drew, in order.
  defp keys(table), do: Enum.map(held_table(table).placed.rows, &elem(&1, 0))
end
