defmodule Macaw.Live.Page.Contained do
  @moduledoc false
  # The page's side of a contained cell (spec/02): what it holds for the cell's process, how
  # it sends the cell its inputs as batches with one in flight and the latest of each kind
  # waiting (spec/02 §3), what it does with an answer, and with a `:DOWN`. Adapted from
  # visualize's `Visualize.Board.Server.Turn` (one turn running, what is asked meanwhile run
  # once after it), here per cell.
  #
  # A contained cell's `run`, beside the cell's `pid` and `pending`:
  #
  #   inputs    the latest inputs for the cell, sent or waiting: `deliveries`, `bound`,
  #             `size` and the render `assigns`, so a restart starts from them (spec/02 §5)
  #   ref       the page's monitor of the process
  #   inflight  the sequence of the batch in flight, or nil
  #   batch     the last sequence sent to this process, from 1 after each start
  #   timers    the page's timers for the cell, by kind, each `{timer, token}`
  #   limit     the heap limit the process runs under
  #
  # Every function takes and answers a cell; the page keeps its index of monitors.

  alias Macaw.Live.{Cell, Clock}

  @doc false
  # The inputs of a contained cell from its entry as `Macaw.Surface.cell/4` builds it with
  # no value given (`values: %{name => nil}`) and its fetched deliveries: each slot's
  # delivery, each bound parameter's value as the settings carry it and the selection
  # handed to the cell (nil when none), its context's size, and the render assigns.
  @spec inputs(Macaw.Surface.Validated.t(), map(), map(), map()) :: map()
  def inputs(validated, values, spec, entry) do
    cell = Map.fetch!(validated.cells, spec.name)

    bound =
      for {param, _state} <- cell.bound,
          into: %{},
          do: {param, Map.fetch!(spec.assigns.settings, param)}

    bound =
      case Map.fetch(validated.identities, spec.name) do
        {:ok, fields} ->
          Map.put(bound, :selection, Macaw.State.Selection.handed(fields, values["selection"]))

        :error ->
          bound
      end

    %{
      deliveries: entry.deliveries,
      bound: bound,
      size: spec.assigns.context.size,
      assigns: Map.take(spec.assigns, [:context, :settings, :declarations, :drawn])
    }
  end

  @doc false
  # A contained cell's run before any process: its inputs, nothing in flight.
  @spec run(map()) :: map()
  def run(inputs),
    do: %{inputs: inputs, ref: nil, inflight: nil, batch: 0, timers: %{}, limit: nil}

  @doc false
  # The cell's process started under `<live>.Cells` with every latest input as its first
  # batch (spec/02 §1, §3): monitored by the page, its batch 1 in flight.
  @spec start(map(), map(), pos_integer()) :: map()
  def start(cell, held, limit) do
    run = cell.run
    inputs = run.inputs

    args = %{
      page: self(),
      instance: cell.instance,
      module: cell.module,
      kind: cell.kind,
      settings: Map.fetch!(held.validated.cells, cell.name).settings,
      context: inputs.assigns.context,
      batch: first(inputs),
      limit: limit
    }

    cells = Macaw.Live.Supervisor.child(Keyword.fetch!(held.env, :live), :cells)
    {:ok, pid} = DynamicSupervisor.start_child(cells, {Cell, args})
    ref = Process.monitor(pid)
    run = %{run | ref: ref, inflight: 1, batch: 1, limit: limit}

    %{cell | pid: pid, pending: nil, run: run}
  end

  @doc false
  # The first batch of a process: every slot's latest delivery, every bound value (a handed
  # selection only when there is one, as render/3 hands it), the size, the render assigns.
  @spec first(map()) :: map()
  def first(inputs) do
    bound =
      if inputs.bound[:selection] == nil,
        do: Map.delete(inputs.bound, :selection),
        else: inputs.bound

    %{deliveries: inputs.deliveries, bound: bound, size: inputs.size, assigns: inputs.assigns}
  end

  @doc false
  # New inputs for a cell: each that differs from the latest held waits in `pending`, the
  # latest of each kind kept, and is sent when nothing is in flight (spec/02 §3). Equal
  # inputs wait for nothing, so a pulse that changes nothing for the cell sends it nothing.
  @spec put(map(), map(), map()) :: map()
  def put(cell, inputs, held) do
    old = cell.run.inputs
    pending = cell.pending || empty()

    deliveries =
      for {slot, delivery} <- inputs.deliveries,
          not Cell.same_delivery?(Map.fetch(old.deliveries, slot), delivery),
          into: pending.deliveries,
          do: {slot, delivery}

    bound =
      for {name, value} <- inputs.bound,
          Map.fetch(old.bound, name) !== {:ok, value},
          into: pending.bound,
          do: {name, value}

    pending = %{
      pending
      | deliveries: deliveries,
        bound: bound,
        size: if(inputs.size !== old.size, do: inputs.size, else: pending.size),
        assigns: pending.assigns or inputs.assigns !== old.assigns
    }

    dispatch(%{cell | pending: pending, run: %{cell.run | inputs: inputs}}, held)
  end

  defp empty, do: %{deliveries: %{}, bound: %{}, size: nil, assigns: false}

  defp empty?(nil), do: true

  defp empty?(pending),
    do:
      pending.deliveries == %{} and pending.bound == %{} and pending.size == nil and
        not pending.assigns

  @doc false
  # What waits sent as the next batch, when the cell's process runs, nothing is in flight
  # and something waits (spec/02 §3).
  @spec dispatch(map(), map()) :: map()
  def dispatch(%{pid: pid, run: %{inflight: nil} = run, pending: pending} = cell, _held)
      when is_pid(pid) do
    if empty?(pending) do
      %{cell | pending: nil}
    else
      seq = run.batch + 1

      batch = %{
        deliveries: pending.deliveries,
        bound: pending.bound,
        size: pending.size,
        assigns: run.inputs.assigns
      }

      send(pid, {:macaw_live, :batch, seq, batch})
      %{cell | pending: nil, run: %{run | inflight: seq, batch: seq}}
    end
  end

  def dispatch(cell, _held), do: cell

  @doc false
  # A cell's answer to the batch in flight (spec/02 §3): its proved assigns taken, the
  # cell's component updated when they moved, and what waited sent next. An answer for any
  # other sequence is ignored.
  @spec answered(map(), pos_integer(), Cell.result(), map()) :: map()
  def answered(%{run: %{inflight: seq} = run} = cell, seq, result, held) do
    cell = %{cell | run: %{run | inflight: nil}}

    cell =
      case result do
        {:value, assigns} ->
          update(%{cell | assigns: assigns, drawn: :ok})

        {:same, assigns} ->
          update(%{cell | assigns: Map.put(assigns, :value, cell.assigns.value), drawn: :ok})

        :unchanged ->
          cell
      end

    dispatch(cell, held)
  end

  def answered(cell, _seq, _result, _held), do: cell

  @doc false
  # The cell's process ended (spec/02 §5): stopped on purpose, it is gone; any other reason
  # is a crash, recorded as a value and drawn `crashed` at once.
  @spec down(map(), term(), map()) :: map()
  def down(cell, reason, _held)
      when reason in [:normal, :shutdown] or (is_tuple(reason) and elem(reason, 0) == :shutdown),
      do: %{cell | pid: nil, run: %{cell.run | ref: nil, inflight: nil}}

  def down(cell, reason, held) do
    cancel(cell.run, held)
    run = %{cell.run | ref: nil, inflight: nil, timers: %{}}
    update(%{cell | pid: nil, pending: nil, run: run, drawn: {:crashed, reason(reason)}})
  end

  @doc false
  # Why a cell died, as a value (spec/02 §5): the exception's module for a raise, never its
  # message; `:killed` for the heap limit; `{:exit, reason}` otherwise.
  @spec reason(term()) :: term()
  def reason(:killed), do: :killed

  def reason({%{__exception__: true, __struct__: module}, stack}) when is_list(stack),
    do: {:raised, module}

  def reason({{:nocatch, _value}, stack}) when is_list(stack), do: {:raised, :throw}
  def reason(other), do: {:exit, other}

  @doc false
  # The cell's process stopped on purpose, its monitor and timers dropped (spec/01 §6).
  @spec stop(map(), map()) :: map()
  def stop(%{pid: pid, run: run} = cell, held) when is_pid(pid) do
    Process.demonitor(run.ref, [:flush])
    cancel(run, held)
    cells = Macaw.Live.Supervisor.child(Keyword.fetch!(held.env, :live), :cells)
    _ = DynamicSupervisor.terminate_child(cells, pid)
    %{cell | pid: nil, pending: nil, run: %{run | ref: nil, inflight: nil, timers: %{}}}
  end

  def stop(%{run: %{} = run} = cell, held) do
    cancel(run, held)
    %{cell | run: %{run | timers: %{}}}
  end

  def stop(cell, _held), do: cell

  defp cancel(run, held) do
    for {_kind, {timer, _token}} <- run.timers, do: Clock.cancel(held.env[:clock], timer)
    :ok
  end

  # The cell's component given what the cell now draws, with the next sequence.
  defp update(cell) do
    cell = %{cell | seq: cell.seq + 1}

    Phoenix.LiveView.send_update(Macaw.Live.CellComponent,
      id: cell.instance,
      update: %{
        module: cell.module,
        kind: cell.kind,
        assigns: cell.assigns,
        seq: cell.seq,
        drawn: cell.drawn
      }
    )

    cell
  end
end
