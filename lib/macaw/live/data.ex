defmodule Macaw.Live.Data do
  @moduledoc """
  How a mounted surface's slots get their data on a connected page (spec/03 §1, §2, §5,
  §8, §10): its readers, from `Macaw.Surface.readers/2`, built into the page's monitors,
  and each monitor's deliveries handed back to the cells that read them. Copied from
  visualize's `Visualize.Board.Server.Budgets` and adapted: the readers are the core's,
  the budgets clamped by the ceiling there, and the board's own feed monitor is replaced by
  `Macaw.Data.Monitor` (spec/08).

  - **A reader is one slot of one cell,** with the request `fetch/2` would send for it.
    The runtime names it `"<instance>/<slot>"` in its monitor, so a live page asks
    exactly what a socketless one fetches (§1).
  - **One monitor per source** (§2): a source is its name in the host's `sources:` and
    its entry there, so two surfaces mapping one name to one source share a monitor, and
    its readers pool in it (§5): one subscription, one holding, one fetch at the largest
    budget, each reader reduced to its own.
  - **A state reader is delivered from the state,** never fetched, and an invalid reader
    is drawn `invalid` and asks nothing.
  - **A cell's drawn state is computed as `fetch/2` computes it**, by
    `Macaw.Surface.drawn/2` over each slot's status and delivery, the highest winning
    (§8). The last delivery stays while a reader is `loading`, `down` or `stale`.
  """

  alias Macaw.Component.Drawn
  alias Macaw.Data.{Delivery, Monitor, Table}
  alias Macaw.Data.Derived.Engine
  alias Macaw.Data.Source.{Finish, Request}
  alias Macaw.Live.Page.Pools

  # The request fields a reader asks its monitor; `now` and `subscription` are the
  # monitor's (macaw_data spec/01 §6.3).
  @asks [:params, :window, :box, :region, :latest, :order, :budget, :reduce, :as_of, :viewer]

  @typedoc "A monitor's key: the source's name and its entry's digest."
  @type key :: {String.t(), non_neg_integer()}

  @doc """
  A reader's name in its monitor (spec/03 §1): the cell's instance and the slot,
  `"<instance>/<slot>"`.

      iex> Macaw.Live.Data.name("status-table_services", "rows")
      "status-table_services/rows"
  """
  @spec name(String.t(), String.t()) :: String.t()
  def name(instance, slot) when is_binary(instance) and is_binary(slot),
    do: instance <> "/" <> slot

  @doc """
  The fields a reader asks its monitor, from the request `readers/2` built: every request
  field but `now` and `subscription`, which are the monitor's.
  """
  @spec ask(Request.t()) :: map()
  def ask(%Request{} = request), do: Map.take(request, @asks)

  @doc """
  The key of the monitor a source's readers read (spec/03 §2): its name and the digest of
  its entry in the host's `sources:`, so one name mapped to two sources is two monitors.
  """
  @spec key(String.t(), term()) :: key()
  def key(name, entry), do: {name, :erlang.phash2(entry)}

  @doc false
  # A surface's readers by cell, each cell's in slot order.
  @spec by_cell([Macaw.Surface.reader_entry()]) :: %{String.t() => [map()]}
  def by_cell(readers), do: Enum.group_by(readers, & &1.cell)

  @doc false
  # Whether a reader reads a source: a host source's or a derived source's.
  @spec fetched?(map()) :: boolean()
  def fetched?(%{reader: {kind, _name, _request}}) when kind in [:source, :derived], do: true
  def fetched?(_reader), do: false

  @doc false
  # Whether a reader is asked of a monitor: a host source's, or a derived source's output
  # the surface's engine doesn't run (a host's own `Macaw.Data.Derived.Output`, read as any
  # source). One the engine runs is delivered from its outputs (spec/03 §3 stage 4).
  @spec monitored?(map(), map()) :: boolean()
  def monitored?(held, %{reader: {:derived, name, _request}}),
    do: not MapSet.member?(Map.get(held, :derived, MapSet.new()), name)

  def monitored?(held, reader), do: fetched?(reader) and not Pools.pooled?(held, reader)

  @doc false
  # Whether a reader reads a derived source the surface's engine runs, delivered from the
  # engine's outputs (spec/03 §3 stage 4).
  @spec engined?(map(), map()) :: boolean()
  def engined?(held, %{reader: {:derived, name, _request}}),
    do: MapSet.member?(Map.get(held, :derived, MapSet.new()), name)

  def engined?(_held, _reader), do: false

  @doc false
  # The source name a fetched reader reads.
  @spec source(map()) :: String.t()
  def source(%{reader: {_kind, name, _request}}), do: name

  # -- the page's monitors --------------------------------------------------------------

  @doc false
  # A surface's readers put into the page's monitors (spec/03 §2): each source reader of
  # each named cell into its source's monitor, made by this process the first time a
  # source is read, so the page is the subscriber whichever process ticks. `{page, keys}`:
  # the keys of the monitors a tick is now due on.
  @spec join(struct(), String.t(), map(), [String.t()]) :: {struct(), MapSet.t()}
  def join(page, surface, held, cells) do
    Enum.reduce(cells, {page, MapSet.new()}, fn cell, acc ->
      held.readers |> Map.get(cell, []) |> Enum.reduce(acc, &put(&2, surface, held, &1))
    end)
  end

  @doc false
  # The readers a surface's derived sources read (spec/03 §3 stage 4): for each host source
  # its engine reads, a reader of the whole source, `"<surface>/derived/<source>"`, in that
  # source's monitor, so the engine is shown each change of it. `{page, keys}`.
  @spec join_engine(struct(), String.t(), map()) :: {struct(), MapSet.t()}
  def join_engine(page, surface, held) do
    case Map.fetch(page.derived, surface) do
      {:ok, %{engine: engine}} ->
        Enum.reduce(Engine.sources_read(engine), {page, MapSet.new()}, fn source, {page, keys} ->
          if Map.has_key?(held.env[:sources], source) do
            key = key(source, Map.get(held.env[:sources], source))
            name = engine_reader(surface, source)

            monitor =
              case Map.fetch(page.monitors, key) do
                {:ok, monitor} -> monitor
                :error -> new_monitor(held, source)
              end

            # The whole source, asked as a slot asking nothing more would ask it.
            given = [source: source, ask: ask(%Request{now: nil})]
            {:ok, monitor} = Monitor.put_reader(monitor, name, given)

            page =
              page
              |> put_monitor(key, monitor, &Monitor.put_reader(&1, name, given))
              |> index(name, {surface, :derived, source, key})

            {page, MapSet.put(keys, key)}
          else
            {page, keys}
          end
        end)

      :error ->
        {page, MapSet.new()}
    end
  end

  @doc false
  # The name of the reader a surface's engine reads a source by.
  @spec engine_reader(String.t(), String.t()) :: String.t()
  def engine_reader(surface, source), do: surface <> "/derived/" <> source

  @doc false
  # The engine's readers taken out of their monitors, at unmount.
  @spec leave_engine(struct(), String.t(), map()) :: struct()
  def leave_engine(page, surface, held) do
    case Map.fetch(page.derived, surface) do
      {:ok, %{engine: engine}} ->
        Enum.reduce(Engine.sources_read(engine), page, fn source, page ->
          key = key(source, Map.get(held.env[:sources], source))
          name = engine_reader(surface, source)

          case Map.fetch(page.monitors, key) do
            {:ok, monitor} ->
              monitor = Monitor.remove_reader(monitor, name)
              page = %{page | readers: Map.delete(page.readers, name)}

              if monitor.readers == %{} do
                :ok = Monitor.stop(monitor)
                %{page | monitors: Map.delete(page.monitors, key)}
              else
                put_monitor(page, key, monitor, &{:ok, Monitor.remove_reader(&1, name)})
              end

            :error ->
              page
          end
        end)

      :error ->
        page
    end
  end

  @doc false
  # A surface's readers taken out of the page's monitors (spec/01 §6, unmount), every
  # monitor left with no reader stopped and dropped: the page.
  @spec leave(struct(), String.t(), map(), [String.t()]) :: struct()
  def leave(page, surface, held, cells) do
    Enum.reduce(cells, page, fn cell, page ->
      held.readers |> Map.get(cell, []) |> Enum.reduce(page, &drop(&2, surface, held, &1))
    end)
  end

  @doc false
  # A cell's readers moved from `old` to `new` (spec/03 §2): a reader whose request moved
  # is `Monitor.ask/2` of its monitor, one added or whose source changed is
  # `put_reader/3`, one gone `remove_reader/2`. `{page, keys}`: the monitors due a tick.
  @spec move(struct(), String.t(), map(), [map()], [map()]) :: {struct(), MapSet.t()}
  def move(page, surface, held, old, new) do
    old_by = Map.new(old, &{&1.slot, &1})
    new_by = Map.new(new, &{&1.slot, &1})

    gone = for {slot, reader} <- old_by, not Map.has_key?(new_by, slot), do: reader
    page = Enum.reduce(gone, page, &drop(&2, surface, held, &1))

    Enum.reduce(new_by, {page, MapSet.new()}, fn {slot, reader}, {page, keys} ->
      case Map.fetch(old_by, slot) do
        {:ok, before} ->
          if signature(before) == signature(reader) do
            {page, keys}
          else
            moved(page, keys, surface, held, before, reader)
          end

        :error ->
          put({page, keys}, surface, held, reader)
      end
    end)
  end

  # What a reader asks: its kind, its source and its request's fields, so a request that
  # moved only its `now` asks nothing new.
  defp signature(%{reader: {kind, name, request}} = reader),
    do: {kind, name, ask(request), reader.clamped}

  defp signature(reader), do: reader

  # A reader of the same monitor asks its new request, but for a narrower budget alone,
  # which it reduces to from what its monitor holds, fetching nothing (spec/03 §10); any
  # other leaves and joins.
  defp moved(page, keys, surface, held, before, reader) do
    same? =
      monitored?(held, before) and monitored?(held, reader) and
        key_of(held, before) == key_of(held, reader)

    pooled? =
      Pools.pooled?(held, before) and Pools.pooled?(held, reader) and
        Pools.key(held, before) == Pools.key(held, reader)

    cond do
      # One pool, its budget moved: joined again at it (spec/03 §6).
      pooled? -> {Pools.join(page, held, reader), keys}
      same? and narrower?(page, held, reader) -> {page, keys}
      same? -> asked(page, keys, surface, held, reader)
      true -> replaced(page, keys, surface, held, before, reader)
    end
  end

  # Whether a reader's request moved only to a budget its monitor's ask already covers.
  defp narrower?(page, held, %{reader: {_kind, _name, request}} = reader) do
    with {:ok, monitor} <- Map.fetch(page.monitors, key_of(held, reader)),
         %{ask: asked} <- monitor.readers[reader_name(held, reader)] do
      new = ask(request)

      Map.delete(asked, :budget) == Map.delete(new, :budget) and
        covers?(asked.budget, new.budget)
    else
      _other -> false
    end
  end

  defp covers?(nil, _budget), do: true
  defp covers?(_held, nil), do: false
  defp covers?(held, budget), do: budget <= held

  defp replaced(page, keys, surface, held, before, reader) do
    page = drop(page, surface, held, before)
    put({page, keys}, surface, held, reader)
  end

  defp put({page, keys}, surface, held, reader) do
    if Pools.pooled?(held, reader),
      do: {Pools.join(page, held, reader), keys},
      else: put_monitored({page, keys}, surface, held, reader)
  end

  defp put_monitored({page, keys}, surface, held, reader) do
    if monitored?(held, reader) do
      key = key_of(held, reader)
      name = reader_name(held, reader)

      monitor =
        case Map.fetch(page.monitors, key) do
          {:ok, monitor} -> monitor
          :error -> new_monitor(held, source(reader))
        end

      given = [source: source(reader), ask: ask(request(reader))]

      case Monitor.put_reader(monitor, name, given) do
        {:ok, monitor} ->
          page =
            page
            |> put_monitor(key, monitor, &Monitor.put_reader(&1, name, given))
            |> index(name, {surface, reader.cell, reader.slot, key})

          {page, MapSet.put(keys, key)}

        # A request the monitor refuses is the core's to have drawn invalid; nothing asked.
        {:error, _faults} ->
          {page, keys}
      end
    else
      {page, keys}
    end
  end

  defp asked(page, keys, _surface, held, reader) do
    key = key_of(held, reader)
    name = reader_name(held, reader)
    asks = %{name => ask(request(reader))}

    case Map.fetch(page.monitors, key) do
      {:ok, monitor} ->
        case Monitor.ask(monitor, asks) do
          {:ok, monitor} ->
            {put_monitor(page, key, monitor, &Monitor.ask(&1, asks)), MapSet.put(keys, key)}

          {:error, _faults} ->
            {page, keys}
        end

      :error ->
        {page, keys}
    end
  end

  defp drop(page, surface, held, reader) do
    if Pools.pooled?(held, reader),
      do: Pools.leave(page, held, reader),
      else: drop_monitored(page, surface, held, reader)
  end

  defp drop_monitored(page, _surface, held, reader) do
    if monitored?(held, reader) do
      key = key_of(held, reader)
      name = reader_name(held, reader)

      case Map.fetch(page.monitors, key) do
        {:ok, monitor} ->
          monitor = Monitor.remove_reader(monitor, name)
          page = %{page | readers: Map.delete(page.readers, name)}

          if monitor.readers == %{} do
            :ok = Monitor.stop(monitor)
            Macaw.Live.Turn.forget(%{page | monitors: Map.delete(page.monitors, key)}, key)
          else
            put_monitor(page, key, monitor, &{:ok, Monitor.remove_reader(&1, name)})
          end

        :error ->
          page
      end
    else
      page
    end
  end

  # The page's copy changed now, and the change kept for the monitor a running turn
  # answers (spec/03 §2.1).
  defp put_monitor(page, key, monitor, edit) do
    page = %{page | monitors: Map.put(page.monitors, key, monitor)}
    Macaw.Live.Turn.edit(page, key, edit)
  end

  defp index(page, name, at), do: %{page | readers: Map.put(page.readers, name, at)}

  defp new_monitor(held, name) do
    env = held.env
    entry = Map.fetch!(env[:sources], name)

    {:ok, monitor} =
      Monitor.new(%{name => entry}, %{},
        every: env[:tick],
        stale_after: env[:stale_after],
        backoff_max: 30_000
      )

    monitor
  end

  @doc false
  # The key of a fetched reader's monitor, from the surface's sources.
  @spec key_of(map(), map()) :: key()
  def key_of(held, reader) do
    name = source(reader)
    key(name, Map.get(held.env[:sources], name))
  end

  @doc false
  # A fetched reader's name in its monitor.
  @spec reader_name(map(), map()) :: String.t()
  def reader_name(held, reader),
    do: name("#{held.validated.surface.name}-#{reader.cell}", reader.slot)

  defp request(%{reader: {_kind, _name, request}}), do: request

  # -- what the monitors hold, handed to cells ------------------------------------------

  @doc false
  # A cell's entry as `fetch/2` answers it (spec/03 §8): `%{deliveries:, drawn:}`, each
  # slot's delivery and drawn state from its reader's status and delivery in its monitor,
  # a state reader delivered from the state, an invalid one drawn invalid; the cell's
  # state its slots' highest (`Drawn.pick/1`).
  @spec entry(struct(), map(), String.t()) :: %{deliveries: map(), drawn: Drawn.t()}
  def entry(page, held, cell) do
    {deliveries, states} =
      held.readers
      |> Map.get(cell, [])
      |> Enum.reduce({%{}, []}, fn reader, {deliveries, states} ->
        {status, delivery} = outcome(page, held, reader)
        {:ok, state} = Macaw.Surface.drawn(status, delivery)

        {if(delivery, do: Map.put(deliveries, reader.slot, delivery), else: deliveries),
         [state | states]}
      end)

    %{deliveries: deliveries, drawn: Drawn.pick(states)}
  end

  @doc false
  # Each named cell's entry: `%{cell => entry}`.
  @spec entries(struct(), map(), [String.t()]) :: %{String.t() => map()}
  def entries(page, held, cells), do: Map.new(cells, &{&1, entry(page, held, &1)})

  defp outcome(_page, _held, %{reader: {:invalid, faults}}), do: {{:invalid, faults}, nil}

  defp outcome(_page, held, %{reader: {:state, name}}),
    do: {:live, state_delivery(name, held.state.values)}

  defp outcome(page, held, %{reader: {:derived, name, request}} = reader) do
    if monitored?(held, reader),
      do: monitored(page, held, reader),
      else: derived(page, held, reader, name, request)
  end

  defp outcome(page, held, reader) do
    if Pools.pooled?(held, reader),
      do: pooled(page, held, reader),
      else: monitored(page, held, reader)
  end

  # A pooled reader's delivery: the pool's, at the largest budget among its pages, reduced
  # to this reader's own (spec/03 §6).
  defp pooled(page, held, reader) do
    {status, delivery} = Pools.outcome(page, held, reader)
    {status, delivery && delivery |> budgeted(held, reader) |> clamped(reader)}
  end

  # A derived source's output the surface's engine holds, finished for the reader's request
  # and reduced to its budget, as fetch/2 finishes a source that honors nothing; its status
  # the engine's: a source down with a last good output is drawn stale.
  defp derived(page, held, reader, name, request) do
    surface = held.validated.surface.name

    with {:ok, %{engine: engine}} <- Map.fetch(page.derived, surface),
         status = Map.get(Engine.status(engine), [name], :loading),
         %Delivery{} = output <- Map.get(Engine.outputs(engine), [name]) do
      description = slot_description(held, reader)

      with {:ok, finished} <- Finish.finish(output, description, request),
           {:ok, reduced} <- Finish.reduce(finished, description.schema, request.budget) do
        {status, clamped(reduced, reader)}
      else
        {:error, faults} -> {{:invalid, faults}, nil}
      end
    else
      :error -> {:loading, nil}
      nil -> {Map.get(derived_status(page, surface), [name], :loading), nil}
    end
  end

  defp derived_status(page, surface) do
    case Map.fetch(page.derived, surface) do
      {:ok, %{engine: engine}} -> Engine.status(engine)
      :error -> %{}
    end
  end

  defp slot_description(held, reader) do
    cell = Map.fetch!(held.validated.cells, reader.cell)
    Map.fetch!(cell.slots, reader.slot).description
  end

  defp monitored(page, held, reader) do
    key = key_of(held, reader)
    name = reader_name(held, reader)

    case Map.fetch(page.monitors, key) do
      {:ok, monitor} ->
        status = Map.get(Monitor.status(monitor), name, :loading)
        delivery = Map.get(Monitor.deliveries(monitor), name)
        {status, delivery && delivery |> budgeted(held, reader) |> clamped(reader)}

      :error ->
        {:loading, nil}
    end
  end

  # A delivery its monitor finished at a budget wider than the reader now asks, reduced to
  # the reader's own (a narrower budget is reduced from what is held, never fetched).
  defp budgeted(
         delivery,
         held,
         %{reader: {_kind, _name, %Request{budget: budget} = request}} = reader
       )
       when is_integer(budget) do
    if rows(delivery) > budget do
      case Finish.reduce(delivery, slot_description(held, reader).schema, request) do
        {:ok, reduced} -> reduced
        {:error, _faults} -> delivery
      end
    else
      delivery
    end
  end

  defp budgeted(delivery, _held, _reader), do: delivery

  defp rows(%Delivery{rows: %Table{} = table}), do: Table.size(table)
  defp rows(%Delivery{rows: rows}) when is_list(rows), do: length(rows)
  defp rows(_delivery), do: 0

  @doc false
  # A reader's budget at its cell's measured size (spec/03 §10): the component's budget in
  # the cell's context at that size, clamped to the ceiling, the clamp marked; a cell not
  # measured keeps the budget at its declared size.
  @spec sized(map(), map()) :: map()
  def sized(held, %{cell: cell, reader: {kind, name, request}} = reader)
      when kind in [:source, :derived] do
    with {:ok, size} <- Map.fetch(held.sizes, cell),
         {:ok, built} <- Map.fetch(held.cells, cell),
         %{context: context, settings: settings} <- built_assigns(built),
         {:ok, rows} <-
           Macaw.Component.budget(
             built.module,
             reader.slot,
             settings,
             at(held, cell, context, size)
           ),
         {:ok, {rows, clamped}} <- Finish.ceiling(rows, host: held.env[:ceiling]) do
      %{reader | reader: {kind, name, %{request | budget: rows}}, clamped: clamped}
    else
      _unmeasured -> reader
    end
  end

  def sized(_held, reader), do: reader

  # The context a measured cell's budget is asked in: its size, and its reported ratio.
  defp at(held, cell, context, size) do
    case Map.fetch(held.ratios, cell) do
      {:ok, ratio} -> %{context | size: size, ratio: ratio}
      :error -> %{context | size: size}
    end
  end

  defp built_assigns(%{run: %{inputs: %{assigns: assigns}}}), do: assigns
  defp built_assigns(%{assigns: assigns}), do: assigns

  # A slot bound to a state source, delivered from it: one row, `%{name => value}`, and no
  # rows while the value is `nil` (macaw spec/03 §1.4), as `fetch/2` delivers it.
  defp state_delivery(name, values) do
    rows = if (value = Map.get(values, name)) == nil, do: [], else: [%{name => value}]
    {:ok, delivery} = Delivery.new(rows)
    delivery
  end

  # A slot the ceiling cut says the runtime brought it within budget (spec/03 §10).
  defp clamped(%Delivery{served: served} = delivery, %{clamped: true}),
    do: %{delivery | served: %{served | reduced_by: :runtime}}

  defp clamped(delivery, _reader), do: delivery

  @doc false
  # Whether two entries are alike, so a pulse delivering one where the other is held marks
  # nothing (spec/03 §3 stage 3): the drawn state equal, and each delivery by its table's
  # identity, else exactly (macaw_data spec/02 §8.2).
  @spec same?(map(), map()) :: boolean()
  def same?(%{drawn: drawn, deliveries: a}, %{drawn: drawn, deliveries: b})
      when map_size(a) == map_size(b),
      do: Enum.all?(a, fn {slot, d} -> same_delivery?(d, Map.get(b, slot)) end)

  def same?(_a, _b), do: false

  @doc false
  # Two deliveries alike: everything but the rows exactly, the rows by the table's identity.
  @spec same_delivery?(term(), term()) :: boolean()
  def same_delivery?(%Delivery{rows: %Table{} = a} = x, %Delivery{rows: %Table{} = b} = y),
    do: %{x | rows: nil} === %{y | rows: nil} and Table.equal?(a, b)

  def same_delivery?(x, y), do: x === y

  @doc false
  # The cells a monitor's readers belong to, `[{surface, cell}]`, each once.
  @spec cells(struct(), key()) :: [{String.t(), String.t()}]
  def cells(page, key) do
    case Map.fetch(page.monitors, key) do
      {:ok, monitor} ->
        for name <- Map.keys(monitor.readers),
            {:ok, {surface, cell, _slot, _key}} <- [Map.fetch(page.readers, name)],
            uniq: true,
            do: {surface, cell}

      :error ->
        []
    end
  end

  @doc false
  # The monitor keys a cell's readers read.
  @spec keys(map(), String.t()) :: [key()]
  def keys(held, cell) do
    for reader <- Map.get(held.readers, cell, []), monitored?(held, reader), uniq: true do
      key_of(held, reader)
    end
  end

  @doc false
  # The monotonic millisecond a monitor is next due a tick, or `nil` for none (spec/03 §2):
  # a pull pool's poll, a retry after a failure, a refetch asked, a staleness to mark, and
  # every `tick` while a reader reads a sliding window. A pushing pool holding what it
  # asked is due nothing: its pushes mark their own pulses.
  @spec due(Monitor.t(), integer(), pos_integer(), boolean()) :: integer() | nil
  def due(%Monitor{} = monitor, now, tick, sliding?) do
    # The monitor's own schedule: its sources' retries and its pools' polls and retries,
    # read from its fields (macaw_data spec/01 §6.3 states them; it has no due/1).
    sources =
      for {_name, %{description: nil, due: due}} <- monitor.sources, do: due || now

    pools =
      for {_key, pool} <- monitor.pools do
        cond do
          pool.refetch and pool.push != nil -> now
          match?({:down, _}, pool.status) -> pool.due || now
          pool.ref == nil and pool.push != nil -> pool.due
          stale?(monitor, pool) -> pool.last_ok + monitor.stale_after + 1
          true -> nil
        end
      end

    slides = if sliding?, do: [now + tick], else: []

    case Enum.reject(sources ++ pools ++ slides, &is_nil/1) do
      [] -> nil
      dues -> Enum.min(dues)
    end
  end

  defp stale?(%Monitor{stale_after: after_ms}, %{status: :live, last_ok: last})
       when is_integer(after_ms) and is_integer(last),
       do: true

  defp stale?(_monitor, _pool), do: false

  @doc false
  # Whether a reader's request reads a sliding window: its window ends at its now, as a
  # `last:` window is resolved (macaw spec/03 §1.2).
  @spec sliding?(map()) :: boolean()
  def sliding?(%{reader: {_kind, _name, %Request{window: [_from, %DateTime{} = to], now: now}}})
      when is_struct(now, DateTime),
      do: DateTime.compare(to, now) == :eq

  def sliding?(_reader), do: false

  @doc false
  # Each monitor's readers' statuses, by source name and reader (spec/01 §6, info/1).
  @spec info(struct()) :: map()
  def info(page) do
    Enum.reduce(page.monitors, %{}, fn {{name, _digest}, monitor}, acc ->
      Map.update(acc, name, Monitor.status(monitor), &Map.merge(&1, Monitor.status(monitor)))
    end)
  end
end
