defmodule Macaw.Live.HeldTest do
  # A keyed render is handed the rows its page and the row memo already hold (spec/01 §3.4,
  # spec/07 §13, macaw#465): the page keeps the rows it placed beside the cell, the memo
  # answers the rows it holds by scope and viewer, and a proof hands both to the render as
  # macaw_component's `held` assign, so the table takes them undrawn.
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Live.{Keyed, Proof, Renders}
  alias Macaw.Live.Page.Render
  alias Macaw.Live.Test.{CountedRenders, Diffs, Moves, Work}

  setup :start_live

  # A keyed render's shape, as `Macaw.Live.Keyed` reads it: the built-in table's.
  alias Macaw.Builtin.Table.Rows, as: Parts

  defp table_cell(t), do: page(t.view).surfaces[t.surface].cells["table"]

  defp html(placed), do: placed |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()

  # A proof's work as the page's thunk runs it, counted in a process of its own: drawing
  # every row, and handed what the page hands (`held`).
  defp proved(context, cell, held) do
    opts = [rows: {context.live, nil}] ++ if(held, do: [held: held], else: [])
    Work.reductions(Proof.pure_thunk(cell.module, cell.kind, cell.assigns, opts))
  end

  # live-proc-memo-held
  @tag verifies: ["spec/01-processes.md#live-proc-memo-held"]
  test "the page keeps the rows it placed beside the cell, the same map when every row was kept, growing with new rows and starting again past its bound; the memo answers its rows by scope and viewer, none of another's, and drops a row's entry with the row",
       context do
    kept_rows()
    memo_rows(context)
  end

  defp kept_rows do
    rows = for i <- 1..3, do: {i, {"c", i, nil}, ["<tr>", Integer.to_string(i), "</tr>"]}
    parts = %Parts{head: [], rows: rows, tail: [], scope: {"s"}}

    kept = Keyed.kept(nil, parts)

    assert kept == %{
             {{"s"}, {"c", 1, nil}} => "<tr>1</tr>",
             {{"s"}, {"c", 2, nil}} => "<tr>2</tr>",
             {{"s"}, {"c", 3, nil}} => "<tr>3</tr>"
           }

    # Every row kept already: the same map; a new row is added; one of no version never.
    assert Keyed.kept(kept, %Parts{parts | rows: Enum.reverse(rows)}) === kept

    more =
      Keyed.kept(kept, %Parts{parts | rows: [{4, {"c", 4, nil}, "<tr>4</tr>"}, {5, nil, "x"}]})

    assert map_size(more) == 4 and more[{{"s"}, {"c", 4, nil}}] == "<tr>4</tr>"

    # Past four times the rows placed, at least 1,000 entries, it starts again from them.
    big = Map.new(1..1_000, &{{{"s"}, {"old", &1, nil}}, "o"})
    assert Keyed.kept(big, parts) == kept

    # A render of no scope, or one that isn't keyed, keeps nothing.
    assert Keyed.kept(kept, %Parts{head: [], rows: rows, tail: [], scope: nil}) == nil
    assert Keyed.kept(kept, {:safe, "<p></p>"}) == nil
  end

  defp memo_rows(context) do
    scope = {"t1", true, ["host"], "host", nil}
    rows = for i <- 1..3, do: {"h#{i}", {"d", i, nil}, "<tr>#{i}</tr>"}
    parts = %Parts{head: [], rows: rows, tail: [], scope: scope}

    _a = Renders.written(context.live, nil, parts)
    _b = Renders.written(context.live, {:viewer, nil, "b"}, %Parts{parts | rows: [hd(rows)]})
    :sys.get_state(Macaw.Live.Supervisor.child(context.live, :renders), :infinity)

    assert Renders.held(context.live, scope, nil) ==
             Map.new(rows, fn {_key, version, html} -> {{scope, version}, html} end)

    assert Renders.held(context.live, scope, {:viewer, nil, "b"}) ==
             %{{scope, {"d", 1, nil}} => "<tr>1</tr>"}

    assert Renders.held(context.live, {"t2", true, ["host"], "host", nil}, nil) == %{}
    assert Renders.held(context.live, nil, nil) == %{}

    # A memo that keeps entries alone drops a row's index entry with the row.
    %{live: small} = start_live_with(renders: {Renders.Memory, entries: 2, bytes: 1_000_000})
    _c = Renders.written(small, nil, parts)
    :sys.get_state(Macaw.Live.Supervisor.child(small, :renders), :infinity)
    assert map_size(Renders.held(small, scope, nil)) == 2

    # A memo without rows/3 answers none.
    %{live: counted} = start_live_with(renders: {CountedRenders, counts: :counters.new(2, [])})
    _d = Renders.written(counted, nil, parts)
    :sys.get_state(Macaw.Live.Supervisor.child(counted, :renders), :infinity)
    assert Renders.held(counted, scope, nil) == %{}
  end

  # live-perf-held-rows-rule
  @tag verifies: ["spec/07-performance.md#live-perf-held-rows-rule"]
  test "the 1,000-row table sorted back to an order the page drew is proved for under a quarter of drawing it, and a 20-row scroll of its 500-row live range for under half; a one-row change draws every row, within a tenth over drawing it; another page's proof of a change takes the rows the first drew from the memo; every placement the same bytes",
       context do
    sort_back(context)
    scroll(context)
    one_row(context)
  end

  defp sort_back(context) do
    t = Moves.table(context)
    rows = Moves.thousand()
    _placed = Moves.push_rows(t, rows)
    _sorted = Moves.sort(t)
    before = table_cell(t)
    back = Moves.sort(t)
    after_ = table_cell(t)
    assert Diffs.rows_sent(back.diffs) == 0

    handed = Render.held_rows(before, after_, context.live, nil)
    {drawn, plain} = proved(context, after_, nil)
    {held, taken} = proved(context, after_, handed)
    assert html(taken) == html(plain) and html(taken) == html(after_.placed)
    assert held * 4 < drawn, "sort back: held #{held}, drawn #{drawn}"
  end

  defp scroll(context) do
    s = "held#{System.unique_integer([:positive])}"

    {:ok, view, _html} =
      visit(context, [{{:big_table, s}, [ceiling: 5_000, row_height: 2_000, debounce: 0]}])

    settle(view)
    t = %{view: view, surface: s, instance: "#{s}-table"}
    _placed = Moves.push_rows(t, Moves.thousand())
    before = table_cell(t)
    {from, count, 1_000} = before.placed.range
    first = from + div(count, 4) + 20

    mw =
      JSON.encode!(%{"instance" => t.instance, "name" => "range", "value" => %{"first" => first}})

    render_hook(view, "mw-event", %{"mw" => mw})
    settle(view)
    after_ = table_cell(t)
    assert {moved, ^count, 1_000} = after_.placed.range
    assert moved == from + 20

    handed = Render.held_rows(before, after_, context.live, nil)
    {drawn, plain} = proved(context, after_, nil)
    {held, taken} = proved(context, after_, handed)
    assert html(taken) == html(plain)
    assert held * 2 < drawn, "scroll: held #{held}, drawn #{drawn}"
  end

  # A one-row change moves every row's version (one chunk): the page's kept rows miss. A
  # second page of another size, proving the change after the first, takes the first's
  # rows from the memo.
  defp one_row(context) do
    t = Moves.table(context)
    rows = Moves.thousand()
    _placed = Moves.push_rows(t, rows)
    before = table_cell(t)
    _changed = Moves.push_rows(t, Moves.one_changed(rows))
    after_ = table_cell(t)

    {drawn, plain} = proved(context, after_, nil)
    {kept, missed} = proved(context, after_, {before.held, nil})
    assert html(missed) == html(plain)
    assert kept <= drawn * 1.1, "one-row change: kept #{kept}, drawn #{drawn}"

    other = %{
      after_
      | assigns: %{after_.assigns | context: %{after_.assigns.context | size: {600, 40_001}}}
    }

    {other_drawn, _} = proved(context, other, nil)
    scope = after_.placed.scope
    {shared, taken} = proved(context, other, {nil, {context.live, scope, nil}})
    assert html(taken) == html(Proof.render(other.module, other.kind, resolved(other)))
    assert shared * 3 < other_drawn, "another page: memo #{shared}, drawn #{other_drawn}"
  end

  defp resolved(cell) do
    {:held, assigns} = Proof.resolved(cell.assigns)
    assigns
  end
end
