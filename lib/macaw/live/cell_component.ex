defmodule Macaw.Live.CellComponent do
  @moduledoc """
  One `Phoenix.LiveComponent` per cell, so the diff a change costs is that cell's alone
  (spec/01 §3.2, visualize spec/15 §9.1). Its id is the cell's instance id
  (`"<surface>-<cell>"`).

  - **Its root** is the cell's `div` with the layout's classes and the instance's id, as
    `Macaw.Surface.render/3` writes it; LiveView adds its `data-phx-component` there.
  - **It places what the proof rendered** (spec/01 §3.3): a cell's update carries its
    proof's `placed` (`Macaw.Live.Proof.render/3`), which it places in its root without
    calling the component's render again: a safe value whole, a HEEx render as the proof
    answered it, with LiveView's change tracking, so LiveView evaluates and sends only
    what changed and a keyed comprehension only the entries that changed.
  - **A connected contained cell** has no `placed`: its process proved its render (spec/02
    §4), and the component renders it as a function component is called, `module.render(
    kind, assigns)` with the seven assigns (`context`, `settings`, `declarations`, `drawn`,
    `deliveries`, `value`, `prepared`) and LiveView's change tracking passed through, so an expression
    reading only unchanged assigns is neither evaluated nor sent, and a keyed comprehension
    sends only the entries that changed.
  - **Its assigns** are the placed render or the seven, with the module, kind and the
    sequence number of the last update it took.
  - **It takes its first assigns from `init`** and later ones only by `send_update/3` from
    the page carrying a sequence number greater than the one it holds. A re-render of the
    parent passes `init` again, and the component ignores it.
  - **A cell whose markup couldn't be proved** renders
    `Macaw.Component.Drawn.render(:crashed, context)` in its root in place of the
    component's render, and a contained cell whose process hasn't answered yet
    `Macaw.Component.Drawn.render(:loading, context)` (spec/02 §1, spec/03 §9).
  - **A container showing panes** (spec/01 §8) takes each shown pane's entry with its
    update, `panes`, by the pane's surface, as `%Macaw.Live.Mounted{}` holds a surface's.
    Its markup is the container's render with each pane's marker
    (`<!--mw-pane:<surface>-->`, the markup the page hands the container for it) replaced
    by the pane rendered as `Macaw.Live.surface/1` renders a surface, one
    `Macaw.Live.CellComponent` per cell, so a pane's cell changes by its own update.
  - **A contained value that draws segments** (spec/05 §9.3) has its stream rendered after
    the component's render, inside the root: `<div data-mw-stream="<instance>"
    data-mw-token="<token>" hidden>` holding one `<i data-k="<key>" data-t="<token>">` per
    segment as a keyed comprehension, with `data-c` the segment's base64 only where markup
    carries its bytes. An unchanged segment's entry is not resent.
  """

  use Phoenix.LiveComponent

  @seven [:context, :settings, :declarations, :drawn, :deliveries, :value, :prepared]

  @impl true
  def mount(socket),
    do: {:ok, socket |> assign(seq: nil, placed: nil) |> assign(Map.new(@seven, &{&1, nil}))}

  @impl true
  def update(%{update: update}, socket) do
    if newer?(update.seq, socket.assigns.seq),
      do: {:ok, take(socket, update)},
      else: {:ok, socket}
  end

  def update(%{init: init, id: id, classes: classes}, socket) do
    case socket.assigns.seq do
      nil -> {:ok, socket |> assign(id: id, classes: classes) |> take(init)}
      _held -> {:ok, socket}
    end
  end

  defp notice(:ok), do: nil
  defp notice(:loading), do: :loading
  defp notice({:crashed, _reason}), do: :crashed

  defp newer?(_seq, nil), do: true
  defp newer?(seq, held), do: seq > held

  # The cell's render: its module, kind and sequence, the notice it draws in place of the
  # component's render when it has none proved, and what its proof rendered or, with none,
  # the seven.
  defp take(socket, cell) do
    socket
    |> assign(
      module: cell.module,
      kind: cell.kind,
      seq: cell.seq,
      notice: notice(cell.drawn),
      placed: Map.get(cell, :placed),
      stream: Map.get(cell.assigns, :stream),
      panes: Map.get(cell, :panes, %{})
    )
    |> assign(Map.take(cell.assigns, @seven))
  end

  @impl true
  # A container showing panes (spec/01 §8): its markup with each pane's marker replaced by
  # the pane rendered as a mounted surface is, its cells components of their own.
  def render(%{panes: panes, notice: nil} = assigns) when map_size(panes) > 0 do
    parts =
      for part <-
            Macaw.Live.Page.Panes.split(
              assigns
              |> Map.take([:module, :kind, :notice, :placed | @seven])
              |> Map.put(:__changed__, nil)
              |> cell()
              |> Phoenix.HTML.Safe.to_iodata()
            ) do
        case part do
          {:pane, surface} ->
            {:pane, surface, %Macaw.Live.Mounted{surfaces: Map.take(panes, [surface])}}

          {:html, html} ->
            {:html, Phoenix.HTML.raw(html)}
        end
      end

    assigns = assign(assigns, :parts, parts)

    ~H"""
    <div class={@classes} id={@id}><%= for part <- @parts do %><%= case part do %><% {:html, html} -> %>{html}<% {:pane, surface, macaw} -> %><Macaw.Live.surface macaw={macaw} name={surface} /><% end %><% end %></div>
    """
  end

  def render(assigns) do
    ~H"""
    <div class={@classes} id={@id}><.cell module={@module} kind={@kind} notice={@notice} placed={@placed} context={@context} settings={@settings} declarations={@declarations} drawn={@drawn} deliveries={@deliveries} value={@value} prepared={@prepared} /><.stream :if={@stream && !@notice} instance={@id} token={@stream.token} entries={@stream.entries} /></div>
    """
  end

  # The value's drawing segments (spec/05 §9.3): each entry under its key, so the keyed
  # diff sends only the entries whose token or carrier moved.
  defp stream(assigns) do
    ~H"""
    <div data-mw-stream={@instance} data-mw-token={@token} hidden><i :for={{key, token, bytes} <- @entries} :key={key} data-k={key} data-t={token} data-c={bytes}></i></div>
    """
  end

  # The notice for a cell with no proved render; what the proof rendered, placed as it is
  # (a safe value whole, a HEEx render with its own diff tracked); or, for a
  # connected contained cell, the component's render called as a function component, the
  # seven assigns and LiveView's change tracking (`__changed__`) passed through.
  defp cell(%{notice: notice} = assigns) when notice != nil,
    do: safe(Macaw.Component.Drawn.render(notice, assigns.context))

  defp cell(%{placed: %Phoenix.LiveView.Rendered{} = rendered}), do: rendered
  defp cell(%{placed: {:safe, _html} = html}), do: safe(html)

  defp cell(%{module: module, kind: kind} = assigns) do
    case module.render(kind, Map.drop(assigns, [:module, :kind, :notice, :placed])) do
      %Phoenix.LiveView.Rendered{} = rendered -> rendered
      html -> safe(html)
    end
  end

  defp safe(html) do
    assigns = %{html: html}

    ~H"{@html}"
  end
end
