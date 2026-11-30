defmodule Macaw.Live.RendersTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Data.Delivery
  alias Macaw.Live.{Proof, Renders}
  alias Macaw.Live.Test.{CountedRenders, Fixtures, Moves, Reports}
  alias Macaw.Surface

  setup :start_live

  @types %{"t" => :time, "v" => :number, "host" => :category}

  # The status fixture's count over services: a pure cell reading one slot, built as the
  # page builds it.
  defp counted do
    {:ok, validated} =
      Surface.validate(Fixtures.surface(:status), Fixtures.registry(), Fixtures.sources())

    env = [sources: Fixtures.sources(), now: Fixtures.now(), ceiling: 1_000]
    fetched = Surface.fetch(validated, env)
    {:ok, cells} = Surface.cells(validated, fetched, env)
    Enum.find(cells, &(&1.name == "count_services"))
  end

  # Rows delivered as a source delivers them, a table of packed columns in chunks.
  defp delivery(rows) do
    {:ok, table} =
      Macaw.Data.Table.new([
        {"t", :time, Enum.map(rows, fn _ -> Fixtures.now() end)},
        {"v", :number, Enum.map(rows, fn {_host, v} -> v * 1.0 end)},
        {"host", :category, Enum.map(rows, &elem(&1, 0))}
      ])

    {:ok, delivery} = Delivery.new(table, types: @types)
    delivery
  end

  # A cell's inputs: its rows, label, size and now, and the viewer its key names.
  defp input do
    gen all(
          rows <- list_of(tuple({member_of(~w(a b c)), integer(1..3)}), max_length: 3),
          label <- member_of(~w(x y)),
          size <- member_of([{4, 2}, {6, 2}]),
          later <- member_of([0, 60]),
          viewer <- member_of([nil, "a"])
        ) do
      %{rows: rows, label: label, size: size, later: later, viewer: viewer}
    end
  end

  defp assigns(cell, input) do
    context = %{
      cell.assigns.context
      | size: input.size,
        now: DateTime.add(Fixtures.now(), input.later, :second)
    }

    %{
      cell.assigns
      | settings: Map.put(cell.assigns.settings, "label", input.label),
        context: context,
        deliveries: %{"rows" => delivery(input.rows)}
    }
  end

  defp key(cell, input),
    do: Renders.key(cell.module, cell.kind, assigns(cell, input), input.viewer)

  defp markup(cell, input),
    do: Proof.render(cell.module, cell.kind, assigns(cell, input)) |> elem(1)

  # Each declared read moved, one at a time.
  @moves [
    {:label, &__MODULE__.relabel/1},
    {:size, &__MODULE__.resize/1},
    {:now, &__MODULE__.later/1},
    {:rows, &__MODULE__.more/1},
    {:viewer, &__MODULE__.other/1}
  ]

  def relabel(input), do: %{input | label: input.label <> "!"}
  def resize(input), do: %{input | size: {elem(input.size, 0) + 1, 2}}
  def later(input), do: %{input | later: input.later + 1}
  def more(input), do: %{input | rows: [{"d", 9} | input.rows]}
  def other(input), do: %{input | viewer: {:other, input.viewer}}

  # live-proc-memo-key
  @tag verifies: ["spec/01-processes.md#live-proc-memo-key"]
  property "equal keys render equal markup for generated inputs, and moving any read (a setting, a context field, a delivery's rows or a chunk's version, the viewer) moves the key; a chunk of no version leaves the cell unkeyed" do
    cell = counted()

    check all(a <- input(), b <- input(), max_runs: 60) do
      {:ok, ka} = key(cell, a)
      {:ok, kb} = key(cell, b)
      if ka == kb, do: assert(markup(cell, a) == markup(cell, b))

      for {read, move} <- @moves do
        {:ok, moved} = key(cell, move.(a))
        assert moved != ka, "moving #{read} kept the key"
      end
    end

    # A chunk's version moved, its rows' run the same: another key.
    base = assigns(cell, %{rows: [{"a", 1}], label: "x", size: {4, 2}, later: 0, viewer: nil})
    {:ok, key} = Renders.key(cell.module, cell.kind, base, nil)
    restamped = stamped(base, "v2")
    assert {:ok, other} = Renders.key(cell.module, cell.kind, restamped, nil)
    assert other != key

    # A chunk of no version: unkeyed.
    pending = stamped(base, :pending)
    assert Renders.key(cell.module, cell.kind, pending, nil) == :none
  end

  # The rows' table with every chunk given a digest (and so a version) of `digest`.
  defp stamped(assigns, digest) do
    %Delivery{rows: table} = delivery = Map.fetch!(assigns.deliveries, "rows")

    chunks =
      for {chunk, first, count} <- Macaw.Data.Table.chunks(table),
          do: {%{chunk | digest: digest}, first, count}

    delivery = %{delivery | rows: %{table | chunks: chunks}}
    %{assigns | deliveries: %{assigns.deliveries | "rows" => delivery}}
  end

  defp reported(instance, n \\ 0) do
    receive do
      {:rendered, ^instance, _settings, _pid} -> reported(instance, n + 1)
    after
      0 -> n
    end
  end

  # An event picked and settled, and what its proof put taken by the memo: a put is a
  # message to the memo's process, so a page looking its key up before then misses it
  # (spec/01 §3.4, #108).
  defp pick(context, view, instance, label) do
    mw = JSON.encode!(%{"instance" => instance, "name" => "pick", "value" => %{"label" => label}})
    render_hook(view, "mw-event", %{"mw" => mw})
    settle(view)
    synced(context.live)
  end

  # live-proc-memo-rule
  @tag verifies: ["spec/01-processes.md#live-proc-memo-rule"]
  test "pages of one surface render a changed pure cell once between them; a viewer-dependent cell is never placed another viewer's render; the memory memo keeps its entry and byte bounds, the oldest dropped, never a render over its bytes",
       context do
    shared(context)
    viewers(context)
    bounded(context)
  end

  # Two pages of one surface: the second places the first's renders; a change both make is
  # rendered once, by the first.
  defp shared(context) do
    s = "memo#{System.unique_integer([:positive])}"
    bound = "#{s}-bound"
    Reports.listen(bound)
    {:ok, one, _html} = visit(context, [{{:wide, s}, []}])
    settle(one)
    synced(context.live)
    # The socketless render and the connected one, each in its mode.
    assert reported(bound) == 2

    {:ok, two, html} = visit(context, [{{:wide, s}, []}])
    settle(two)
    synced(context.live)
    assert reported(bound) == 0
    assert html =~ ~s(id="#{bound}"><p>zero</p>)

    pick(context, one, bound, "Shared")
    assert reported(bound) == 1
    pick(context, two, bound, "Shared")
    assert reported(bound) == 0
    assert render(two) =~ ~s(id="#{bound}"><p>Shared</p>)
  end

  # A count over services, a source that isn't viewer-independent: one viewer's render is
  # placed for that viewer's next page, never for another viewer's.
  defp viewers(context) do
    s = "viewer#{System.unique_integer([:positive])}"
    count = "#{s}-count_services"
    Reports.listen(count)

    for {viewer, renders} <- [{"a", 2}, {"a", 0}, {"b", 2}] do
      {:ok, view, _html} = visit(context, [{{:status, s}, [viewer_id: viewer]}])
      settle(view)
      # What the visit's proofs put, taken by the memo before the next visit looks it up.
      synced(context.live)
      assert reported(count) == renders, "viewer #{viewer}"
    end
  end

  # The memory memo's bounds: entries and bytes, the oldest dropped.
  defp bounded(_context) do
    name = :"Elixir.Macaw.Live.RendersTest.M#{System.unique_integer([:positive])}"
    start_supervised!({Renders.Memory, name: name, entries: 2, bytes: 100}, id: name)
    arg = [name: name]
    put = fn key, html -> Renders.Memory.put(arg, key, {:safe, html}) end
    held = fn key -> (_ = :sys.get_state(name, :infinity)) && Renders.Memory.get(arg, key) end

    put.(:a, "aaaa")
    put.(:b, "bbbb")
    put.(:c, "cccc")
    assert held.(:a) == :miss
    assert held.(:b) == {:ok, {:safe, "bbbb"}} and held.(:c) == {:ok, {:safe, "cccc"}}

    # Past the bytes: the oldest go until it fits; a render over the bound is never held.
    put.(:d, String.duplicate("d", 95))
    assert held.(:b) == :miss and held.(:c) != :miss and held.(:d) != :miss
    put.(:e, String.duplicate("e", 101))
    assert held.(:e) == :miss and held.(:d) != :miss
  end

  # live-proc-memo-rows
  @tag verifies: ["spec/01-processes.md#live-proc-memo-rows"]
  test "a keyed render's rows are held by key, content version and scope: one changed row on 10 pages renders one row; pages proving a table their memo keys don't share write none of its rows; a viewer-dependent row is never another viewer's",
       _context do
    one_row()
    pages()
    row_viewers()
    row_keys()
  end

  # A supervisor whose memo counts what it holds.
  defp counted_live do
    counts = :counters.new(2, [])
    {start_live_with(renders: {CountedRenders, counts: counts}), counts}
  end

  defp rows_put(counts), do: elem(CountedRenders.counted(counts), 0)

  defp synced(live), do: :sys.get_state(Macaw.Live.Supervisor.child(live, :renders), :infinity)

  # Ten proofs of the 1,000-row table whose cell keys differ (each its own size), after one
  # row changed alone in a chunk of its own: the row is written once, and every proof's
  # markup is the render's.
  defp one_row do
    {context, counts} = counted_live()
    table = Moves.table(context)
    held = page(table.view).surfaces[table.surface].cells["table"]
    {first, [last]} = Enum.split(Moves.thousand(), 999)

    chunked = fn last ->
      {:ok, table} =
        Macaw.Data.Table.append(
          Macaw.Data.Table.from!(first, types: @types),
          Macaw.Data.Table.from!([last], types: @types)
        )

      {:ok, delivery} = Delivery.new(table, types: @types)
      delivery
    end

    proved = fn delivery, i ->
      sized = %{held.assigns.context | size: {600, 40_000 + i}}
      assigns = %{held.assigns | deliveries: %{"rows" => delivery}, context: sized}
      memo = Proof.render(held.module, held.kind, assigns, rows: {context.live, nil})
      synced(context.live)
      {memo, Proof.render(held.module, held.kind, assigns)}
    end

    _first = proved.(chunked.(last), 0)
    before = rows_put(counts)
    changed = chunked.(%{last | "t" => ~U[2020-01-01 00:00:00Z]})

    for i <- 1..10 do
      {memo, plain} = proved.(changed, i)
      assert html(memo) == html(plain)
    end

    assert rows_put(counts) - before == 1
  end

  defp html(placed), do: placed |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()

  # Ten pages of one table visited at ten instants, so no two share a cell's key: the first
  # writes its rows, the nine after it take every row as held.
  defp pages do
    {context, counts} = counted_live()
    s = "rows#{System.unique_integer([:positive])}"
    mounts = [{{:big_table, s}, [ceiling: 5_000, row_height: 40_000, debounce: 0]}]

    written =
      for _page <- 1..10 do
        before = rows_put(counts)
        {:ok, view, _html} = visit(context, mounts)
        settle(view)
        synced(context.live)
        Macaw.Data.Clock.Manual.advance(context.clock, 1_000)
        rows_put(counts) - before
      end

    assert [first | rest] = written
    assert first > 0 and Enum.all?(rest, &(&1 == 0))
  end

  # The table over a source that isn't viewer-independent: a viewer's rows are taken by its
  # next page and never by another viewer's, which writes its own.
  defp row_viewers do
    {context, counts} = counted_live()
    s = "rowviewer#{System.unique_integer([:positive])}"

    written =
      for viewer <- ["a", "a", "b"] do
        before = rows_put(counts)
        overrides = [ceiling: 5_000, row_height: 40_000, debounce: 0, viewer_id: viewer]
        {:ok, view, _html} = visit(context, [{{:big_table, s}, overrides}])
        settle(view)
        synced(context.live)
        Macaw.Data.Clock.Manual.advance(context.clock, 1_000)
        rows_put(counts) - before
      end

    assert [a, 0, b] = written
    assert a > 0 and b == a
  end

  # A row's key moves with the render's scope, the row's key, its version and the viewer;
  # a row of no version, or a render of no scope, has none.
  defp row_keys do
    scope = {"t1", true, ["host"], "host"}
    version = {"digest", 0, nil}
    {:ok, key} = Renders.row_key(scope, "a", version, nil)

    for {s, k, v, viewer} <- [
          {{"t2", true, ["host"], "host"}, "a", version, nil},
          {{"t1", false, ["host"], "host"}, "a", version, nil},
          {{"t1", true, ["ms"], "host"}, "a", version, nil},
          {scope, "b", version, nil},
          {scope, "a", {"other", 0, nil}, nil},
          {scope, "a", {"digest", 1, nil}, nil},
          {scope, "a", {"digest", 0, :selected}, nil},
          {scope, "a", version, {:viewer, nil, "a"}}
        ] do
      assert {:ok, other} = Renders.row_key(s, k, v, viewer)
      assert other != key
    end

    assert Renders.row_key(scope, "a", nil, nil) == :none
    assert Renders.row_key(nil, "a", version, nil) == :none
  end
end
