defmodule Macaw.Live.Page.Panes do
  @moduledoc false
  # A page's containers and their panes (spec/01 §8, macaw spec/05 §5): panes compute
  # eagerly and render lazily.
  #
  #   * **Every pane is mounted.** `Macaw.Live.mount_page/3` mounts every surface
  #     `Macaw.Page.surfaces/1` answers in this process, panes among them, in page order,
  #     so a container's surface is held before its panes. A pane its container doesn't
  #     show is mounted closed (`Macaw.Live.Page.Mount.closed/5`): its state is held, it
  #     takes and publishes its exports and its derived sources run, but it has no cells,
  #     so no readers, no components and no contained processes.
  #   * **Opening one is a view change.** A pulse on a surface holding containers
  #     (`Macaw.Live.Pulse.event/4`) reconciles first: each pane whose container now shows
  #     it is built as a surface's mount builds it (its cells fetched, proved and their
  #     contained processes started), each one it no longer shows has its cells stopped and
  #     its readers left, its state kept. Then the container's cell renders with the panes
  #     it shows, so their cells render then.
  #   * **How a pane reaches the client.** A container's cell is handed each shown pane's
  #     markup as a marker, `<!--mw-pane:<surface>-->` (`markers/2`), and its component's
  #     update carries each shown pane's entry, its chrome and its cells as
  #     `Macaw.Live.Mounted` holds a surface's (`of/3`). `Macaw.Live.CellComponent` renders
  #     the container's markup with each marker replaced by the pane rendered as a mounted
  #     surface is, one `Macaw.Live.CellComponent` per cell, so a pane's cell changes by its
  #     own update as any cell does.
  #
  # A surface `Macaw.Live.mount/3` mounts alone holds no panes: its containers are handed
  # none and each draws its one empty pane (macaw spec/05 §5.2).

  alias Macaw.Data.Clock
  alias Macaw.Live.Page
  alias Macaw.Live.Page.{Contained, Mount}

  @marker ~r/<!--mw-pane:([a-z][a-z0-9_]*)-->/

  @doc false
  # Each surface's containers, `%{surface => %{cell => [{pane, pane_surface}]}}`, from a
  # validated page's surfaces (`Macaw.Page.surfaces/1`), each container's panes in order.
  @spec containers([Macaw.Page.Validated.entry()]) :: %{
          String.t() => %{String.t() => [{String.t(), String.t()}]}
        }
  def containers(entries) do
    Enum.reduce(entries, %{}, fn
      %{surface: surface, container: %{surface: on, cell: cell, pane: pane}}, acc ->
        Map.update(acc, on, %{cell => [{pane, surface}]}, fn cells ->
          Map.update(cells, cell, [{pane, surface}], &(&1 ++ [{pane, surface}]))
        end)

      _region, acc ->
        acc
    end)
  end

  @doc false
  # The marker a container's cell is handed for a shown pane, and the one regex reading it.
  @spec marker(String.t()) :: Phoenix.HTML.safe()
  def marker(surface), do: {:safe, "<!--mw-pane:" <> surface <> "-->"}

  @doc false
  @spec marker_regex() :: Regex.t()
  def marker_regex, do: @marker

  @doc false
  # The panes a held surface's container cell shows now, `[{pane, pane_surface}]` in pane
  # order: what `Macaw.Container.shown/3` answers at the surface's state and mode.
  @spec shown(map(), String.t()) :: [{String.t(), String.t()}]
  def shown(held, cell) do
    case Map.fetch(held.containers, cell) do
      {:ok, panes} ->
        mode = held.env[:mode] || :socketless

        case Macaw.Container.shown(held.validated, cell, state: held.state, mode: mode) do
          {:ok, names} -> Enum.filter(panes, fn {pane, _surface} -> pane in names end)
          {:error, _faults} -> []
        end

      :error ->
        []
    end
  end

  @doc false
  # What `Macaw.Surface.cell/4` is handed for a held surface's cell: `panes:` with a marker
  # for each pane it shows, for a container cell of a page's surface; nothing otherwise.
  @spec markers(map(), String.t()) :: keyword()
  def markers(held, cell) do
    case shown(held, cell) do
      [] ->
        []

      panes ->
        [panes: %{cell => Map.new(panes, fn {pane, surface} -> {pane, marker(surface)} end)}]
    end
  end

  @doc false
  # Whether a pane's surface should be open: its container's surface held here and open,
  # and the container showing it. A surface that is no pane is open.
  @spec open?(Page.t(), map(), String.t()) :: boolean()
  def open?(page, parents, surface) do
    case Map.fetch(parents, surface) do
      :error ->
        true

      {:ok, {on, cell}} ->
        case Map.fetch(page.surfaces, on) do
          {:ok, held} ->
            open?(page, parents, on) and Enum.any?(shown(held, cell), &(elem(&1, 1) == surface))

          :error ->
            false
        end
    end
  end

  @doc false
  # Each pane's container, `%{pane_surface => {surface, cell}}`, from `containers/1`'s map.
  @spec parents(map()) :: %{String.t() => {String.t(), String.t()}}
  def parents(containers) do
    for {on, cells} <- containers,
        {cell, panes} <- cells,
        {_pane, surface} <- panes,
        into: %{},
        do: {surface, {on, cell}}
  end

  # -- reconciling -------------------------------------------------------------------------

  @doc false
  # The panes below a surface whose state moved, opened and closed to what their containers
  # now show (spec/01 §8): each newly shown built, parents first, and each no longer shown
  # closed, children first. Only a container about to render can show other panes, so a
  # pulse rendering none of the surface's containers changes nothing.
  @spec reconcile(Phoenix.LiveView.Socket.t(), String.t(), [String.t()]) ::
          Phoenix.LiveView.Socket.t()
  def reconcile(socket, surface, rendering) do
    page = Page.get(socket)

    case page.surfaces[surface] do
      %{containers: containers} when containers != %{} ->
        if Enum.any?(rendering, &Map.has_key?(containers, &1)),
          do: reconciled(socket, page, surface),
          else: socket

      _other ->
        socket
    end
  end

  defp reconciled(socket, page, surface) do
    parents = Map.get(page.place || %{}, :panes, %{})
    {opening, closing} = page |> below(surface) |> Enum.split_with(&open?(page, parents, &1))

    socket =
      closing
      |> Enum.reverse()
      |> Enum.filter(&(not Map.fetch!(page.surfaces, &1).closed))
      |> Enum.reduce(socket, &close(&2, &1))

    Enum.reduce(opening, socket, fn name, socket ->
      page = Page.get(socket)

      if Map.fetch!(page.surfaces, name).closed and open?(page, parents, name),
        do: open(socket, name),
        else: socket
    end)
  end

  # Every pane held below a surface, depth first in page order.
  defp below(page, surface) do
    held = Map.fetch!(page.surfaces, surface)

    for cell <- held.validated.order,
        panes = Map.get(held.containers, cell),
        panes != nil,
        {_pane, name} <- panes,
        Map.has_key?(page.surfaces, name),
        name <- [name | below(page, name)],
        do: name
  end

  @doc false
  # A closed pane opened: built as a surface's mount builds it, at the page's now, its state
  # kept, its derived sources' engine kept running. A build that fails leaves it closed.
  @spec open(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def open(socket, name) do
    page = Page.get(socket)
    held = Map.fetch!(page.surfaces, name)
    now = page.now || Clock.now(held.env[:clock])

    case Mount.build(page, held.validated, held.state, held.env, now) do
      {:ok, page, built, _chrome} ->
        built = %{built | containers: held.containers}
        Page.put(socket, Page.put_surface(page, name, built))

      {:error, _faults} ->
        socket
    end
  end

  @doc false
  # An open pane closed: its contained cells stopped, its readers left and its cells
  # dropped with their instances; its state, its edges and its derived sources kept.
  @spec close(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def close(socket, name) do
    page = Page.get(socket)
    held = Map.fetch!(page.surfaces, name)
    Enum.each(held.cells, fn {_cell, cell} -> Contained.stop(cell, held) end)
    page = Macaw.Live.Data.leave(page, name, held, held.order)
    waiting = for {{s, _c} = at, v} <- page.waiting, s != name, into: %{}, do: {at, v}
    instances = for {i, {s, _c} = at} <- page.instances, s != name, into: %{}, do: {i, at}

    processes =
      for {ref, instance} <- page.processes,
          Map.has_key?(instances, instance),
          into: %{},
          do: {ref, instance}

    held = %{held | cells: %{}, order: [], positions: %{}, readers: %{}, closed: true}

    Page.put(socket, %{
      page
      | surfaces: Map.put(page.surfaces, name, held),
        waiting: waiting,
        instances: instances,
        processes: processes
    })
  end

  # -- what the client is handed -----------------------------------------------------------

  @doc false
  # Each pane a held surface's cell shows, by its surface: its entry as `Macaw.Live.Mounted`
  # holds a surface's, `%{chrome:, cells:}`, each cell's init carrying its own panes.
  @spec of(Page.t(), map(), String.t()) :: %{String.t() => map()}
  def of(page, held, cell) do
    for {_pane, surface} <- shown(held, cell),
        %{closed: false} = pane <- [page.surfaces[surface]],
        into: %{},
        do: {surface, entry(page, pane)}
  end

  @doc false
  # A held surface's entry, its chrome at its state and its cells in reading order.
  @spec entry(Page.t(), map()) :: map()
  def entry(page, held) do
    chrome =
      case Macaw.Surface.chrome(held.validated, Page.render_env(held.env, held.state, held.now)) do
        {:ok, chrome} -> chrome
        {:error, _faults} -> %{open: {:safe, ""}, close: {:safe, ""}}
      end

    %{chrome: chrome, cells: cells(page, held)}
  end

  @doc false
  # A held surface's cells as the template places them, `Macaw.Live.Mounted`'s.
  @spec cells(Page.t(), map()) :: [Macaw.Live.Mounted.cell()]
  def cells(page, held) do
    for name <- held.order do
      cell = Map.fetch!(held.cells, name)
      %{instance: cell.instance, classes: cell.classes, init: init(page, held, cell)}
    end
  end

  @doc false
  # A cell's render as its component takes it, with the panes it shows: what its proof
  # rendered (`placed`), which the component places, or, with none, the six assigns its
  # component renders or draws its notice from (spec/01 §3.2). A placed cell's assigns
  # aren't carried: its component reads none of them.
  @spec init(Page.t(), map(), Page.cell()) :: map()
  def init(page, held, cell) do
    placed = cell.placed

    %{
      module: cell.module,
      kind: cell.kind,
      placed: placed,
      assigns: if(placed, do: %{}, else: cell.assigns),
      seq: cell.seq,
      drawn: cell.drawn,
      panes: of(page, held, cell.name)
    }
  end

  @doc false
  # Every surface the template renders written into the `@macaw` assign again, before the
  # socket connects (a mount, a restore): each cell's init with the panes it shows.
  @spec remounted(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def remounted(%Phoenix.LiveView.Socket{assigns: %{macaw: %Macaw.Live.Mounted{}}} = socket) do
    page = Page.get(socket)
    mounted = socket.assigns.macaw

    surfaces =
      Map.new(mounted.surfaces, fn {name, entry} ->
        case Map.fetch(page.surfaces, name) do
          {:ok, %{containers: containers} = held} when containers != %{} ->
            {name, %{entry | cells: cells(page, held)}}

          _other ->
            {name, entry}
        end
      end)

    Phoenix.Component.assign(socket, :macaw, %{mounted | surfaces: surfaces})
  end

  # A holder that mounted nothing yet has nothing to write.
  def remounted(socket), do: socket

  @doc false
  # A container's rendered markup split at its panes' markers: `{:html, binary}` and
  # `{:pane, surface}` in document order.
  @spec split(iodata()) :: [{:html, binary()} | {:pane, String.t()}]
  def split(iodata) do
    @marker
    |> Regex.split(IO.iodata_to_binary(iodata), include_captures: true, trim: true)
    |> Enum.map(fn piece ->
      case Regex.run(@marker, piece) do
        [^piece, surface] -> {:pane, surface}
        _other -> {:html, piece}
      end
    end)
  end
end
