defmodule Macaw.Live.Test.Canvas do
  @moduledoc false
  # The reference streaming component (spec/05 §9, spec/07 §9): the reference grid's 2,500
  # items drawn as binary records on a canvas, as macaw_frame's binary canvas draws, and
  # handed to the runtime as raw segments through `segments/1` (the seam, spec/05 §9.1).
  # Each segment holds the records of 250 items, 24 bytes an item, under the drawing token
  # of the move that last changed it. Connected (`:live`), its render holds no segment: the
  # runtime renders the stream and decides each segment's carrier. Before the socket
  # connects (`:socketless`) it renders its own stream, every segment base64, as the first
  # render always has. Neutral and print carry no stream and no token.
  use Macaw.Component, name: "test.canvas", kinds: [:content]
  use Phoenix.Component

  @per 250

  # `mode: "bad"` answers segments/1 with a drawing of no allowed shape.
  @impl true
  def parameters, do: %{"mode" => %{type: :text, default: "ok"}}

  @impl true
  def declarations(_settings),
    do:
      {:ok,
       slots: %{"cells" => %{}},
       events: ["pick"],
       writes: %{"selection" => :identity},
       isolation: :contained}

  @impl true
  def init(settings, context),
    do: %{
      instance: context.instance,
      bad: settings["mode"] == "bad",
      rows: %{},
      selected: nil,
      drawing: 0,
      chunks: %{}
    }

  @impl true
  def delivery(value, _slot, delivery) do
    rows =
      delivery
      |> Macaw.Data.Delivery.rows!()
      |> Map.new(&{trunc(&1["id"]), {trunc(&1["x"]), trunc(&1["y"]), &1["v"]}})

    moved =
      for {id, row} <- rows, Map.get(value.rows, id) != row, uniq: true, do: div(id, @per)

    gone =
      for id <- Map.keys(value.rows), not Map.has_key?(rows, id), uniq: true, do: div(id, @per)

    redraw(%{value | rows: rows}, Enum.uniq(moved ++ gone))
  end

  @impl true
  def bound(value, "selection", handed) do
    selected =
      case handed do
        [%{value: id}] when is_number(id) -> trunc(id)
        _none -> nil
      end

    chunks = for id <- [value.selected, selected], id != nil, uniq: true, do: div(id, @per)
    redraw(%{value | selected: selected}, chunks)
  end

  def bound(value, _name, _new), do: value

  @impl true
  def size(value, _size), do: value

  # The chunks named drawn again under the next drawing token; an emptied one dropped.
  defp redraw(value, []), do: value

  defp redraw(value, chunks) do
    drawing = value.drawing + 1
    token = Integer.to_string(drawing)

    by_chunk = Enum.group_by(Map.keys(value.rows), &div(&1, @per))

    kept =
      Enum.reduce(chunks, value.chunks, fn c, kept ->
        case Map.fetch(by_chunk, c) do
          {:ok, ids} -> Map.put(kept, c, {token, records(value, Enum.sort(ids))})
          :error -> Map.delete(kept, c)
        end
      end)

    %{value | drawing: drawing, chunks: kept}
  end

  # One item's record, 24 bytes: an opcode, its selection, its id and five numbers.
  defp records(value, ids) do
    for id <- ids, into: <<>> do
      {x, y, v} = Map.fetch!(value.rows, id)
      on = if id == value.selected, do: 1, else: 0
      <<0x60, on, id::16, x::float-32, y::float-32, 1.0::float-32, 1.0::float-32, v::float-32>>
    end
  end

  # The seam (spec/05 §9.1): the drawing's token and each segment, `{key, token, bytes}`,
  # in drawing order. A callback of macaw_component's contract since f246040.
  @impl true
  def segments(%{bad: true}), do: {"1", [{"", "1", :bytes}, {"c0", "1", ""}, {"c0", "1", ""}]}

  def segments(value) do
    segments =
      for c <- value.chunks |> Map.keys() |> Enum.sort() do
        {token, bytes} = Map.fetch!(value.chunks, c)
        {"c#{c}", token, bytes}
      end

    {Integer.to_string(value.drawing), segments}
  end

  # Socketless, the first render of a live page: its own stream element, every segment
  # base64, since the runtime may not be there.
  @impl true
  def render(:content, %{drawn: :live, context: %{mode: :socketless}} = assigns) do
    {token, segments} = segments(assigns.value)

    assigns =
      Map.merge(assigns, %{
        token: token,
        entries: for({k, t, bytes} <- segments, do: {k, t, Base.encode64(bytes)}),
        __changed__: nil
      })

    ~H"""
    <canvas id={@context.instance <> "-canvas"} data-mw-instance={@context.instance} width="50" height="50"></canvas><div data-mw-stream={@context.instance} data-mw-token={@token} hidden><i :for={{k, t, c} <- @entries} data-k={k} data-t={t} data-c={c}></i></div>
    """
  end

  # Live, the runtime renders the stream after the render. Neutral and print are static
  # renders carrying no runtime state, so neither the stream element nor a drawing token
  # (spec/05 §9.1, macaw_component 02 §3).
  def render(:content, %{drawn: :live} = assigns) do
    assigns = Map.put_new(assigns, :__changed__, nil)

    ~H"""
    <canvas id={@context.instance <> "-canvas"} data-mw-instance={@context.instance} width="50" height="50"></canvas>
    """
  end

  def render(:content, assigns), do: Macaw.Component.Drawn.render(assigns.drawn, assigns.context)
end
