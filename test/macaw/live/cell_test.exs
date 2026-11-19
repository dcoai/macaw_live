defmodule Macaw.Live.CellTest do
  # The contained cell (spec/02): its process, its order, its batches, its answers and its
  # proof, each through the page a host mounts or, for the order and the answers, a cell
  # started straight under the test's Cells with this test process as its page.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host
  import ExUnit.CaptureLog

  alias Macaw.Live.{Cell, Page}
  alias Macaw.Live.Test.{Diffs, Fixtures, Reports, Rows, Tally}

  setup :start_live

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  defp mw(instance, name, value) do
    %{"mw" => JSON.encode!(%{"instance" => instance, "name" => name, "value" => value})}
  end

  defp event(view, payload) do
    render_hook(view, "mw-event", payload)
    settle(view)
    render(view)
  end

  # A delivery of rows as packed columns, a table built anew each call.
  defp delivery(rows) do
    {:ok, table} = Macaw.Data.Table.from(rows)

    {:ok, delivery} =
      Macaw.Data.Delivery.new(table, types: %{"t" => :time, "v" => :number, "host" => :category})

    delivery
  end

  defp validated({_fixture, _name} = fixture) do
    {:ok, validated} =
      Macaw.Surface.validate(Fixtures.surface(fixture), Fixtures.registry(), Fixtures.sources())

    validated
  end

  # A cell's inputs as the page builds them, from the fixture's first fetch.
  defp inputs(fixture, name) do
    validated = validated({fixture, unique(Atom.to_string(fixture))})
    {:ok, state} = Macaw.State.new(validated)
    env = [sources: Fixtures.sources(), ceiling: 1_000, now: Fixtures.now(), state: state]
    fetched = Macaw.Surface.fetch(validated, env)
    renv = [now: Fixtures.now(), state: state, mode: :live, values: %{name => nil}]
    {:ok, spec} = Macaw.Surface.cell(validated, name, fetched, renv)
    inputs = Page.Contained.inputs(validated, state, spec, fetched[name])
    {validated, spec, inputs}
  end

  # A cell started straight under the test's Cells, this process its page, which sends it
  # its first batch once started, as the page does once it monitors it (spec/02 §1).
  defp start_cell(context, validated, spec, batch, limit \\ 1_000_000) do
    args = %{
      page: self(),
      instance: spec.instance,
      module: spec.module,
      kind: spec.kind,
      settings: validated.cells[spec.name].settings,
      context: spec.assigns.context,
      limit: limit
    }

    cells = Macaw.Live.Supervisor.child(context.live, :cells)
    {:ok, pid} = DynamicSupervisor.start_child(cells, {Cell, args})
    send(pid, {:macaw_live, :batch, 1, batch})
    pid
  end

  defp proved(instance, seq) do
    assert_receive {:macaw_live, :proved, ^instance, ^seq, result}, 5_000
    result
  end

  # The cell process a transition of `instance` waits in at a gatekeeper's gate.
  defp held_cell(instance) do
    assert_receive {:waiting, ^instance, pid}, 5_000
    pid
  end

  # live-cells-process-rule
  @tag verifies: ["spec/02-contained-cells.md#live-cells-process-rule"]
  test "a cell is started temporary under the supervisor's Cells, sets its heap limit before anything else, monitors its page and stops normally when the page ends; start_child answers before the component's init runs; the supervisor never restarts it",
       context do
    process(context)
  end

  defp process(context) do
    cells = Macaw.Live.Supervisor.child(context.live, :cells)
    assert %{restart: :temporary} = Cell.child_spec(%{})

    # start_child answers while the component's init is held at its gate.
    {validated, spec, inputs} = inputs(:contained, "tally")
    keeper = Reports.gatekeeper(spec.instance, :init)
    pid = start_cell(context, validated, spec, Page.Contained.first(inputs), 2_000_000)
    assert pid in for({_, child, _, _} <- DynamicSupervisor.which_children(cells), do: child)
    assert_receive {:waiting, _instance, ^pid}, 5_000

    # Its heap limit was set before init ran, and it monitors this page, unlinked.
    assert {:max_heap_size, %{size: 2_000_000, kill: true, include_shared_binaries: false}} =
             Process.info(pid, :max_heap_size)

    assert {:process, self()} in elem(Process.info(pid, :monitors), 1)
    refute self() in elem(Process.info(pid, :links), 1)
    Reports.ungate(keeper)
    send(pid, :go)
    assert {:value, _assigns} = proved(spec.instance, 1)

    # Killed, it is not started again by the supervisor.
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    assert DynamicSupervisor.which_children(cells) == []

    # Through a host's page: the cell stops normally when its page ends.
    {:ok, view, _html} = visit(context, [{:contained, []}])
    settle(view)
    cell = cell_pid(view, "contained-tally")
    assert is_pid(cell)
    ref = watch(cell)
    refute cell in elem(Process.info(view.pid, :links), 1)
    Process.flag(:trap_exit, true)
    Process.exit(view.pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^cell, :normal}, 5_000
  end

  # live-cells-order
  @tag verifies: ["spec/02-contained-cells.md#live-cells-order"]
  test "for generated sequences of deliveries, bound values and sizes, a cell's value equals the component's transitions folded in the stated order, and equals Macaw.Surface.render/3's value for the same inputs; a re-delivered equal table, an equal bound value and an equal size apply no transition; a theme or now change applies none and reaches the render",
       context do
    order(context)
  end

  defp order(context) do
    {validated, spec, inputs} = inputs(:contained, "tally")
    inputs = %{inputs | deliveries: %{"rows" => delivery(Fixtures.rows())}}
    declared = inputs.size
    rowsets = [Fixtures.rows(), Rows.rows(4), Rows.rows(2)]

    batch =
      fixed_map(%{
        rows: one_of([constant(nil), member_of(rowsets)]),
        label: one_of([constant(nil), member_of(~w(Hello a b))]),
        size: one_of([constant(nil), member_of([declared, {300, 120}])])
      })

    check all(batches <- list_of(batch, max_length: 6), max_runs: 25) do
      # The last batch carries the declared size, so render/3 builds at the same size.
      batches = batches ++ [%{rows: nil, label: nil, size: declared}]
      spec = put_in(spec.instance, unique("order"))
      instance = spec.instance
      pid = start_cell(context, validated, spec, Page.Contained.first(inputs))
      assert {:value, %{value: first}} = proved(instance, 1)

      {last, _seq} =
        Enum.reduce(batches, {first, 1}, fn b, {_value, seq} ->
          send(pid, {:macaw_live, :batch, seq + 1, sent(b, inputs)})

          case proved(instance, seq + 1) do
            {:value, %{value: value}} ->
              {value, seq + 1}

            {:same, assigns} ->
              refute Map.has_key?(assigns, :value) and {last_value(pid), seq + 1}

            :unchanged ->
              {last_value(pid), seq + 1}
          end
        end)

      assert last == expected(inputs, batches, inputs.assigns.context.instance)

      # render/3's value for the same inputs, its transitions run from scratch.
      label = batches |> Enum.map(& &1.label) |> Enum.reject(&is_nil/1) |> List.last() || "Hello"
      rows = batches |> Enum.map(& &1.rows) |> Enum.reject(&is_nil/1) |> List.last()
      built = rendered_value(validated, spec.name, label, rows || Fixtures.rows())
      assert Map.drop(last, [:log, :instance]) == Map.drop(built, [:log, :instance])
      DynamicSupervisor.terminate_child(Macaw.Live.Supervisor.child(context.live, :cells), pid)
    end

    # Equal inputs apply nothing: an equal table delivered again (a table built anew), an
    # equal bound value, an equal size.
    instance = unique("equal")
    spec = put_in(spec.instance, instance)
    pid = start_cell(context, validated, spec, Page.Contained.first(inputs))
    assert {:value, %{value: before}} = proved(instance, 1)
    # The same rows in other chunks: not `===`, equal by the table's identity.
    rows = Fixtures.rows()
    {:ok, head} = Macaw.Data.Table.from(Enum.take(rows, 1))
    {:ok, tail} = Macaw.Data.Table.from(Enum.drop(rows, 1))
    {:ok, table} = Macaw.Data.Table.append(head, tail)
    rechunked = %{inputs.deliveries["rows"] | rows: table}
    refute rechunked === inputs.deliveries["rows"]
    assert Macaw.Data.Table.equal?(rechunked.rows, inputs.deliveries["rows"].rows)
    again = %{inputs | deliveries: %{"rows" => rechunked}}
    send(pid, {:macaw_live, :batch, 2, Page.Contained.first(again)})
    assert proved(instance, 2) == :unchanged
    assert last_value(pid).log == before.log

    # A now or theme change applies no transition and reaches the render.
    later = DateTime.add(Fixtures.now(), 60)
    context_later = %{inputs.assigns.context | now: later, theme: Macaw.Layers.Theme.default()}
    moved = put_in(inputs.assigns.context, context_later)
    send(pid, {:macaw_live, :batch, 3, Page.Contained.first(moved)})
    assert {:same, assigns} = proved(instance, 3)
    assert last_value(pid).log == before.log

    html =
      Tally.render(:content, Map.put(assigns, :value, before)) |> Phoenix.HTML.safe_to_string()

    assert html =~ inspect(later)
  end

  defp sent(b, inputs) do
    %{
      deliveries: if(b.rows, do: %{"rows" => delivery(b.rows)}, else: %{}),
      bound: if(b.label, do: %{"label" => b.label}, else: %{}),
      size: b.size,
      assigns: inputs.assigns
    }
  end

  defp last_value(pid), do: :sys.get_state(pid).value

  # The component's transitions folded in the stated order over the same inputs, an input
  # equal to the one held skipped.
  defp expected(inputs, batches, instance) do
    [rows] = Map.values(inputs.deliveries) |> Enum.map(&Macaw.Data.Delivery.rows!/1)
    project = fn rows -> Enum.map(rows, &Map.take(&1, ["host", "v"])) end

    first = %{
      instance: instance,
      fail: "none",
      rows: project.(rows),
      bound: Page.Contained.first(inputs).bound,
      size: inputs.size,
      log:
        [:init, {:delivery, "rows", length(rows)}] ++
          for({name, v} <- Enum.sort(Page.Contained.first(inputs).bound), do: {:bound, name, v}) ++
          [{:size, inputs.size}]
    }

    Enum.reduce(batches, first, fn b, value ->
      value =
        if b.rows && project.(b.rows) != value.rows,
          do: %{
            value
            | rows: project.(b.rows),
              log: value.log ++ [{:delivery, "rows", length(b.rows)}]
          },
          else: value

      value =
        if b.label && b.label != value.bound["label"],
          do: %{
            value
            | bound: Map.put(value.bound, "label", b.label),
              log: value.log ++ [{:bound, "label", b.label}]
          },
          else: value

      if b.size && b.size != value.size,
        do: %{value | size: b.size, log: value.log ++ [{:size, b.size}]},
        else: value
    end)
  end

  defp rendered_value(validated, _name, label, rows) do
    {:ok, state} = Macaw.State.new(validated)
    picker = "#{validated.surface.name}-picker"
    payload = mw(picker, "pick", %{"label" => label, "mode" => "ok"})
    {:ok, event} = Macaw.State.event(validated, payload, Fixtures.now())
    {:ok, state, _changed} = Macaw.State.apply(state, event)
    fetched = %{"tally" => %{deliveries: %{"rows" => delivery(rows)}, drawn: :live}}

    {:ok, spec} =
      Macaw.Surface.cell(validated, "tally", fetched,
        now: Fixtures.now(),
        state: state,
        mode: :live
      )

    spec.assigns.value
  end

  # live-cells-batches-rule
  @tag verifies: ["spec/02-contained-cells.md#live-cells-batches-rule"]
  test "deliveries arriving ten times faster than a cell transitions reach it as batches holding only the newest delivery per slot, never more than one in flight, and its last value is the transitions over the newest inputs; the page answers other cells and events meanwhile; an answer for another sequence is ignored",
       context do
    batches(context)
  end

  defp batches(context) do
    s = unique("b")
    other = "#{s}-other"
    keeper = Reports.gatekeeper(other)
    {:ok, view, _html} = visit(context, [{{:contained, s}, []}])
    cell = held_cell(other)

    # Ten deliveries while the cell is held in its first: each fetched and waiting.
    newest =
      for n <- 1..10 do
        rows = Rows.rows(n + 4)

        # The source as described, its params kept: only its rows move.
        {metrics, nil} = Fixtures.sources()["metrics"]
        sources = Map.put(Fixtures.sources(), "metrics", {%{metrics | rows: rows}, nil})

        :ok =
          run(view, fn socket ->
            {:ok, socket} = Macaw.Live.put_sources(socket, s, sources)
            {:ok, socket}
          end)

        settle_turns(view)
        rows
      end
      |> List.last()

    # One batch in flight, none in the cell's mailbox, the newest delivery waiting.
    {:messages, mailbox} = Process.info(cell, :messages)
    refute Enum.any?(mailbox, &match?({:macaw_live, :batch, _, _}, &1))
    held = cell(view, other)
    assert held.run.inflight == 1

    assert held.pending.deliveries["rows"]
           |> delivered()
           |> Macaw.Data.Delivery.rows!()
           |> length() ==
             length(newest)

    # The page answers an event on another cell meanwhile.
    html = event_now(view, mw("#{s}-picker", "pick", %{"label" => "Moved", "mode" => "ok"}))
    assert html =~ "<p>Moved</p>"

    # Released, the cell takes one more batch, the newest delivery, and draws it.
    Reports.ungate(keeper)
    send(cell, :go)
    settle(view)
    value = cell(view, other).assigns.value
    assert Enum.count(value.log, &match?({:delivery, _, _}, &1)) == 2
    assert length(value.rows) == length(newest)
    assert render(view) =~ "Other: #{length(newest)} rows"

    # An answer for another sequence is ignored.
    before = cell(view, other)
    send(view.pid, {:macaw_live, :proved, other, 99, {:value, %{bogus: true}}})
    settle(view)
    assert cell(view, other).assigns == before.assigns
  end

  defp event_now(view, payload) do
    render_hook(view, "mw-event", payload)
    _ = :sys.get_state(view.pid)
    render(view)
  end

  @tag verifies: ["spec/02-contained-cells.md#live-cells-batches-rule"]
  test "the batch protocol's model holds over every ordering, and breaks when the page sends a busy cell another batch" do
    assert Macaw.Live.Test.Model.assert_holds(Macaw.Live.Specs.Batch).status == :ok

    broken =
      Macaw.Live.Test.Model.check(Macaw.Live.Specs.Batch, %{constants: %{one_in_flight: false}})

    assert broken.status == :violation
    assert ExTLA.Trace.format(broken.violation) =~ "one_batch_in_mailbox"
  end

  # live-cells-results
  @tag verifies: ["spec/02-contained-cells.md#live-cells-results"]
  test "a batch that changes the value answers it with the proved assigns; one that changes only the render assigns answers same without the value; one that changes nothing answers unchanged, and the page sends no diff for that cell",
       context do
    results(context)
  end

  defp results(context) do
    {validated, spec, inputs} = inputs(:contained, "tally")
    pid = start_cell(context, validated, spec, Page.Contained.first(inputs))
    instance = spec.instance
    assert {:value, seven} = proved(instance, 1)

    assert Map.keys(seven) |> Enum.sort() == [
             :context,
             :declarations,
             :deliveries,
             :drawn,
             :prepared,
             :settings,
             :value
           ]

    send(
      pid,
      {:macaw_live, :batch, 2, %{Page.Contained.first(inputs) | bound: %{"label" => "New"}}}
    )

    assert {:value, %{value: %{bound: %{"label" => "New"}}}} = proved(instance, 2)

    later = put_in(inputs.assigns.context.now, DateTime.add(Fixtures.now(), 1))

    send(
      pid,
      {:macaw_live, :batch, 3, %{Page.Contained.first(later) | bound: %{"label" => "New"}}}
    )

    assert {:same, six} = proved(instance, 3)

    assert Map.keys(six) |> Enum.sort() == [
             :context,
             :declarations,
             :deliveries,
             :drawn,
             :prepared,
             :settings
           ]

    send(
      pid,
      {:macaw_live, :batch, 4, %{Page.Contained.first(later) | bound: %{"label" => "New"}}}
    )

    assert proved(instance, 4) == :unchanged

    # Through the page: a delivery the value ignores answers unchanged, and its cell is in
    # no diff.
    s = unique("r")
    {:ok, view, _html} = visit(context, [{{:pieces, s}, []}])
    settle(view)
    cids = cids(view)
    seq = cell(view, "#{s}-pieces").seq

    sources =
      Map.put(Fixtures.sources(), "services", {%Rows{rows: Rows.rows(7), name: "services"}, nil})

    {diffs, :ok} =
      Diffs.during(view, fn ->
        :ok =
          run(view, fn socket ->
            {:ok, socket} = Macaw.Live.put_sources(socket, s, sources)
            {:ok, socket}
          end)

        settle(view)
      end)

    held = cell(view, "#{s}-pieces")
    assert held.run.batch == 2 and held.seq == seq
    refute cids["#{s}-pieces"] in Diffs.components(diffs)
  end

  # live-cells-proof-rule
  @tag verifies: ["spec/02-contained-cells.md#live-cells-proof-rule"]
  test "a component raising in render after a transition kills its cell, drawn crashed, and the page never renders the assigns it failed on; a value whose drawing is held as binaries crosses at a flat size independent of how many bytes the binaries hold; same and unchanged copy no value",
       context do
    proof(context)
  end

  defp proof(context) do
    capture_log(fn ->
      s = unique("p")
      {:ok, view, _html} = visit(context, [{{:contained, s}, []}])
      settle(view)
      before = cell(view, "#{s}-tally")
      pid = before.pid
      ref = watch(pid)
      html = event(view, mw("#{s}-picker", "pick", %{"label" => "Hello", "mode" => "render"}))
      assert_receive {:DOWN, ^ref, :process, ^pid, {%ArgumentError{}, _stack}}
      settle(view)
      held = cell(view, "#{s}-tally")
      assert held.drawn == {:crashed, {:raised, ArgumentError}}
      assert held.assigns == before.assigns
      refute held.assigns.settings["mode"] == "render"
      notice = Macaw.Component.Drawn.render(:crashed, nil) |> Phoenix.HTML.safe_to_string()
      assert render(view) =~ ~s(id="#{s}-tally">#{notice}</div>)
      assert html =~ "<p>Hello</p>"
      assert Process.alive?(view.pid)
    end)

    # The value's crossing is its flat size, its binaries counted by reference.
    {validated, spec, inputs} = inputs(:pieces, "pieces")

    crossings =
      for bytes <- [100, 100_000] do
        instance = unique("x")
        spec = put_in(spec.instance, instance)

        pid =
          start_cell(context, validated, spec, %{
            Page.Contained.first(inputs)
            | bound: %{"bytes" => bytes}
          })

        result = proved(instance, 1)
        assert {:value, %{value: %{pieces: [piece | _]}}} = result
        assert byte_size(piece) == bytes

        send(
          pid,
          {:macaw_live, :batch, 2,
           %{
             Page.Contained.first(inputs)
             | bound: %{"bytes" => bytes},
               assigns: put_in(inputs.assigns.context.now, DateTime.add(Fixtures.now(), 1))
           }}
        )

        assert {:same, five} = proved(instance, 2)
        refute Map.has_key?(five, :value)

        send(
          pid,
          {:macaw_live, :batch, 3,
           %{
             Page.Contained.first(inputs)
             | bound: %{"bytes" => bytes},
               assigns: put_in(inputs.assigns.context.now, DateTime.add(Fixtures.now(), 1))
           }}
        )

        assert proved(instance, 3) == :unchanged
        {:erts_debug.flat_size(result), :erts_debug.flat_size(five)}
      end

    [{small, five}, {large, five_large}] = crossings
    assert large == small
    assert five == five_large
  end
end
