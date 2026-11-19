defmodule Macaw.Live.ManagersTest do
  # Source managers (spec/03 §2, §6, dco-tek/macaw/macaw#108) over the time series
  # (`Macaw.Live.Test.Series`), on the manual clock: a poll is a timer a test fires by
  # advancing it, never a sleep.
  use ExUnit.Case, async: true

  import Macaw.Live.Test.Host

  alias Macaw.Data.{Delivery, Event}
  alias Macaw.Data.Source.Request
  alias Macaw.Live.Clock.Manual
  alias Macaw.Live.Manager
  alias Macaw.Live.Manager.Reader, as: Read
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
      assert_receive {:read, ^from, {:ok, %Delivery{} = delivery}}, 60_000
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
      Manager.lookup(context.live, Manager.key("series", sources["series"], request, true))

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
    {:ok, index, :live} = Read.index(context.live, manager_key(view))
    before = Map.new(index.chunks, fn {k, id, seq} -> {k, {id, seq}} end)

    Manual.advance(context.clock, 1_000)
    settle(view)

    # One read, of the open chunk: at most a chunk's ten minutes and the second since.
    assert [{:series, rows, [from, _to]}] = flush(:series)
    assert rows <= 10 * 60 + 2
    assert DateTime.diff(Fixtures.now(), from, :second) in 0..(10 * 60)

    {:ok, index, :live} = Read.index(context.live, manager_key(view))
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
    :ok = :sys.suspend(manager)
    assert {:live, %Delivery{} = delivery} = Read.read(context.live, key, request)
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
    :ok = :sys.resume(manager)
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
    {:ok, pid, _table} = Manager.lookup(context.live, key)
    until(fn -> match?({:ok, %{readers: r}} when r == %{}, Manager.info(pid, :infinity)) end)

    assert Macaw.Live.Reader.window(reader, "nope", request) ==
             {:error, {:unknown_source, "nope"}}
  end

  # spec/07 §11: a 1M-row polled time series read by 10 pages in 3 overlapping windows.
  @tag verifies: ["spec/07-performance.md#live-perf-managed-rule"]
  @tag timeout: 300_000
  test "a polled 1,000,000-row time series read by 10 pages in 3 overlapping sliding windows costs one manager's reads a poll, its open chunk and later, not a read a window a page",
       context do
    m = Macaw.Live.Test.Scenarios.managed_series(context, pages: 10, polls: 3)
    # Per poll: the one manager's reads, the open chunk and the second since.
    for poll <- m.polls do
      assert poll.calls <= 2, inspect(poll)
      assert poll.rows <= 2 * (10 * 60 + 2), inspect(poll)
    end

    assert m.managers == 1
  end
end
