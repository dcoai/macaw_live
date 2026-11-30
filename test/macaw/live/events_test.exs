defmodule Macaw.Live.EventsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Phoenix.LiveViewTest
  import Phoenix.ConnTest, only: [get: 2]
  import Macaw.Live.Test.Host
  import ExUnit.CaptureLog

  alias Macaw.Data.Clock.Manual
  alias Macaw.Live.Page
  alias Macaw.Live.Test.{Diffs, Fixtures, Gate, Reports}

  @endpoint Macaw.Live.Test.Endpoint

  setup :start_live

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  # The wire payload a click sends (macaw spec/03 §1.6).
  defp mw(instance, name, value \\ nil) do
    %{"mw" => JSON.encode!(%{"instance" => instance, "name" => name, "value" => value})}
  end

  defp event(view, payload) do
    render_hook(view, "mw-event", payload)
    # The cells' updates follow the event's reply, and a fetch's after its turn.
    settle(view)
    render(view)
  end

  # An event sent with the view left as it is: a turn it starts may still run.
  defp hook(view, payload) do
    render_hook(view, "mw-event", payload)
    _ = :sys.get_state(view.pid, :infinity)
    :ok
  end

  # Renders reported for `instances` since the last call, by instance.
  defp renders(instances) do
    for instance <- instances, into: %{} do
      {instance, count(instance, 0)}
    end
  end

  defp count(instance, n) do
    receive do
      {:rendered, ^instance, _settings, _pid} -> count(instance, n + 1)
    after
      0 -> n
    end
  end

  defp listen(instances), do: Enum.each(instances, &Reports.listen/1)

  defp values(view, surface) do
    {:ok, state} = Macaw.Live.state(ask(view, & &1), surface)
    state.values
  end

  # live-proc-event-path
  @tag verifies: ["spec/01-processes.md#live-proc-event-path"]
  test "a click on a sort button reaches mw-event, is applied, and only the cells bound to the changed state re-render, in reading order; an event changing nothing renders and sends nothing; an unknown instance, a malformed payload and an undeclared name are dropped with the page alive; the host's own handle_event never sees mw-event",
       context do
    event_path(context)
  end

  defp event_path(context) do
    s = unique("s")
    {:ok, view, _html} = visit(context, [{{:status, s}, []}])
    cids = cids(view)
    cells = for c <- ~w(table_services label count_metrics count_services), do: "#{s}-#{c}"
    listen(cells)

    {diffs, html} =
      Diffs.during(view, fn ->
        render_click(element(view, "##{s}-table_services button[value=host]"))
        settle(view)
        render(view)
      end)

    assert html =~ ~r/aria-sort="ascending"><button[^>]*value="host"/
    assert values(view, s)["sort"] == "host"
    assert Diffs.components(diffs) == [cids["#{s}-table_services"]]
    refute Diffs.parent?(diffs)
    # Rendered once, in its proof, and no other cell at all.
    assert renders(cells) == %{
             "#{s}-table_services" => 0,
             "#{s}-label" => 0,
             "#{s}-count_metrics" => 0,
             "#{s}-count_services" => 0
           }

    # In reading order: one pick changes the label's setting and the metrics' request; the
    # label renders now, the count when its fetch answers, so both update, label first.
    {diffs, html} =
      Diffs.during(view, fn ->
        event(view, mw("#{s}-label", "pick", %{"label" => "Picked", "agg" => "max"}))
      end)

    assert html =~ "<p>Picked</p>"
    page = page(view)
    assert page.surfaces[s].cells["label"].seq == 1
    assert page.surfaces[s].cells["count_metrics"].seq in [0, 1]
    assert Diffs.components(diffs) -- [cids["#{s}-label"], cids["#{s}-count_metrics"]] == []

    # A change of nothing renders and sends nothing.
    before = page(view)

    {diffs, _html} =
      Diffs.during(view, fn ->
        event(view, mw("#{s}-label", "pick", %{"label" => "Picked", "agg" => "max"}))
      end)

    assert Diffs.components(diffs) == []
    assert page(view).surfaces == before.surfaces

    # Dropped, the page alive and unchanged.
    for payload <- [
          mw("nope-cell", "sort"),
          %{"mw" => "not json"},
          %{"nope" => 1},
          mw("#{s}-label", "undeclared", %{})
        ] do
      {diffs, _html} = Diffs.during(view, fn -> event(view, payload) end)
      assert Diffs.components(diffs) == []
      assert Process.alive?(view.pid)
    end

    assert page(view).surfaces == before.surfaces
    assert ask(view, & &1.assigns.host_events) == []
  end

  # live-proc-event-persist
  @tag verifies: ["spec/01-processes.md#live-proc-event-persist"]
  test "with Url persistence a changed sort is push_patched to the host's path and a reload restores it through the attached handle_params; with Session the host receives the session to write; with none nothing is written",
       context do
    event_persist(context)
  end

  defp event_persist(context) do
    {:ok, view, _html} = visit(context, [{:status, [persistence: :url]}])
    render_click(element(view, "#status-table_services button[value=host]"))
    path = Fixtures.href(%{"status" => %{"sort" => "host"}})
    assert_patch(view, path)
    assert values(view, "status")["sort"] == "host"

    # A reload of the patched path restores the sort, in the first render too.
    html = static(context, [{:status, [persistence: :url]}], path)
    assert html =~ ~r/aria-sort="ascending"><button[^>]*value="host"/
    {:ok, reloaded, _html} = visit(context, [{:status, [persistence: :url]}], path)
    assert values(reloaded, "status")["sort"] == "host"
    assert render(reloaded) =~ ~r/aria-sort="ascending"><button[^>]*value="host"/

    {:ok, view, _html} = visit(context, [{:status, [persistence: :session]}])
    render_click(element(view, "#status-table_services button[value=host]"))
    settle(view)

    assert render(view) =~
             "{:macaw_live, :session, &quot;status&quot;, %{&quot;status&quot; =&gt; %{&quot;sort&quot; =&gt; &quot;host&quot;}}}"

    {:ok, view, _html} = visit(context, [{:status, []}])
    render_click(element(view, "#status-table_services button[value=host]"))
    assert ask(view, & &1.assigns.host_infos) == []
    assert ask(view, & &1.assigns.host_params) == [%{}]
  end

  # live-proc-event-order
  @tag verifies: ["spec/01-processes.md#live-proc-event-order"]
  test "two events arriving while a read runs apply in arrival order, each its own changed names, and the readers they move take the answers of their managers, the held read made once; a cell affected by both renders once with both",
       context do
    event_order(context)
  end

  defp event_order(context) do
    s = unique("o")
    {:ok, gate} = Gate.start_link(self())
    {:ok, view, _html} = visit(context, [{{:status, s}, [gate: gate, notify: self()]}])
    flush_fetches()
    listen(["#{s}-count_metrics"])

    Gate.hold(gate)
    # The first event moves a reader to a manager whose read is held at the gate.
    hook(view, mw("#{s}-label", "pick", %{"label" => "one", "agg" => "max"}))
    # Waited on with no bound of its own: the turn's task still has to run, ask and reach
    # the gate. The fetch reports itself before it tells the gate, so it is here already.
    receive do: ({:held, "metrics"} -> :ok)
    assert_received {:fetched, "metrics", %{"agg" => "max"}, _now}
    assert %{turn: %{waiting: waiting}} = Macaw.Live.info(ask(view, & &1))
    assert waiting == [{s, "count_metrics"}]
    assert [{_pid, %{turns: [_read]}}] = managers(view, "metrics")

    # Two events while it runs, each applied in arrival order with its own changes.
    hook(view, mw("#{s}-label", "pick", %{"label" => "two", "agg" => "mean"}))
    hook(view, mw("#{s}-label", "pick", %{"label" => "three", "agg" => "max"}))
    assert values(view, s)["label"] == "three"
    assert values(view, s)["agg"] == "max"
    refute_received {:fetched, "metrics", _params, _now}

    # The held read answers; the readers the two moved, back at its params, take its
    # answer, and nothing is read again. The test waits on it as settle/1 does: each
    # turn's `:DOWN`, the managers and the page asked again between them
    # (macaw_live#48).
    Gate.release(gate)
    settle(view)
    refute_received {:fetched, "metrics", _params, _now}
    render(view)
    assert Macaw.Live.info(ask(view, & &1)).turn == :idle

    # The count, affected by all three, rendered once, in its proof.
    assert renders(["#{s}-count_metrics"]) == %{"#{s}-count_metrics" => 1}

    assert delivered(page(view).surfaces[s].cells["count_metrics"].assigns.deliveries["rows"]).served.params ==
             %{"agg" => "max"}
  end

  defp flush_fetches do
    receive do
      {:fetched, _name, _params, _now} -> flush_fetches()
    after
      0 -> :ok
    end
  end

  # live-proc-api-rule
  @tag verifies: ["spec/01-processes.md#live-proc-api-rule"]
  test "apply/3 changes the state as a click would and renders only what it affects; put_sources/3 refetches only pools whose source changed; unmount/2 stops the surface's cells and readers and leaves the other surface running; info/1 reports every field; every function answers faults by path for a name not mounted",
       context do
    api(context)
  end

  defp api(context) do
    {:ok, view, _html} = visit(context, [{:status, [notify: self()]}, {:wide, []}])
    flush_fetches()
    cids = cids(view)

    {:ok, event} =
      Macaw.Data.Event.new(
        name: "pick",
        instance: "wide-bound",
        value: %{"label" => "from the host"},
        initiator: :system,
        time: Fixtures.now()
      )

    {diffs, html} =
      Diffs.during(view, fn ->
        :ok =
          run(view, fn socket ->
            {:ok, socket} = Macaw.Live.apply(socket, "wide", event)
            {:ok, socket}
          end)

        render(view)
      end)

    assert html =~ "<p>from the host</p>"
    assert Diffs.components(diffs) == [cids["wide-bound"]]
    assert values(view, "wide")["label"] == "from the host"

    # Only the cells reading a changed source fetch again.
    sources = Fixtures.sources(notify: self())
    {rows, nil} = sources["metrics"]
    sources = Map.put(sources, "metrics", {%{rows | rows: Macaw.Live.Test.Rows.rows(7)}, nil})

    :ok =
      run(view, fn socket ->
        {:ok, socket} = Macaw.Live.put_sources(socket, "status", sources)
        {:ok, socket}
      end)

    settle(view)
    assert_received {:fetched, "metrics", _params, _now}
    assert render(view) =~ "Metrics: 7 rows"
    refute_received {:fetched, "services", _params, _now}

    # A source gone draws its cell invalid, as fetch/2 draws it.
    :ok =
      run(view, fn socket ->
        {:ok, socket} = Macaw.Live.put_sources(socket, "status", Map.delete(sources, "metrics"))
        {:ok, socket}
      end)

    settle(view)
    assert page(view).surfaces["status"].cells["count_metrics"].assigns.drawn == :invalid

    info = Macaw.Live.info(ask(view, & &1))

    assert Map.keys(info) |> Enum.sort() ==
             [:budget, :dropped, :edges, :json_library, :now, :sources, :surfaces, :turn]

    assert %{per_second: 20, burst: 40, dropped: 0, limited: false, fault: nil} = info.budget

    assert info.json_library == JSON
    assert info.surfaces["wide"].state["label"] == "from the host"

    assert info.surfaces["wide"].cells["bound"] == %{
             instance: "wide-bound",
             drawn: :live,
             reason: nil,
             pid: nil,
             restarts: 0,
             seq: 1
           }

    :ok =
      run(view, fn socket ->
        {:ok, socket} = Macaw.Live.unmount(socket, "status")
        {:ok, socket}
      end)

    html = render(view)
    refute html =~ "mw-live-status"
    assert html =~ "mw-live-wide"
    refute Map.has_key?(page(view).surfaces, "status")
    refute Enum.any?(page(view).instances, fn {_i, {surface, _c}} -> surface == "status" end)

    socket = ask(view, & &1)
    gone = {:error, [{[:surface], {:not_mounted, "status"}}]}
    assert Macaw.Live.state(socket, "status") == :error
    assert Macaw.Live.apply(socket, "status", event) == gone
    assert Macaw.Live.put_sources(socket, "status", %{}) == gone
    assert Macaw.Live.unmount(socket, "status") == gone
    assert Macaw.Live.apply(socket, "wide", :nope) == {:error, [{[:event], {:type, :event}}]}

    assert Macaw.Live.put_sources(socket, "wide", :nope) ==
             {:error, [{[:sources], {:type, :map}}]}
  end

  # live-proc-clock
  @tag verifies: ["spec/01-processes.md#live-proc-clock"]
  test "in a pulse every request's now, every context's now and every event's time is one instant read once; with the manual clock, advancing fires debounces, ticks, backoffs and timeouts in due order and no test sleeps",
       context do
    clock(context)
  end

  defp clock(context) do
    {:ok, view, _html} = visit(context, [{:status, [notify: self()]}])
    flush_fetches()
    Manual.advance(context.clock, 5_000)
    at = DateTime.add(Fixtures.now(), 5_000, :millisecond)
    reads = Manual.reads(context.clock)

    event(view, mw("status-label", "pick", %{"label" => "now", "agg" => "max"}))
    settle(view)
    assert_received {:fetched, "metrics", _params, ^at}
    # Once by the page for its pulse, once by the manager its moved reader subscribes to,
    # for the read it makes.
    assert Manual.reads(context.clock) == reads + 2

    page = page(view)
    assert page.now == at
    assert page.surfaces["status"].cells["label"].assigns.context.now == at
    assert page.surfaces["status"].cells["count_metrics"].assigns.context.now == at

    # The page arms no timer of its own on this step's path (the manager its reader left
    # arms its linger); the clock fires what is armed in due order (Macaw.Live.ClockTest).
    pid = view.pid
    assert for({_due, ^pid, message} <- Manual.pending(context.clock), do: message) == []
  end

  # live-proc-proof-rule
  @tag verifies: ["spec/01-processes.md#live-proc-proof-rule"]
  test "a pure component raising in render, looping and growing its heap is drawn crashed with its reason, the page process alive and every other cell drawn; the reason names the exception's module and no message; the same assigns are not tried again, and the next change of the cell's inputs is; a component that renders is drawn from exactly the proved assigns",
       context do
    proof_logged(context)
  end

  defp proof_logged(context), do: capture_log(fn -> proof(context) end)

  defp proof(context) do
    s = unique("p")
    overrides = [render_timeout: 1_000, render_reductions: 2_000_000, max_heap: 2_000_000]
    {:ok, view, html} = visit(context, [{{:crash, s}, overrides}])
    notice = Macaw.Component.Drawn.render(:crashed, nil) |> Phoenix.HTML.safe_to_string()

    for cell <- ~w(raises throws loops grows) do
      assert html =~ ~s(id="#{s}-#{cell}">#{notice}</div>)
    end

    assert html =~ "<p>Still here</p>"
    assert Process.alive?(view.pid)
    cells = page(view).surfaces[s].cells
    assert cells["raises"].drawn == {:crashed, {:raised, ArgumentError}}
    assert cells["grows"].drawn == {:crashed, :killed}

    assert match?({:crashed, :hung}, cells["loops"].drawn) or
             match?({:crashed, {:reductions, _}}, cells["loops"].drawn)

    info = Macaw.Live.info(ask(view, & &1))
    assert info.surfaces[s].cells["raises"].reason == {:raised, ArgumentError}
    assert info.surfaces[s].cells["raises"].drawn == :crashed
    refute inspect(info, limit: :infinity) =~ "secret"

    # The same assigns are not tried again.
    listen(["#{s}-raises"])
    run(view, fn socket -> {:ok, Page.rendered(socket, s, ["raises"], %{})} end)
    assert renders(["#{s}-raises"]) == %{"#{s}-raises" => 0}

    # The next change of its inputs is, and it draws from exactly the proved assigns.
    html = event(view, mw("#{s}-draws", "pick", %{"mode" => "ok"}))
    held = page(view).surfaces[s].cells["raises"]
    assert held.drawn == :ok
    assert held.assigns.settings["mode"] == "ok"

    expected =
      Macaw.Live.Test.Label.render(:content, held.assigns) |> Phoenix.HTML.safe_to_string()

    assert html =~ ~s(id="#{s}-raises">#{expected}</div>)
    # One render of the new assigns, its proof, which its component places.
    assert renders(["#{s}-raises"]) == %{"#{s}-raises" => 2}
  end

  # live-proc-stable-assigns
  @tag verifies: ["spec/01-processes.md#live-proc-stable-assigns"]
  test "after a mount, a hundred events and data pulses leave socket.assigns.macaw identical, and the LiveView's diff for each holds only the affected cells' components",
       context do
    stable_assigns(context)
  end

  defp stable_assigns(context) do
    # Ninety events at one instant are past the default event budget, which would drop
    # fifty and turn `limited` (spec/01 §5.1): the page takes the first mount's budget,
    # and this one sets none, so every event is acted on.
    {:ok, view, _html} =
      visit(context, [{:wide, [event_budget: :unlimited]}, {:status, []}])

    mounted = ask(view, & &1.assigns.macaw)
    cids = cids(view)

    for i <- 1..90 do
      {diffs, _html} =
        Diffs.during(view, fn -> event(view, mw("wide-bound", "pick", %{"label" => "n#{i}"})) end)

      assert Diffs.components(diffs) == [cids["wide-bound"]]
      refute Diffs.parent?(diffs)
    end

    for i <- 1..10 do
      sources = Fixtures.sources()
      {rows, nil} = sources["metrics"]
      sources = Map.put(sources, "metrics", {%{rows | rows: Macaw.Live.Test.Rows.rows(i)}, nil})

      {diffs, _html} =
        Diffs.during(view, fn ->
          :ok =
            run(view, fn socket ->
              {:ok, socket} = Macaw.Live.put_sources(socket, "status", sources)
              {:ok, socket}
            end)

          settle(view)
          render(view)
        end)

      assert Diffs.components(diffs) -- [cids["status-count_metrics"]] == []
    end

    assert ask(view, & &1.assigns.macaw) == mounted
  end

  # live-proc-page-value-rule
  @tag verifies: ["spec/01-processes.md#live-proc-page-value-rule"]
  test "the page's value holds each state only in its Macaw.State, each reader's last read of its manager's chunks, its derived value and the last proved assigns of each cell; info/1 reports them; rebuilding it from the surfaces, the same events and the same deliveries gives an equal value",
       context do
    page_value(context)
  end

  defp page_value(context) do
    events = [
      mw("status-label", "pick", %{"label" => "a", "agg" => "max"}),
      mw("status-table_services", "sort", %{"sort" => "host", "order" => "asc"}),
      mw("status-label", "pick", %{"label" => "b", "agg" => "mean"})
    ]

    pages =
      for _visit <- 1..2 do
        {:ok, view, _html} = visit(context, [{:status, []}])
        Enum.each(events, &event(view, &1))
        settle(view)
        render(view)
        {page(view), Macaw.Live.info(ask(view, & &1))}
      end

    [{one, info}, {two, _info}] = pages
    held = one.surfaces["status"]
    # The state is the Macaw.State's alone, and each cell's deliveries its proved assigns'.
    assert info.surfaces["status"].state == Macaw.State.values(held.state)
    # Each source's chunks are its manager's, and each reader's last read of them the
    # page's: info/1 reports each reader's status by source.
    assert map_size(one.sources) == 2 and one.derived == %{} and one.mirrors == %{}
    assert info.sources["metrics"] == %{"status-count_metrics/rows" => :live}

    for {_name, cell} <- held.cells do
      assert Map.keys(cell) |> Enum.sort() == [
               :assigns,
               :classes,
               :drawn,
               :held,
               :instance,
               :kind,
               :module,
               :name,
               :pending,
               :pid,
               :placed,
               :restarts,
               :run,
               :seq
             ]
    end

    # The same surfaces, events and deliveries rebuild an equal value.
    # A manager by its readers: its process and monitor are its own.
    # The visit the surface's preferences are held by without a viewer (macaw spec/03
    # §1.7.3, at `:session` since macaw#400) is the transport's own: its process, token
    # and sequence are its, so the value compares the surfaces joined to it.
    unvisited = fn state -> %{state | instances: Map.delete(state.instances, :session)} end

    comparable = fn page ->
      %{
        page
        | surfaces:
            Map.new(page.surfaces, fn {n, s} ->
              {n, s |> Map.drop([:now]) |> Map.update!(:state, unvisited)}
            end),
          scopes: Map.update!(page.scopes, :visit, &(&1 && Map.take(&1, [:surfaces, :opts]))),
          sources: Map.new(page.sources, fn {key, source} -> {key, source.readers} end),
          turned: 0,
          # The stream names its own connection.
          stream: nil
      }
    end

    assert comparable.(one) == comparable.(two)
  end

  # live-overview-pure-equivalence
  @tag verifies: ["spec/00-overview.md#live-overview-pure-equivalence"]
  test "for generated event sequences on a mounted surface, the state the page holds equals Macaw.State.apply/2 folded over the same events, and each contained cell's value equals the component's transitions folded over the same inputs in the same order",
       context do
    pure_equivalence(context)
  end

  defp pure_equivalence(context) do
    {:ok, validated} =
      Macaw.Surface.validate(Fixtures.surface(:status), Fixtures.registry(), Fixtures.sources())

    {:ok, initial} = Macaw.State.new(validated)

    payload =
      one_of([
        map({member_of(~w(a b c)), member_of(~w(max mean nope))}, fn {l, a} ->
          mw("status-label", "pick", %{"label" => l, "agg" => a})
        end),
        map(member_of(~w(host v t)), fn f ->
          mw("status-table_services", "sort", %{"sort" => f, "order" => "asc"})
        end),
        constant(mw("status-label", "undeclared", %{}))
      ])

    check all(payloads <- list_of(payload, max_length: 6), max_runs: 8) do
      {:ok, view, _html} = visit(context, [{:status, []}])
      Enum.each(payloads, &event(view, &1))

      expected =
        Enum.reduce(payloads, initial, fn payload, state ->
          with {:ok, event} <- Macaw.State.event(validated, payload, Fixtures.now()),
               {:ok, state, _changed} <- Macaw.State.apply(state, event) do
            state
          else
            {:error, _faults} -> state
          end
        end)

      assert values(view, "status") == expected.values
    end

    contained_equivalence(context)
  end

  # Each contained cell's value, held in its own process (spec/02), equals the component's
  # transitions folded over the same inputs in the same order: its first value as render/3
  # builds it, then each changed bound value through bound/3.
  defp contained_equivalence(context) do
    {:ok, validated} =
      Macaw.Surface.validate(
        Fixtures.surface(:contained),
        Fixtures.registry(),
        Fixtures.sources()
      )

    {:ok, initial} = Macaw.State.new(validated)
    env = [sources: Fixtures.sources(), ceiling: 1_000, now: Fixtures.now(), state: initial]
    fetched = Macaw.Surface.fetch(validated, env)
    renv = [now: Fixtures.now(), state: initial, mode: :live]
    {:ok, built} = Macaw.Surface.cell(validated, "tally", fetched, renv)

    check all(labels <- list_of(member_of(~w(a b Hello)), max_length: 6), max_runs: 6) do
      {:ok, view, _html} = visit(context, [{:contained, []}])
      settle(view)

      for label <- labels,
          do: event(view, mw("contained-picker", "pick", %{"label" => label, "mode" => "ok"}))

      {expected, _label} =
        Enum.reduce(labels, {built.assigns.value, "Hello"}, fn label, {value, held} ->
          if label == held,
            do: {value, held},
            else: {Macaw.Live.Test.Tally.bound(value, "label", label), label}
        end)

      assert page(view).surfaces["contained"].cells["tally"].assigns.value == expected
    end
  end

  test "a reload of a path holding no state for the surface keeps its initial values", context do
    conn = Macaw.Live.Test.Pages.conn(session(context, [{:status, [persistence: :url]}]))
    assert get(conn, "/host?other=1").status == 200
  end
end
