defmodule Macaw.Live.DataTest do
  # A connected page's live data (spec/03 §1, §2, §2.1): its readers from readers/2, one
  # monitor per source, and the turns that tick them off the page's process, all on the
  # manual clock: a first wait, a turn's timeout and a poll are timers a test fires by
  # advancing it, never a sleep.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host
  import ExUnit.CaptureLog

  alias Macaw.Live.{Data, Page}
  alias Macaw.Data.Clock.Manual
  alias Macaw.Live.Test.{Fixtures, Gate}
  alias Macaw.Surface

  setup :start_live

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  defp mw(instance, name, value) do
    %{"mw" => JSON.encode!(%{"instance" => instance, "name" => name, "value" => value})}
  end

  defp event(view, instance, name, value) do
    render_hook(view, "mw-event", mw(instance, name, value))
    _ = :sys.get_state(view.pid, :infinity)
    :ok
  end

  # Every message of `pattern`'s shape now in the mailbox, taken.
  defp flush(tag) do
    receive do
      message when elem(message, 0) == tag -> [message | flush(tag)]
    after
      0 -> []
    end
  end

  # What each source was asked, as fetch/2 asks it at the page's state and now.
  defp socketless_requests(held, now) do
    sources = Fixtures.sources(notify: self())
    env = Page.fetch_env(Keyword.put(held.env, :sources, sources), held.state, now)
    _ = Surface.fetch(held.validated, env)
    flush(:requested) |> Enum.map(&elem(&1, 2)) |> Enum.sort()
  end

  # Each managed reader subscribed to its source's manager as readers/2 builds it, its
  # window its request's; a state reader and an invalid one subscribed to none.
  defp assert_readers(page, held) do
    {:ok, readers} =
      Surface.readers(held.validated, Page.fetch_env(held.env, held.state, page.now))

    assert Enum.flat_map(held.order, &Map.get(held.readers, &1, [])) == readers

    for reader <- readers do
      name = Data.reader_name(held, reader)

      case reader.reader do
        {kind, source, request} when kind in [:source, :derived] ->
          assert %{key: {^source, _entry, _reads, _viewer} = key, window: window} =
                   Map.fetch!(page.readers, name)

          assert window == request.window
          assert MapSet.member?(page.sources[key].readers, name)

        _state_or_invalid ->
          refute Map.has_key?(page.readers, name)
      end
    end
  end

  # live-data-readers-rule
  @tag verifies: ["spec/03-live-data.md#live-data-readers-rule"]
  test "for every fixture surface, state and size, the readers' requests equal the requests fetch/2 sends, bound values resolved, orders resolved and budgets clamped, each subscribed to its source's manager, which asks the source each one's params; a state-bound slot is never fetched; an invalid reader is drawn invalid and asks nothing",
       context do
    readers(context)
  end

  defp readers(context) do
    for fixture <- [:status, :contained, :budgeted, :stated], width <- [480, 1200, 2400] do
      s = unique("r")
      mounts = [{{fixture, s}, [notify: self(), width: width]}]
      {:ok, view, _html} = connect(context, mounts, fn -> flush(:requested) end)
      settle(view)
      page = page(view)
      held = page.surfaces[s]
      # The managers the socketless render warmed read nothing more; what fetch/2 asks,
      # its readers ask their managers.
      assert flush(:requested) == []
      fetched = socketless_requests(held, page.now)

      for {source, request} <- fetched do
        assert Enum.any?(Map.values(page.readers), fn %{key: {name, _, _, _}} ->
                 name == source
               end)

        assert is_map(request.params)
      end

      assert_readers(page, held)
    end

    # A state moved: the reader whose params it moves subscribes to that request's manager,
    # which reads the source once with them; the budget is the reader's own.
    s = unique("r")
    {:ok, view, _html} = visit(context, [{{:status, s}, [notify: self(), ceiling: 2]}])
    settle(view)
    flush(:requested)
    event(view, "#{s}-label", "pick", %{"label" => "moved", "agg" => "max"})
    settle(view)
    page = page(view)
    held = page.surfaces[s]
    assert_readers(page, held)
    [request] = flush(:requested) |> Enum.map(&elem(&1, 2))
    assert request.params == %{"agg" => "max"} and request.budget == nil
    assert [%{reader: {:source, "metrics", %{budget: 2}}}] = held.readers["count_metrics"]

    # A budget past the ceiling is clamped, and its delivery says the runtime reduced it.
    s = unique("r")
    {:ok, view, _html} = visit(context, [{{:budgeted, s}, [ceiling: 2]}])
    settle(view)
    held = page(view).surfaces[s]
    assert [%{clamped: true, reader: {:source, "services", %{budget: 2}}}] = held.readers["tally"]
    delivery = delivered(held.cells["tally"].run.inputs.deliveries["rows"])
    assert delivery.served.reduced_by == :runtime

    # A slot bound to a state is delivered from it, never fetched.
    s = unique("r")
    {:ok, view, _html} = visit(context, [{{:stated, s}, [notify: self()]}])
    settle(view)
    flush(:requested)
    event(view, "#{s}-picker", "pick", %{"label" => "Moved"})
    settle(view)
    assert flush(:requested) == []
    stated = page(view).surfaces[s].cells["stated"]
    assert Macaw.Data.Delivery.rows!(stated.assigns.deliveries["rows"]) == [%{"label" => "Moved"}]

    # A budget the component refuses: the reader is invalid, drawn so, and asks nothing.
    s = unique("r")
    {:ok, view, _html} = visit(context, [{{:budgeted, s}, [notify: self()]}])
    settle(view)
    flush(:requested)
    event(view, "#{s}-picker", "pick", %{"budget" => 0})
    settle(view)
    page = page(view)
    held = page.surfaces[s]
    assert [%{reader: {:invalid, _faults}}] = held.readers["tally"]
    assert held.cells["tally"].run.inputs.assigns.drawn == :invalid
    assert flush(:requested) == []
    assert_readers(page, held)
  end

  # live-data-monitor-rule
  @tag verifies: ["spec/03-live-data.md#live-data-monitor-rule"]
  test "a page reading two sources subscribes to two managers, each subscribed to its source; a source that hangs leaves the other source's readers delivered; a manager with nothing due reads nothing; a polled source is read every tick: on the manual clock, once for every reader of it, and a pushing one only on pushes and moves",
       context do
    managed(context)
  end

  defp managed(context) do
    clock = context.clock
    {:ok, gate} = Gate.start_link(self(), advance: {clock, 1_000})
    s = unique("m")
    # A data pulse at once (spec/03 §3's debounce is the pulses' to test).
    mounts = [{{:status, s}, [notify: self(), gate: gate, debounce: 0]}]

    # The managers the socketless render warmed linger out before the socket connects, so
    # the connected mount reads afresh: once each has armed its linger (#88).
    running = source_managers(context.live)

    {:ok, view, html} =
      connect(context, mounts, fn ->
        linger_out(context, source_managers(context.live) -- running)
        Gate.hold(gate)
      end)

    # Two sources, two managers, each subscribed to its source.
    page = page(view)

    assert page.sources |> Map.keys() |> Enum.map(&elem(&1, 0)) |> Enum.sort() == [
             "metrics",
             "services"
           ]

    managers = for {_key, %{pid: pid}} <- page.sources, into: MapSet.new(), do: pid

    # Metrics hangs past the first wait: the services readers are delivered, the metrics
    # one loading.
    await({:held, "metrics"})
    assert html =~ "Loading"
    until(fn -> page(view).surfaces[s].cells["count_services"].assigns.drawn == :live end)
    subscribed = for {:subscribed, _name, owner, _ref} <- flush(:subscribed), do: owner
    assert MapSet.subset?(managers, MapSet.new(subscribed))
    assert render(view) =~ "Services: 3 rows"
    assert page(view).surfaces[s].cells["count_metrics"].assigns.drawn == :loading
    Gate.release(gate)
    settle(view)
    assert render(view) =~ "Metrics: 4 rows"

    # Pushing sources with nothing due: ten minutes of the clock read nothing, and arm the
    # page nothing.
    flush(:fetched)
    pid = view.pid
    Manual.advance(clock, 600_000)
    _ = page(view)
    assert flush(:fetched) == []
    assert for({_due, ^pid, message} <- Manual.pending(clock), do: message) == []

    # A move asks the pushing source again; a push reaches its manager and the page.
    event(view, "#{s}-label", "pick", %{"label" => "x", "agg" => "max"})
    settle(view)
    assert [{:fetched, "metrics", %{"agg" => "max"}, _now}] = flush(:fetched)
    rows = [%{"t" => Fixtures.now(), "v" => 9.0, "host" => "d"}]

    {:ok, increment} =
      Macaw.Data.Delivery.new(rows, types: %{"t" => :time, "v" => :number, "host" => :category})

    push(view, "services", increment)
    settle(view)
    assert render(view) =~ "Services: 4 rows"
    assert flush(:fetched) == []

    # A polled source is read every `tick:` on the manual clock, and only then: once for
    # every reader of it, the table's sorted request and the count's of services one read.
    s = unique("m")

    {:ok, view, _html} =
      visit(context, [{{:status, s}, [notify: self(), push: false, debounce: 0]}])

    settle(view)
    flush(:fetched)

    for _poll <- 1..3 do
      Manual.advance(clock, 999)
      _ = page(view)
      assert flush(:fetched) == []
      Manual.advance(clock, 1)
      settle(view)
      assert flush(:fetched) |> Enum.map(&elem(&1, 1)) |> Enum.sort() == ["metrics", "services"]
    end
  end

  # live-data-turns-rule
  @tag verifies: ["spec/03-live-data.md#live-data-turns-rule"]
  test "while a manager reads a 50,000-row source in a turn the page answers an event and info/1 at once; a push and the readers moved meanwhile are applied when it answers, and the read is made once; a read past timeout is killed, its readers without a delivery drawn loading, and the read is tried again; a crashing read leaves its manager and the page running; the published index is independent of the rows held",
       context do
    turns(context)
  end

  defp turns(context) do
    clock = context.clock
    s = unique("t")
    {:ok, gate} = Gate.start_link(self())

    {:ok, view, _html} =
      visit(context, [
        {{:status, s}, [notify: self(), gate: gate, metrics: 50_000, debounce: 0]}
      ])

    settle(view)
    # Reduced to its budget from the 50,000 rows its manager holds: drawn capped, as
    # fetch/2 draws a runtime reduction.
    assert metrics_rows(view, s) == {1_000, :capped}
    flush(:fetched)

    # A read held on the 50,000-row source: the page answers an event and info/1 at once.
    Gate.hold(gate)
    event(view, "#{s}-label", "pick", %{"label" => "one", "agg" => "max"})
    await({:held, "metrics"})
    event(view, "#{s}-label", "pick", %{"label" => "two", "agg" => "mean"})
    assert render(view) =~ "<p>two</p>"
    assert %{sources: %{"metrics" => _statuses}} = Macaw.Live.info(page_socket(view))

    # Moved back while the read runs, and a push to it meanwhile: taken when it answers.
    event(view, "#{s}-label", "pick", %{"label" => "three", "agg" => "max"})

    [{held, %{turns: [_read]}}] =
      Enum.filter(managers(view, "metrics"), fn {_pid, i} -> i.turns != [] end)

    {:ok, increment} =
      Macaw.Data.Delivery.new([%{"t" => Fixtures.now(), "v" => 0.5, "host" => "z"}],
        types: %{"t" => :time, "v" => :number, "host" => :category}
      )

    {:ok, info} = Macaw.Data.Manager.info(held, :infinity)
    send(held, Macaw.Data.Source.Push.increment_message(info.ref, 1, increment))
    Gate.release(gate)
    settle(view)
    # The held read, once.
    assert [{:fetched, "metrics", %{"agg" => "max"}, _}] = flush(:fetched)
    assert render(view) =~ "<p>three</p>"
    assert metrics_rows(view, s) == {1_000, :capped}

    # A read past its timeout is killed; its reader without a delivery stays loading, and
    # the read is tried again after the backoff.
    {:ok, gate} = Gate.start_link(self(), advance: {clock, 1_000})
    s = unique("t")
    mounts = [{{:status, s}, [gate: gate, debounce: 0]}]

    {:ok, view, _html} =
      connect(context, mounts, fn ->
        Manual.advance(clock, 5_000)
        Gate.hold(gate)
      end)

    await({:held, "metrics"})
    assert page(view).surfaces[s].cells["count_metrics"].assigns.drawn == :loading
    [{pid, _info}] = managers(view, "metrics")
    Manual.advance(clock, 4_000)
    until(fn -> match?({:ok, %{turns: []}}, Macaw.Data.Manager.info(pid, :infinity)) end)
    settle(view)
    assert page(view).surfaces[s].cells["count_metrics"].assigns.drawn == :loading
    Manual.advance(clock, 1_000)
    await({:held, "metrics"})
    Gate.release(gate)
    settle(view)
    assert render(view) =~ "Metrics: 4 rows"

    # A read that crashes leaves its manager and the page running.
    capture_log(fn ->
      s = unique("t")
      {:ok, view, html} = visit(context, [{{:status, s}, [fail: :raise]}])
      settle(view)
      assert Process.alive?(view.pid)
      assert html =~ "Services: 3 rows"
      assert page(view).surfaces[s].cells["count_metrics"].assigns.drawn == :loading
      assert [{pid, _info}] = managers(view, "metrics")
      assert Process.alive?(pid)
    end)

    # A reader's read copies the published index and the views of its chunks: the index
    # grows with the rows only by its chunks' entries.
    {small, _} = published(500)
    {large, chunks} = published(50_000)
    assert large <= 1.1 * (small + chunks)
  end

  defp page_socket(view), do: ask(view, & &1)

  # The metrics count's rows and drawn state.
  defp metrics_rows(view, s) do
    cell = page(view).surfaces[s].cells["count_metrics"]

    {length(Macaw.Data.Delivery.rows!(delivered(cell.assigns.deliveries["rows"]))),
     cell.assigns.drawn}
  end

  @tag verifies: ["spec/03-live-data.md#live-data-turns-rule"]
  test "the turn's replay model holds over every ordering, and breaks when the kept edits are dropped or a killed turn's answer is left in the mailbox" do
    assert Macaw.Live.Test.Model.assert_holds(Macaw.Live.Specs.Turn).status == :ok

    dropped = Macaw.Live.Test.Model.check(Macaw.Live.Specs.Turn, %{constants: %{replay: false}})
    assert dropped.status == :violation
    assert ExTLA.Trace.format(dropped.violation) =~ "every_edit_held"

    left = Macaw.Live.Test.Model.check(Macaw.Live.Specs.Turn, %{constants: %{flush: false}})
    assert left.status == :violation
    assert ExTLA.Trace.format(left.violation) =~ "never_stale"
  end

  # A manager's published index over a source of `n` packed rows: its flat size, and the
  # words its extra chunks' entries add.
  defp published(n) do
    source = Macaw.Live.Test.Board.new(n)
    {:ok, description} = Macaw.Data.Source.describe(source, nil)
    {:ok, m} = Macaw.Data.Source.Manager.new("board", description)
    {:ok, m} = Macaw.Data.Source.Manager.subscribe(m, :r, nil, 1_000)
    {[read], m} = Macaw.Data.Source.Manager.take_reads(m)
    {:ok, request} = Macaw.Data.Source.Manager.request(m, read, Fixtures.now())
    {:ok, delivery} = Macaw.Data.Source.fetch(source, description, request)
    {:ok, m} = Macaw.Data.Source.Manager.answer(m, read.id, {:ok, delivery})
    m = Macaw.Data.Source.Manager.drain(m, fn _name -> {:error, :none} end)
    {publication, _m} = Macaw.Data.Source.Manager.take(m)
    chunks = length(publication.index.chunks)
    extra = (chunks - 1) * :erts_debug.flat_size(hd(publication.index.chunks))
    {:erts_debug.flat_size(publication.index), extra}
  end

  doctest Macaw.Live.Data
end
