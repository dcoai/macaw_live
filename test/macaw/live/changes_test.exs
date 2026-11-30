defmodule Macaw.Live.ChangesTest do
  # A visitor's changes to a source's rows, live (spec/01 §5.4, spec/03 §2.5; macaw spec/13
  # §3, #94): the add form's `"mw-submit"` through `Macaw.State.submit/4`, the remove
  # control's and the reset's `"mw-event"`, the overlays the visit holds, and the managed
  # reads made through them. Every wait is on a message or a round trip, never a sleep.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Data.{Delivery, Table}
  alias Macaw.Data.Source.Request
  alias Macaw.Live.Manager.Reader
  alias Macaw.Live.Test.{Fixtures, Rows, Work}
  alias Macaw.Live.Visit
  alias Macaw.Overlay
  alias Macaw.Overlay.Policy

  setup :start_live

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  # The changes fixture, mounted as `s` with the host's policy `policy` (`write:`, `held:`),
  # and settled: its add form drawn, and the page joined to its visit, which holds the
  # visitor's changes.
  defp changes(context, s, policy \\ [write: true], env \\ []) do
    {:ok, view, html} = visit(context, [{{:changes, s}, [overlays: policy] ++ env}])
    joined(view, s)
    {:ok, view, html}
  end

  defp joined(view, s) do
    assert has_element?(view, "##{s}-add form.mw-add")
    settle(view)
    assert %{pid: visit} = page(view).scopes.visit
    assert is_pid(visit)
    :ok
  end

  # The visit's publication of a change the page forwarded landed: the page's own state,
  # read by `:sys.get_state/2` (no call of the runtime's), holds an overlay of `size`
  # changes, since the visit's message and the test's are two senders' and not ordered
  # (macaw_live#40); then the page settled, its readers read again through it.
  defp synced(view, s, size) do
    %{socket: socket} = :sys.get_state(view.pid, :infinity)
    overlay = Macaw.Live.Page.get(socket).surfaces[s].state.overlays["services"]

    if Overlay.size(overlay) == size do
      settle(view)
    else
      :erlang.yield()
      synced(view, s, size)
    end
  end

  # The add form submitted as a browser does: its own fields, the payload its hidden `mw`
  # carries among them, and the row typed in.
  defp add(view, s, row) do
    view |> element("##{s}-add form.mw-add") |> render_submit(%{"mw-row" => row})
    :ok
  end

  defp remove(view, s, host) do
    view |> element("##{s}-services button[aria-label='Remove #{host}']") |> render_click()
    :ok
  end

  defp state(view, s), do: page(view).surfaces[s].state
  defp overlay(view, s), do: state(view, s).overlays["services"]

  # The hosts the visitor's table shows, in its order.
  defp hosts(view, s) do
    view
    |> element("##{s}-services")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("td.mw-remove button")
    |> LazyHTML.attribute("aria-label")
    |> Enum.map(&String.replace_prefix(&1, "Remove ", ""))
  end

  defp seqs(view, s), do: Map.new(page(view).surfaces[s].cells, fn {n, c} -> {n, c.seq} end)

  # The visit's overlay of the services, as it holds it.
  defp held(view) do
    {:ok, info} = Visit.info(page(view).scopes.visit.pid)
    info.values[{:overlay, "services"}]
  end

  # live-proc-changes-visitor
  @tag verifies: ["spec/01-processes.md#live-proc-changes-visitor"]
  test "live, a row added through the add form and one removed through its control show in that visitor's table alone, the changers rendered again and no other cell; another visitor's page over the same manager shows the source's rows, which its manager holds unchanged; the changes survive a live navigation within the visit and end with it",
       context do
    # Its body is a function of its own: a fun in a test this long names an atom too long.
    visitor(context)
  end

  defp visitor(context) do
    s = unique("v")
    {:ok, a, _html} = changes(context, s)
    {:ok, b, _html} = changes(context, s)
    assert hosts(a, s) == ["b", "c", "a"]
    before = seqs(a, s)

    # Added through the form as a browser submits it: the visit applies it, and its
    # publication renders the table, read through the overlay, and the form.
    :ok = add(a, s, %{"host" => "z", "v" => "9"})
    synced(a, s, 1)
    assert hosts(a, s) == ["b", "c", "a", "z"]
    assert Overlay.size(held(a)) == 1

    added = seqs(a, s)
    assert added["services"] > before["services"]
    assert added["other"] == before["other"]

    # Removed through the row's own control, a `"mw-event"`.
    :ok = remove(a, s, "c")
    synced(a, s, 2)
    assert hosts(a, s) == ["b", "a", "z"]
    assert seqs(a, s)["other"] == before["other"]

    # The other visitor's page reads the same manager and shows the source's rows, which
    # the manager holds as the source gave them: nothing was written to it.
    settle(b)
    assert hosts(b, s) == ["b", "c", "a"]
    assert Overlay.empty?(overlay(b, s))
    assert Map.keys(page(a).sources) == Map.keys(page(b).sources)
    [key] = Map.keys(page(a).sources)

    assert {:live, %Delivery{} = held} =
             Reader.read(context.live, key, Request.new!(now: Fixtures.now()), nil)

    assert held |> Delivery.rows!() |> Enum.map(& &1["host"]) |> Enum.sort() == ["a", "b", "c"]

    navigated(context)
  end

  # A visit of two pages: the changes made on the first are the visit's, read on the next
  # page after a live navigation, and gone with the visit's transport.
  defp navigated(context) do
    one = unique("n")
    two = unique("n")
    policy = [overlays: [write: true]]

    pages = %{
      1 => session(context, [{{:changes, one}, policy}])["mounts"],
      2 => session(context, [{{:changes, two}, policy}])["mounts"]
    }

    {:ok, parent, _html} = visit_with(%{"live" => context.live, "pages" => pages}, "/visit")
    first = shown(parent, 1)
    joined(first, one)
    :ok = add(first, one, %{"host" => "y", "v" => "4"})
    synced(first, one, 1)
    assert hosts(first, one) == ["b", "c", "a", "y"]

    transport = ask(first, & &1.transport_pid)
    visit = Visit.whereis(context.live, transport)
    send(parent.pid, {:navigate, 2})
    next = shown(parent, 2)
    settle(next)
    assert Visit.whereis(context.live, transport) == visit
    assert hosts(next, two) == ["b", "c", "a", "y"]

    ended = watch(visit)
    {_ref, _topic, proxy} = parent.proxy
    Process.unlink(proxy)
    Process.exit(proxy, {:shutdown, :closed})
    await({:DOWN, ^ended, :process, _pid, :normal})
  end

  defp shown(parent, n) do
    _html = render(parent)
    find_live_child(parent, "page-#{n}")
  end

  # live-proc-changes-refused
  @tag verifies: ["spec/01-processes.md#live-proc-changes-refused"]
  test "live, a refused row shows its faults at their fields, macaw's words and the host rule's text, the entered text kept, the visit holding no change and the table not rendered again; the next row taken clears them",
       context do
    refused(context)
  end

  defp refused(context) do
    s = unique("r")
    {:ok, view, _html} = changes(context, s)
    before = seqs(view, s)

    # macaw's own checks, every field at once: no identity, and a v that is no number.
    :ok = add(view, s, %{"host" => "", "v" => "lots"})
    form = view |> element("##{s}-add") |> render()
    assert form =~ "host is required"
    assert form =~ "v must be a number"
    assert form =~ ~s(aria-invalid="true")
    assert form =~ ~s(role="alert")
    assert form =~ ~s(value="lots")

    # The host's rule, its text as it is, at its field.
    :ok = add(view, s, %{"host" => "q", "v" => "-3"})
    form = view |> element("##{s}-add") |> render()
    assert form =~ "can&#39;t be negative"
    refute form =~ "host is required"
    assert form =~ ~s(value="q")
    assert form =~ ~s(value="-3")

    # Nothing reached the visit, and only the form rendered.
    settle(view)
    assert Overlay.empty?(overlay(view, s))
    assert Overlay.empty?(held(view))
    assert hosts(view, s) == ["b", "c", "a"]
    assert seqs(view, s)["services"] == before["services"]
    assert seqs(view, s)["other"] == before["other"]
    assert seqs(view, s)["add"] > before["add"]

    # A row taken clears the form's feedback.
    :ok = add(view, s, %{"host" => "q", "v" => "3"})
    synced(view, s, 1)
    form = view |> element("##{s}-add") |> render()
    refute form =~ "can&#39;t be negative"
    refute form =~ ~s(aria-invalid="true")
    assert hosts(view, s) == ["b", "c", "a", "q"]
  end

  # live-proc-changes-reset
  @tag verifies: ["spec/01-processes.md#live-proc-changes-reset"]
  test "live, after rows added and removed, the reset control's reset: all restores the source's rows in the table and leaves the visit holding no change",
       context do
    reset(context)
  end

  defp reset(context) do
    s = unique("x")
    {:ok, view, _html} = changes(context, s)
    :ok = add(view, s, %{"host" => "z", "v" => "9"})
    synced(view, s, 1)
    :ok = remove(view, s, "a")
    synced(view, s, 2)
    assert hosts(view, s) == ["b", "c", "z"]

    view |> element("##{s}-start_over button.mw-reset") |> render_click()
    synced(view, s, 0)
    assert hosts(view, s) == ["b", "c", "a"]
    assert Overlay.empty?(held(view))
  end

  # live-proc-budget-submit
  @tag verifies: ["spec/01-processes.md#live-proc-budget-submit"]
  test "mw-submit is spent from the event budget: past it a row is dropped, never judged or added, and counted among the dropped",
       context do
    budget(context)
  end

  defp budget(context) do
    s = unique("b")
    {:ok, view, _html} = changes(context, s, [write: true], event_budget: [burst: 2])

    for host <- ~w(p q r), do: :ok = add(view, s, %{"host" => host, "v" => "1"})
    synced(view, s, 2)
    assert hosts(view, s) == ["b", "c", "a", "p", "q"]
    assert %{dropped: 1, limited: true} = ask(view, &Macaw.Live.info(&1).budget)
  end

  # The services' schema and description, and a policy writing them, as the host gives it.
  defp described do
    {:ok, description} = Rows.describe(%Rows{}, nil)
    description
  end

  defp change(edits) do
    {:ok, policy} = Policy.new(rules: &Fixtures.rules/1, write: true)
    {:ok, overlay} = Overlay.new("services", described().schema)

    overlay =
      Enum.reduce(edits, overlay, fn
        {:add, row}, o -> elem(Overlay.add(o, row, policy), 1)
        {:remove, host}, o -> elem(Overlay.remove(o, host, policy), 1)
      end)

    %{overlay: overlay, filters: policy.filters, description: described()}
  end

  defp read_hosts({_status, %Delivery{} = delivery}),
    do: delivery |> Delivery.rows!() |> Enum.map(& &1["host"])

  defp managers(live), do: Macaw.Live.Supervisor.child(live, :managers)

  # live-data-overlay-rule
  @tag verifies: ["spec/03-live-data.md#live-data-overlay-rule"]
  test "a managed reader of a source its visitor changed reads its window through the overlay, the removed rows retracted and the added appended, ordered and cut to the budget with the source's, the window asked as many more rows as were removed; the read carries the overlay, so what draws its cell resolves the same rows; an unchanged source is read as it always is",
       context do
    rule(context)
  end

  defp rule(context) do
    assert Code.ensure_loaded?(Reader) and function_exported?(Reader, :read, 4)
    s = unique("o")
    {:ok, view, _html} = changes(context, s)
    [key] = Map.keys(page(view).sources)
    live = context.live
    request = Request.new!(now: Fixtures.now(), order: [{"v", :desc}], budget: 2)

    # Unchanged, the budget's first rows in the order, as macaw_data's table read reads them.
    plain = Macaw.Data.Manager.Reader.read(managers(live), key, request)
    assert read_hosts(plain) == ["c", "a"]
    assert Reader.read(live, key, request, nil) == plain

    # c removed and z added: the window is asked three rows so a budget of two still holds
    # two once c is retracted, and z sorts among the source's.
    change = change(add: %{"host" => "z", "v" => 2.5}, remove: "c")
    assert {:live, %Delivery{} = overlaid} = Reader.read(live, key, request, change)
    assert read_hosts({:live, overlaid}) == ["z", "a"]
    whole = %{request | budget: nil}
    assert read_hosts(Reader.read(live, key, whole, change)) == ["z", "a", "b"]

    # A table the overlay can't take draws the reader invalid.
    {:ok, bad} =
      Overlay.new("services", Macaw.Data.Schema.new!(%{"host" => %{type: :text, identity: true}}))

    {:ok, policy} = Policy.new(rules: &Fixtures.rules/1, write: true)
    {:ok, bad} = Overlay.add(bad, %{"host" => "w"}, policy)

    assert {{:invalid, [{[:overlay], {:columns, _expected, _given}}]}, nil} =
             Reader.read(live, key, request, %{change | overlay: bad})

    # The read carries its overlay, and resolves to the rows it was read with.
    read = Macaw.Live.Manager.Read.of(live, key, request, false, :live, overlaid, change)
    assert read.overlay == change
    assert {:ok, resolved} = Macaw.Live.Manager.Read.resolve(read)
    assert read_hosts({:live, resolved}) == ["z", "a"]

    # On the page, the table's read is made through the visitor's overlay.
    :ok = remove(view, s, "c")
    synced(view, s, 1)
    reads = for {_name, {_status, %Macaw.Live.Manager.Read{} = r}} <- page(view).reads, do: r
    assert [%{overlay: %{overlay: held}}] = reads
    assert Overlay.size(held) == 1
  end

  # Measured 2026-11-23, counted (`Macaw.Live.Test.Work.reductions/1`): the plain read of a
  # 100,000-row window, finished once and read from the manager's table, cost 214
  # reductions, and through an overlay of two removed rows and one added 28,192, so the
  # overlay's work is 27,978, 0.28 a row; folding the window's identity column, 1,000,335.
  # live-data-overlay-cost
  @tag verifies: ["spec/03-live-data.md#live-data-overlay-cost"]
  test "reading a 100,000-row managed window through an overlay costs over the plain read under a twentieth of decoding its identity column and under half a reduction a row; every chunk the read holds is the manager's or the overlay's",
       context do
    cost(context)
  end

  defp cost(context) do
    assert Code.ensure_loaded?(Reader) and function_exported?(Reader, :read, 4)
    {:ok, rows} = Agent.start_link(fn -> Rows.rows(100_000) end)
    s = unique("c")
    {:ok, view, _html} = changes(context, s, [write: true], services: rows)
    [key] = Map.keys(page(view).sources)
    live = context.live
    request = Request.new!(now: Fixtures.now())
    change = change(add: %{"host" => "z", "v" => 2.5}, remove: "h77777", remove: "h54321")

    {plain, {:live, %Delivery{rows: %Table{} = table}}} =
      Work.reductions(fn -> Macaw.Data.Manager.Reader.read(managers(live), key, request) end)

    {through, {:live, %Delivery{rows: %Table{} = overlaid}}} =
      Work.reductions(fn -> Reader.read(live, key, request, change) end)

    {decode, _count} =
      Work.reductions(fn -> Table.fold_column(table, "host", 0, fn _v, n -> n + 1 end) end)

    assert Table.size(table) == 100_000
    assert Table.size(overlaid) == 100_000 - 2 + 1
    extra = through - plain
    assert extra * 20 < decode, "the overlay cost #{extra} reductions, decoding #{decode}"
    assert extra / 100_000 < 0.5, "the overlay cost #{extra / 100_000} reductions a row"

    held =
      for {chunk, _first, _count} <-
            Table.chunks(table) ++
              Enum.flat_map(change.overlay.added, fn {_k, t} -> Table.chunks(t) end),
          into: MapSet.new(),
          do: chunk

    for {chunk, _first, _count} <- Table.chunks(overlaid), do: assert(MapSet.member?(held, chunk))
  end
end
