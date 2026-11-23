defmodule Macaw.Live.Page.Render do
  @moduledoc false
  # How the page builds, proves and renders its cells (spec/01 §3.2, §3.3, spec/02 §6,
  # spec/07 §6): each named cell built by `Macaw.Surface.cell/4` at that cell's cost, in
  # the context the client measured (spec/05 §7); proved in a process of its own, several
  # at once, under its heap limit derived from its slots' budgets; and each whose outcome
  # moved sent to its component, by `send_update/3` once connected or as the mounted
  # surface's init before (spec/01 §5). A connected contained cell takes its new inputs as
  # a batch (spec/02 §3).
  #
  # `Macaw.Live.Page.Mount` builds a surface's first cells with these; `Macaw.Live.Pulse`
  # renders a surface's moved cells with `rendered/4`.

  alias Macaw.Live.Page
  alias Macaw.Live.Page.{Contained, Legal, Panes}

  @doc false
  # Each named cell as `Macaw.Surface.cell/4` builds it, one cell's input at that cell's
  # cost (spec/07 §6): `{:ok, [spec]}` in the order named. A contained cell is built without
  # its value (`values:`), which its proof or its process builds. `legal` is the turn's
  # legal values (`Macaw.Live.Page.Legal.offer/4`), which a control cell offering a
  # `values_from` state is handed as `legal:` (spec/01 §5.3); no other cell is.
  @spec specs(map(), map(), [String.t()], DateTime.t(), boolean(), map()) ::
          {:ok, [map()]} | {:error, [Macaw.Layers.Fault.t(), ...]}
  def specs(held, fetched, names, now, contained, legal) do
    renv = Page.render_env(held.env, held.state, now)
    validated = held.validated

    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, specs} ->
      env = if contained, do: Keyword.put(renv, :values, %{name => nil}), else: renv
      # A container cell of a page's surface is handed a marker for each pane it shows.
      env = Keyword.merge(env, Panes.markers(held, name))

      env =
        case Legal.offered(validated, [name]) do
          [] -> env
          offered -> Keyword.put(env, :legal, Map.take(legal, offered))
        end

      case Macaw.Surface.cell(validated, name, fetched, env) do
        {:ok, spec} -> {:cont, {:ok, [measured_context(held, name, spec) | specs]}}
        {:error, faults} -> {:halt, {:error, faults}}
      end
    end)
    |> case do
      {:ok, specs} -> {:ok, Enum.reverse(specs)}
      {:error, faults} -> {:error, faults}
    end
  end

  # What the client measured, in the cell's context (spec/05 §7): its size with `measured:
  # true`, the display's pixel ratio its hook reported, and the page's root font size. A
  # cell the client never measured keeps its declared size.
  defp measured_context(held, name, %{assigns: %{context: context} = assigns} = spec) do
    context =
      case Map.fetch(held.sizes, name) do
        {:ok, size} -> %{context | size: size, measured: true}
        :error -> context
      end

    context =
      case Map.fetch(held.ratios, name) do
        {:ok, ratio} -> %{context | ratio: ratio}
        :error -> context
      end

    context = if held.font, do: %{context | root_font_size: held.font}, else: context
    %{spec | assigns: %{assigns | context: context}}
  end

  @doc false
  # The named cells of a held surface built from `fetched` at `now` and proved, each in a
  # process of its own and several at once (spec/01 §3.3): `{:ok, [cell]}` in the order
  # named, each with what its proof rendered (`placed`, which its component places) or its
  # crash. The page's process builds only what runs no component code: a contained cell's
  # value is built in its proof by `Macaw.Live.Proof.contained/4`'s path, as render/3
  # builds it. A pure cell whose assigns equal the ones it last tried keeps its outcome and
  # is not proved again (spec/01 §3.3: the same assigns would fail the same way); one whose
  # key the supervisor's render memo holds is placed from it, unproved (spec/01 §3.4), and
  # one proved is put there. `legal` is the turn's legal values for the named cells'
  # controls (`Macaw.Live.Page.Legal.offer/4`).
  @spec proved(map(), map(), [String.t()], DateTime.t(), map()) ::
          {:ok, [Page.cell()]} | {:error, [Macaw.Layers.Fault.t(), ...]}
  def proved(_held, _fetched, [], _now, _legal), do: {:ok, []}

  def proved(held, fetched, names, now, legal) do
    validated = held.validated
    {contained, pure} = Enum.split_with(names, &contained?(validated, &1))

    with {:ok, pure_specs} <- specs(held, fetched, pure, now, false, legal),
         {:ok, contained_specs} <- specs(held, fetched, contained, now, true, legal) do
      {tried, untried} =
        Enum.split_with(pure_specs, fn spec ->
          case Map.fetch(held.cells, spec.name) do
            {:ok, cell} -> cell.assigns == spec.assigns
            :error -> false
          end
        end)

      live = Keyword.fetch!(held.env, :live)
      keys = Map.new(untried, &{&1.name, memo_key(held, &1)})

      {memoized, untried} =
        untried
        |> Enum.map(fn spec ->
          case Map.fetch!(keys, spec.name) do
            {:ok, key} -> {spec, Macaw.Live.Renders.get(live, key)}
            :none -> {spec, :miss}
          end
        end)
        |> Enum.split_with(&match?({_spec, {:ok, _placed}}, &1))

      untried = Enum.map(untried, &elem(&1, 0))

      proofs =
        Enum.map(untried, &{&1.name, thunk(held, &1), proof_opts(held, &1.name)}) ++
          Enum.map(contained_specs, fn spec ->
            inputs = Contained.inputs(validated, held.state, spec, Map.fetch!(fetched, spec.name))
            {spec.name, contained_thunk(held, spec, inputs), proof_opts(held, spec.name)}
          end)

      outcomes = proofs |> Macaw.Live.Proof.many(tasks(held.env)) |> Map.new()

      for spec <- untried,
          {:ok, key} <- [Map.fetch!(keys, spec.name)],
          {:ok, placed} <- [Map.fetch!(outcomes, spec.name)],
          not match?({:unheld, _placed}, placed),
          do: Macaw.Live.Renders.put(live, key, placed)

      built =
        Map.new(tried, &{&1.name, Map.fetch!(held.cells, &1.name)})
        |> Map.merge(
          Map.new(memoized, fn {spec, {:ok, placed}} ->
            {spec.name, outcome(held, spec, {:ok, spec.assigns, placed})}
          end)
        )
        |> Map.merge(
          Map.new(untried, fn spec ->
            {spec.name, outcome(held, spec, answered(spec, Map.fetch!(outcomes, spec.name)))}
          end)
        )
        |> Map.merge(
          Map.new(contained_specs, fn spec ->
            inputs = Contained.inputs(validated, held.state, spec, Map.fetch!(fetched, spec.name))
            cell = outcome(held, spec, answered_value(spec, Map.fetch!(outcomes, spec.name)))
            {spec.name, %{cell | run: Contained.run(inputs)}}
          end)
        )

      {:ok, Enum.map(names, &Map.fetch!(built, &1))}
    end
  end

  @doc false
  # Whether a surface's named cell is contained, its value built in a process of its own.
  @spec contained?(Macaw.Surface.Validated.t(), String.t()) :: boolean()
  def contained?(validated, name),
    do: Map.fetch!(validated.cells, name).declarations.isolation == :contained

  # A pure cell's render memo key (spec/01 §3.4): `Macaw.Live.Renders.key/4` of what it
  # renders, with the viewer when one of its slots reads a source that isn't
  # viewer-independent, so no viewer is ever placed another's render of such a source.
  defp memo_key(held, spec),
    do: Macaw.Live.Renders.key(spec.module, spec.kind, spec.assigns, viewer(held, spec))

  # The viewer a pure cell's memo keys name: the env's when one of its slots reads a source
  # that isn't viewer-independent, else `nil`.
  defp viewer(held, spec) do
    slots = Map.fetch!(held.validated.cells, spec.name).slots

    if Enum.all?(slots, fn {_slot, slot} -> independent?(slot) end),
      do: nil,
      else: {:viewer, held.env[:viewer], held.env[:viewer_id]}
  end

  defp independent?(%{description: %{viewer_independent: true}}), do: true
  defp independent?(%{description: %{}}), do: false
  defp independent?(_slot), do: true

  # A pure cell's proof renders its assigns and answers what it rendered, never the assigns,
  # which the page holds; a contained cell's builds its value by render/3's path and renders
  # it, answering the value and what it rendered.
  # Its deliveries are reads the proof resolves from their managers' tables (spec/03 §2.2),
  # so the rows are the proof's alone. A keyed render's rows are written through the render
  # memo (spec/01 §3.4), keyed with the cell's viewer as its own key is.
  # The render is handed the rows the page kept beside the cell (spec/01 §3.4, macaw#465),
  # and, when its deliveries moved since its last proof, so that another page may have
  # drawn the new rows, the memo's rows under its last scope: read in the proof, never
  # here. Neither is in the cell's assigns or its memo key: held rows change no render's
  # answer.
  defp thunk(held, spec) do
    live = Keyword.fetch!(held.env, :live)
    viewer = viewer(held, spec)

    opts = [
      rows: {live, viewer},
      held: held_rows(Map.get(held.cells, spec.name), spec, live, viewer)
    ]

    Macaw.Live.Proof.pure_thunk(spec.module, spec.kind, spec.assigns, opts)
  end

  @doc false
  # What a pure cell's proof is handed (`Macaw.Live.Proof.render/4`'s `held:`): `{kept,
  # memo}`, the rows the cell kept and, when its deliveries moved since its last proof,
  # `{live, scope, viewer}` for the memo's rows under its last scope; `nil` for a cell that
  # keeps none.
  @spec held_rows(Page.cell() | nil, map(), atom(), term()) :: {map(), term()} | nil
  def held_rows(%{held: kept, placed: placed, assigns: assigns}, spec, live, viewer)
      when is_map(kept) do
    # The scope of the cell's last keyed render: none after a crash, which placed nothing.
    scope = if is_map(placed), do: Map.get(placed, :scope)

    if scope == nil or assigns.deliveries == spec.assigns.deliveries,
      do: {kept, nil},
      else: {kept, {live, scope, viewer}}
  end

  def held_rows(_cell, _spec, _live, _viewer), do: nil

  # A render of a window moved or gone since its read (spec/03 §2.2): placed, never kept
  # in the memo; the move's read, or the manager's restart, proves the cell again.
  defp answered(spec, {:ok, {:unheld, placed}}), do: {:ok, spec.assigns, placed}

  defp answered(spec, {:ok, placed}), do: {:ok, spec.assigns, placed}
  defp answered(_spec, {:crashed, reason}), do: {:crashed, reason}

  defp answered_value(spec, {:ok, {value, placed}}),
    do: {:ok, Map.put(spec.assigns, :value, value), placed}

  defp answered_value(_spec, {:crashed, reason}), do: {:crashed, reason}

  defp contained_thunk(held, spec, inputs) do
    Macaw.Live.Proof.contained_thunk(spec.module, spec.kind, %{
      settings: Map.fetch!(held.validated.cells, spec.name).settings,
      context: spec.assigns.context,
      deliveries: inputs.deliveries,
      bound: Contained.first(inputs).bound,
      size: inputs.size,
      assigns: inputs.assigns
    })
  end

  @doc false
  # A cell as the page holds it from its spec and its proof's outcome, keeping the sequence
  # its component last took: `{:ok, assigns, placed}`, the assigns proved and what they
  # rendered (`nil` for a contained cell whose process renders it), or the crash.
  @spec outcome(
          map(),
          map(),
          {:ok, map(), Macaw.Live.Proof.placed() | nil} | {:crashed, term()}
        ) :: Page.cell()
  def outcome(held, spec, outcome) do
    {assigns, placed, drawn} =
      case outcome do
        {:ok, assigns, placed} -> {assigns, placed, :ok}
        {:crashed, reason} -> {spec.assigns, nil, {:crashed, reason}}
      end

    previous = Map.get(held.cells, spec.name)
    kept = previous && previous.held

    %{
      name: spec.name,
      instance: spec.instance,
      module: spec.module,
      kind: spec.kind,
      classes: spec.classes,
      assigns: assigns,
      placed: placed,
      drawn: drawn,
      # The rows the cell keeps for its next proof (spec/01 §3.4): those it placed, with
      # those it kept; a crash keeps what it had.
      held: if(placed, do: Macaw.Live.Keyed.kept(kept, placed), else: kept),
      seq: if(previous, do: previous.seq, else: 0),
      pending: nil,
      pid: nil,
      restarts: 0,
      run: nil
    }
  end

  defp tasks(env), do: Macaw.Live.Supervisor.child(Keyword.fetch!(env, :live), :tasks)

  # A cell's proof bounds: the env's, its heap the derivation over its slots' budgets
  # (spec/02 §6).
  defp proof_opts(held, name) do
    env = held.env

    [
      timeout: env[:render_timeout],
      reductions: env[:render_reductions],
      heap: limit(held, name)
    ]
  end

  @doc false
  # A cell's heap limit, derived from its slots' budgets (spec/02 §6).
  @spec limit(map(), String.t()) :: pos_integer()
  def limit(held, name) do
    env = held.env
    budgets = for reader <- Map.get(held.readers, name, []), do: budget(reader)
    Macaw.Live.Cell.limit(budgets, env[:ceiling], env[:max_heap])
  end

  defp budget(%{reader: {kind, _name, request}}) when kind in [:source, :derived],
    do: request.budget

  defp budget(_reader), do: 0

  @doc false
  # Each contained cell's heap limit derived again from the surface's readers (spec/02 §6),
  # after its budgets moved: a raised limit set at once, a lowered one at the next start.
  @spec limits(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def limits(socket, surface) do
    held = Map.fetch!(Page.get(socket).surfaces, surface)
    limits(socket, surface, held.order)
  end

  # The named cells' limits alone, so an event costs the cells it moves (spec/07 §6).
  @doc false
  @spec limits(Phoenix.LiveView.Socket.t(), String.t(), [String.t()]) ::
          Phoenix.LiveView.Socket.t()
  def limits(socket, surface, names) do
    page = Page.get(socket)
    held = Map.fetch!(page.surfaces, surface)

    cells =
      Enum.reduce(names, held.cells, fn name, cells ->
        case Map.fetch(cells, name) do
          {:ok, %{run: %{limit: limit}} = cell} when is_integer(limit) ->
            Map.put(cells, name, Contained.limit(cell, limit(held, name)))

          _other ->
            cells
        end
      end)

    Page.put(socket, %{page | surfaces: Map.put(page.surfaces, surface, %{held | cells: cells})})
  end

  @doc false
  # The named cells of a surface rendered at the page's now with their deliveries as held,
  # `fetched` replacing those just answered, each proved, and each whose outcome moved sent
  # to its component with the next sequence, in reading order (spec/01 §3.2, §5). `legal`
  # is what the turn read of the current legal values already, its event's write check's:
  # the named controls' offered names it lacks are read here, once for them all
  # (spec/01 §5.3).
  @spec rendered(Phoenix.LiveView.Socket.t(), String.t(), [String.t()], map(), map()) ::
          Phoenix.LiveView.Socket.t()
  def rendered(socket, _surface, [], _fetched, _legal), do: socket

  def rendered(socket, surface, names, fetched, legal) do
    page = Page.get(socket)
    held = Map.fetch!(page.surfaces, surface)

    # A closed pane's cells aren't built: nothing of it renders until it opens.
    names =
      names
      |> Enum.uniq()
      |> Enum.filter(&Map.has_key?(held.cells, &1))
      |> Enum.sort_by(&Map.fetch!(held.positions, &1))

    # Only the named cells' entries are read: the rest of the surface costs nothing here
    # (spec/07 §6).
    fetched =
      Map.new(names, fn name ->
        {name, Map.get_lazy(fetched, name, fn -> held_entry(Map.fetch!(held.cells, name)) end)}
      end)

    {processes, rest} =
      if Phoenix.LiveView.connected?(socket),
        do: Enum.split_with(names, &contained?(held.validated, &1)),
        else: {[], names}

    legal = Legal.offer(held, names, page.now, legal)

    with {:ok, cells} <- proved(held, fetched, rest, page.now, legal),
         {:ok, specs} <- specs(held, fetched, processes, page.now, true, legal) do
      connected? = Page.live?(socket)

      {cells, socket} =
        Enum.map_reduce(cells, socket, &updated(&1, &2, held, surface, connected?))

      # A connected contained cell takes its new inputs as a batch (spec/02 §3).
      batched =
        Enum.map(specs, fn spec ->
          inputs =
            Contained.inputs(held.validated, held.state, spec, Map.fetch!(fetched, spec.name))

          Contained.put(Map.fetch!(held.cells, spec.name), inputs, held)
        end)

      held = %{held | cells: Map.merge(held.cells, Map.new(cells ++ batched, &{&1.name, &1}))}
      socket = Page.put(socket, %{page | surfaces: Map.put(page.surfaces, surface, held)})

      # A pane's cells reach the first render through their container's init.
      if connected? or Map.has_key?(socket.assigns.macaw.surfaces, surface),
        do: socket,
        else: Panes.remounted(socket)
    else
      {:error, _faults} -> socket
    end
  end

  # What a cell holds of its last fetch: a pure cell's deliveries are its assigns', a
  # contained cell's its latest inputs'.
  @doc false
  @spec held_entry(Page.cell()) :: map()
  def held_entry(%{run: %{inputs: inputs}}),
    do: %{deliveries: inputs.deliveries, drawn: inputs.assigns.drawn}

  def held_entry(cell), do: %{deliveries: cell.assigns.deliveries, drawn: cell.assigns.drawn}

  # A cell's new outcome reaches its component only when it moved: connected, by
  # send_update/3 with the next sequence; before the socket connects, as the mounted
  # surface's init, which the first render reads.
  defp updated(cell, socket, held, surface, connected?) do
    old = Map.fetch!(held.cells, cell.name)

    cond do
      cell.assigns == old.assigns and cell.drawn == old.drawn ->
        {old, socket}

      connected? ->
        cell = %{cell | seq: old.seq + 1}

        Phoenix.LiveView.send_update(Macaw.Live.CellComponent,
          id: cell.instance,
          update: Panes.init(Page.get(socket), held, cell)
        )

        {cell, socket}

      true ->
        {cell, remounted(socket, surface, held, cell)}
    end
  end

  # A pane's surface isn't in the assign: `rendered/4` writes its container's init again.
  defp remounted(socket, surface, held, cell) do
    mounted = socket.assigns.macaw

    case Map.fetch(mounted.surfaces, surface) do
      {:ok, entry} ->
        init = Panes.init(Page.get(socket), held, cell)

        cells =
          Enum.map(entry.cells, fn
            %{instance: instance} = placed when instance == cell.instance ->
              %{placed | init: init}

            placed ->
              placed
          end)

        Phoenix.Component.assign(socket, :macaw, %{
          mounted
          | surfaces: Map.put(mounted.surfaces, surface, %{entry | cells: cells})
        })

      :error ->
        socket
    end
  end
end
