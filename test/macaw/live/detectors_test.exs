defmodule Macaw.Live.DetectorsTest do
  # Change detectors beside managers and notices routed by what they name (spec/03 §7,
  # §7.1), over the time series (`Macaw.Live.Test.Series`) on the manual clock.
  use ExUnit.Case, async: true

  import Macaw.Live.Test.Host

  alias Macaw.Data.Event
  alias Macaw.Data.Source.Change
  alias Macaw.Data.Clock.Manual
  alias Macaw.Data.Manager
  alias Macaw.Live.Test.{Detected, Fixtures}

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  defp flush(tag) do
    receive do
      message when elem(message, 0) == tag -> [message | flush(tag)]
    after
      0 -> []
    end
  end

  # The last hour of the series, as the surface's picker sets it.
  defp last_hour(view, surface) do
    now = Fixtures.now()

    {:ok, event} =
      Event.new(
        name: "pick",
        instance: "#{surface}-picker",
        value: %{"window" => %{from: DateTime.add(now, -3_600, :second), to: now}},
        initiator: :system,
        time: now
      )

    :ok =
      run(view, fn socket ->
        {:ok, socket} = Macaw.Live.apply(socket, surface, event)
        {:ok, socket}
      end)

    settle(view)
  end

  # A settled ten-minute slot of the series, `[from, to)`, `minutes` back from now.
  defp slot(minutes) do
    start = div(DateTime.to_unix(Fixtures.now()) - minutes * 60, 600) * 600
    {DateTime.from_unix!(start), DateTime.from_unix!(start + 600)}
  end

  defp reads, do: for({:series, rows, window} <- flush(:series), do: {rows, window})

  @tag verifies: ["spec/03-live-data.md#live-data-detect-rule"]
  test "a source a detector watches is never polled: the detector runs every every: over the held slots in a turn, and its range notice reads that range alone; its fault is the manager's error and it runs again",
       _context do
    live = :"Elixir.Macaw.Live.DetectorsTest.L#{System.unique_integer([:positive])}"
    clock = start_supervised!({Manual, at: Fixtures.now()}, id: {:clock, live})
    inbox = :ets.new(:inbox, [:public])

    detectors = %{
      "series" => {Detected, [inbox: inbox, notify: self(), axis: :holding], every: 2_000}
    }

    start_supervised!({Macaw.Live.Supervisor, name: live, detectors: detectors}, id: live)
    context = %{live: live, clock: clock}
    s = unique("d")
    {:ok, view, _html} = visit(context, [{{:series, s}, [notify: self(), rows: 20_000]}])
    settle(view)
    last_hour(view, s)
    flush(:series)
    flush(:detected)

    # Its tick passes and reads nothing; at every:, the detector is asked the held slots.
    Manual.advance(clock, 1_000)
    settle(view)
    assert reads() == []
    assert flush(:detected) == []
    Manual.advance(clock, 1_000)
    settle(view)
    assert [{:detected, [_ | _]}] = flush(:detected)
    assert reads() == []

    # A notice of one settled slot reads it, and nothing else.
    {from, to} = slot(40)
    Detected.queue(inbox, [Change.range("series", from, to)])
    Manual.advance(clock, 2_000)
    settle(view)
    assert [{:detected, _ranges}] = flush(:detected)
    assert [{rows, [at, _to]}] = reads()
    assert DateTime.compare(at, from) == :eq
    assert rows <= 601
    assert DateTime.compare(to, Fixtures.now()) == :lt

    # A fault: kept among the manager's errors, nothing read, and it runs again.
    Detected.queue(inbox, {:fail, :boom})
    Manual.advance(clock, 2_000)
    settle(view)
    [{manager, _info}] = managers(view, "series")
    {:ok, info} = Manager.info(manager, :infinity)
    assert {:detect, :boom} in info.errors
    assert [{:detected, _ranges}] = flush(:detected)
    assert reads() == []
    Manual.advance(clock, 2_000)
    settle(view)
    assert [{:detected, _ranges}] = flush(:detected)
  end

  @tag verifies: ["spec/03-live-data.md#live-data-detect-rule"]
  test "a detector the supervisor can't use is refused by name, and the detectors option must be a map" do
    assert {:error, [{[:detectors, "series"], {:type, Macaw.Data.Source.Detector}}]} =
             Macaw.Live.Supervisor.start_link(name: :nope, detectors: %{"series" => {String, []}})

    assert {:error, [{[:detectors], {:type, :map}}]} =
             Macaw.Live.Supervisor.start_link(name: :nope, detectors: [])
  end

  @tag verifies: ["spec/03-live-data.md#live-data-notify-route-rule"]
  test "a notice naming a range reaches every manager of the source's name and reads that range alone, once for a burst; a notice of no change notice's shape is its fault",
       context do
    context = Map.merge(context, start_live(context))
    # Two entries of one name, two managers.
    {s, t} = {unique("n"), unique("m")}
    {:ok, one, _html} = visit(context, [{{:series, s}, [notify: self(), rows: 20_000]}])
    {:ok, two, _html} = visit(context, [{{:series, t}, [notify: self(), rows: 20_001]}])
    settle(one)
    settle(two)
    last_hour(one, s)
    last_hour(two, t)
    [{m1, _info}] = managers(one, "series")
    [{m2, _info}] = managers(two, "series")
    assert m1 != m2
    flush(:series)

    # A burst: three notices in each manager's mailbox at once (a notice after a read has
    # begun is read again, since the read may predate its write).
    {from, to} = slot(40)
    :ok = :sys.suspend(m1, :infinity)
    :ok = :sys.suspend(m2, :infinity)

    for _notice <- 1..3,
        do: assert(Macaw.Live.notify(context.live, "series", {:range, from, to}) == :ok)

    :ok = :sys.resume(m1, :infinity)
    :ok = :sys.resume(m2, :infinity)

    {:ok, _info} = Manager.info(m1, :infinity)
    {:ok, _info} = Manager.info(m2, :infinity)
    settle(one)
    settle(two)

    # Once a manager, that slot alone.
    assert [{r1, [a1, _]}, {r2, [a2, _]}] = reads()
    assert DateTime.compare(a1, from) == :eq and DateTime.compare(a2, from) == :eq
    assert r1 <= 601 and r2 <= 601

    assert Macaw.Live.notify(context.live, "series", {:range, to, from}) ==
             {:error, [{[:what], {:window, :inverted}}]}

    assert Macaw.Live.notify(context.live, "series", :some) ==
             {:error, [{[:what], {:type, :what}}]}
  end
end
