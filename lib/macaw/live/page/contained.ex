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
  #   limit     the heap limit the process runs under, and `wanted` a lowered one its next
  #             start takes (spec/02 §6)
  #   hung      whether the page killed it for its liveness bound (spec/02 §7)
  #   since     the page's monotonic ms when the process started, and `backoff` its
  #             restart schedule (spec/02 §5)
  #   ticks     whether the component has the tick callbacks: its batches carry the
  #             page's ms for the easing clock, and its answers its interval (spec/02 §2.1)
  #   due       the page's monotonic ms its armed tick is due at, the tick's `ms`
  #   stream    the value's drawing segments as the page carries them, a
  #             `Macaw.Live.Stream.Carrier` held drawing, or nil for a value that draws
  #             none (spec/05 §9)
  #
  # Every function takes and answers a cell; the page keeps its index of monitors.

  alias Macaw.Data.Clock
  alias Macaw.Live.Cell
  alias Macaw.Live.Stream.Carrier

  @doc false
  # The inputs of a contained cell from its entry as `Macaw.Surface.cell/4` builds it with
  # no value given (`values: %{name => nil}`) and its fetched deliveries: each slot's
  # delivery, each bound parameter's value as the settings carry it and the selection
  # handed to the cell (`Macaw.State.selection/2`, nil when none), its context's size, and
  # the render assigns.
  @spec inputs(Macaw.Surface.Validated.t(), Macaw.State.t(), map(), map()) :: map()
  def inputs(validated, state, spec, entry) do
    cell = Map.fetch!(validated.cells, spec.name)

    bound =
      for {param, _state} <- cell.bound,
          into: %{},
          do: {param, Map.fetch!(spec.assigns.settings, param)}

    bound =
      case Macaw.State.selection(state, spec.name) do
        {:ok, handed} -> Map.put(bound, :selection, handed)
        :error -> bound
      end

    %{
      deliveries: entry.deliveries,
      bound: bound,
      size: spec.assigns.context.size,
      assigns: Map.take(spec.assigns, [:context, :settings, :declarations, :drawn, :prepared])
    }
  end

  @doc false
  # A contained cell's run before any process: its inputs, nothing in flight.
  @spec run(map()) :: map()
  def run(inputs),
    do: %{
      inputs: inputs,
      ref: nil,
      inflight: nil,
      batch: 0,
      timers: %{},
      limit: nil,
      wanted: nil,
      hung: false,
      since: nil,
      backoff: Cell.Backoff.new(),
      ticks: false,
      due: nil,
      stream: nil
    }

  @doc false
  # The cell's process started under `<live>.Cells` with every latest input as its first
  # batch (spec/02 §1, §3), under `limit`: monitored by the page, its batch 1 in flight
  # under the liveness bound (spec/02 §7), the time it started kept for its backoff.
  @spec start(map(), map(), pos_integer()) :: map()
  def start(cell, held, limit) do
    run = cell.run
    inputs = run.inputs
    ticks = ticks?(cell.module)
    clock = held.env[:clock]
    batch = first(inputs)
    batch = if ticks, do: Map.put(batch, :ms, Clock.monotonic_ms(clock)), else: batch

    args = %{
      page: self(),
      instance: cell.instance,
      module: cell.module,
      kind: cell.kind,
      settings: Map.fetch!(held.validated.cells, cell.name).settings,
      context: inputs.assigns.context,
      limit: limit
    }

    cells = Macaw.Live.Supervisor.child(Keyword.fetch!(held.env, :live), :cells)
    {:ok, pid} = DynamicSupervisor.start_child(cells, {Cell, args})
    # Monitored before its first batch is sent, so a cell that stops on it is seen with its
    # reason: a monitor set after it ended reads only `:noproc` (macaw_live#37).
    ref = Process.monitor(pid)
    send(pid, {:macaw_live, :batch, 1, batch})

    run = %{
      run
      | ref: ref,
        inflight: 1,
        batch: 1,
        limit: limit,
        wanted: nil,
        hung: false,
        since: Clock.monotonic_ms(clock),
        ticks: ticks
    }

    %{
      cell
      | pid: pid,
        pending: nil,
        run: arm(run, :timeout, :timeout, held.env[:cell_timeout], cell, held)
    }
  end

  defp ticks?(module) do
    Code.ensure_loaded?(module) and Macaw.Layers.Callback.exported?(module, :tick_interval, 1) and
      Macaw.Layers.Callback.exported?(module, :tick, 2)
  end

  @doc false
  # The value's tick came due (spec/02 §2.1): it waits as pending, an input like any other,
  # at the page's monotonic ms it was due at, and two due ticks are one. A timer this cell
  # no longer holds ticks nothing.
  @spec tick(map(), reference(), map()) :: map()
  def tick(%{run: %{timers: %{tick: {_timer, token}}} = run} = cell, token, held) do
    pending = cell.pending || empty()
    run = %{run | timers: Map.delete(run.timers, :tick), due: nil}
    dispatch(%{cell | run: run, pending: %{pending | tick: cell.run.due}}, held)
  end

  def tick(cell, _token, _held), do: cell

  @doc false
  # A hook's request to the value (spec/05 §7): it waits as pending, the latest of each
  # name kept in the order the names first came, and rides the next batch.
  @spec request(map(), String.t(), term(), map()) :: map()
  def request(%{run: %{}} = cell, name, payload, held) do
    pending = cell.pending || empty()

    request =
      if List.keymember?(pending.request, name, 0),
        do: List.keyreplace(pending.request, name, 0, {name, payload}),
        else: pending.request ++ [{name, payload}]

    dispatch(%{cell | pending: %{pending | request: request}}, held)
  end

  @doc false
  # The backoff's timer fired (spec/02 §5): the cell started again from init with the
  # latest inputs, under the limit it now wants, its restarts counted. A timer this cell no
  # longer holds starts nothing.
  @spec restart(map(), reference(), map()) :: map()
  def restart(%{pid: nil, run: %{timers: %{restart: {_timer, token}}} = run} = cell, token, held) do
    cell = %{
      cell
      | restarts: cell.restarts + 1,
        run: %{run | timers: Map.delete(run.timers, :restart)}
    }

    start(cell, held, run.wanted || run.limit)
  end

  def restart(cell, _token, _held), do: cell

  @doc false
  # A batch's liveness bound passed (spec/02 §7): the cell is killed, and its `:DOWN`
  # recorded as `:hung`. A timer for another batch, or one already answered, does nothing.
  @spec timeout(map(), reference(), map()) :: map()
  def timeout(%{pid: pid, run: %{timers: %{timeout: {_timer, token}}} = run} = cell, token, _held)
      when is_pid(pid) do
    Process.exit(pid, :kill)
    %{cell | run: %{run | hung: true, timers: Map.delete(run.timers, :timeout)}}
  end

  def timeout(cell, _token, _held), do: cell

  @doc false
  # The heap limit a moved budget asks for (spec/02 §6): a raised one sent to the cell and
  # set at once, a lowered one kept for the cell's next start.
  @spec limit(map(), pos_integer()) :: map()
  def limit(%{run: %{limit: limit} = run, pid: pid} = cell, words)
      when is_pid(pid) and words > limit do
    send(pid, {:macaw_live, :limit, words})
    %{cell | run: %{run | limit: words, wanted: nil}}
  end

  def limit(%{run: %{limit: limit} = run} = cell, words) when words == limit,
    do: %{cell | run: %{run | wanted: nil}}

  def limit(%{run: %{} = run} = cell, words), do: %{cell | run: %{run | wanted: words}}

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

  defp empty,
    do: %{deliveries: %{}, bound: %{}, size: nil, assigns: false, tick: nil, request: []}

  defp empty?(nil), do: true

  defp empty?(pending),
    do:
      pending.deliveries == %{} and pending.bound == %{} and pending.size == nil and
        not pending.assigns and pending.tick == nil and pending.request == []

  @doc false
  # What waits sent as the next batch, when the cell's process runs, nothing is in flight
  # and something waits (spec/02 §3), under the liveness bound (spec/02 §7).
  @spec dispatch(map(), map()) :: map()
  def dispatch(%{pid: pid, run: %{inflight: nil} = run, pending: pending} = cell, held)
      when is_pid(pid) do
    if empty?(pending) do
      %{cell | pending: nil}
    else
      seq = run.batch + 1

      batch = %{
        deliveries: pending.deliveries,
        bound: pending.bound,
        size: pending.size,
        assigns: run.inputs.assigns,
        tick: pending.tick,
        request: pending.request
      }

      batch =
        if run.ticks,
          do: Map.put(batch, :ms, Clock.monotonic_ms(held.env[:clock])),
          else: batch

      send(pid, {:macaw_live, :batch, seq, batch})

      run =
        arm(
          %{run | inflight: seq, batch: seq},
          :timeout,
          :timeout,
          held.env[:cell_timeout],
          cell,
          held
        )

      %{cell | pending: nil, run: run}
    end
  end

  def dispatch(cell, _held), do: cell

  @doc false
  # A cell's answer to the batch in flight (spec/02 §3): its liveness timer canceled, its
  # proved assigns taken, the cell's component updated when they moved, its next tick armed
  # when it declared one (§2.1), and what waited sent next. A value's drawing segments are
  # carried by `channel`, the page's stream (a pid, or nil), when it is joined, else as
  # base64 in markup (spec/05 §9.3). An answer for any other sequence is ignored.
  @spec answered(map(), pos_integer(), Cell.result(), map(), pid() | nil) :: map()
  def answered(
        %{pid: pid, run: %{inflight: seq, hung: false} = run} = cell,
        seq,
        result,
        held,
        channel
      )
      when is_pid(pid) do
    {result, run} = paced(result, disarm(%{run | inflight: nil}, :timeout, held), cell, held)
    cell = %{cell | run: run}

    cell =
      case result do
        {:value, assigns} ->
          update(streamed(%{cell | drawn: :ok}, assigns, channel))

        {:same, assigns} ->
          assigns = Map.put(assigns, :value, cell.assigns.value)

          assigns =
            case Map.fetch(cell.assigns, :stream) do
              {:ok, stream} -> Map.put(assigns, :stream, stream)
              :error -> assigns
            end

          update(%{cell | assigns: assigns, drawn: :ok})

        :unchanged ->
          cell
      end

    dispatch(cell, held)
  end

  def answered(cell, _seq, _result, _held, _channel), do: cell

  # A moved value's assigns taken, its drawing segments carried (spec/05 §9.3): the frames
  # sent to the channel, the markup entries put in the assigns as `stream`.
  defp streamed(cell, assigns, channel) do
    case Map.pop(assigns, :segments) do
      {nil, assigns} ->
        %{cell | assigns: assigns}

      {drawing, assigns} ->
        {stream, frames} = Carrier.carry(cell.run.stream, drawing, channel, cell.instance)
        frames(channel, frames)

        %{
          cell
          | assigns: Map.put(assigns, :stream, Carrier.rendered(stream)),
            run: %{cell.run | stream: stream}
        }
    end
  end

  defp frames(_channel, []), do: :ok
  defp frames(channel, frames), do: send(channel, {:macaw_live, :frames, frames})

  @doc false
  # The client's ask for keys of a drawing it holds only the markup of (spec/05 §9.4):
  # re-sent as frames on `channel`, or with none rendered as base64 in place.
  @spec resend(map(), String.t(), [String.t()], pid() | nil) :: map()
  def resend(%{run: %{stream: %{} = stream} = run} = cell, token, keys, channel) do
    case Carrier.resend(stream, token, keys, channel, cell.instance) do
      {stream, [], true} ->
        assigns = Map.put(cell.assigns, :stream, Carrier.rendered(stream))
        update(%{cell | assigns: assigns, run: %{run | stream: stream}})

      {stream, frames, _rerendered} ->
        frames(channel, frames)
        %{cell | run: %{run | stream: stream}}
    end
  end

  def resend(cell, _token, _keys, _channel), do: cell

  @doc false
  # Whether `seq` is the batch in flight to the cell's running process.
  @spec current?(map(), pos_integer()) :: boolean()
  def current?(%{pid: pid, run: %{inflight: seq, hung: false}}, seq) when is_pid(pid), do: true
  def current?(_cell, _seq), do: false

  # The interval a ticking value answers beside its result: its next tick armed on the
  # page's clock, never under 16 ms, replacing the one it had; `nil` arms none.
  @floor 16

  defp paced({:unchanged, interval}, run, cell, held),
    do: {:unchanged, next_tick(run, interval, cell, held)}

  defp paced({kind, assigns, interval}, run, cell, held),
    do: {{kind, assigns}, next_tick(run, interval, cell, held)}

  defp paced(result, run, _cell, _held), do: {result, run}

  defp next_tick(run, nil, _cell, held), do: %{disarm(run, :tick, held) | due: nil}

  defp next_tick(run, interval, cell, held) do
    delay = max(interval, @floor)
    due = Clock.monotonic_ms(held.env[:clock]) + delay
    %{arm(run, :tick, :tick, delay, cell, held) | due: due}
  end

  @doc false
  # The cell's process ended (spec/02 §5): stopped on purpose, it is gone; any other reason
  # is a crash, recorded as a value, drawn `crashed` at once, and its restart armed after
  # its backoff on the page's clock.
  @spec down(map(), term(), map()) :: map()
  def down(cell, reason, held)
      when reason in [:normal, :shutdown] or (is_tuple(reason) and elem(reason, 0) == :shutdown) do
    run = cancel(cell.run, held)
    %{cell | pid: nil, run: %{run | ref: nil, inflight: nil}}
  end

  def down(cell, reason, held) do
    run = cancel(cell.run, held)
    reason = if run.hung, do: :hung, else: reason(reason)
    alive = Clock.monotonic_ms(held.env[:clock]) - run.since
    {delay, backoff} = Cell.Backoff.crashed(run.backoff, alive)
    # The restarted value's first drawing is carried whole in markup (spec/05 §9.3).
    stream = if run.stream, do: Carrier.reset(run.stream), else: nil
    run = %{run | ref: nil, inflight: nil, hung: false, backoff: backoff, stream: stream}
    run = arm(run, :restart, :restart, delay, cell, held)
    assigns = Map.delete(cell.assigns, :stream)

    update(%{
      cell
      | pid: nil,
        pending: nil,
        run: run,
        drawn: {:crashed, reason},
        assigns: assigns
    })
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
    run = cancel(run, held)
    cells = Macaw.Live.Supervisor.child(Keyword.fetch!(held.env, :live), :cells)
    _ = DynamicSupervisor.terminate_child(cells, pid)
    %{cell | pid: nil, pending: nil, run: %{run | ref: nil, inflight: nil}}
  end

  def stop(%{run: %{} = run} = cell, held), do: %{cell | run: cancel(run, held)}
  def stop(cell, _held), do: cell

  # A timer of `kind` on the page's clock, sent to the page as `{:macaw_live, tag,
  # instance, token}` after `ms`, replacing the one of that kind the cell held.
  defp arm(run, kind, tag, ms, cell, held) do
    run = disarm(run, kind, held)
    token = make_ref()
    message = {:macaw_live, tag, cell.instance, token}
    timer = Clock.send_after(held.env[:clock], self(), message, ms)
    %{run | timers: Map.put(run.timers, kind, {timer, token})}
  end

  defp disarm(run, kind, held) do
    case Map.pop(run.timers, kind) do
      {{timer, _token}, timers} ->
        Clock.cancel(held.env[:clock], timer)
        %{run | timers: timers}

      {nil, _timers} ->
        run
    end
  end

  defp cancel(run, held) do
    for {_kind, {timer, _token}} <- run.timers, do: Clock.cancel(held.env[:clock], timer)
    %{run | timers: %{}}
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
