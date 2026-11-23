defmodule Macaw.Live.FlakesTest do
  # The regression cases of the pulse tests' intermittent failures (macaw_live#37): each
  # cause held still, so the failure it made is certain under the old code rather than one
  # run in four. The failing seeds themselves reproduce only under load (the suite at
  # once with others); the weekly stress schedule runs them so (.gitlab-ci.yml `stress`).
  # Each wait is a receive with no bound of its own: ExUnit's timeout is the only one.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Live.Clock.Manual
  alias Macaw.Live.Test.{Fixtures, Gate, Reports, Streams}

  setup :start_live

  # A clock that tells `owner` the tasks running under `tasks` when a timer is armed, the
  # manual clock beneath it. The tasks are read before the timer is armed, and the owner
  # told only once the manual clock holds it: told first, a test advancing the clock at
  # once could reach the clock before the arming process's call, two senders' messages
  # being unordered (macaw_live#40), and the timer it was told of would never fire
  # (macaw_live#118).
  defmodule Arming do
    @moduledoc false
    @behaviour Macaw.Live.Clock

    @impl true
    def now({clock, _owner, _tasks}), do: Manual.now(clock)

    @impl true
    def monotonic_ms({clock, _owner, _tasks}), do: Manual.monotonic_ms(clock)

    @impl true
    def send_after({clock, owner, tasks}, pid, message, ms) do
      children = Task.Supervisor.children(tasks)
      ref = Manual.send_after(clock, pid, message, ms)
      send(owner, {:arming, message, children})
      ref
    end

    @impl true
    def cancel({clock, _owner, _tasks}, ref), do: Manual.cancel(clock, ref)
  end

  defp mw(instance, name, value) do
    %{"mw" => JSON.encode!(%{"instance" => instance, "name" => name, "value" => value})}
  end

  # Whether `watcher` monitors `pid`, or has ended: one of the two comes, under either
  # settle, so the loop ends; each look yields the scheduler.
  defp watching(watcher, pid) do
    {:monitored_by, by} = Process.info(pid, :monitored_by)

    cond do
      watcher in by -> :watching
      not Process.alive?(watcher) -> :ended
      true -> :erlang.yield() && watching(watcher, pid)
    end
  end

  test "settle waits on a held turn by its process, however long it is held, and answers once the turn has: never a count of round trips (the seeds 1, 2 and 3 of the full suite on 2026-11-17, never settled)",
       context do
    s = "settle#{System.unique_integer([:positive])}"
    {:ok, gate} = Gate.start_link(self())
    {:ok, view, _html} = visit(context, [{{:status, s}, [gate: gate, debounce: 0]}])
    settle(view)

    Gate.hold(gate)
    render_hook(view, "mw-event", mw("#{s}-label", "pick", %{"label" => "x", "agg" => "max"}))
    receive do: ({:held, "metrics"} -> :ok)
    turn = held_read(view)

    # The old settle asked 100,000 times, about 2 s, then raised, its task with it, which
    # ends this test; this one watches the manager's read turn for as long as it runs.
    settler = Task.async(fn -> settle(view) end)
    assert watching(settler.pid, turn) == :watching
    assert Process.alive?(turn)

    Gate.release(gate)
    assert Task.await(settler, :infinity) == :ok
    assert page(view).reading == %{}
    assert render(view) =~ "<p>x</p>"
  end

  # The read turn a manager of the view's page holds at a gate.
  defp held_read(view) do
    [turn] =
      for {_pid, %{turns: turns}} <- managers(view, "metrics"), turn <- turns, do: turn

    turn
  end

  test "a read held past its gate's opening is waited on through the manager's turns, never a receive's 100 ms, and its readers moved meanwhile take its answer, read once (the events test's event order, under load, macaw_live#48)",
       context do
    s = unique("late")
    {:ok, gate} = Gate.start_link(self())
    {:ok, view, _html} = visit(context, [{{:status, s}, [gate: gate, notify: self()]}])
    settle(view)
    flush_fetches()

    Gate.hold(gate)
    render_hook(view, "mw-event", mw("#{s}-label", "pick", %{"label" => "one", "agg" => "max"}))
    receive do: ({:held, "metrics"} -> :ok)
    assert_received {:fetched, "metrics", %{"agg" => "max"}, _now}
    render_hook(view, "mw-event", mw("#{s}-label", "pick", %{"label" => "two", "agg" => "mean"}))
    render_hook(view, "mw-event", mw("#{s}-label", "pick", %{"label" => "three", "agg" => "max"}))
    turn = held_read(view)

    # The held read's task held still, as a loaded scheduler holds it: its gate open, its
    # answer not yet sent. The old wait, `assert_receive` with its 100 ms, failed here
    # every time; the wait on the turns watches the held task for as long as it is held.
    true = :erlang.suspend_process(turn)
    Gate.release(gate)
    settler = Task.async(fn -> settle(view) end)
    assert watching(settler.pid, turn) == :watching
    refute_received {:fetched, "metrics", _params, _now}

    true = :erlang.resume_process(turn)
    assert Task.await(settler, :infinity) == :ok
    # The readers moved back to the held read's params take its answer: no read again.
    refute_received {:fetched, "metrics", _params, _now}
    assert page(view).reading == %{}
    assert render(view) =~ "<p>three</p>"
  end

  defp flush_fetches do
    receive do
      {:fetched, _name, _params, _now} -> flush_fetches()
    after
      0 -> :ok
    end
  end

  test "settle waits for a turn's task of the page still ending after the page has its answer, whose exit would cost the idle page reductions later (the perf test's idle page, under load)",
       context do
    {:ok, view, _html} = visit(context, [{{:status, "ending"}, [debounce: 0]}])
    settle(view)
    tasks = Macaw.Live.Supervisor.child(context.live, :tasks)

    # A task of the page's that no turn holds, as one is once the page has taken its
    # answer and before it has ended.
    # Running before settle looks, as an ending task has: a task names the process it was
    # started for (`$callers`) once it runs.
    me = self()

    task =
      run(view, fn socket ->
        task =
          Task.Supervisor.async_nolink(tasks, fn ->
            send(me, :running)
            receive do: (:go -> :ok)
          end)

        {task.pid, socket}
      end)

    receive do: (:running -> :ok)

    # The old settle saw no turn and answered at once, its task ending, so this sees it gone.
    settler = Task.async(fn -> settle(view) end)
    assert watching(settler.pid, task) == :watching
    send(task, :go)
    assert Task.await(settler, :infinity) == :ok
    refute Process.alive?(task)
  end

  test "settle answers once the test client has taken what the view pushed, so a pushed event is in the test's mailbox as settle answers (the ticks test's mw:answer, under load)",
       context do
    {:ok, view, _html} = visit(context, [{{:status, "client"}, [debounce: 0]}])
    settle(view)
    {_ref, _topic, client} = view.proxy

    # The client held still, as a loaded scheduler holds it: settle waits for it.
    true = :erlang.suspend_process(client)
    settler = Task.async(fn -> settle(view) end)
    assert asked(settler.pid, client) == :asked
    true = :erlang.resume_process(client)
    assert Task.await(settler, :infinity) == :ok
  end

  # Whether `asker` has a system message waiting in `pid`'s mailbox, or has ended.
  defp asked(asker, pid) do
    {:messages, messages} = Process.info(pid, :messages)

    cond do
      Enum.any?(messages, &match?({:system, {^asker, _tag}, _request}, &1)) -> :asked
      not Process.alive?(asker) -> :ended
      true -> :erlang.yield() && asked(asker, pid)
    end
  end

  # The liveness bound of spec/03 §2.1: `timeout:` from the turn's start.
  @tag verifies: ["spec/03-live-data.md#live-data-turns"]
  test "a turn's liveness bound is armed before its work begins, so the clock moving while the work runs can't carry the bound later (the drawn test's hanging source, under load)",
       context do
    tasks = Macaw.Live.Supervisor.child(context.live, :tasks)
    clock = {Arming, {context.clock, self(), tasks}}
    entry = Map.fetch!(Fixtures.sources([]), "services")
    request = Macaw.Data.Source.Request.new!(now: Fixtures.now())
    manager = Macaw.Live.Manager.key("services", entry, request, false)
    inputs = [{"services", {manager, [entry: entry, clock: {Manual, context.clock}]}}]
    key = Macaw.Live.Derived.key(Fixtures.engine(), [{"services", manager}])

    {:ok, derived} =
      Macaw.Live.Derived.ensure(context.live, key,
        engine: Fixtures.engine(),
        inputs: inputs,
        clock: clock,
        timeout: 100,
        debounce: 0
      )

    # Its input held: a step armed, then run, its bound armed before its turn's task. The
    # step's notice comes once the manual clock holds its timer, which nothing but this
    # test's advance fires, so the advance after it fires the step (macaw_live#118).
    await({:arming, {:macaw_live, :timer, :step, _token} = step, _children})
    assert {derived, step} in for({_due, pid, m} <- Manual.pending(context.clock), do: {pid, m})
    Manual.advance(context.clock, 0)
    await({:arming, {:macaw_live, :turn_timeout, _token}, children})
    # No task the derived process started ran when its bound was armed.
    callers =
      for child <- children,
          {:dictionary, dictionary} <- [Process.info(child, :dictionary)],
          do: dictionary |> Keyword.get(:"$callers", []) |> List.first()

    refute derived in callers
  end

  test "a gatekeeper stopped leaves its gate open at once: no transition waits on a keeper that has gone (the cell test's batches, under load)" do
    instance = "gated#{System.unique_integer([:positive])}"
    keeper = Reports.gatekeeper(instance)
    assert [{^keeper, {:gate, :delivery}}] = Registry.lookup(Reports.registry(), instance)

    Reports.ungate(keeper)
    assert Registry.lookup(Reports.registry(), instance) == []
    assert Reports.wait(instance, :delivery) == :ok
  end

  test "a gate whose holder has ended is open, though the registry still names it" do
    instance = "gated#{System.unique_integer([:positive])}"
    me = self()

    {holder, ref} =
      spawn_monitor(fn ->
        Reports.gate(instance)
        send(me, :registered)
        receive do: (:stop -> :ok)
      end)

    receive do: (:registered -> :ok)
    # The registry's process the holder is linked to by registering, its only link, held
    # so it can't drop the ended holder's entry, as on a loaded host it hasn't yet.
    {:links, [partition]} = Process.info(holder, :links)
    :ok = :sys.suspend(partition, :infinity)
    on_exit(fn -> :sys.resume(partition, :infinity) end)
    send(holder, :stop)
    assert :normal = receive(do: ({:DOWN, ^ref, :process, ^holder, reason} -> reason))
    assert [{^holder, _}] = Registry.lookup(Reports.registry(), instance)
    assert Reports.wait(instance, :delivery) == :ok
    :ok = :sys.resume(partition, :infinity)
  end

  # The proof's liveness bound of spec/01 §3.3: it times a render blocked, never its code
  # loading (the render test's keyed fixture drawn hung, under load, macaw_live#116).
  # live-proc-proof-loaded
  @tag verifies: ["spec/01-processes.md#live-proc-proof-loaded"]
  test "a supervisor loads its node's application code before it starts, so no proof's first call of a module waits on the code server past its liveness bound" do
    module = Macaw.Live.Test.Unloaded
    true = :code.delete(module)
    _purged = :code.purge(module)
    refute :erlang.module_loaded(module)

    start_live_with([])
    assert :erlang.module_loaded(module)
  end

  # The load at a supervisor's start, once the node's loadable code is loaded: it asks the
  # code server for no module. It asked again at every start for each module without
  # object code (hex's 123 under Mix), 85 ms of the code server's that every module load
  # of the node queued behind, and small tests timed out under load (macaw_live#126).
  test "a supervisor's start, once the node's loadable code is loaded, asks the code server to load no module, a module without object code among them" do
    :ok = Macaw.Live.Supervisor.loaded()
    me = self()

    loader =
      spawn(fn ->
        receive do: (:go -> :ok)
        :ok = Macaw.Live.Supervisor.loaded()
        send(me, :loaded)
      end)

    # The load's own processes too: `:code` reads object code in processes it spawns.
    :erlang.trace(loader, true, [:send, :set_on_spawn])
    send(loader, :go)
    await(:loaded)
    delivered = :erlang.trace_delivered(:all)
    await({:trace_delivered, :all, ^delivered})

    # `:code` sends the code server by its registered name.
    asked = for {:code_call, _pid, request} <- sent(:code_server), do: request
    assert Enum.all?(asked, &match?({:dir, {:lib_dir, _app}}, &1)), inspect(asked, limit: 5)
  end

  # Every message a traced process sent `to`, as the mailbox holds them now.
  defp sent(to) do
    receive do
      {:trace, _pid, :send, message, ^to} -> [message | sent(to)]
      {:trace, _pid, :send, _message, _other} -> sent(to)
    after
      0 -> []
    end
  end

  # The process rule of spec/02 §1: the first batch is the page's to send.
  @tag verifies: ["spec/02-contained-cells.md#live-cells-process"]
  test "a started cell does nothing until its page sends its first batch, so its page monitors it before any work that could stop it (the stream test's malformed segments, under load)",
       context do
    s = "first#{System.unique_integer([:positive])}"

    {:ok, validated} =
      Macaw.Surface.validate(
        Fixtures.surface({:contained, s}),
        Fixtures.registry(),
        Fixtures.sources()
      )

    {:ok, state} = Macaw.State.new(validated)
    env = [sources: Fixtures.sources(), ceiling: 1_000, now: Fixtures.now(), state: state]
    fetched = Macaw.Surface.fetch(validated, env)
    renv = [now: Fixtures.now(), state: state, mode: :live, values: %{"tally" => nil}]
    {:ok, spec} = Macaw.Surface.cell(validated, "tally", fetched, renv)
    inputs = Macaw.Live.Page.Contained.inputs(validated, state, spec, fetched["tally"])
    keeper = Reports.gatekeeper(spec.instance, :init)

    args = %{
      page: self(),
      instance: spec.instance,
      module: spec.module,
      kind: spec.kind,
      settings: validated.cells["tally"].settings,
      context: spec.assigns.context,
      limit: 2_000_000
    }

    cells = Macaw.Live.Supervisor.child(context.live, :cells)
    {:ok, pid} = DynamicSupervisor.start_child(cells, {Macaw.Live.Cell, args})

    # Idle, not in the component's init: the old cell ran its first batch at once and sat at
    # the init gate, where this system message waited behind it.
    assert %{built: false} = :sys.get_state(pid, :infinity)
    ref = Process.monitor(pid)
    send(pid, {:macaw_live, :batch, 1, Macaw.Live.Page.Contained.first(inputs)})
    receive do: ({:waiting, _instance, ^pid} -> :ok)
    Reports.ungate(keeper)
    send(pid, :go)
    instance = spec.instance

    assert {:value, _assigns} =
             receive(do: ({:macaw_live, :proved, ^instance, 1, result} -> result))

    refute_received {:DOWN, ^ref, :process, ^pid, _reason}
  end

  # -- macaw_live#40: a monitor requested is not a monitor in place ----------------------

  # The race held still: `pid` ends, through `ending`, before this process's monitor
  # request reaches it, as the BEAM may deliver it when the end comes from a third process
  # (signals keep their order between two processes, never across three). Another
  # process's monitor, in place first, sees the end; then this one's request lands: the
  # reason it reads.
  defp landing_late(pid, ending) do
    me = self()

    seer =
      spawn(fn ->
        ref = watch(pid)
        send(me, {:seeing, self()})
        receive do: ({:DOWN, ^ref, :process, ^pid, why} -> send(me, {:seen, self(), why}))
      end)

    receive do: ({:seeing, ^seer} -> :ok)
    ending.()
    receive do: ({:seen, ^seer, _why} -> :ok)
    ref = Process.monitor(pid)
    receive do: ({:DOWN, ^ref, :process, ^pid, why} -> why)
  end

  # Whether a process other than this one sees this one among `pid`'s monitors: never
  # through a signal of this process's own, which `pid` handles in order behind the
  # monitor's request whether or not the BEAM reorders a third's.
  defp seen_watching?(pid) do
    me = self()
    seer = spawn(fn -> send(me, {:by, self(), Process.info(pid, :monitored_by)}) end)
    receive do: ({:by, ^seer, {:monitored_by, by}} -> me in by)
  end

  defp channel do
    page = spawn(fn -> receive do: (:stop -> :ok) end)
    token = Macaw.Live.Stream.token(Macaw.Live.Test.Endpoint, "fake", page)
    {:ok, _reply, joined} = Streams.try_join("mw:fake", %{"token" => token})
    Process.unlink(joined.channel_pid)
    {page, joined.channel_pid}
  end

  test "a stream channel's end read through a monitor whose request lands after its page's :DOWN is :noproc, never :normal; watch/1 answers once its monitor is in place, before the page ends, so the channel's :normal is read (stream_test's channel ending with its page, which waited 5 s for a :normal that never came)" do
    channel_ends_with_page()
  end

  defp channel_ends_with_page do
    {page, channel} = channel()
    assert landing_late(channel, fn -> send(page, :stop) end) == :noproc

    {page, channel} = channel()
    ref = watch(channel)
    assert seen_watching?(channel)
    send(page, :stop)
    await({:DOWN, ^ref, :process, ^channel, :normal})
  end

  test "a contained cell's end with its page read through a monitor whose request lands after the page's :DOWN is :noproc, never :normal; watch/1 answers once its monitor is in place, before the page is killed, so the cell's :normal is read (render_test's crash scope, whose 'other' cell read :noproc)",
       context do
    cell_ends_with_page(context)
  end

  defp cell_ends_with_page(context) do
    capture = fn s ->
      {:ok, view, _html} = visit(context, [{{:contained, s}, []}])
      settle(view)
      {view, cell_pid(view, "#{s}-other")}
    end

    Process.flag(:trap_exit, true)

    {view, other} = capture.(unique("late"))
    assert Process.alive?(other)
    assert landing_late(other, fn -> Process.exit(view.pid, :kill) end) == :noproc

    {view, other} = capture.(unique("watched"))
    ref = watch(other)
    assert seen_watching?(other)
    Process.exit(view.pid, :kill)
    await({:DOWN, ^ref, :process, ^other, :normal})
  end

  test "a manager arms its linger when it takes its last reader's leaving, a message of its own, so a clock moved before then lingers it out never and its next reader reads it warm; linger_out/2 waits for the linger armed, so the manager ends (the drawn test's 3 s source, read warm under load, macaw_live#88)",
       context do
    linger_after_the_clock(context)
  end

  defp linger_after_the_clock(context) do
    running = source_managers(context.live)
    {:ok, view, _html} = visit(context, [{{:status, unique("linger")}, []}])
    settle(view)
    [_ | _] = managers = source_managers(context.live) -- running

    # The old order, held still: the page ends while its managers can't take its leaving,
    # and the clock moves past the linger before they do.
    Enum.each(managers, &:sys.suspend(&1, :infinity))
    Process.flag(:trap_exit, true)
    page = view.pid
    ended = Process.monitor(page)
    Process.exit(page, :kill)
    await({:DOWN, ^ended, :process, ^page, :killed})
    Manual.advance(context.clock, 5_000)
    Enum.each(managers, &:sys.resume(&1, :infinity))

    # Each took the leaving after the clock moved, so its linger is armed 5 s on, and it
    # runs still: a mount now would read it warm.
    for manager <- managers do
      until(fn ->
        match?({:ok, %{readers: r}} when r == %{}, Macaw.Live.Manager.info(manager, :infinity))
      end)

      assert Process.alive?(manager)

      assert manager in for(
               {_due, pid, {:macaw_live, :timer, :linger, _}} <- Manual.pending(context.clock),
               do: pid
             )
    end

    # linger_out/2 moves the clock once the linger is armed, and waits for each to end.
    linger_out(context, managers)
    refute Enum.any?(managers, &Process.alive?/1)
    assert source_managers(context.live) -- running == []
  end

  test "a manager's linger counts from its last reader's leaving: a later leave that empties nothing, a reader unsubscribed twice, keeps the linger armed, so the clock moved past it ends the manager (data test's socketless managers, never lingered out under load, macaw_live#88)",
       context do
    linger_once(context)
  end

  defp linger_once(context) do
    running = source_managers(context.live)
    {:ok, view, _html} = visit(context, [{{:status, unique("once")}, []}])
    settle(view)
    [manager | _] = source_managers(context.live) -- running
    {:ok, %{readers: readers}} = Macaw.Live.Manager.info(manager, :infinity)
    [{page, [name | _]}] = Map.to_list(readers)

    # The page ends: its readers leave and the linger is armed.
    Process.flag(:trap_exit, true)
    ended = Process.monitor(page)
    Process.exit(page, :kill)
    await({:DOWN, ^ended, :process, ^page, :killed})

    armed = fn ->
      for {due, ^manager, {:macaw_live, :timer, :linger, _}} <- Manual.pending(context.clock),
          do: due
    end

    until(fn -> armed.() != [] end)
    [due] = armed.()

    # A second leave of a reader already gone, the clock moved meanwhile: the linger stays.
    Manual.advance(context.clock, 1_000)
    :ok = Macaw.Live.Manager.unsubscribe(manager, {page, name})
    {:ok, _info} = Macaw.Live.Manager.info(manager, :infinity)
    assert armed.() == [due]

    watched = Process.monitor(manager)
    Manual.advance(context.clock, 4_000)
    await({:DOWN, ^watched, :process, ^manager, :normal})
  end

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"
end
