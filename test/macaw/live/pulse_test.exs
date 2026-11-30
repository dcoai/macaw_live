defmodule Macaw.Live.PulseTest do
  # The page's pulses and push sources (spec/03 §3, §4), all on the manual clock: a
  # debounce is a timer a test fires by advancing it, never a sleep.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Data.Delivery
  alias Macaw.Data.Derived.Engine
  alias Macaw.Data.Source.Push
  alias Macaw.Data.Clock.Manual
  alias Macaw.Live.Pulse
  alias Macaw.Live.Test.{Diffs, Fixtures, Gate, Reports}

  setup :start_live

  doctest Macaw.Live.Pulse

  @types %{"t" => :time, "v" => :number, "host" => :category}

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  defp mw(instance, name, value) do
    %{"mw" => JSON.encode!(%{"instance" => instance, "name" => name, "value" => value})}
  end

  defp event(view, instance, name, value) do
    render_hook(view, "mw-event", mw(instance, name, value))
    _ = :sys.get_state(view.pid, :infinity)
    :ok
  end

  # Renders reported for `instance` since the last call: a pure cell's proof and its
  # component each report one.
  defp renders(instance, n \\ 0) do
    receive do
      {:rendered, ^instance, _settings, _pid} -> renders(instance, n + 1)
    after
      0 -> n
    end
  end

  defp flush(tag) do
    receive do
      message when elem(message, 0) == tag -> [message | flush(tag)]
    after
      0 -> []
    end
  end

  # The manager of `source` the page reads, its subscription and its next increment's
  # number.
  defp subscription(view, source) do
    [{pid, info}] = managers(view, source)
    {pid, info.ref, info.position + 1}
  end

  # A push to every manager the page reads of `source`, as the source sends one to each
  # of its subscribers, each numbered after the last it holds (`gap` more).
  defp push_all(view, source, delivery, gap \\ 0), do: push(view, source, delivery, gap)

  defp rows(hosts), do: for(h <- hosts, do: %{"t" => Fixtures.now(), "v" => 1.0, "host" => h})

  defp increment(hosts, opts \\ []) do
    {:ok, delivery} = Delivery.new(rows(hosts), Keyword.put(opts, :types, @types))
    delivery
  end

  defp pulses(clock, pid) do
    Enum.count(Manual.pending(clock), &match?({_, ^pid, {:macaw_live, :pulse, _}}, &1))
  end

  # live-data-pulses-rule
  @tag verifies: ["spec/03-live-data.md#live-data-pulses-rule"]
  test "pushes from three sources within the debounce run one pulse; an event runs its pulse at once; each reader is asked and each cell rendered at most once per pulse, a cell with a changed setting and a refetched slot once after the fetch answers; an equal delivery, an unchanged derived answer and equal proved assigns each stop propagation; nothing after the first stage writes state",
       context do
    pulses(context)
  end

  defp pulses(context) do
    clock = context.clock
    s = unique("p")
    {:ok, gate} = Gate.start_link(self())
    {:ok, view, _html} = visit(context, [{{:three, s}, [notify: self(), gate: gate]}])
    settle(view)
    pid = view.pid
    for cell <- ~w(services metrics events bound), do: Reports.listen("#{s}-#{cell}")
    state = page(view).surfaces[s].state

    # Three sources pushed within the debounce: one pulse, after it, each cell rendered once.
    for {source, host} <- [{"services", "d"}, {"metrics", "h9"}, {"events", "e9"}] do
      push_all(view, source, increment([host]))
      Manual.advance(clock, 50)
    end

    _ = page(view)
    assert pulses(clock, pid) == 1
    assert renders("#{s}-services") == 0
    Manual.advance(clock, 100)
    settle(view)
    html = render(view)
    assert html =~ "Services: 4 rows" and html =~ "Metrics: 5 rows" and html =~ "Events: 3 rows"

    for cell <- ~w(services events), do: assert(renders("#{s}-#{cell}") == 1)
    # The bound count reads metrics too, and renders once in the pulse.
    assert renders("#{s}-metrics") == 1 and renders("#{s}-bound") == 1
    # Nothing after the first stage writes state.
    assert page(view).surfaces[s].state == state

    # An event runs its pulse at once; a cell with a changed setting and a refetched slot
    # renders once, after its fetch answers, with both.
    Gate.hold(gate)
    flush(:fetched)
    event(view, "#{s}-picker", "pick", %{"label" => "Moved", "agg" => "max"})
    await({:held, "metrics"})
    assert renders("#{s}-bound") == 0
    refute render(view) =~ "Moved"
    Gate.release(gate)
    settle(view)
    # Its request moved, the reader left the pushed pool for one fetched afresh.
    assert render(view) =~ "Moved: 4 rows"
    assert renders("#{s}-bound") == 1
    # Each reader asked once: the moved request's pool fetched once.
    assert [{:fetched, "metrics", %{"agg" => "max"}, _}] = flush(:fetched)

    # Equal proved assigns send nothing: a cell asked again at the pulse's now, its delivery
    # the same, is absent from the diff.
    cids = cids(view)

    {diffs, _} =
      Diffs.during(view, fn ->
        :ok =
          run(view, fn socket ->
            {:ok, Pulse.ask(socket, s, ["services"])}
          end)

        settle(view)
      end)

    refute cids["#{s}-services"] in Diffs.components(diffs)

    # An equal delivery marks nothing: a schema pushed again is drained and ticks, and no
    # cell renders.
    {manager, ref, _seq} = subscription(view, "services")
    {:ok, description} = Macaw.Data.Source.describe(%Macaw.Live.Test.Rows{}, nil)
    send(manager, Push.schema_message(ref, description.schema))
    {:ok, _info} = Macaw.Data.Manager.info(manager, :infinity)
    _ = :sys.get_state(pid, :infinity)
    Manual.advance(clock, 250)
    settle(view)
    assert renders("#{s}-services") == 0

    # An unchanged derived answer marks no reader: the derived count's cell isn't
    # rendered when a push leaves its answer as it was.
    s = unique("p")
    {:ok, view, _html} = visit(context, [{{:derived, s}, [derived: :engine, debounce: 0]}])
    settle(view)
    Manual.advance(clock, 0)
    settle(view)
    assert render(view) =~ "Rows: 7 rows"
    Reports.listen("#{s}-both")
    Reports.listen("#{s}-total")
    # A row retracted and the same row inserted: services' delivery is the same.
    same = increment(["c"], retracted: [%{"host" => "c", "v" => 3.0}])

    push_all(view, "services", %{
      same
      | rows:
          Delivery.new!([%{"t" => Fixtures.now(), "v" => 3.0, "host" => "c"}], types: @types).rows
    })

    settle(view)
    Manual.advance(clock, 0)
    settle(view)
    assert renders("#{s}-both") == 0 and renders("#{s}-total") == 0
  end

  # live-data-pulse-ranks
  @tag verifies: ["spec/03-live-data.md#live-data-pulse-ranks"]
  test "a derived source reading two sources that change in one pulse runs once with both; a cell reading the derived source renders once after it; a failing derived source keeps its last output and marks no reader",
       context do
    ranks(context)
  end

  defp ranks(context) do
    clock = context.clock
    s = unique("k")
    {:ok, view, _html} = visit(context, [{{:derived, s}, [derived: :engine]}])
    settle(view)
    Manual.advance(clock, 0)
    settle(view)
    assert render(view) =~ "Rows: 7 rows"
    # The engine the host's derived process runs for the surface (spec/03 §3.1).
    engine = fn ->
      {:ok, info} = Macaw.Live.Derived.info(page(view).derived[s].pid, :infinity)
      info.engine
    end

    runs = Engine.runs(engine.())
    Reports.listen("#{s}-both")
    Reports.listen("#{s}-total")

    # Both sources pushed in one pulse: both answer, then the derived source runs once.
    push_all(view, "services", increment(["d"]))
    push_all(view, "metrics", increment(["h9"]))
    Manual.advance(clock, 250)
    settle(view)
    Manual.advance(clock, 0)
    settle(view)
    assert Engine.runs(engine.())[["both"]] == runs[["both"]] + 1
    assert Engine.runs(engine.())[["total"]] == runs[["total"]] + 1
    assert render(view) =~ "Rows: 9 rows"
    # Each reading cell rendered once, after it, in its proof.
    assert renders("#{s}-both") == 1 and renders("#{s}-total") == 1

    # A failing derived source keeps its last output and marks no reader: the source
    # reading it doesn't run, and the cell reading it keeps its rows, drawn stale.
    push_all(view, "services", increment(~w(e f)))
    Manual.advance(clock, 250)
    settle(view)
    Manual.advance(clock, 0)
    settle(view)
    status = Engine.status(engine.())
    assert {:down, {:derived, "both", _kind}} = status[["both"]]
    assert Engine.runs(engine.())[["total"]] == runs[["total"]] + 1
    both = page(view).surfaces[s].cells["both"]
    assert length(Delivery.rows!(delivered(both.assigns.deliveries["rows"]))) == 9
    assert both.assigns.drawn == :stale
    assert renders("#{s}-total") == 0
  end

  # live-data-push-rule
  @tag verifies: ["spec/03-live-data.md#live-data-push-rule"]
  test "fifty pushes between two pulses drain once in their manager and each reader of the source receives one delivery finished for it; a sliding window moves with the page's now; a gap is closed by exactly one snapshot fetch, the pushes after it applied; a push after the last reader leaves changes no page",
       context do
    push(context)
  end

  defp push(context) do
    clock = context.clock
    s = unique("u")
    # The source's relation and its stream's position, which the test moves as it pushes,
    # so a snapshot fetched after a gap states where the stream is (macaw_data spec/01
    # §4.1).
    {:ok, held} = Agent.start_link(fn -> Fixtures.rows() end)
    {:ok, stream} = Agent.start_link(fn -> 0 end)
    mounts = [{{:status, s}, [notify: self(), services: held, stream: stream]}]
    {:ok, view, _html} = visit(context, mounts)
    settle(view)
    pid = view.pid
    Reports.listen("#{s}-count_services")
    flush(:fetched)

    # Fifty pushes between two pulses: drained by their manager, one delivery per reader,
    # read in one read turn.
    {manager, ref, seq} = subscription(view, "services")
    turned = page(view).turned

    for i <- 0..49,
        do: send(manager, Push.increment_message(ref, seq + i, increment(["n#{i}"])))

    Agent.update(held, &(&1 ++ rows(for i <- 0..49, do: "n#{i}")), :infinity)
    Agent.update(stream, fn _ -> seq + 49 end, :infinity)

    {:ok, _info} = Macaw.Data.Manager.info(manager, :infinity)
    {:ok, _info} = Macaw.Data.Manager.info(manager, :infinity)
    _ = page(view)
    assert page(view).reading == %{}
    Manual.advance(clock, 250)
    settle(view)
    assert page(view).turned > turned
    assert render(view) =~ "Services: 53 rows"
    assert renders("#{s}-count_services") == 1
    assert flush(:fetched) == []

    # Each reader of the source finished for itself: the count's own budget.
    {_status, read} = page(view).reads["#{s}-count_services/rows"]
    delivery = delivered(read)
    assert Macaw.Data.Table.size(delivery.rows) == 53

    # A gap: an increment past the next is held back until a snapshot is handed in, and
    # the manager's value plans exactly one snapshot read, which the manager fetches as any
    # read (macaw_data spec/01 §6.4.4): the source's fetches, as it reports them, are one,
    # its snapshot at the stream's position closes the gap, and the next push in order
    # applies after it with nothing fetched.
    {_manager, _ref, seq} = subscription(view, "services")
    Agent.update(held, &(&1 ++ rows(["late"])), :infinity)
    Agent.update(stream, fn _ -> seq + 5 end, :infinity)
    push_all(view, "services", increment(["late"]), 5)
    # The snapshot read answered and published, its readers told; then their pulse.
    settle(view)
    Manual.advance(clock, 250)
    settle(view)
    assert [{:fetched, "services", _, _}] = flush(:fetched)
    assert render(view) =~ "Services: 54 rows"

    {manager, ref, seq} = subscription(view, "services")
    push_all(view, "services", increment(["after"]))
    Manual.advance(clock, 250)
    settle(view)
    assert render(view) =~ "Services: 55 rows"
    assert flush(:fetched) == []

    # A push after the surface unmounted changes no page: its readers left their manager.
    :ok =
      run(view, fn socket ->
        {:ok, socket} = Macaw.Live.unmount(socket, s)
        {:ok, socket}
      end)

    send(manager, Push.increment_message(ref, seq + 1, increment(["gone"])))
    {:ok, info} = Macaw.Data.Manager.info(manager, :infinity)
    _ = page(view)
    assert Process.alive?(pid)
    assert info.readers == %{}
    assert page(view).sources == %{} and page(view).readers == %{}

    # A sliding window moves with the page's now each `tick:`: the reader is asked at the
    # pulse's now and its window moved in its manager, which reads at most what its
    # holding doesn't answer.
    sliding(context)
  end

  defp sliding(context) do
    clock = context.clock
    s = unique("w")
    {:ok, view, _html} = visit(context, [{{:sliding, s}, [notify: self()]}])
    settle(view)

    {:ok, event} =
      Macaw.Data.Event.new(
        name: "pick",
        instance: "#{s}-picker",
        value: %{"window" => %{last: 60}},
        initiator: :system,
        time: Fixtures.now()
      )

    :ok =
      run(view, fn socket ->
        {:ok, socket} = Macaw.Live.apply(socket, s, event)
        {:ok, socket}
      end)

    settle(view)
    flush(:fetched)
    name = "#{s}-count/rows"
    ask = fn -> page(view).readers[name] end
    [_from, to] = ask.().window

    Manual.advance(clock, 1_000)
    _ = page(view)
    Manual.advance(clock, 250)
    settle(view)
    [_from, moved] = ask.().window
    assert DateTime.diff(moved, to, :millisecond) == 1_250
    assert length(flush(:fetched)) <= 1
    # Armed again for the next `tick:`.
    pid = view.pid
    assert Enum.any?(Manual.pending(clock), &match?({_, ^pid, {:macaw_live, :slide, _}}, &1))
  end
end
