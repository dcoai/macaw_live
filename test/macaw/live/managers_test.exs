defmodule Macaw.Live.ManagersTest do
  # Source managers (spec/03 §2, §6, dco-tek/macaw/macaw#108) over the time series
  # (`Macaw.Live.Test.Series`), on the manual clock: a poll is a timer a test fires by
  # advancing it, never a sleep.
  use ExUnit.Case, async: true

  import Macaw.Live.Test.Host

  alias Macaw.Data.{Delivery, Event}
  alias Macaw.Data.Source.Request
  alias Macaw.Data.Clock.Manual
  alias Macaw.Data.Manager
  alias Macaw.Data.Manager.Reader, as: Read
  alias Macaw.Live.Test.{Fixtures, Series}

  setup :start_live

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  defp flush(tag) do
    receive do
      message when elem(message, 0) == tag -> [message | flush(tag)]
    after
      0 -> []
    end
  end

  # The window `minutes` minutes back from the fixtures' instant, `{from, to}` of minutes.
  defp minutes({from, to}) do
    now = Fixtures.now()
    %{from: DateTime.add(now, -from * 60, :second), to: DateTime.add(now, -to * 60, :second)}
  end

  defp window(view, surface, value) do
    {:ok, event} =
      Event.new(
        name: "pick",
        instance: "#{surface}-picker",
        value: %{"window" => value},
        initiator: :system,
        time: Fixtures.now()
      )

    :ok =
      run(view, fn socket ->
        {:ok, socket} = Macaw.Live.apply(socket, surface, event)
        {:ok, socket}
      end)

    settle(view)
  end

  @tag verifies: ["spec/03-live-data.md#live-data-managers-union"]
  test "two readers subscribing overlapping windows of one source cause one manager to read their union, each row once, held once, and each reads its own window from it",
       context do
    sources = %{"series" => {%Series{n: 20_000, notify: self()}, nil}}

    reader =
      Macaw.Live.Reader.new(context.live, sources,
        independent: ["series"],
        # A bound no loaded run reaches: the reads are what is measured, not the wait.
        timeout: 60_000,
        clock: {Manual, context.clock}
      )

    me = self()

    # 3:00 to 2:00 ago and 2:30 to 1:30 ago, each read by a process of its own at once.
    asks =
      for {from, to} <- [{180, 120}, {150, 90}] do
        %{from: a, to: b} = minutes({from, to})
        request = Request.new!(window: [a, b], now: Fixtures.now())

        spawn_link(fn ->
          send(me, {:read, from, Macaw.Live.Reader.window(reader, "series", request)})
        end)

        {from, request}
      end

    for {from, _request} <- asks do
      await({:read, ^from, {:ok, %Delivery{} = delivery}})
      # Each its own window, its end inclusive.
      assert length(Delivery.rows!(delivery)) == 60 * 60 + 1
    end

    # One row a second, each kept once, by one manager.
    # The union read in whole ten-minute slots, 9:00 to 10:40: one read, or two when the
    # second subscribes after the first read is planned, each window's end inclusive (so
    # the boundary second read twice, the range replacement keeping it once).
    reads = for {:series, rows, _window} <- flush(:series), do: rows
    assert Enum.sum(reads) == 100 * 60 + length(reads)
    {_from, request} = hd(asks)

    {:ok, pid, _table} =
      Manager.lookup(
        managers(context.live),
        Manager.key("series", sources["series"], request, true)
      )

    {:ok, info} = Manager.info(pid, :infinity)
    # Held once: the union's ten-minute slots among the held ones.
    slot = fn minutes -> div(DateTime.to_unix(Fixtures.now()) - minutes * 60, 600) end
    assert Macaw.Data.Source.Ranges.covers?(info.manager.held, {slot.(180), slot.(90)})
    assert info.manager.chunks == 10
  end

  @tag verifies: ["spec/03-live-data.md#live-data-managers-poll"]
  test "a polled time series is read every tick: only its open chunk and later, its settled chunks kept as they were published",
       context do
    s = unique("p")
    {:ok, view, _html} = visit(context, [{{:series, s}, [notify: self(), rows: 20_000]}])
    settle(view)
    window(view, s, minutes({60, 0}))
    flush(:series)
    [{manager, _info}] = managers(view, "series")
    {:ok, index, :live} = Read.index(managers(context.live), manager_key(view))
    before = Map.new(index.chunks, fn {k, id, seq} -> {k, {id, seq}} end)

    Manual.advance(context.clock, 1_000)
    settle(view)

    # One read, of the open chunk: at most a chunk's ten minutes and the second since.
    assert [{:series, rows, [from, _to]}] = flush(:series)
    assert rows <= 10 * 60 + 2
    assert DateTime.diff(Fixtures.now(), from, :second) in 0..(10 * 60)

    {:ok, index, :live} = Read.index(managers(context.live), manager_key(view))
    after_ = Map.new(index.chunks, fn {k, id, seq} -> {k, {id, seq}} end)
    open = after_ |> Map.keys() |> Enum.max()
    for {k, kept} <- before, k < open - 1, do: assert(after_[k] == kept)
    assert Process.alive?(manager)
  end

  defp manager_key(view) do
    [key] = Map.keys(page(view).sources)
    key
  end

  @tag verifies: ["spec/03-live-data.md#live-data-managers-readers"]
  test "a reader reads published chunks without calling the manager: a manager suspended mid-write leaves every held window readable, through the page's key and through macaw's reader",
       context do
    s = unique("r")
    {:ok, view, _html} = visit(context, [{{:series, s}, [notify: self(), rows: 20_000]}])
    settle(view)
    key = manager_key(view)
    [{manager, _info}] = managers(view, "series")

    request =
      Request.new!(
        window: [DateTime.add(Fixtures.now(), -600, :second), Fixtures.now()],
        now: Fixtures.now()
      )

    # Suspended, as a manager is while it drains a large write.
    :ok = :sys.suspend(manager, :infinity)
    assert {:live, %Delivery{} = delivery} = Read.read(managers(context.live), key, request)
    assert length(Delivery.rows!(delivery)) == 601

    reader =
      Macaw.Live.Reader.new(
        context.live,
        %{"series" => {%Series{n: 20_000, notify: self()}, nil}},
        independent: ["series"]
      )

    flush(:series)
    assert {:ok, %Delivery{}} = Macaw.Live.Reader.window(reader, "series", request)

    assert {:ok, ids} =
             Macaw.Live.Reader.distinct(reader, "series", "id", %{request | window: nil})

    assert MapSet.size(ids) == 20_001
    assert flush(:series) == []
    :ok = :sys.resume(manager, :infinity)
  end

  @tag verifies: ["spec/03-live-data.md#live-data-managers-readers"]
  test "macaw's reader reads a window its manager doesn't hold by subscribing, waiting within its bound and reading, then leaves; an unknown source is its error",
       context do
    sources = %{"series" => {%Series{n: 20_000, notify: self()}, nil}}

    reader =
      Macaw.Live.Reader.new(context.live, sources,
        independent: ["series"],
        timeout: 60_000,
        clock: {Manual, context.clock}
      )

    request =
      Request.new!(
        window: [DateTime.add(Fixtures.now(), -120, :second), Fixtures.now()],
        now: Fixtures.now()
      )

    assert {:ok, %Delivery{} = delivery} = Macaw.Live.Reader.window(reader, "series", request)
    assert length(Delivery.rows!(delivery)) == 121
    assert [_one_read] = flush(:series)

    # Read again, held: no read of the source, and the caller subscribed nowhere.
    assert {:ok, ^delivery} = Macaw.Live.Reader.window(reader, "series", request)
    assert flush(:series) == []
    key = Manager.key("series", sources["series"], request, true)
    {:ok, pid, _table} = Manager.lookup(managers(context.live), key)
    until(fn -> match?({:ok, %{readers: r}} when r == %{}, Manager.info(pid, :infinity)) end)

    assert Macaw.Live.Reader.window(reader, "nope", request) ==
             {:error, {:unknown_source, "nope"}}
  end

  # The finished entries of a manager's table, by key.
  defp finished(table) do
    :ets.select(table, [{{{:finished, :_, :_, :_}, :_}, [], [{:element, 1, :"$_"}]}])
  end

  @tag verifies: ["spec/03-live-data.md#live-data-finished-rule"]
  test "readers asking one window at once finish it once, each answered the same delivery, and a one-off ask is finished in its asker's own process; an entry is deleted once its manager supersedes a chunk it read",
       context do
    s = unique("f")
    {:ok, view, _html} = visit(context, [{{:series, s}, [notify: self(), rows: 20_000]}])
    settle(view)
    window(view, s, minutes({60, 0}))
    key = manager_key(view)
    [{manager, _info}] = managers(view, "series")
    {:ok, _pid, table} = Manager.lookup(managers(context.live), key)
    now = Fixtures.now()

    request =
      Request.new!(
        window: [DateTime.add(now, -1_800, :second), DateTime.add(now, -600, :second)],
        budget: 100,
        now: now
      )

    {:ok, %{finished: before}} = Manager.info(manager, :infinity)
    me = self()

    readers =
      for i <- 1..8 do
        spawn_link(fn ->
          receive do
            :go -> send(me, {:read, i, Read.read(managers(context.live), key, request)})
          end
        end)
      end

    Enum.each(readers, &send(&1, :go))

    answers =
      for i <- 1..8 do
        await({:read, ^i, answer})
        answer
      end

    assert [{:live, %Delivery{} = delivery}] = Enum.uniq(answers)
    assert length(Delivery.rows!(delivery)) <= 100
    {:ok, %{finished: shared}} = Manager.info(manager, :infinity)
    assert shared.count - before.count == 1

    # One asker: finished here, its reductions this process's, no message left behind.
    one = %{request | budget: 50}
    {:reductions, mine} = Process.info(self(), :reductions)
    assert {:live, %Delivery{}} = Read.read(managers(context.live), key, one)
    {:reductions, mine_after} = Process.info(self(), :reductions)
    {:ok, %{finished: alone}} = Manager.info(manager, :infinity)
    assert alone.count - shared.count == 1
    assert mine_after - mine >= alone.reductions - shared.reductions
    {:messages, left} = Process.info(self(), :messages)
    refute Enum.any?(left, &match?({:macaw_live, :finished, _reply, _result}, &1))

    # A poll supersedes the open chunk: the entries that read it go, the rest read only
    # what is published.
    held = finished(table)
    Manual.advance(context.clock, 1_000)
    settle(view)
    after_poll = finished(table)
    assert Enum.any?(held, &(&1 not in after_poll))

    for {:finished, _ask, inputs, _served} <- after_poll,
        input <- inputs,
        do: assert(:ets.member(table, input))
  end

  @tag verifies: ["spec/03-live-data.md#live-data-finished-rule"]
  test "an ask's claimer answers every asker waiting for it, and one that ends before finishing leaves the ask to the next asker",
       _context do
    alias Macaw.Data.Manager.Finished
    table = :ets.new(:finished_test, [:set, :public])
    :ok = Finished.counting(table)
    true = :ets.insert(table, {{1, 1}, :chunk})
    key = {:finished, Request.new!(now: Fixtures.now()), [{1, 1}], %{}}
    me = self()

    claim = fn answer ->
      spawn(fn ->
        Finished.once(table, key, fn ->
          send(me, :claimed)
          receive do: (:go -> answer)
        end)
      end)
    end

    # A claimer killed mid-finish: its waiter finishes the ask itself.
    claimer = claim.({:ok, :never})
    await(:claimed)
    waiter = Task.async(fn -> Finished.once(table, key, fn -> {:ok, :mine} end) end)
    until(fn -> Process.info(claimer, :message_queue_len) == {:message_queue_len, 1} end)
    Process.exit(claimer, :kill)
    assert Task.await(waiter, :infinity) == {:ok, :mine}
    assert Finished.counted(table).count == 1
    assert Finished.once(table, key, fn -> flunk("finished again") end) == {:ok, :mine}

    # A claimer that finishes answers each asker waiting.
    :ets.delete(table, key)
    claimer = claim.({:ok, :shared})
    await(:claimed)

    waiters =
      for _ <- 1..3,
          do: Task.async(fn -> Finished.once(table, key, fn -> flunk("finished twice") end) end)

    until(fn -> Process.info(claimer, :message_queue_len) == {:message_queue_len, 3} end)
    send(claimer, :go)
    assert Enum.map(waiters, &Task.await(&1, :infinity)) == List.duplicate({:ok, :shared}, 3)
    assert Finished.counted(table).count == 2
  end

  # spec/07 §11: a 1M-row polled time series read by 10 pages in 3 overlapping windows.
  @tag verifies: ["spec/07-performance.md#live-perf-managed-rule"]
  @tag timeout: 300_000
  test "a polled 1,000,000-row time series read by 10 pages in 3 overlapping sliding windows costs one manager's reads a poll, its open chunk and later, not a read a window a page",
       context do
    # Each poll's order held still: the poll's answer published before any page moves its
    # sliding windows, which the clock's one tick fires beside it (#93).
    m = Macaw.Live.Test.Scenarios.managed_series(context, pages: 10, polls: 3, answer_first: true)
    # Per poll: the one manager's reads, the open chunk and the second since.
    for poll <- m.polls do
      assert poll.calls <= 2, inspect(poll)
      # Each window's ask finished once for its ten pages and their proofs (§2.3): the
      # three windows' asks over the poll's publication, where thirty readers and thirty
      # proofs finished sixty. A count of events the test drives, not of scheduling: left
      # to the scheduler, a page moving its windows before the poll's answer finishes them
      # at the publication before too, 3 to 12 a poll by load (#93). What finishing costs
      # is bounded under the pools' whole poll (6.3 M reductions).
      assert poll.finishes == 3, inspect(poll)
      assert poll.finishing <= 5_000_000, inspect(poll)
      assert poll.rows <= 2 * (10 * 60 + 2), inspect(poll)
    end

    assert m.managers == 1
  end

  # Measured 2026-11-23 (`Macaw.Live.Test.Work.reductions/1`, each count in a process of
  # its own): the 50,000-row metrics entry walked as a document, `Owners.digest/1`, cost
  # 38,500,000 reductions; written out, `Manager.entry_digest/1`, 2,840,000 (macaw_live#110,
  # three digests a visit, about 4 s of DataTest's 10.5 s). Here at 5,000 rows.
  # live-data-monitor-key
  @tag verifies: ["spec/03-live-data.md#live-data-monitor-key"]
  test "a manager's key names its source's entry by its external form's digest: equal entries one key, entries that differ two, and an entry holding its rows digested at under a fifth of a document walk of them" do
    request = Request.new!(now: Fixtures.now())
    entry = Map.fetch!(Fixtures.sources(metrics: 5_000), "metrics")
    same = Map.fetch!(Fixtures.sources(metrics: 5_000), "metrics")
    other = Map.fetch!(Fixtures.sources(metrics: 4_999), "metrics")

    assert Manager.key("metrics", entry, request, true) ==
             Manager.key("metrics", same, request, true)

    refute Manager.key("metrics", entry, request, true) ==
             Manager.key("metrics", other, request, true)

    {written, digest} = Macaw.Live.Test.Work.reductions(fn -> Manager.entry_digest(entry) end)
    {walked, _digest} = Macaw.Live.Test.Work.reductions(fn -> Macaw.Live.Owners.digest(entry) end)
    assert {"metrics", ^digest, _reads, nil} = Manager.key("metrics", entry, request, true)
    assert written * 5 < walked, "written out #{written}, walked #{walked}"
  end

  @tag verifies: ["spec/03-live-data.md#live-data-monitor-data"]
  test "the managers are macaw_data's: macaw_live defines none of its own, and its supervisor starts macaw_data's with the host's transport, topics, told?, detectors and budget",
       context do
    # The copies that moved to macaw_data (macaw_live#137) are gone, so a manager or a
    # clock of macaw_live's own can't come back beside macaw_data's.
    for gone <- [
          Macaw.Live.Manager,
          Macaw.Live.Manager.Budget,
          Macaw.Live.Manager.Finished,
          Macaw.Live.Manager.Tables,
          Macaw.Live.Clock,
          Macaw.Live.Clock.System,
          Macaw.Live.Clock.Manual
        ] do
      refute Code.ensure_loaded?(gone), "#{inspect(gone)} is macaw_data's now"
    end

    live = context.live
    managers = managers(live)

    assert {^managers, pid, :supervisor, [Macaw.Data.Manager.Supervisor]} =
             List.keyfind(Supervisor.which_children(live), managers, 0)

    assert is_pid(pid)
    option = &Macaw.Data.Manager.Supervisor.option(managers, &1)

    assert option.(:notify) ==
             {Macaw.Live.Notify.Local, Macaw.Live.Supervisor.child(live, :topics)}

    assert option.(:topic).("services") == Macaw.Live.Notify.topic(live, :source, "services")
    assert option.(:told?) == (&Macaw.Live.Derived.Source.told?/1)
    assert option.(:detectors) == %{}
    assert option.(:memory) == nil

    # A host's own transport, detectors and budget reach the managers as given.
    other = start_live_with(notify: {Macaw.Live.Test.Notify, nil}, memory: 1_000_000)
    managers = managers(other.live)

    assert Macaw.Data.Manager.Supervisor.option(managers, :notify) ==
             {Macaw.Live.Test.Notify, nil}

    assert Macaw.Data.Manager.Supervisor.option(managers, :memory) == 1_000_000
  end

  defp managers(live), do: Macaw.Live.Supervisor.child(live, :managers)
end
