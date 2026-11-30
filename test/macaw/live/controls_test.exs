defmodule Macaw.Live.ControlsTest do
  # Declared view controls live (spec/01 §5.3): a control offering a `values_from` state is
  # handed that state's current legal values, read with the lookup the write check makes,
  # once a turn, and read anew when a delivery of its source arrives. Every wait is on a
  # message or a round trip, never a sleep.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Data.Clock.Manual
  alias Macaw.Live.Page.Legal
  alias Macaw.Live.Test.{Fixtures, Work}

  setup :start_live

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  # The sources fetched since the last call, in order.
  defp fetched(names) do
    receive do
      {:fetched, name, _params, _now} -> fetched([name | names])
    after
      0 -> Enum.reverse(names)
    end
  end

  # What a control was handed for its one choice, as the page holds it.
  defp choice(view, s, cell) do
    [choice] = page(view).surfaces[s].cells[cell].assigns.settings["choices"]
    choice
  end

  defp options(view, s, cell), do: for(%{"value" => v} <- choice(view, s, cell)["options"], do: v)

  # The words of the options the control's select draws, as the client has it.
  defp drawn(view, s, cell) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s([id="#{s}-#{cell}"] select option))
    |> Enum.map(&LazyHTML.text/1)
  end

  defp filter(view, s, cell, value) do
    params = %{
      "mw" => JSON.encode!(%{"instance" => "#{s}-#{cell}", "name" => "filter", "value" => value})
    }

    render_hook(view, "mw-event", params)
    :ok
  end

  # live-proc-controls-rule
  @tag verifies: ["spec/01-processes.md#live-proc-controls-rule"]
  test(
    "connected, each declared control draws its options, which equal the data's values: a filter of a fetched field's hosts, one of a field's declared values and a sort of closed values; a filter's event is checked and its control rendered at the new current with one lookup of its source, the render handed what the check read; no control's form lacks an id",
    context,
    do: offered(context)
  )

  defp offered(context) do
    # Every render of the visit, LiveViewTest's checks among them: no form without an id.
    {:ok, warned} = ExUnit.CaptureIO.with_io(:stderr, fn -> offered_live(context) end)
    refute warned =~ "missing id"
  end

  defp offered_live(context) do
    s = unique("controls")
    {:ok, view, _html} = visit(context, [{{:controls, s}, [notify: self()]}])
    settle(view)
    _mount = fetched([])

    # The data's values, never `loading`: the services' hosts and the hosts' declared ones.
    assert options(view, s, "host") == ["a", "b", "c"]
    assert options(view, s, "kind") == ["a", "b", "c"]
    assert page(view).surfaces[s].cells["host"].assigns.drawn == :live
    assert page(view).surfaces[s].cells["kind"].assigns.drawn == :live
    assert ["All", "a", "b", "c"] == drawn(view, s, "host")
    assert ["All", "a", "b", "c"] == drawn(view, s, "kind")
    # A sort's options are its closed values, offered with no lookup.
    [sort, _order] = page(view).surfaces[s].cells["sort"].assigns.settings["choices"]
    assert for(%{"value" => v} <- sort["options"], do: v) == ["host", "v"]
    assert selected(view, s, "host") == ["All"]

    # The filter's event: its write checked against the services' hosts and the control
    # rendered at its new current in the same turn, one lookup for both, the render handed
    # what the check read; the other filter isn't rendered.
    seq = page(view).surfaces[s].cells["host"].seq
    kind = page(view).surfaces[s].cells["kind"].seq
    :ok = filter(view, s, "host", "b")
    settle(view)
    assert page(view).surfaces[s].state.values["host"] == "b"
    assert choice(view, s, "host")["current"] == "b"
    assert selected(view, s, "host") == ["b"]
    assert page(view).surfaces[s].cells["host"].seq == seq + 1
    assert page(view).surfaces[s].cells["kind"].seq == kind
    assert fetched([]) == ["services"]

    :ok = filter(view, s, "host", "c")
    settle(view)
    assert selected(view, s, "host") == ["c"]
    assert fetched([]) == ["services"]

    # A value the data doesn't hold is refused, nothing applied or rendered.
    :ok = filter(view, s, "host", "zz")
    settle(view)
    assert page(view).surfaces[s].state.values["host"] == "c"
    assert page(view).surfaces[s].cells["host"].seq == seq + 2
    assert fetched([]) == ["services"]
    :ok
  end

  # The words of the option the control's select has selected, as the client has it.
  defp selected(view, s, cell) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s([id="#{s}-#{cell}"] select option[selected]))
    |> Enum.map(&LazyHTML.text/1)
  end

  # live-proc-controls-delivery
  @tag verifies: ["spec/01-processes.md#live-proc-controls-delivery"]
  test(
    "a delivery of the source a control's values_from state reads renders the control again with the values the data holds now; a control over another source is not rendered again",
    context,
    do: redelivered(context)
  )

  defp redelivered(context) do
    s = unique("delivery")
    {:ok, rows} = Agent.start_link(fn -> Fixtures.rows() end)
    {:ok, view, _html} = visit(context, [{{:controls, s}, [notify: self(), services: rows]}])
    settle(view)
    assert options(view, s, "host") == ["a", "b", "c"]
    before = page(view).surfaces[s].cells

    # The services gain a host and say so; their manager reads them and delivers.
    :ok =
      Agent.update(
        rows,
        &(&1 ++ [%{"t" => Fixtures.now(), "v" => 4.0, "host" => "d"}]),
        :infinity
      )

    assert Macaw.Live.notify(context.live, "services") == :ok
    # Its manager's read answered, the page's data pulse is due after the debounce.
    settle(view)
    Manual.advance(context.clock, 250)
    settle(view)

    assert options(view, s, "host") == ["a", "b", "c", "d"]
    assert ["All", "a", "b", "c", "d"] == drawn(view, s, "host")
    after_cells = page(view).surfaces[s].cells
    assert after_cells["host"].seq == before["host"].seq + 1
    assert after_cells["kind"].seq == before["kind"].seq
    assert after_cells["sort"].seq == before["sort"].seq
  end

  # Measured 2026-11-23 and pinned, counted (`Macaw.Live.Test.Work.gate/1`): over every
  # cell of a surface that declares five `values_from` states and no control, the page's
  # read of its controls' legal values and of the controls a delivery renders again each
  # answer at their first clause, 13 and 6 reductions, and look nothing up; the same
  # reads over the controls surface, looking its two sources up, cost 2,400 and 112.
  @no_controls 20

  # live-proc-controls-cost
  @tag verifies: ["spec/01-processes.md#live-proc-controls-cost"]
  test(
    "a page with no controls pays no lookup: over a surface declaring five values_from states and no control, the render's read of its controls' legal values and the controls a delivery renders again cost their pinned reductions and fetch nothing",
    context,
    do: cost(context)
  )

  defp cost(context) do
    now = Fixtures.now()

    for {fixture, controls?} <- [legal: false, controls: true] do
      s = unique("cost")
      {:ok, view, _html} = visit(context, [{{fixture, s}, [notify: self()]}])
      settle(view)
      _mount = fetched([])
      held = page(view).surfaces[s]
      order = held.validated.order

      {offer, legal} = Work.gate(fn -> Legal.offer(held, order, now, %{}) end)

      {controls, cells} =
        Work.gate(fn -> Legal.controls(held.validated, ["services", "hosts"]) end)

      if controls? do
        assert Map.keys(legal) == ["host", "kind"]
        assert cells == ["host", "kind"]
        assert offer > @no_controls
      else
        assert legal == %{}
        assert cells == []
        assert offer <= @no_controls
        assert controls <= @no_controls
        assert fetched([]) == []
      end
    end
  end
end
