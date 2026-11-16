defmodule Macaw.Live.ClockTest do
  use ExUnit.Case, async: true

  alias Macaw.Live.Clock
  alias Macaw.Live.Clock.Manual

  @at ~U[2026-11-16 12:00:00Z]

  test "the manual clock fires every timer due by an advance in due order, cancels, and moves the wall time" do
    {:ok, clock} = Manual.start_link(at: @at)
    c = {Manual, clock}
    assert Clock.clock?(c) and Clock.clock?({Clock.System, nil})
    refute Clock.clock?({String, nil}) or Clock.clock?(:nope)

    assert Clock.now(c) == @at
    assert Clock.monotonic_ms(c) == 0
    _late = Clock.send_after(c, self(), :late, 300)
    _first = Clock.send_after(c, self(), :first, 100)
    _tie = Clock.send_after(c, self(), :tie, 100)
    gone = Clock.send_after(c, self(), :gone, 50)
    assert Clock.cancel(c, gone) == :ok

    assert Manual.advance(clock, 99) == :ok
    refute_received _any
    assert Manual.advance(clock, 1) == :ok
    assert_received :first
    assert_received :tie
    refute_received :late
    assert Clock.now(c) == DateTime.add(@at, 100, :millisecond)
    assert Clock.monotonic_ms(c) == 100

    assert Manual.advance(clock, 1_000) == :ok
    assert_received :late
    refute_received :gone
    assert Manual.pending(clock) == []

    assert Manual.set(clock, ~U[2030-01-01 00:00:00Z]) == :ok
    assert Clock.now(c) == ~U[2030-01-01 00:00:00Z]
    assert Clock.monotonic_ms(c) == 1_100
    assert Manual.start_link([]) == {:error, [{[:at], :required}]}
    assert Manual.start_link(at: 1) == {:error, [{[:at], {:type, :time}}]}
  end

  test "the manual clock's timers fire in due order whatever order they were armed in" do
    {:ok, clock} = Manual.start_link(at: @at)

    for ms <- [500, 20, 300, 20, 1] do
      Clock.send_after({Manual, clock}, self(), {:due, ms}, ms)
    end

    Manual.advance(clock, 1_000)

    assert Process.info(self(), :messages) ==
             {:messages, Enum.map([1, 20, 20, 300, 500], &{:due, &1})}
  end
end
