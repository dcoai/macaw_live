defmodule Macaw.Live.BudgetTest do
  # The visit's event budget (spec/01 §5.1): a token bucket on the page's clock, stepped
  # with the manual clock, never a sleep. Every event is a `render_hook/3` round trip, so
  # the page has handled it when the call returns.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Live.Clock.Manual
  alias Macaw.Live.Test.{Frozen, Work}

  doctest Macaw.Live.Visit.Budget

  setup :start_live

  # A pick on the wide fixture's bound cell, setting its label.
  defp pick(view, label) do
    payload =
      JSON.encode!(%{
        "instance" => "wide-bound",
        "name" => "pick",
        "value" => %{"label" => label}
      })

    render_hook(view, "mw-event", %{"mw" => payload})
    :ok
  end

  defp label(view) do
    {:ok, state} = Macaw.Live.state(ask(view, & &1), "wide")
    state.values["label"]
  end

  # Read with `Map.get/2`, so a page that keeps no budget fails the test's assertions.
  defp budget(view), do: ask(view, &Map.get(Macaw.Live.info(&1), :budget))

  defp limited(view), do: ask(view, &Map.get(&1.assigns.macaw, :limited))

  # test: live-proc-budget-rule
  @tag verifies: ["spec/01-processes.md#live-proc-budget-rule"]
  test "with the default budget, sixty events at one instant act on forty and drop twenty, the page alive, info/1 reporting twenty dropped with the over_budget fault and @macaw.limited true; advancing the manual clock a second admits twenty more and turns limited false; ten events a second for twenty seconds drop none; an unlimited budget drops none of sixty; no test sleeps",
       context do
    # Its body is a function of its own: a fun in a test this long names an atom too long.
    bounded(context)
  end

  defp bounded(context) do
    {:ok, view, _html} = visit(context, [{:wide, []}])
    refute limited(view)

    # A burst past the budget is bounded: the first forty are acted on, the rest dropped.
    for i <- 1..60, do: pick(view, "b#{i}")
    assert Process.alive?(view.pid)
    assert label(view) == "b40"

    assert %{per_second: 20, burst: 40, dropped: 20, limited: true, fault: fault} = budget(view)
    assert fault == {[:event], {:over_budget, %{per_second: 20, burst: 40}}}
    assert limited(view)

    # A second on the clock refills twenty: those are acted on, the twenty-first dropped.
    :ok = Manual.advance(context.clock, 1_000)
    pick(view, "r1")
    refute limited(view)
    for i <- 2..21, do: pick(view, "r#{i}")
    assert label(view) == "r20"
    assert %{dropped: 21} = budget(view)
    assert limited(view)

    # Normal use is untouched: ten events a second, for twenty seconds, after a full refill.
    :ok = Manual.advance(context.clock, 2_000)

    for i <- 1..200 do
      :ok = Manual.advance(context.clock, 100)
      pick(view, "n#{i}")
      assert label(view) == "n#{i}"
    end

    assert %{dropped: 21} = budget(view)
    refute limited(view)

    # An unlimited budget spends nothing.
    {:ok, free, _html} = visit(context, [{:wide, [event_budget: :unlimited]}])
    for i <- 1..60, do: pick(free, "u#{i}")
    assert label(free) == "u60"
    assert budget(free) == :unlimited
    refute limited(free)
  end

  test "a host's own rate and burst bound the visit, either key alone taking the other's default",
       context do
    {:ok, view, _html} = visit(context, [{:wide, [event_budget: [per_second: 2, burst: 3]]}])
    for i <- 1..5, do: pick(view, "h#{i}")
    assert label(view) == "h3"
    assert %{per_second: 2, burst: 3, dropped: 2} = budget(view)

    # Half a second at two a second refills one event.
    :ok = Manual.advance(context.clock, 500)
    pick(view, "h6")
    pick(view, "h7")
    assert label(view) == "h6"
    assert %{dropped: 3} = budget(view)

    {:ok, burst, _html} = visit(context, [{:wide, [event_budget: [burst: 5]]}])
    for i <- 1..6, do: pick(burst, "k#{i}")
    assert label(burst) == "k5"
    assert %{per_second: 20, burst: 5, dropped: 1} = budget(burst)
  end

  test "every client event the runtime acts on spends the budget, and a host's apply/3 spends none",
       context do
    {:ok, view, _html} = visit(context, [{:wide, [event_budget: [per_second: 1, burst: 2]]}])

    render_hook(view, "mw-size", %{"font" => 16, "sizes" => []})
    render_hook(view, "mw-shortcut", %{"id" => "nope", "key" => nil})
    pick(view, "dropped")
    assert %{dropped: 1} = budget(view)
    render_hook(view, "mw-request", %{"instance" => "nope", "name" => "x", "payload" => nil})
    assert %{dropped: 2} = budget(view)

    {:ok, event} =
      Macaw.Data.Event.new(
        name: "pick",
        instance: "wide-bound",
        value: %{"label" => "host"},
        initiator: :system,
        time: Macaw.Live.Test.Fixtures.now()
      )

    :ok =
      run(view, fn socket ->
        {:ok, socket} = Macaw.Live.apply(socket, "wide", event)
        {:ok, socket}
      end)

    assert label(view) == "host"
    assert %{dropped: 2} = budget(view)
  end

  # test: live-proc-budget-faults
  @tag verifies: ["spec/01-processes.md#live-proc-budget-faults"]
  test "event_budget: is judged with mount's other keys: a value neither a keyword list nor :unlimited, an unknown key and a rate or burst that isn't a positive integer are each a fault by path, every one at once, and nothing is mounted",
       context do
    judged(context)
  end

  defp judged(context) do
    for {option, expected} <- [
          {:none, [{[:event_budget], {:type, :event_budget}}]},
          {[1, 2], [{[:event_budget], {:type, :event_budget}}]},
          {[per_second: 0, burst: 1.5, every: 1],
           [
             {[:event_budget, :every], :unknown_key},
             {[:event_budget, :per_second], {:type, :pos_integer}},
             {[:event_budget, :burst], {:type, :pos_integer}}
           ]}
        ] do
      {:ok, view, _html} = visit(context, [{:wide, [event_budget: option, tick: 0]}])
      faults = ask(view, & &1.assigns.faults)
      assert {[:tick], {:type, :pos_integer}} in faults
      assert Enum.filter(faults, &match?({[:event_budget | _], _}, &1)) == expected
      assert ask(view, & &1.assigns[:macaw]) == nil
    end
  end

  # The cost of a spend (spec/07 §0's counting), counted (`Work.gate/1`) on the handler's
  # path over the page's socket in a process of its own, so nothing else the page process
  # handles is counted. Measured 2026-11-19 and pinned: a client event dropped past the
  # budget costs the handler 40 reductions, the clock read and the spend, the same after
  # two drops as after two hundred; measured again 2026-11-23 on a frozen clock
  # (`Macaw.Live.Test.Frozen`), 25 on every run, where the manual clock's call read 38 or
  # 42 as its reply was waited for or not (macaw_live#127); an event admitted under the default budget costs 35
  # more than the same event under `:unlimited` (3,733 and 3,698 over #74's source
  # managers), the event's own work unchanged.
  @dropped 100
  @admitted_over_unlimited 100

  # test: live-proc-budget-cost
  @tag verifies: ["spec/01-processes.md#live-proc-budget-cost"]
  test "a spend costs constant reductions whatever the events before it, gated with Work.gate; the page's handling of a client event admitted under the budget, and of one dropped past it, each costs its pinned reductions on the handler's path",
       context do
    costed(context)
  end

  defp costed(context) do
    payload =
      JSON.encode!(%{"instance" => "wide-bound", "name" => "pick", "value" => %{"label" => "g"}})

    params = %{"mw" => payload}
    handle = fn socket -> fn -> Macaw.Live.Page.handle_event("mw-event", params, socket) end end

    # Dropped: the bucket emptied by forty events, then by two hundred, each spend counted
    # on a clock frozen at the page's instant, so its count is the spend's and never the
    # wait for the manual clock's reply (macaw_live#127).
    {:ok, view, _html} = visit(context, [{:wide, []}])
    for i <- 1..42, do: pick(view, "d#{i}")
    early = Frozen.frozen(ask(view, & &1))
    {few, {:halt, after_few}} = Work.gate(handle.(early))
    for i <- 1..200, do: pick(view, "e#{i}")
    {many, {:halt, _socket}} = Work.gate(handle.(Frozen.frozen(ask(view, & &1))))

    # Dropped, so the state is as the socket held it.
    {:ok, state} = Macaw.Live.state(after_few, "wide")
    assert state.values["label"] == "d40"
    assert few <= @dropped
    assert abs(many - few) <= 2

    # Admitted: the same event under the default budget, and under none.
    {:ok, fresh, _html} = visit(context, [{:wide, []}])
    {:ok, free, _html} = visit(context, [{:wide, [event_budget: :unlimited]}])
    settle(fresh)
    settle(free)
    {budgeted, {:halt, admitted}} = Work.gate(handle.(ask(fresh, & &1)))
    {unlimited, {:halt, _socket}} = Work.gate(handle.(ask(free, & &1)))

    {:ok, state} = Macaw.Live.state(admitted, "wide")
    assert state.values["label"] == "g"
    assert budgeted - unlimited <= @admitted_over_unlimited
  end
end
