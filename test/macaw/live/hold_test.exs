defmodule Macaw.Live.HoldTest do
  # Readers hold no chunks (spec/03 §2.2, dco-tek/macaw/macaw#108): a source's rows are its
  # manager's table's alone, on the manual clock.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Data.Delivery
  alias Macaw.Data.Clock.Manual
  alias Macaw.Live.Manager.Read
  alias Macaw.Live.Test.Moves

  setup :start_live

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  defp holds(pid, chunks) do
    held = Moves.binaries(pid)
    held -- (held -- chunks)
  end

  # The delay of a cell's armed restart, from the clock's present.
  defp restart_in(context, instance) do
    now = Macaw.Data.Clock.monotonic_ms({Manual, context.clock})

    [due] =
      for {due, _pid, {:macaw_live, :restart, ^instance, _token}} <- Manual.pending(context.clock),
          do: due

    due - now
  end

  @tag verifies: ["spec/03-live-data.md#live-data-hold-rule"]
  test "after their turns, no page, pure cell's proof or contained cell process references a chunk binary of its managers' tables, each holding its readers' reads; a cell's read is equal while its window is unchanged; a contained cell restarted reads its managers' current versions",
       context do
    # Its body is a function of its own: a fun in a test this long names an atom too long.
    held(context)
  end

  defp held(context) do
    s = unique("h")
    mounts = [{{:held, s}, [board: 5_000, ceiling: 5_000, debounce: 0, notify: self()]}]
    {:ok, view, _html} = visit(context, mounts)
    settle(view)
    assert render(view) =~ "Board: 5000 rows"

    # Each slot holds a read, never a delivery; the rows are the table's.
    count = cell(view, "#{s}-count")
    assert %Read{drawn: :live} = read = count.assigns.deliveries["rows"]
    chunks = Moves.chunk_binaries(read)
    assert chunks != []
    assert holds(view.pid, chunks) == []
    assert holds(cell_pid(view, "#{s}-counting"), chunks) == []
    assert Enum.all?(Map.values(page(view).reads), &match?({_status, %Read{}}, &1))

    # A move that doesn't touch the window leaves the read equal: nothing is sent.
    renders = cell(view, "#{s}-count").seq
    Manual.advance(context.clock, 1_000)
    settle(view)
    assert cell(view, "#{s}-count").assigns.deliveries["rows"] == read
    assert cell(view, "#{s}-count").seq == renders

    # A tally restarted after a change pushed while it was down reads the current version.
    capture_log(fn ->
      tally = "#{s}-tally"
      Process.exit(cell_pid(view, tally), :kill)
      until(fn -> cell(view, tally).pid == nil end)
      settle(view)

      {:ok, more} =
        Delivery.new([%{"t" => Macaw.Live.Test.Fixtures.now(), "v" => 4.0, "host" => "d"}])

      push(view, "services", more)
      settle(view)
      Manual.advance(context.clock, restart_in(context, tally))
      until(fn -> is_pid(cell(view, tally).pid) end)
      settle(view)
      value = :sys.get_state(cell_pid(view, tally), :infinity).value
      assert length(value.rows) == 4
    end)

    assert holds(view.pid, chunks) == []
  end
end
