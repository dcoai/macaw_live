defmodule Macaw.Live.PulseTest do
  # The page's pulses and push sources (spec/03 §3, §4), all on the manual clock: a
  # debounce is a timer a test fires by advancing it, never a sleep.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Data.{Delivery, Monitor}
  alias Macaw.Data.Derived.Engine
  alias Macaw.Data.Source.Push
  alias Macaw.Live.Clock.Manual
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
    _ = :sys.get_state(view.pid)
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

  # The subscription a source's pool `pick` holds in the page's monitor, and its next
  # increment's number.
  defp subscription(view, source, pick \\ fn _ask -> true end) do
    page = page(view)
    {_key, monitor} = Enum.find(page.monitors, fn {{name, _}, _m} -> name == source end)
    {ref, key} = Enum.find(monitor.refs, fn {_ref, {_source, ask}} -> pick.(ask) end)
    {ref, Push.position(monitor.pools[key].push) + 1}
  end

  # A push to every subscription the page holds of `source`, as the source sends one to
  # each of its subscribers, each numbered after the last its pool holds (`gap` more).
  defp push_all(view, source, delivery, gap \\ 0) do
    page = page(view)

    for {{name, _}, monitor} <- page.monitors, name == source, {ref, key} <- monitor.refs do
      seq = Push.position(monitor.pools[key].push) + 1 + gap
      send(view.pid, Push.increment_message(ref, seq, delivery))
    end

    # Taken by the page before the test moves the clock.
    _ = :sys.get_state(view.pid)
    :ok
  end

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

    for cell <- ~w(services events), do: assert(renders("#{s}-#{cell}") == 2)
    # The bound count reads metrics too, and renders once in the pulse.
    assert renders("#{s}-metrics") == 2 and renders("#{s}-bound") == 2
    # Nothing after the first stage writes state.
    assert page(view).surfaces[s].state == state

    # An event runs its pulse at once; a cell with a changed setting and a refetched slot
    # renders once, after its fetch answers, with both.
    Gate.hold(gate)
    flush(:fetched)
    event(view, "#{s}-picker", "pick", %{"label" => "Moved", "agg" => "max"})
    assert_receive {:held, "metrics"}
    assert renders("#{s}-bound") == 0
    refute render(view) =~ "Moved"
    Gate.release(gate)
    settle(view)
    # Its request moved, the reader left the pushed pool for one fetched afresh.
    assert render(view) =~ "Moved: 4 rows"
    assert renders("#{s}-bound") == 2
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
    {ref, _seq} = subscription(view, "services")
    {:ok, description} = Macaw.Data.Source.describe(%Macaw.Live.Test.Rows{}, nil)
    send(pid, Push.schema_message(ref, description.schema))
    _ = :sys.get_state(pid)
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
    engine = fn -> page(view).derived[s].engine end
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
    # Each reading cell rendered once, after it: its proof and its component.
    assert renders("#{s}-both") == 2 and renders("#{s}-total") == 2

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
    assert length(Delivery.rows!(both.assigns.deliveries["rows"])) == 9
    assert both.assigns.drawn == :stale
    assert renders("#{s}-total") == 0
  end

  # live-data-push-rule
  @tag verifies: ["spec/03-live-data.md#live-data-push-rule"]
  test "fifty pushes between two pulses drain once and each reader of the source receives one delivery finished for it; a sliding window trims whole chunks; a gap fetches a snapshot while readers keep their last delivery; a push of an unmounted surface's source is ignored",
       context do
    push(context)
  end

  defp push(context) do
    clock = context.clock
    s = unique("u")
    {:ok, view, _html} = visit(context, [{{:status, s}, [notify: self()]}])
    settle(view)
    pid = view.pid
    Reports.listen("#{s}-count_services")
    flush(:fetched)

    # Fifty pushes between two pulses: one drain in one turn, one delivery per reader.
    {ref, seq} = subscription(view, "services", &(&1.order == []))
    turned = page(view).turned

    for i <- 0..49,
        do: send(pid, Push.increment_message(ref, seq + i, increment(["n#{i}"])))

    _ = :sys.get_state(pid)

    _ = page(view)
    assert page(view).turn == %{}
    Manual.advance(clock, 250)
    settle(view)
    assert page(view).turned > turned
    assert render(view) =~ "Services: 53 rows"
    assert renders("#{s}-count_services") == 2
    assert flush(:fetched) == []

    # Each reader of the source's pool finished for itself: the count's own budget.
    {_key, monitor} = Enum.find(page(view).monitors, fn {{name, _}, _m} -> name == "services" end)
    deliveries = Monitor.deliveries(monitor)
    assert Macaw.Data.Table.size(deliveries["#{s}-count_services/rows"].rows) == 53

    # A gap: an increment past the next fetches a snapshot; the readers keep their last
    # delivery meanwhile.
    {ref, seq} = subscription(view, "services", &(&1.order == []))
    push_all(view, "services", increment(["late"]), 5)
    Manual.advance(clock, 250)
    settle(view)
    assert [{:fetched, "services", _, _} | _] = flush(:fetched)
    assert render(view) =~ "Services: "

    # A push of a surface unmounted is ignored: its subscription is gone with its monitor.
    :ok =
      run(view, fn socket ->
        {:ok, socket} = Macaw.Live.unmount(socket, s)
        {:ok, socket}
      end)

    send(pid, Push.increment_message(ref, seq + 6, increment(["gone"])))
    _ = page(view)
    assert Process.alive?(pid)
    assert page(view).monitors == %{} and page(view).early == []

    # A sliding window moves with the page's now each `tick:`: the reader is asked at the
    # pulse's now and its monitor ticked once, which trims the holding's chunks wholly
    # before the window (`Push.trim/2`, the monitor's own) or, when what it holds doesn't
    # answer the window, fetches it once.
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
    ask = fn -> Enum.find_value(page(view).monitors, &elem(&1, 1).readers[name]).ask end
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
    assert Enum.any?(Manual.pending(clock), &match?({_, ^pid, {:macaw_live, :due, _, _}}, &1))
  end
end
