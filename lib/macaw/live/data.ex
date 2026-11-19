defmodule Macaw.Live.Data do
  @moduledoc """
  How a mounted surface's slots get their data on a connected page (spec/03 §1, §2, §5,
  §6, §8, §10): its readers, from `Macaw.Surface.readers/2`, subscribed to the source
  managers that hold their sources (`Macaw.Live.Manager`), and each reader's window read
  from what its manager published, handed back to the cells that read it. Adapted from
  visualize's `Visualize.Board.Server.Budgets`: the readers are the core's, the budgets
  clamped by the ceiling there.

  - **A reader is one slot of one cell,** with the request `fetch/2` would send for it.
    The runtime names it `"<instance>/<slot>"`, so a live page asks exactly what a
    socketless one fetches (§1).
  - **Each reader of a source subscribes its window to the source's manager** (§2): the
    manager of the source's name, its entry in the host's `sources:`, what its reads ask
    (`params`, `as_of`) and its viewer, none for a source that declares itself
    `viewer_independent` (`Macaw.Live.Manager.key/4`). So readers of one source, on any
    page, are one demand, one read of what their windows need, held once (§5, §6), and
    each reader finishes its own window from it.
  - **A reader reads its window alone** (`Macaw.Live.Manager.Reader.read/3`), never
    calling its manager: its delivery is its window finished for its request, reduced to
    its own budget.
  - **A state reader is delivered from the state,** never fetched, and an invalid reader
    is drawn `invalid` and asks nothing.
  - **A cell's drawn state is computed as `fetch/2` computes it**, by
    `Macaw.Surface.drawn/2` over each slot's status and delivery, the highest winning
    (§8). The last delivery stays while a reader is `loading`, `down` or `stale`.
  """

  alias Macaw.Component.Drawn
  alias Macaw.Data.{Delivery, Table}
  alias Macaw.Data.Derived.Engine
  alias Macaw.Data.Source.{Finish, Request}
  alias Macaw.Live.{Manager, Owners}
  alias Macaw.Live.Manager.Read
  alias Macaw.Live.Manager.Reader

  @doc """
  A reader's name (spec/03 §1): the cell's instance and the slot, `"<instance>/<slot>"`.

      iex> Macaw.Live.Data.name("status-table_services", "rows")
      "status-table_services/rows"
  """
  @spec name(String.t(), String.t()) :: String.t()
  def name(instance, slot) when is_binary(instance) and is_binary(slot),
    do: instance <> "/" <> slot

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
  # Whether a reader reads through a manager: a host source's, or a derived source's output
  # the surface's engine doesn't run (a host's own `Macaw.Data.Derived.Output`, read as any
  # source). One the engine runs is delivered from its outputs (spec/03 §3 stage 4).
  @spec managed?(map(), map()) :: boolean()
  def managed?(held, %{reader: {:derived, name, _request}}),
    do: not MapSet.member?(Map.get(held, :derived, MapSet.new()), name)

  def managed?(_held, reader), do: fetched?(reader)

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

  # -- subscribing ---------------------------------------------------------------------------

  @doc false
  # A surface's readers subscribed to their managers (spec/03 §2): each managed reader of
  # each named cell. `{page, names}`: the readers now waiting for their managers' answer.
  @spec join(struct(), String.t(), map(), [String.t()]) :: {struct(), MapSet.t()}
  def join(page, surface, held, cells) do
    Enum.reduce(cells, {page, MapSet.new()}, fn cell, acc ->
      held.readers |> Map.get(cell, []) |> Enum.reduce(acc, &put(&2, surface, held, &1))
    end)
  end

  @doc false
  # The readers a surface's derived sources read (spec/03 §3 stage 4): for each host source
  # its engine reads, a reader of the whole source, `"<surface>/derived/<source>"`,
  # subscribed to that source's manager, so the engine is shown each change of it.
  # `{page, names}`.
  @spec join_engine(struct(), String.t(), map()) :: {struct(), MapSet.t()}
  def join_engine(page, surface, held) do
    case Map.fetch(page.derived, surface) do
      {:ok, %{engine: engine}} ->
        Enum.reduce(Engine.sources_read(engine), {page, MapSet.new()}, fn source, acc ->
          if Map.has_key?(held.env[:sources], source) do
            # The whole source, asked as a slot asking nothing more would ask it.
            request = %Request{now: page.now, viewer: held.env[:viewer]}
            reader = %{cell: :derived, slot: source, reader: {:source, source, request}}
            subscribe(acc, surface, held, reader, engine_reader(surface, source))
          else
            acc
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
  # The engine's readers unsubscribed, at unmount.
  @spec leave_engine(struct(), String.t(), map()) :: struct()
  def leave_engine(page, surface, _held) do
    case Map.fetch(page.derived, surface) do
      {:ok, %{engine: engine}} ->
        engine
        |> Engine.sources_read()
        |> Enum.reduce(page, &unsubscribe(&2, engine_reader(surface, &1)))

      :error ->
        page
    end
  end

  @doc false
  # A surface's readers unsubscribed (spec/01 §6, unmount), every manager left with no
  # reader of this page unwatched: the page.
  @spec leave(struct(), String.t(), map(), [String.t()]) :: struct()
  def leave(page, _surface, held, cells) do
    Enum.reduce(cells, page, fn cell, page ->
      held.readers
      |> Map.get(cell, [])
      |> Enum.reduce(page, fn reader, page ->
        if managed?(held, reader), do: unsubscribe(page, reader_name(held, reader)), else: page
      end)
    end)
  end

  @doc false
  # A cell's readers moved from `old` to `new` (spec/03 §2): a reader whose window moved
  # is moved in its manager, one whose manager changed (a param, its source) leaves one and
  # subscribes to the other, one added subscribes and one gone leaves; a request that moved
  # only in what the reader finishes itself (its order, budget or reducer) moves nothing in
  # its manager. `{page, names}`: every managed reader whose request moved, to be read
  # again once its manager answers.
  @spec move(struct(), String.t(), map(), [map()], [map()]) :: {struct(), MapSet.t()}
  def move(page, surface, held, old, new) do
    old_by = Map.new(old, &{&1.slot, &1})
    new_by = Map.new(new, &{&1.slot, &1})

    page =
      for {slot, reader} <- old_by, not Map.has_key?(new_by, slot), reduce: page do
        page ->
          if managed?(held, reader),
            do: unsubscribe(page, reader_name(held, reader)),
            else: page
      end

    Enum.reduce(new_by, {page, MapSet.new()}, fn {slot, reader}, {page, names} ->
      before = Map.get(old_by, slot)

      cond do
        before != nil and asked(before) == asked(reader) ->
          {page, names}

        before != nil and signature(before) == signature(reader) ->
          {page, MapSet.put(names, reader_name(held, reader))}

        before != nil and managed?(held, before) and not managed?(held, reader) ->
          {unsubscribe(page, reader_name(held, before)), names}

        true ->
          put({page, names}, surface, held, reader)
      end
    end)
  end

  # What a reader asks its manager: its kind, its source, its window and what its
  # manager's reads ask, so a request that moved only its `now` or what the reader finishes
  # itself (its order, budget or reducer) asks nothing new.
  defp signature(%{reader: {kind, name, request}}),
    do: {kind, name, request.window, reads(request)}

  defp signature(reader), do: reader

  # Everything a reader asks, but its request's `now`.
  defp asked(%{reader: {kind, name, request}} = reader),
    do: {kind, name, %{request | now: nil}, Map.get(reader, :clamped)}

  defp asked(reader), do: reader

  defp reads(request), do: {request.params, request.as_of, request.viewer}

  defp put(acc, surface, held, reader) do
    if managed?(held, reader),
      do: subscribe(acc, surface, held, reader, reader_name(held, reader)),
      else: acc
  end

  # A reader subscribed to its source's manager, found or started, the page watching it;
  # a reader already subscribed to the same manager moved there. One whose manager can't
  # be started holds none and is drawn `loading`.
  defp subscribe({page, names}, surface, held, %{reader: {_kind, source, request}} = reader, name) do
    {page, key} = key_of(page, surface, held, reader)
    page = if subscribed_elsewhere?(page, name, key), do: unsubscribe(page, name), else: page
    at = {surface, reader.cell, reader.slot}
    entry = %{at: at, key: key, window: request.window, budget: request.budget}
    page = sliding(page, name, reader)

    case manager(page, key, held, source, request) do
      {:ok, page, pid} ->
        :ok = Manager.subscribe(pid, {self(), name}, request.window, request.budget)
        page = %{page | readers: Map.put(page.readers, name, entry)}
        page = update_in(page.sources[key].readers, &MapSet.put(&1, name))
        {%{page | pending: MapSet.put(page.pending, name)}, MapSet.put(names, name)}

      :error ->
        {%{page | readers: Map.put(page.readers, name, entry)}, names}
    end
  end

  # The page's sliding readers, which its slide timer moves every `tick:` (spec/03 §2).
  defp sliding(page, name, reader) do
    if sliding?(reader),
      do: %{page | sliding: MapSet.put(page.sliding, name)},
      else: %{page | sliding: MapSet.delete(page.sliding, name)}
  end

  defp subscribed_elsewhere?(page, name, key) do
    case Map.fetch(page.readers, name) do
      {:ok, %{key: ^key}} -> false
      {:ok, _other} -> true
      :error -> false
    end
  end

  # The manager of `key` the page watches, found or started.
  defp manager(page, key, held, source, request) do
    case Map.fetch(page.sources, key) do
      {:ok, %{pid: pid}} ->
        {:ok, page, pid}

      :error ->
        env = held.env

        opts = [
          entry: Map.fetch!(env[:sources], source),
          params: request.params,
          as_of: request.as_of,
          viewer: request.viewer,
          clock: env[:clock],
          tick: env[:tick],
          timeout: env[:timeout],
          stale_after: env[:stale_after]
        ]

        case Manager.ensure(Keyword.fetch!(page.config, :live), key, opts) do
          {:ok, pid} ->
            source = %{pid: pid, ref: Process.monitor(pid), readers: MapSet.new(), opts: opts}
            {:ok, %{page | sources: Map.put(page.sources, key, source)}, pid}

          {:error, _reason} ->
            :error
        end
    end
  end

  # A reader unsubscribed, and a manager left with no reader of this page unwatched.
  defp unsubscribe(page, name) do
    case Map.pop(page.readers, name) do
      {%{key: key}, readers} ->
        page = %{
          page
          | readers: readers,
            reads: Map.delete(page.reads, name),
            pending: MapSet.delete(page.pending, name),
            sliding: MapSet.delete(page.sliding, name),
            refused: Map.delete(page.refused, name)
        }

        case Map.fetch(page.sources, key) do
          {:ok, source} ->
            :ok = Manager.unsubscribe(source.pid, {self(), name})
            readers = MapSet.delete(source.readers, name)

            if MapSet.size(readers) == 0 do
              Process.demonitor(source.ref, [:flush])
              %{page | sources: Map.delete(page.sources, key)}
            else
              put_in(page.sources[key].readers, readers)
            end

          :error ->
            page
        end

      {nil, _readers} ->
        page
    end
  end

  @doc false
  # The key of a managed reader's manager (`Macaw.Live.Manager.key/4`), its entry's digest
  # computed once per surface and source: `{page, key}`.
  @spec key_of(struct(), String.t(), map(), map()) :: {struct(), Manager.key()}
  def key_of(page, surface, held, %{reader: {_kind, source, request}} = reader) do
    {page, digest} =
      case Map.fetch(page.digests, {surface, source}) do
        {:ok, digest} ->
          {page, digest}

        :error ->
          digest = Owners.digest(Map.get(held.env[:sources], source))
          {%{page | digests: Map.put(page.digests, {surface, source}, digest)}, digest}
      end

    viewer =
      if independent?(held, reader), do: nil, else: Owners.digest({:viewer, request.viewer})

    reads = Owners.digest(%{params: request.params, as_of: request.as_of})
    {page, {source, digest, reads, viewer}}
  end

  # Whether a reader's slot reads a source that declares itself viewer-independent, read
  # with the anonymous viewer by one manager for every viewer (spec/03 §6). An engine's
  # reader of a source reads it as the surface's slots do.
  defp independent?(held, %{cell: :derived, slot: source}) do
    Enum.any?(held.validated.cells, fn {_name, cell} ->
      Enum.any?(cell.slots, fn {_slot, slot} ->
        match?(%{source: ^source, description: %{viewer_independent: true}}, slot)
      end)
    end)
  end

  defp independent?(held, %{cell: cell, slot: slot}) do
    match?(
      %{slots: %{^slot => %{description: %{viewer_independent: true}}}},
      Map.get(held.validated.cells, cell)
    )
  end

  @doc false
  # A managed reader's name.
  @spec reader_name(map(), map()) :: String.t()
  def reader_name(held, reader),
    do: name("#{held.validated.surface.name}-#{reader.cell}", reader.slot)

  @doc false
  # A manager's answer to the page (spec/03 §2): each named reader's status taken, its
  # wait over. `{page, names}`, the readers of the page the answer names.
  @spec answered(struct(), Manager.key(), %{term() => Manager.status()}) ::
          {struct(), [String.t()]}
  def answered(page, key, statuses) do
    names =
      for {name, _status} <- statuses,
          match?({:ok, %{key: ^key}}, Map.fetch(page.readers, name)),
          do: name

    refused =
      Enum.reduce(names, page.refused, fn name, refused ->
        case Map.fetch!(statuses, name) do
          {:down, {:request, _faults}} = down -> Map.put(refused, name, down)
          _status -> Map.delete(refused, name)
        end
      end)

    pending = Enum.reduce(names, page.pending, &MapSet.delete(&2, &1))
    {%{page | pending: pending, refused: refused}, names}
  end

  @doc false
  # A watched manager's `:DOWN` (spec/03 §2): its readers keep their last deliveries and
  # subscribe again to the manager restarted or started, waiting for it. `{:ok, page,
  # names}`, or `:error` for a reference no manager holds.
  @spec down(struct(), reference()) :: {:ok, struct(), [String.t()]} | :error
  def down(page, ref) do
    case Enum.find(page.sources, fn {_key, source} -> source.ref == ref end) do
      {key, source} ->
        page = %{page | sources: Map.delete(page.sources, key)}
        live = Keyword.fetch!(page.config, :live)
        names = MapSet.to_list(source.readers)

        case Manager.ensure(live, key, source.opts) do
          {:ok, pid} ->
            page = put_in(page.sources[key], %{source | pid: pid, ref: Process.monitor(pid)})

            page =
              Enum.reduce(names, page, fn name, page ->
                %{window: window, budget: budget} = Map.fetch!(page.readers, name)
                :ok = Manager.subscribe(pid, {self(), name}, window, budget)
                %{page | pending: MapSet.put(page.pending, name)}
              end)

            {:ok, page, names}

          {:error, _reason} ->
            {:ok, page, names}
        end

      nil ->
        :error
    end
  end

  # -- what the managers hold, handed to cells ------------------------------------------------

  @doc false
  # A cell's entry as `fetch/2` answers it (spec/03 §8): `%{deliveries:, drawn:}`, each
  # slot's delivery and drawn state from its manager's status and its window read from what
  # the manager published, a state reader delivered from the state, an invalid one drawn
  # invalid; the cell's state its slots' highest (`Drawn.pick/1`). A reader whose window
  # isn't held yet keeps the delivery its cell holds.
  @spec entry(struct(), map(), String.t()) :: %{deliveries: map(), drawn: Drawn.t()}
  def entry(page, held, cell) do
    last = last(held, cell)

    {deliveries, states} =
      held.readers
      |> Map.get(cell, [])
      |> Enum.reduce({%{}, []}, fn reader, {deliveries, states} ->
        {state, value} = drawn(outcome(page, held, reader, Map.get(last, reader.slot)))

        {if(value, do: Map.put(deliveries, reader.slot, value), else: deliveries),
         [state | states]}
      end)

    %{deliveries: deliveries, drawn: Drawn.pick(states)}
  end

  # A slot's drawn state and what its cell is handed: a fresh read as its read drew it; a
  # read kept from before (its window not held now) as it drew while its source is live,
  # else by the status (`loading`, `down`, `stale`), as a kept delivery is; a delivery as
  # `fetch/2` draws it.
  defp drawn({:read, %Read{drawn: drawn} = read}), do: {drawn, read}
  defp drawn({:live, %Read{drawn: drawn} = kept}), do: {drawn, kept}

  defp drawn({status, %Read{} = kept}) do
    {:ok, state} = Macaw.Surface.drawn(status, nil)
    {state, kept}
  end

  defp drawn({status, delivery}) do
    {:ok, state} = Macaw.Surface.drawn(status, delivery)
    {state, delivery}
  end

  @doc false
  # Each named cell's entry: `%{cell => entry}`.
  @spec entries(struct(), map(), [String.t()]) :: %{String.t() => map()}
  def entries(page, held, cells), do: Map.new(cells, &{&1, entry(page, held, &1)})

  # The deliveries a cell holds, by slot: its last entry's.
  defp last(held, cell) do
    case Map.fetch(held.cells, cell) do
      {:ok, %{run: %{inputs: inputs}}} -> inputs.deliveries
      {:ok, %{assigns: %{deliveries: deliveries}}} -> deliveries
      _none -> %{}
    end
  end

  defp outcome(_page, _held, %{reader: {:invalid, faults}}, _last), do: {{:invalid, faults}, nil}

  defp outcome(_page, held, %{reader: {:state, name}}, _last),
    do: {:live, state_delivery(name, held.state.values)}

  defp outcome(page, held, %{reader: {:derived, name, request}} = reader, last) do
    if managed?(held, reader),
      do: read(page, held, reader, last),
      else: derived(page, held, reader, name, request)
  end

  defp outcome(page, held, reader, last), do: read(page, held, reader, last)

  # A managed reader's window as its last read turn read it from its manager's publication
  # (`Macaw.Live.Page.Reads`), its last delivery kept while its window isn't held.
  defp read(page, held, reader, last) do
    name = reader_name(held, reader)

    cond do
      not Map.has_key?(page.readers, name) -> {:loading, last}
      Map.has_key?(page.refused, name) -> {Map.fetch!(page.refused, name), last}
      MapSet.member?(page.pending, name) -> {:loading, last}
      true -> read_as(Map.get(page.reads, name), last)
    end
  end

  defp read_as(nil, last), do: {:loading, last}
  defp read_as({status, nil}, last), do: {status, last}
  defp read_as({_status, %Read{} = read}, _last), do: {:read, read}
  defp read_as({status, delivery}, _last), do: {status, delivery}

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

  @doc false
  # The deliveries and schemas a surface's engine reads: each source's whole window read
  # from its manager, by the engine's readers (spec/03 §3 stage 4). `{deliveries,
  # schemas}`, a source not held yet absent.
  @spec engine_inputs(struct(), String.t(), Engine.t()) :: {map(), map()}
  def engine_inputs(page, surface, engine) do
    live = Keyword.fetch!(page.config, :live)

    for source <- Engine.sources_read(engine),
        name = engine_reader(surface, source),
        {:ok, %{key: key}} <- [Map.fetch(page.readers, name)],
        not MapSet.member?(page.pending, name),
        {_status, %Delivery{} = delivery} <- [Map.get(page.reads, name)],
        {:ok, index, _status} <- [Reader.index(live, key)],
        reduce: {%{}, %{}} do
      {deliveries, schemas} ->
        {Map.put(deliveries, source, delivery), Map.put(schemas, source, index.schema)}
    end
  end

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
  # The cells the named readers belong to, `[{surface, cell}]`, each once; an engine's
  # reader as `{surface, :derived}`.
  @spec cells(struct(), [String.t()]) :: [{String.t(), String.t() | :derived}]
  def cells(page, names) do
    for name <- names,
        {:ok, %{at: {surface, cell, _slot}}} <- [Map.fetch(page.readers, name)],
        uniq: true,
        do: {surface, cell}
  end

  @doc false
  # Whether a cell's managed readers are all answered (spec/03 §3): none waits for its
  # manager or for its read.
  @spec answered?(struct(), map(), String.t()) :: boolean()
  def answered?(page, held, cell) do
    held.readers
    |> Map.get(cell, [])
    |> Enum.all?(fn reader ->
      name = reader_name(held, reader)

      not managed?(held, reader) or
        not (MapSet.member?(page.pending, name) or Macaw.Live.Page.Reads.reading?(page, name))
    end)
  end

  @doc false
  # Whether a reader's request reads a sliding window: its window ends at its now, as a
  # `last:` window is resolved (macaw spec/03 §1.2).
  @spec sliding?(map()) :: boolean()
  def sliding?(%{reader: {_kind, _name, %Request{window: [_from, %DateTime{} = to], now: now}}})
      when is_struct(now, DateTime),
      do: DateTime.compare(to, now) == :eq

  def sliding?(_reader), do: false

  @doc false
  # Each managed reader's status, by source name and reader (spec/01 §6, info/1): waiting
  # for its manager `loading`, refused its own fault, else its manager's published status.
  @spec info(struct()) :: map()
  def info(%{config: []}), do: %{}

  def info(page) do
    live = Keyword.fetch!(page.config, :live)

    Enum.reduce(page.readers, %{}, fn {name, %{key: {source, _, _, _} = key}}, acc ->
      status =
        cond do
          Map.has_key?(page.refused, name) -> Map.fetch!(page.refused, name)
          MapSet.member?(page.pending, name) -> :loading
          true -> Reader.status(live, key)
        end

      Map.update(acc, source, %{name => status}, &Map.put(&1, name, status))
    end)
  end
end
