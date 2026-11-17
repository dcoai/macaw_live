defmodule Macaw.Live.Cell do
  @moduledoc """
  The contained cell (spec/02): the process that holds one `:contained` component's value,
  drives its transitions as inputs arrive, proves its render, and hands the page what to
  draw. Copied from visualize's `Visualize.Board.Cell` (the host part of
  `Visualize.Visual`) and adapted: generic, it knows a component only through
  `Macaw.Component`'s dispatch functions and its `render/2`, and its coalescing has moved to
  the sender (spec/02 §3). visualize's board, subscribers, views, tokens and click
  resolution are not carried over (spec/08).

  **The process** (spec/02 §1) is a `GenServer`, `restart: :temporary`, started by the page
  under `<live>.Cells`. Its first act is its heap limit (spec/02 §6), its second a monitor
  on the page, whose `:DOWN` stops it with `:normal`; it is not linked to the page. It does
  its work after `init/1` returns, so starting a cell never waits on the component.

  **The order** (spec/02 §2) is the one `Macaw.Surface.render/3` builds a contained value
  in: `init/2` once per process, then within each batch every delivery in slot name order,
  every bound value in name order (the selection handed to the cell last, as `render/3`
  hands it), then the size. An input equal to the one held is not applied: a delivery by
  the table's identity (`Macaw.Data.Table.equal?/2`) and exactly (`===`) for the rest, as
  `Macaw.Data.Derived.Engine` judges a delivery; a bound value or a size by `===`.

  **The batch protocol** (spec/02 §3):

      page → cell   {:macaw_live, :batch, seq, batch}
      cell → page   {:macaw_live, :proved, instance, seq, result}

  `result` is `{:value, assigns}` (the value changed: the six assigns proved),
  `{:same, assigns}` (only the render assigns changed: the five proved, without the value)
  or `:unchanged`. A transition or render that raises answers nothing: the cell dies, and
  the page reads its `:DOWN` (spec/02 §5).

  **The proof** (spec/02 §4): after each batch that changed anything the cell renders
  `module.render(kind, assigns)` with the six assigns and writes it out to iodata, so the
  page renders only assigns that rendered whole.
  """

  use GenServer, restart: :temporary

  alias Macaw.Component
  alias Macaw.Data.{Delivery, Table}

  @typedoc """
  The inputs one batch carries (spec/02 §3): the latest delivery per slot, the latest value
  per bound name (`:selection` for the selection handed to the cell), the size, the render
  assigns (`context`, `settings`, `declarations`, `drawn`), and `ms`, the page's monotonic
  milliseconds when it sent the batch.
  """
  @type batch :: %{
          required(:deliveries) => %{String.t() => Delivery.t()},
          required(:bound) => %{(String.t() | :selection) => term()},
          required(:size) => {number(), number()} | nil,
          required(:assigns) => map(),
          optional(:tick) => integer() | nil,
          optional(:request) => [{String.t(), term()}],
          optional(:ms) => integer() | nil
        }

  @typedoc "What a cell answers a batch with (spec/02 §3)."
  @type result :: {:value, map()} | {:same, map()} | :unchanged

  @typedoc "The inputs a cell holds, the last of each it applied."
  @type held :: %{
          deliveries: %{String.t() => Delivery.t()},
          bound: %{(String.t() | :selection) => term()},
          size: {number(), number()} | nil
        }

  @doc false
  # Started by the page under `<live>.Cells` (spec/02 §1): `args` is the page's pid, the
  # instance, the component's module and kind, its validated settings with each bound
  # parameter at its default, the context, the first batch and the heap limit in words.
  @spec start_link(map()) :: GenServer.on_start()
  def start_link(%{} = args), do: GenServer.start_link(__MODULE__, args)

  @doc false
  # What a cell holds before its first batch.
  @spec empty() :: held()
  def empty, do: %{deliveries: %{}, bound: %{}, size: nil}

  @doc false
  # A batch's inputs applied to `value` in the contract's order (spec/02 §2), each equal to
  # the one `held` holds skipped: `{value, held}`. A pure function of its arguments, so the
  # cell and the socketless proof (`Macaw.Live.Proof.contained/4`) fold alike.
  @spec fold(module(), term(), held(), batch()) :: {term(), held()}
  def fold(module, value, held, batch) do
    {value, deliveries} =
      batch.deliveries
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce({value, held.deliveries}, fn {slot, delivery}, {value, holding} ->
        if same_delivery?(Map.fetch(holding, slot), delivery),
          do: {value, holding},
          else:
            {Component.delivery(module, value, slot, delivery), Map.put(holding, slot, delivery)}
      end)

    {value, bound} =
      batch.bound
      |> Enum.sort_by(fn {name, _new} -> bound_order(name) end)
      |> Enum.reduce({value, held.bound}, fn {name, new}, {value, holding} ->
        if Map.fetch(holding, name) === {:ok, new},
          do: {value, holding},
          else:
            {Component.bound(module, value, bound_name(name), new), Map.put(holding, name, new)}
      end)

    {value, size} =
      case batch.size do
        nil -> {value, held.size}
        size when size === held.size -> {value, held.size}
        size -> {Component.size(module, value, size), size}
      end

    {value, %{deliveries: deliveries, bound: bound, size: size}}
  end

  # Bound parameters in name order, then the selection handed to the cell, as render/3
  # applies them.
  defp bound_order(:selection), do: {1, "selection"}
  defp bound_order(name), do: {0, name}

  defp bound_name(:selection), do: "selection"
  defp bound_name(name), do: name

  # A delivery is new when it is not, value for value, the one last applied (spec/02 §2):
  # everything but its rows exactly, and its rows by the table's identity when both are
  # tables (as `Macaw.Data.Derived.Engine` judges a delivery, macaw_data spec/02 §8.2).
  @doc false
  # `held` as `Map.fetch/2` answers it.
  @spec same_delivery?({:ok, term()} | :error, term()) :: boolean()
  def same_delivery?(:error, _delivery), do: false

  def same_delivery?({:ok, %Delivery{rows: %Table{} = a} = x}, %Delivery{rows: %Table{} = b} = y),
    do: %{x | rows: nil} === %{y | rows: nil} and Table.equal?(a, b)

  def same_delivery?({:ok, held}, delivery), do: held === delivery

  # The heap limit's derivation (spec/02 §6): a floor for a value's fixed parts and 4,096
  # words a row, twice visualize's measured 1,800 words an item rounded up (D-216).
  @floor 1_000_000
  @per_row 4_096

  @doc """
  The heap limit of a cell whose slots ask `budgets` rows (spec/02 §6), in words:
  `min(max_heap, 1,000,000 + 4,096 × rows)`, `rows` the sum of the budgets, each clamped
  to `ceiling` and a `nil` budget (every row) read at the ceiling. A pure cell's proof is
  limited by the same derivation over its slots (spec/01 §3.3).

      iex> Macaw.Live.Cell.limit([2_500], 5_000, 25_000_000)
      11_240_000
      iex> Macaw.Live.Cell.limit([nil, nil], 5_000, 25_000_000)
      25_000_000
  """
  @spec limit([non_neg_integer() | nil], pos_integer(), pos_integer()) :: pos_integer()
  def limit(budgets, ceiling, max_heap)
      when is_list(budgets) and is_integer(ceiling) and ceiling > 0 and is_integer(max_heap) and
             max_heap > 0 do
    rows = budgets |> Enum.map(&min(&1 || ceiling, ceiling)) |> Enum.sum()
    min(max_heap, @floor + @per_row * rows)
  end

  @doc false
  # The heap limit as `Process.flag(:max_heap_size, …)` takes it (spec/02 §6): the VM kills
  # the process past it and logs why, shared binaries not counted.
  @spec heap(pos_integer()) :: map()
  def heap(words),
    do: %{size: words, kill: true, error_logger: true, include_shared_binaries: false}

  @impl true
  def init(%{page: page, limit: limit} = args) do
    # Before anything else: the cell's whole life is under its limit (spec/02 §1, §6).
    Process.flag(:max_heap_size, heap(limit))
    # Then the page, whose end is this cell's: monitored, never linked (spec/01 §4).
    page_ref = Process.monitor(page)

    state = %{
      page: page,
      page_ref: page_ref,
      instance: args.instance,
      module: args.module,
      kind: args.kind,
      settings: args.settings,
      context: args.context,
      built: false,
      value: nil,
      held: empty(),
      assigns: nil
    }

    # The work comes after init/1 answers, so start_child never waits on the component.
    {:ok, state, {:continue, {1, args.batch}}}
  end

  @impl true
  def handle_continue({seq, batch}, state), do: {:noreply, run(state, seq, batch)}

  @impl true
  def handle_info({:macaw_live, :batch, seq, batch}, state),
    do: {:noreply, run(state, seq, batch)}

  # A raised heap limit, set at once (spec/02 §6).
  def handle_info({:macaw_live, :limit, words}, state) do
    Process.flag(:max_heap_size, heap(words))
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{page_ref: ref} = state),
    do: {:stop, :normal, state}

  def handle_info(_other, state), do: {:noreply, state}

  # One batch: the value built on the first, its inputs folded in order, the render proved
  # when anything moved, and the answer sent (spec/02 §2–§4). A raise anywhere here ends
  # the process before it answers.
  defp run(state, seq, batch) do
    value =
      if state.built,
        do: state.value,
        else: Component.init(state.module, state.settings, state.context)

    {value, held} = fold(state.module, value, state.held, batch)
    assigns = Map.put(batch.assigns, :deliveries, %{})

    result =
      cond do
        not state.built or value !== state.value ->
          six = Map.put(assigns, :value, value)
          prove(state, six)
          {:value, six}

        assigns !== state.assigns ->
          prove(state, Map.put(assigns, :value, value))
          {:same, assigns}

        true ->
          :unchanged
      end

    send(state.page, {:macaw_live, :proved, state.instance, seq, result})
    %{state | built: true, value: value, held: held, assigns: assigns}
  end

  # The render written out whole: a raise kills the cell, as a raise in a transition does.
  defp prove(state, assigns) do
    _iodata = state.module.render(state.kind, assigns) |> Phoenix.HTML.Safe.to_iodata()
    :ok
  end
end
