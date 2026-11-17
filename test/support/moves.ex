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
  #   * a data move: a delivery of the board with three rows changed arrives at the page,
  #     which renders the grid with it, as a pulse does once its fetch or push has answered
  #     (the push increment that carries it is dco-tek/macaw/macaw_live#3's).

  import Phoenix.LiveViewTest

  alias Macaw.Live.Test.{Diffs, Fixtures, Host}

  # The board mounted: `fixture` (`:grid` or `:grid_counting`) of `n` items, connected and
  # settled, in the test's context (`%{live:, clock:}`).
  def mount(context, fixture, n, overrides \\ []) do
    s = "m#{System.unique_integer([:positive])}"
    mounts = [{{fixture, s}, Keyword.merge([board: n, ceiling: 5_000], overrides)}]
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

  # A data move: the board delivered with `changes` (`%{id => v}`), its items `ids`.
  def data(board, changes, opts \\ []) do
    %Macaw.Live.Test.Board{delivery: delivery} = Macaw.Live.Test.Board.new(board.n, changes, opts)
    entry = %{deliveries: %{"cells" => delivery}, drawn: :live}

    measured(board, fn ->
      :ok =
        Host.run(board.view, fn socket ->
          {:ok, Macaw.Live.Page.rendered(socket, board.surface, ["grid"], %{"grid" => entry})}
        end)
    end)
  end

  # One move's work per process, the diffs it sent, their bytes JSON-encoded as the socket
  # carries them, uncompressed, and the keyed entries they carry (spec/07 §0).
  defp measured(board, move) do
    view = board.view
    cell = Host.cell_pid(view, board.instance)
    {page0, cell0} = {reductions(view.pid), reductions(cell)}

    {diffs, _} =
      Diffs.during(view, fn ->
        move.()
        Host.settle(view)
      end)

    {page1, cell1} = {reductions(view.pid), reductions(cell)}
    held = Host.cell(view, board.instance)

    %{
      reductions: %{page: page1 - page0, cell: cell1 - cell0},
      total: page1 - page0 + (cell1 - cell0),
      bytes: diffs |> Enum.map(&byte_size(JSON.encode!(&1))) |> Enum.sum(),
      entries: diffs |> Enum.map(&entries/1) |> Enum.sum(),
      flat: %{value: :erts_debug.flat_size({:value, held.assigns})}
    }
  end

  defp reductions(pid), do: pid |> Process.info(:reductions) |> elem(1)

  # The entries a keyed comprehension's diff sends the content of, wherever it is nested:
  # an entry that only moved is sent as its old index, an integer, and is not counted.
  def entries(%{k: keyed}) when is_map(keyed),
    do: Enum.count(keyed, fn {key, entry} -> is_integer(key) and is_map(entry) end)

  def entries(%{} = diff), do: diff |> Map.values() |> Enum.map(&entries/1) |> Enum.sum()
  def entries(_leaf), do: 0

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
end
