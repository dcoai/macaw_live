defmodule Macaw.Live.Test.Board do
  @moduledoc false
  # The reference grid's source (spec/07 §1): a fixed delivery of packed columns, built
  # once, its rows `id` (the identity), `x`, `y` and `v`. Fetching it hands the delivery
  # as it is, so a move measures the runtime and the component, not the source's work. It
  # pushes: a subscription answers a reference and sends nothing of its own, and a data move
  # is an increment the test sends to the page under it (spec/07 §1, spec/03 §4).
  @behaviour Macaw.Data.Source

  alias Macaw.Data.{Delivery, Schema, Table}
  alias Macaw.Data.Source.Description

  defstruct delivery: nil

  @schema Schema.new!(%{
            "id" => %{type: :number, identity: true},
            "x" => %{type: :number},
            "y" => %{type: :number},
            "v" => %{type: :number}
          })

  @types %{"id" => :number, "x" => :number, "y" => :number, "v" => :number}

  # A board of `n` items on a grid `side` wide, each `v` 0, but for the `{id, v}` given.
  def new(n, changes \\ %{}, opts \\ []) do
    side = Keyword.get(opts, :side, 50)
    ids = Keyword.get(opts, :ids, Enum.to_list(0..(n - 1)))

    columns = [
      {"id", :number, ids},
      {"x", :number, Enum.map(ids, &rem(trunc(&1), side))},
      {"y", :number, Enum.map(ids, &div(trunc(&1), side))},
      {"v", :number, Enum.map(ids, &Map.get(changes, &1, 0))}
    ]

    {:ok, table} = Table.new(columns)
    {:ok, delivery} = Delivery.new(table, types: @types, schema: Schema.version(@schema))
    %__MODULE__{delivery: delivery}
  end

  @impl true
  def describe(%__MODULE__{}, _context), do: Description.new(schema: @schema, supports: [:push])

  @impl true
  def fetch(%__MODULE__{delivery: delivery}, request),
    do:
      {:ok,
       %{delivery | served: %{delivery.served | position: Macaw.Live.Test.Rows.position(request)}}}

  @impl true
  def subscribe(%__MODULE__{}, _owner), do: {:ok, make_ref()}

  @impl true
  def unsubscribe(%__MODULE__{}, _ref), do: :ok

  # The increment that moves the board to `changes` (`%{id => v}`): each changed item's
  # row retracted by its identity and inserted with its new value.
  def increment(n, changes, opts \\ []) do
    side = Keyword.get(opts, :side, 50)

    rows =
      for {id, v} <- Enum.sort(changes),
          do: %{"id" => id, "x" => rem(id, side), "y" => div(id, side), "v" => v}

    {:ok, delivery} =
      Delivery.new(rows,
        types: @types,
        schema: Schema.version(@schema),
        retracted: for({id, _v} <- Enum.sort(changes), do: %{"id" => id})
      )

    _ = n
    delivery
  end
end

defmodule Macaw.Live.Test.Grid do
  @moduledoc false
  # The reference contained component (spec/07 §1): one keyed item per row on a 50 × 50
  # grid, drawn as keyed segments (visualize D-203–D-205). Its value keeps each item's
  # drawing as a binary segment of its own, so the value crosses at the cost of their
  # references (spec/07 §5), and redraws only the items whose row or selection changed. Its
  # render is a keyed comprehension over the items, each under its id, and its legend a
  # part of the value of its own, evaluated only when it changes (spec/07 §4). A pick on an
  # item writes the selection, which is handed back to it through `bound/3`.
  use Macaw.Component, name: "test.grid", kinds: [:content]
  use Phoenix.Component

  alias Macaw.Live.Test.Reports

  @impl true
  def parameters, do: %{"pad" => %{type: :number, default: 0}}

  @impl true
  def declarations(_settings),
    do:
      {:ok,
       slots: %{"cells" => %{}},
       events: ["pick"],
       writes: %{"selection" => :identity},
       isolation: :contained}

  @impl true
  def init(settings, context) do
    %{
      instance: context.instance,
      pad: String.duplicate("·", trunc(settings["pad"])),
      rows: %{},
      order: [],
      segments: %{},
      selected: nil,
      legend: Phoenix.HTML.raw(~s(<text class="mw-grid-legend" x="0" y="52">items</text>))
    }
  end

  @impl true
  def delivery(value, _slot, delivery) do
    rows =
      delivery
      |> Macaw.Data.Delivery.rows!()
      |> Map.new(&{trunc(&1["id"]), {trunc(&1["x"]), trunc(&1["y"]), &1["v"]}})

    order = Enum.sort(Map.keys(rows))

    segments =
      for {id, row} <- rows,
          Map.get(value.rows, id) != row,
          into: Map.take(value.segments, order),
          do: {id, segment(id, row, id == value.selected, value.pad)}

    %{value | rows: rows, order: order, segments: segments}
  end

  @impl true
  def bound(value, "selection", handed) do
    selected =
      case handed do
        [%{value: id}] when is_number(id) -> trunc(id)
        _none -> nil
      end

    redraw = Enum.reject(Enum.uniq([value.selected, selected]), &is_nil/1)

    segments =
      Enum.reduce(redraw, value.segments, fn id, segments ->
        case Map.fetch(value.rows, id) do
          {:ok, row} -> Map.put(segments, id, segment(id, row, id == selected, value.pad))
          :error -> segments
        end
      end)

    %{value | selected: selected, segments: segments}
  end

  def bound(value, _name, _new), do: value

  @impl true
  def size(value, _size), do: value

  # One item's drawing, a binary of its own of more than 64 bytes, shared by reference
  # when the value crosses.
  defp segment(id, {x, y, v}, selected, pad) do
    state = if selected, do: "on", else: "off"

    Phoenix.HTML.raw(
      ~s(<rect id="g#{id}" x="#{x}" y="#{y}" width="1" height="1" class="mw-grid-#{state}" data-v="#{v}" data-pad="#{pad}"/>)
    )
  end

  @impl true
  def render(:content, %{drawn: :live} = assigns) do
    assigns = Map.put_new(assigns, :__changed__, nil)

    ~H"""
    <svg class="mw-grid" viewBox="0 0 50 52"><g :for={{id, segment} <- items(@value)} :key={id}>{segment}</g>{legend(@value.legend, @value.instance)}</svg>
    """
  end

  def render(:content, assigns), do: Macaw.Component.Drawn.render(assigns.drawn, assigns.context)

  # Each item under its id with its segment: an entry reads only its own, so the keyed
  # diff sends only the entries whose segment changed.
  defp items(value), do: Enum.map(value.order, &{&1, Map.fetch!(value.segments, &1)})

  # The legend, a part of the value of its own: each evaluation reported.
  defp legend(legend, instance) do
    Reports.rendered(instance, :legend)
    legend
  end
end

defmodule Macaw.Live.Test.Counting do
  @moduledoc false
  # The contained counting component (spec/07 §2): its value counts its transitions, and
  # each transition and render reports itself, so a test counts what a change ran. Its
  # render is a paragraph, so a move it draws costs nothing of its own.
  use Macaw.Component, name: "test.counting", kinds: [:content]

  alias Macaw.Live.Test.Reports

  @impl true
  def parameters, do: %{"label" => %{type: :text, default: "count", bindable: true}}

  @impl true
  def declarations(_settings),
    do:
      {:ok,
       slots: %{"cells" => %{}},
       events: ["pick"],
       writes: %{"selection" => :identity},
       isolation: :contained}

  @impl true
  def init(_settings, context), do: %{instance: context.instance, transitions: 0}

  @impl true
  def delivery(value, _slot, _delivery), do: counted(value, :delivery)

  @impl true
  def bound(value, name, _new), do: counted(value, {:bound, name})

  @impl true
  def size(value, _size), do: counted(value, :size)

  defp counted(value, what) do
    Reports.transitioned(value.instance, what)
    %{value | transitions: value.transitions + 1}
  end

  @impl true
  def render(:content, assigns) do
    Reports.rendered(assigns.context.instance, assigns.settings)
    {:safe, ["<p>", Integer.to_string(assigns.value.transitions), "</p>"]}
  end
end

defmodule Macaw.Live.Test.Counting.Pure do
  @moduledoc false
  # The pure counting component (spec/07 §2): each render reports itself.
  use Macaw.Component, name: "test.counting_pure", kinds: [:content]

  @impl true
  def parameters, do: %{"label" => %{type: :text, default: "count", bindable: true}}

  @impl true
  def render(:content, assigns) do
    Macaw.Live.Test.Reports.rendered(assigns.context.instance, assigns.settings)
    {:safe, ["<p>", assigns.settings["label"], "</p>"]}
  end
end

defmodule Macaw.Live.Test.GridPackage do
  @moduledoc false
  def __members__,
    do: [
      Macaw.Live.Test.Grid,
      Macaw.Live.Test.Counting,
      Macaw.Live.Test.Counting.Pure,
      Macaw.Live.Test.Canvas
    ]
end
