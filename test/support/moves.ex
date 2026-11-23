defmodule Macaw.Live.Test.Moves do
  @moduledoc false
  # The moves spec/07 measures on the reference grid (§1, §4, §5), shared by the tests that
  # pin their bounds and the bench scenarios that report them (§8). A move is measured
  # from its arrival at the page to the component's diff, its server work counted per
  # process with Process.info(pid, :reductions) before and after (§0): the page and the
  # contained cell, the only processes these moves touch.
  #
  #   * an interaction move: a visitor's pick on an item writes `selection`, which the grid
  #     is handed through bound/3, and two items redraw;
  #   * a data move: a push increment changing three rows arrives at the page, which drains
  #     it into the board's holding in a turn and renders the grid with the delivery
  #     finished from it (spec/03 §4); the turn's own reductions are counted with the
  #     page's and the cell's.

  import Phoenix.LiveViewTest

  alias Macaw.Live.Test.{Diffs, Fixtures, Host}

  # The page heap, in words, a placement's count opens on (`Host.uncollected/3`): a keyed
  # or whole placement of the 1,000-row table allocates under it, so nothing is collected
  # in its window (measured 2026-11-23: the page's collections fell at heaps of 114,000 to
  # 514,000 words, and none fell with this minimum, macaw_live#115).
  @placement_heap 4_000_000

  # The board mounted: `fixture` (`:grid` or `:grid_counting`) of `n` items, connected and
  # settled, in the test's context (`%{live:, clock:}`).
  def mount(context, fixture, n, overrides \\ []) do
    s = "m#{System.unique_integer([:positive])}"
    # A move is measured from its arrival: a data pulse runs at once.
    mounts = [{{fixture, s}, Keyword.merge([board: n, ceiling: 5_000, debounce: 0], overrides)}]
    {:ok, view, _html} = Host.visit(context, mounts)
    Host.settle(view)
    %{view: view, surface: s, instance: "#{s}-grid", n: n}
  end

  # An interaction move: a pick on item `id`.
  def interaction(board, id) do
    payload = %{
      "mw" =>
        JSON.encode!(%{
          "instance" => board.instance,
          "name" => "pick",
          "identity" => %{"id" => id}
        })
    }

    measured(board, fn -> render_hook(board.view, "mw-event", payload) end)
  end

  # A data move: the board's push increment setting `changes` (`%{id => v}`), sent to its
  # source manager under the board's subscription, numbered after the last it holds.
  def data(board, changes) do
    {manager, ref, seq} = subscription(board)
    increment = Macaw.Live.Test.Board.increment(board.n, changes)
    message = Macaw.Data.Source.Push.increment_message(ref, seq + 1, increment)
    measured(board, fn -> send(manager, message) end)
  end

  # A data move that replaces the board with `n` items of ids `ids` (spec/07 §4): a
  # snapshot pushed under its subscription, positioned after what it holds.
  def snapshot(board, changes, ids) do
    {manager, ref, seq} = subscription(board)

    %Macaw.Live.Test.Board{delivery: delivery} =
      Macaw.Live.Test.Board.new(board.n, changes, ids: ids)

    delivery = %{delivery | served: %{delivery.served | position: seq + 1}}
    message = Macaw.Data.Source.Push.snapshot_message(ref, delivery)
    measured(board, fn -> send(manager, message) end)
  end

  # The board's source manager, its subscription and the position its holding is at.
  defp subscription(board) do
    [{manager, info}] = Host.managers(board.view, "board")
    {manager, info.ref, info.position}
  end

  # The board's manager, whose drain a data move costs (spec/07 §0: every process the
  # change touches).
  defp manager(view) do
    case Host.managers(view, "board") do
      [{manager, _info}] -> manager
      [] -> nil
    end
  end

  # A counting surface of `n` cells mounted (spec/07 §2, §6), connected and settled.
  def counting(context, n) do
    s = "c#{System.unique_integer([:positive])}"
    {:ok, view, _html} = Host.visit(context, [{{:counting, s}, [cells: n]}])
    Host.settle(view)
    %{view: view, surface: s, n: n}
  end

  # An event affecting one cell of a counting surface: the page's work from its arrival to
  # its reply, which carries the cell's update, and the diff it sent.
  def event(surface, label) do
    value = %{"label" => label}

    mw =
      JSON.encode!(%{
        "instance" => "#{surface.surface}-picker",
        "name" => "pick",
        "value" => value
      })

    view = surface.view
    {:reductions, a} = Process.info(view.pid, :reductions)

    {diffs, _} =
      Diffs.during(view, fn ->
        render_hook(view, "mw-event", %{"mw" => mw})
        {:reductions, b} = Process.info(view.pid, :reductions)
        send(self(), {:spent, b - a})
        Host.settle(view)
      end)

    spent = receive do: ({:spent, n} -> n)

    %{
      reductions: %{page: spent},
      bytes: diffs |> Enum.map(&byte_size(JSON.encode!(&1))) |> Enum.sum(),
      components: length(Diffs.components(diffs))
    }
  end

  # One move's work per process, the diffs it sent, their bytes JSON-encoded as the socket
  # carries them, uncompressed, and the keyed entries they carry (spec/07 §0).
  defp measured(board, move) do
    view = board.view
    cell = Host.cell_pid(view, board.instance)
    manager = manager(view)
    turned0 = Host.page(view).turned
    {page0, cell0, manager0} = {reductions(view.pid), reductions(cell), reductions(manager)}

    {diffs, _} =
      Diffs.during(view, fn ->
        move.()
        Host.settle(view)
      end)

    {page1, cell1, manager1} = {reductions(view.pid), reductions(cell), reductions(manager)}
    held = Host.cell(view, board.instance)
    turn = Host.page(view).turned - turned0
    managed = manager1 - manager0

    %{
      reductions: %{page: page1 - page0, cell: cell1 - cell0, turn: turn, manager: managed},
      total: page1 - page0 + (cell1 - cell0) + turn + managed,
      bytes: diffs |> Enum.map(&byte_size(JSON.encode!(&1))) |> Enum.sum(),
      entries: diffs |> Enum.map(&entries/1) |> Enum.sum(),
      flat: %{value: :erts_debug.flat_size({:value, held.assigns})}
    }
  end

  defp reductions(nil), do: 0
  defp reductions(pid), do: pid |> Process.info(:reductions) |> elem(1)

  # The entries a keyed comprehension's diff sends the content of, wherever it is nested:
  # an entry that only moved is sent as its old index, an integer, and is not counted.
  def entries(%{k: keyed}) when is_map(keyed),
    do: Enum.count(keyed, fn {key, entry} -> is_integer(key) and is_map(entry) end)

  def entries(%{} = diff), do: diff |> Map.values() |> Enum.map(&entries/1) |> Enum.sum()
  def entries(_leaf), do: 0

  # The 1,000-row table mounted (spec/07 §10): the `big_table` fixture over `plain`, its
  # cell tall enough for 1,000 rows at the live table's 32 px a row (macaw#440), so a sort
  # re-renders every row, connected and settled.
  def table(context) do
    s = "t#{System.unique_integer([:positive])}"
    mounts = [{{:big_table, s}, [ceiling: 5_000, row_height: 40_000, debounce: 0]}]
    {:ok, view, _html} = Host.visit(context, mounts)
    Host.settle(view)
    %{view: view, surface: s, instance: "#{s}-table"}
  end

  # A live sort of the table: a click on the sort button of the column its state doesn't
  # sort by. Placed keyed (spec/01 §3.2), it moves every row and draws none again. Measured
  # as `wire/2` measures a move.
  def sort(table) do
    held = Host.page(table.view).surfaces[table.surface]
    by = if Macaw.State.values(held.state)["sort"] == "v", do: "host", else: "v"

    wire(table, fn ->
      render_click(element(table.view, "##{table.instance} button[value=#{by}]"))
    end)
  end

  # A live change of every row of the table (spec/07 §10): a snapshot of 1,000 rows, each
  # at time `at`, which a caller moves from the time the rows were last sent with, so every
  # row is drawn and sent again. Measured as `wire/2` measures a move.
  def rewrite(table, %DateTime{} = at) do
    rows = Macaw.Live.Test.Rows.rows(1_000, at)
    [{manager, info}] = Host.managers(table.view, "plain")
    {:ok, delivery} = Macaw.Live.Test.Rows.delivery(rows, position: info.position + 1)

    wire(table, fn ->
      send(manager, Macaw.Data.Source.Push.snapshot_message(info.ref, delivery))
    end)
  end

  # A move of the table and what it sent: the diffs, the page's reductions, and each
  # library's encode of the diffs (`encode_to_iodata!/1`, as Phoenix's serializer calls
  # it) counted in a process of its own: `Phoenix.json_library/0`'s and Jason's.
  defp wire(table, move) do
    page0 = reductions(table.view.pid)

    {diffs, _} =
      Diffs.during(table.view, fn ->
        move.()
        Host.settle(table.view)
      end)

    page = reductions(table.view.pid) - page0

    encode = fn library ->
      {reductions, _iodata} =
        Macaw.Live.Test.Work.reductions(fn ->
          Enum.map(diffs, &library.encode_to_iodata!/1)
        end)

      reductions
    end

    %{
      reductions: %{
        page: page,
        encode: encode.(Phoenix.json_library()),
        encode_jason: encode.(Jason)
      },
      bytes:
        diffs
        |> Enum.map(&IO.iodata_length(Phoenix.json_library().encode_to_iodata!(&1)))
        |> Enum.sum(),
      diffs: diffs
    }
  end

  # A snapshot of `rows` pushed to the table's source, `plain`, under its manager's
  # subscription and positioned after what it holds, as the source would send one: the
  # diffs the page sent, their bytes, and the page's and the manager's reductions.
  def push_rows(table, rows) do
    [{manager, info}] = Host.managers(table.view, "plain")
    {:ok, delivery} = Macaw.Live.Test.Rows.delivery(rows, position: info.position + 1)
    page0 = reductions(table.view.pid)

    {diffs, _} =
      Diffs.during(table.view, fn ->
        send(manager, Macaw.Data.Source.Push.snapshot_message(info.ref, delivery))
        Host.settle(table.view)
      end)

    %{
      reductions: %{page: reductions(table.view.pid) - page0},
      bytes: Diffs.bytes(diffs),
      diffs: diffs
    }
  end

  # The 1,000 rows the placement moves are measured on, and the same with one row's time
  # changed: a column the table doesn't sort by, so the row keeps its place.
  def thousand, do: Macaw.Live.Test.Rows.rows(1_000)

  def one_changed(rows), do: List.update_at(rows, 499, &%{&1 | "t" => ~U[2020-01-01 00:00:00Z]})

  # One row of the 1,000-row table changed, placed `form` (spec/01 §3.2): `:keyed`, the
  # table's keyed render as its proof answers it, or `:whole`, the same render flattened
  # to one binary, as a safe value is placed. The table is placed the 1,000 rows first,
  # then the change is measured: its render (the proof's work, counted in a process of its
  # own), the page's diff of the component's update, and the diff's encode under the
  # host's JSON library; and the bytes it sent.
  def placement(table, form) do
    rows = thousand()
    _first = place(table, rows, form)
    place(table, one_changed(rows), form)
  end

  defp place(table, rows, form) do
    page = Host.page(table.view)
    surface = page.surfaces[table.surface]
    held = surface.cells["table"]
    {:ok, delivery} = Macaw.Live.Test.Rows.delivery(rows, [])
    assigns = %{held.assigns | deliveries: %{held.assigns.deliveries | "rows" => delivery}}

    {render, placed} =
      Macaw.Live.Test.Work.reductions(fn ->
        as_placed(form, Macaw.Live.Proof.render(held.module, held.kind, assigns))
      end)

    # Past any sequence the page sends while this measures.
    seq = held.seq + 1_000_000 + System.unique_integer([:positive, :monotonic])
    update = %{Macaw.Live.Page.Panes.init(page, surface, held) | seq: seq, placed: placed}

    # The page's work alone, never a collection its heap's history puts in the window
    # (macaw_live#115): its heap holds the move, which allocates under 4,000,000 words.
    {page, diffs} =
      Host.uncollected(table.view, @placement_heap, fn ->
        page0 = reductions(table.view.pid)

        {diffs, _} =
          Diffs.during(table.view, fn ->
            Host.ask(table.view, fn _socket ->
              Phoenix.LiveView.send_update(Macaw.Live.CellComponent,
                id: table.instance,
                update: update
              )
            end)

            Host.ask(table.view, fn _socket -> :ok end)
          end)

        {reductions(table.view.pid) - page0, diffs}
      end)

    library = Phoenix.json_library()

    {encode, _iodata} =
      Macaw.Live.Test.Work.reductions(fn -> Enum.map(diffs, &library.encode_to_iodata!/1) end)

    %{
      reductions: %{render: render, page: page, encode: encode},
      total: render + page + encode,
      bytes: Diffs.bytes(diffs),
      diffs: diffs
    }
  end

  defp as_placed(:keyed, placed), do: placed

  defp as_placed(:whole, placed),
    do: {:safe, placed |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()}

  # A two-column table of `rows` numbers delivered, as a source's packed columns.
  def table_delivery(rows) do
    {:ok, table} =
      Macaw.Data.Table.new([
        {"id", :number, Enum.to_list(1..rows)},
        {"v", :number, Enum.map(1..rows, &(&1 * 0.5))}
      ])

    {:ok, delivery} = Macaw.Data.Delivery.new(table, types: %{"id" => :number, "v" => :number})
    delivery
  end

  # What a batch carrying `delivery` copies into a cell, in words (spec/07 §5).
  def batch_words(delivery) do
    batch = %{deliveries: %{"cells" => delivery}, bound: %{}, size: nil, assigns: %{}}
    :erts_debug.flat_size({:macaw_live, :batch, 2, batch})
  end

  # How many chunks a table of the board of `n` items is laid in, and the words one chunk's
  # reference costs in a copy: `{chunks, words}`.
  def board_chunks(n) do
    %Macaw.Live.Test.Board{delivery: delivery} = Macaw.Live.Test.Board.new(n)
    chunks = Macaw.Data.Table.chunks(delivery.rows)
    {length(chunks), :erts_debug.flat_size(hd(chunks))}
  end

  # How many chunks the two-column table of `rows` is laid in, and one chunk's words.
  def table_chunks(rows) do
    chunks = Macaw.Data.Table.chunks(table_delivery(rows).rows)
    {length(chunks), :erts_debug.flat_size(hd(chunks))}
  end

  # What a turn hands back for the board of `n` items: the fetched answer, in words.
  def turn_words(n) do
    {:ok, validated} =
      Macaw.Surface.validate(
        Fixtures.surface(:grid),
        Fixtures.registry(),
        Fixtures.board_sources(n)
      )

    {:ok, state} = Macaw.State.new(validated)

    fetched =
      Macaw.Surface.fetch(validated,
        sources: Fixtures.board_sources(n),
        ceiling: 60_000,
        now: Fixtures.now(),
        state: state
      )

    :erts_debug.flat_size(fetched)
  end

  # A pooled surface of `readers` contained readers of the board of `rows` rows (spec/03 §5),
  # mounted, connected and settled, and what its delivery costs each process it reaches
  # (spec/07 §5): the page's words (`:erts_debug.size/1`, which counts a term held twice
  # once) and each cell's, and the referenced binaries of more than 64 bytes each holds,
  # `{address, bytes}`, read after a collection so none is garbage.
  def pooled(context, readers, rows) do
    s = "p#{System.unique_integer([:positive])}"
    mounts = [{{:pooled, s}, [board: rows, readers: readers, ceiling: 60_000, debounce: 0]}]
    {:ok, view, _html} = Host.visit(context, mounts)
    Host.settle(view)
    cells = for i <- 1..readers, do: Host.cell_pid(view, "#{s}-r#{i}")
    page = Host.ask(view, &:erts_debug.size(Macaw.Live.Page.get(&1)))

    held = Enum.map(cells, &Map.fetch!(:sys.get_state(&1, :infinity).held.deliveries, "cells"))

    %{
      page: page,
      cells: Enum.map(cells, &:erts_debug.flat_size(:sys.get_state(&1, :infinity))),
      binaries: %{page: binaries(view.pid), cells: Enum.map(cells, &binaries/1)},
      held: held,
      chunks: chunk_binaries(hd(held))
    }
  end

  # The binaries the manager's published chunks are, as a reader of its table holds them:
  # those a process reading the window references and didn't before (spec/03 §2.2).
  def chunk_binaries(%Macaw.Live.Manager.Read{} = read) do
    me = self()

    {:ok, pid} =
      Task.start_link(fn ->
        before = binaries(self())
        {:ok, delivery} = Macaw.Live.Manager.Read.resolve(read)
        send(me, {:chunks, self(), binaries(self()) -- before})
        # Holding the delivery until the measure is taken.
        receive do: (:stop -> delivery)
      end)

    receive do
      {:chunks, ^pid, chunks} ->
        send(pid, :stop)
        chunks
    end
  end

  def binaries(pid) do
    true = :erlang.garbage_collect(pid)
    {:binary, list} = Process.info(pid, :binary)
    for({address, bytes, _refs} <- list, bytes > 64, do: {address, bytes}) |> Enum.uniq()
  end

  # The words one table of the board of `rows` rows costs in a copy beyond a 500-row one's:
  # its extra chunks' references.
  def extra_chunks(rows) do
    words = &:erts_debug.flat_size(Macaw.Live.Test.Board.new(&1).delivery.rows)
    words.(rows) - words.(500)
  end

  # A contained value crossing from its cell to the page (spec/07 §5): the cell's answer
  # for the grid of `board`, its words and the reductions its send costs the cell, the
  # send counted in a process of its own (`Macaw.Live.Test.Work.reductions/2`).
  def crossing(board) do
    held = Host.cell(board.view, board.instance)
    message = {:macaw_live, :proved, board.instance, 1, {:value, held.assigns}}
    sink = spawn(fn -> receive do: (:stop -> :ok) end)

    {reductions, :sent} =
      Macaw.Live.Test.Work.reductions(fn ->
        send(sink, message)
        :sent
      end)

    send(sink, :stop)
    %{words: :erts_debug.flat_size(message), reductions: reductions}
  end
end
