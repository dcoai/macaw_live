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
  its work after `init/1` returns, its first batch sent by the page as every later one is,
  once the page monitors it: starting a cell never waits on the component, and a cell that
  stops on its first batch is seen stopping with its reason, never `:noproc`.

  **The order** (spec/02 §2) is the one `Macaw.Surface.render/3` builds a contained value
  in: `init/2` once per process, then within each batch every delivery in slot name order,
  every bound value in name order (the selection handed to the cell last, as `render/3`
  hands it), then the size. An input equal to the one held is not applied: a delivery by
  the table's identity (`Macaw.Data.Table.equal?/2`) and exactly (`===`) for the rest, as
  `Macaw.Data.Derived.Engine` judges a delivery; a bound value or a size by `===`.

  **The batch protocol** (spec/02 §3):

      page → cell   {:macaw_live, :batch, seq, batch}
      cell → page   {:macaw_live, :proved, instance, seq, result}

  `result` is `{:value, assigns}` (the value changed: the seven assigns proved),
  `{:same, assigns}` (only the render assigns changed: the five proved, without the value)
  or `:unchanged`. A transition or render that raises answers nothing: the cell dies, and
  the page reads its `:DOWN` (spec/02 §5).

  **Ticks** (spec/02 §2.1): a component with `tick_interval/1` and `tick/2` answers each
  result with its interval beside it (`{:value, assigns, interval}`, `{:same, assigns,
  interval}`, `{:unchanged, interval}`), and a batch's `tick: ms` steps it after the batch's
  other inputs. Such a value is also given the easing clock, `clock/2` at the batch's `ms`,
  before the batch's inputs (macaw_component spec/02 §7.4). A hook's requests (`request:`)
  are answered after the size and before the tick, their answers sent to the page as
  `{:macaw_live, :answers, instance, seq, [{name, answer}]}` before the result.

  **The proof** (spec/02 §4): after each batch that changed anything the cell renders
  `module.render(kind, assigns)` with the seven assigns and writes it out to iodata, so the
  page renders only assigns that rendered whole.

  **Drawing segments** (spec/05 §9.1): when the value moved and its component exports
  `segments/1`, the cell reads its drawing with `Macaw.Live.Stream.segments/2` and hands it
  beside the seven assigns as `segments:`, its binaries crossing by reference; a drawing of
  no allowed shape stops the cell with `{:segments, faults}`.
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

  @typedoc """
  What a cell answers a batch with (spec/02 §3), and for a value that ticks the same with
  its tick interval beside it (§2.1).
  """
  @type result ::
          {:value, map()}
          | {:same, map()}
          | :unchanged
          | {:value, map(), pos_integer() | nil}
          | {:same, map(), pos_integer() | nil}
          | {:unchanged, pos_integer() | nil}

  @typedoc "The inputs a cell holds, the last of each it applied."
  @type held :: %{
          deliveries: %{String.t() => Delivery.t()},
          bound: %{(String.t() | :selection) => term()},
          size: {number(), number()} | nil
        }

  @doc false
  # Started by the page under `<live>.Cells` (spec/02 §1): `args` is the page's pid, the
  # instance, the component's module and kind, its validated settings with each bound
  # parameter at its default, the context and the heap limit in words. Its first batch
  # comes after, as a message.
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
        cond do
          same_delivery?(Map.fetch(holding, slot), delivery) ->
            {value, holding}

          # A read resolved here from its manager's table (spec/03 §2.2), its window as
          # published now if it moved since; one whose window the manager no longer holds
          # waits for the next batch, its value as it was.
          true ->
            case Macaw.Live.Manager.Read.resolve(delivery) do
              {resolved, rows} when resolved in [:ok, :moved] ->
                {Component.delivery(module, value, slot, rows), Map.put(holding, slot, delivery)}

              :gone ->
                {value, holding}
            end
        end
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

  @doc false
  # A connected batch's own steps around `fold/4` (spec/02 §2, §2.1; macaw_component
  # spec/02 §7.3, §7.4): the easing clock at the batch's `ms` before its inputs, for a value
  # that ticks; then the inputs; then a hook's requests in the order they came; then the
  # tick. `{:ok, value, held, answers}`, `answers` each request's `{name, answer}`, or
  # `{:error, reason}` for a request answered with no `{answer, value}` pair.
  @spec step(module(), term(), held(), batch()) ::
          {:ok, term(), held(), [{String.t(), term()}]} | {:error, term()}
  def step(module, value, held, batch) do
    value =
      case batch[:ms] do
        ms when is_integer(ms) -> Component.clock(module, value, ms)
        nil -> value
      end

    {value, held} = fold(module, value, held, batch)

    with {:ok, value, answers} <- requests(module, value, Map.get(batch, :request, [])) do
      value =
        case batch[:tick] do
          ms when is_integer(ms) -> Component.tick(module, value, ms)
          nil -> value
        end

      {:ok, value, held, answers}
    end
  end

  # Each request answered by the value in turn; a component without request/2 answers
  # none, and drops them (macaw_component spec/02 §7.3).
  defp requests(module, value, requests) do
    Enum.reduce_while(requests, {:ok, value, []}, fn {name, _payload} = request,
                                                     {:ok, value, answers} ->
      case Component.request(module, value, request) do
        {:ok, {answer, value}} -> {:cont, {:ok, value, [{name, answer} | answers]}}
        {:error, :no_request} -> {:cont, {:ok, value, answers}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, value, answers} -> {:ok, value, Enum.reverse(answers)}
      {:error, reason} -> {:error, reason}
    end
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
      assigns: nil,
      ticks: ticks?(args.module)
    }

    # The work comes after init/1 answers, so start_child never waits on the component:
    # the first batch is the page's to send, once it monitors this process.
    {:ok, state}
  end

  # A component ticks only with both tick callbacks (macaw_component spec/02 §7.2).
  defp ticks?(module) do
    Code.ensure_loaded?(module) and Macaw.Layers.Callback.exported?(module, :tick_interval, 1) and
      Macaw.Layers.Callback.exported?(module, :tick, 2)
  end

  @impl true
  def handle_info({:macaw_live, :batch, seq, batch}, state), do: run(state, seq, batch)

  # A raised heap limit, set at once (spec/02 §6).
  def handle_info({:macaw_live, :limit, words}, state) do
    Process.flag(:max_heap_size, heap(words))
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{page_ref: ref} = state),
    do: {:stop, :normal, state}

  def handle_info(_other, state), do: {:noreply, state}

  # One batch: the value built on the first, its inputs folded in order, the render proved
  # when anything moved, and the answer sent (spec/02 §2–§4), with the value's tick
  # interval beside it when it ticks (§2.1) and its requests' answers before it. A raise
  # anywhere here ends the process before it answers; a request or an interval of no
  # shape the contract allows stops it with that reason.
  defp run(state, seq, batch) do
    value =
      if state.built,
        do: state.value,
        else: Component.init(state.module, state.settings, state.context)

    with {:ok, value, held, answers} <- step(state.module, value, state.held, batch),
         {:ok, interval} <- Component.tick_interval(state.module, value) do
      # The rows its reads resolved to are dropped with the batch: collected now, so this
      # long-lived process references no chunk its value doesn't keep (spec/02 §5).
      if reads?(batch), do: :erlang.garbage_collect()

      if answers != [],
        do: send(state.page, {:macaw_live, :answers, state.instance, seq, answers})

      case answer(state, seq, batch, value, held, interval) do
        {:ok, state} -> {:noreply, state}
        {:error, reason} -> {:stop, reason, state}
      end
    else
      {:error, reason} -> {:stop, reason, state}
    end
  end

  defp reads?(%{deliveries: deliveries}),
    do: Enum.any?(deliveries, fn {_slot, d} -> is_struct(d, Macaw.Live.Manager.Read) end)

  defp answer(state, seq, batch, value, held, interval) do
    assigns = Map.put(batch.assigns, :deliveries, %{})
    moved = not state.built or value !== state.value

    with {:ok, drawing} <- drawing(state.module, value, moved) do
      result =
        cond do
          moved ->
            seven = Map.put(assigns, :value, value)
            prove(state, seven)
            {:value, if(drawing, do: Map.put(seven, :segments, drawing), else: seven)}

          assigns !== state.assigns ->
            prove(state, Map.put(assigns, :value, value))
            {:same, assigns}

          true ->
            :unchanged
        end

      send(
        state.page,
        {:macaw_live, :proved, state.instance, seq, paced(result, state, interval)}
      )

      {:ok, %{state | built: true, value: value, held: held, assigns: assigns}}
    end
  end

  # A moved value's drawing segments, read through its component's `segments/1` when it
  # has one (spec/05 §9.1), carried beside the seven assigns: `{:ok, drawing | nil}`, or the
  # error the cell stops with.
  defp drawing(_module, _value, false), do: {:ok, nil}

  defp drawing(module, value, true) do
    case Macaw.Live.Stream.segments(module, value) do
      {:ok, drawing} -> {:ok, drawing}
      :none -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  # A value that ticks answers its interval beside its result (spec/02 §2.1).
  defp paced(result, %{ticks: false}, _interval), do: result
  defp paced(:unchanged, %{ticks: true}, interval), do: {:unchanged, interval}
  defp paced({kind, assigns}, %{ticks: true}, interval), do: {kind, assigns, interval}

  # The render written out whole: a raise kills the cell, as a raise in a transition does.
  defp prove(state, assigns) do
    _iodata = state.module.render(state.kind, assigns) |> Phoenix.HTML.Safe.to_iodata()
    :ok
  end
end
