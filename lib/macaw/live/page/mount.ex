defmodule Macaw.Live.Page.Mount do
  @moduledoc false
  # A surface's mount into the page (spec/01 §2 step 4, §3.3, spec/02 §1, spec/03 §9): the
  # surface fetched once at its mount's now, its readers and chrome, and every cell built.
  # Before the socket connects every cell is proved, its data read through the host's
  # source managers (`Macaw.Live.Reader`); connected, its readers subscribe to their
  # managers and the mount waits up to `first_wait:` for their answers, each contained
  # cell's process is started on its inputs and drawn `loading` until it answers.
  # The page's live settings are taken from its first mount, and a surface's derived
  # sources' engine is held by the page (spec/03 §3 stage 4).
  #
  # The cells are built and proved by `Macaw.Live.Page.Render`.

  alias Macaw.Live.{Data, Page, Pulse}
  alias Macaw.Live.Page.{Contained, Legal, Render}

  @doc false
  # A surface fetched once with `Macaw.Surface.fetch/2` at `now`, its readers and chrome,
  # and every cell built (spec/01 §2 step 4, §3.3): `{:ok, surface, chrome}`. Before the
  # socket connects every cell is proved; connected, each contained cell's process is
  # started with its inputs as its first batch and drawn `loading` until it answers
  # (spec/02 §1, spec/03 §9). Connected, its readers subscribe to their managers, and the
  # mount waits up to `first_wait:` for their answers: what answered is built with its
  # data, what didn't is drawn `loading` and rendered when it answers.
  @spec build(Page.t(), Macaw.Surface.Validated.t(), Macaw.State.t(), keyword(), DateTime.t()) ::
          {:ok, Page.t(), map(), Macaw.Surface.chrome()} | {:error, [Macaw.Layers.Fault.t(), ...]}
  def build(page, validated, state, env, now) do
    fetch_env = Page.fetch_env(env, state, now)

    with {:ok, readers} <- Macaw.Surface.readers(validated, fetch_env),
         {:ok, chrome} <- Macaw.Surface.chrome(validated, Page.render_env(env, state, now)) do
      held = %{
        validated: validated,
        state: state,
        env: env,
        readers: Data.by_cell(readers),
        order: validated.order,
        positions: validated.order |> Enum.with_index() |> Map.new(),
        cells: %{},
        now: now,
        derived: Macaw.Live.Env.derived(env),
        sizes: %{},
        ratios: %{},
        font: nil,
        plain: MapSet.new(),
        containers: Keyword.get(env, :containers, %{}),
        closed: false
      }

      {page, fetched} =
        if env[:mode] == :live,
          do: first(page, held, now),
          else: {page, fetch(page, held, validated, fetch_env)}

      with {:ok, held, chrome} <- built(held, fetched, chrome, now) do
        {:ok, page, held, chrome}
      end
    end
  end

  @doc false
  # A closed pane's surface mounted (spec/01 §8): its state held, its derived sources run
  # and nothing else. It has no cells, so no readers, no components and no contained
  # processes until it opens (`Macaw.Live.Page.Panes.open/2` builds it then, by `build/5`).
  @spec closed(Page.t(), Macaw.Surface.Validated.t(), Macaw.State.t(), keyword(), DateTime.t()) ::
          {:ok, Page.t(), map()}
  def closed(page, validated, state, env, now) do
    held = %{
      validated: validated,
      state: state,
      env: env,
      readers: %{},
      order: [],
      positions: %{},
      cells: %{},
      now: now,
      derived: Macaw.Live.Env.derived(env),
      sizes: %{},
      ratios: %{},
      font: nil,
      plain: MapSet.new(),
      containers: Keyword.get(env, :containers, %{}),
      closed: true
    }

    if env[:mode] == :live do
      page = %{configured(page, env) | now: now}
      name = validated.surface.name
      page = %{page | surfaces: Map.put(page.surfaces, name, held)}
      {page, _waiting} = engine(page, name, held)
      {:ok, Pulse.shown_engine(page, name), held}
    else
      {:ok, page, held}
    end
  end

  # A connected surface's first data (spec/03 §9): its readers subscribed to their
  # managers, their answers waited for up to `first_wait:`.
  defp first(page, held, now) do
    page = %{configured(page, held.env) | now: now}
    name = held.validated.surface.name
    # Held here already, so the page reads its readers while it waits; mount/3 puts it.
    page = %{page | surfaces: Map.put(page.surfaces, name, held)}
    # The bound armed before anything subscribes (macaw_live#37).
    deadline = Pulse.deadline(page, held.env[:first_wait])
    {page, _waiting} = Data.join(page, name, held, held.order)
    {page, _waiting} = engine(page, name, held)
    page = Pulse.await(page, deadline)
    page = page |> Pulse.shown_engine(name) |> Pulse.slides()
    {page, Data.entries(page, held, held.order)}
  end

  @doc false
  # A socketless fetch of a held surface's `validated` cells (spec/03 §9): `fetch/2` with
  # the host's source managers as its reader (`Macaw.Live.Reader`), each manager subscribed
  # first so the reads wait for the slowest, not their sum. A surface whose supervisor
  # isn't running fetches its sources directly.
  @spec fetch(Page.t(), map(), Macaw.Surface.Validated.t(), keyword()) :: map()
  def fetch(_page, held, validated, env) do
    live = held.env[:live]

    if Macaw.Live.Supervisor.running?(live) do
      reader =
        Macaw.Live.Reader.new(live, env[:sources],
          independent: independent(validated),
          timeout: env[:timeout],
          clock: held.env[:clock],
          tick: held.env[:tick],
          stale_after: held.env[:stale_after]
        )

      case Macaw.Surface.readers(validated, env) do
        {:ok, readers} -> Macaw.Live.Reader.prefetch(reader, readers)
        {:error, _faults} -> :ok
      end

      Macaw.Surface.fetch(validated, Keyword.put(env, :manager, {Macaw.Live.Reader, reader}))
    else
      Macaw.Surface.fetch(validated, env)
    end
  end

  # The names of the sources a surface's slots read that declare themselves
  # viewer-independent.
  defp independent(validated) do
    for {_name, cell} <- validated.cells,
        {_slot, %{source: source, description: %{viewer_independent: true}}} <- cell.slots,
        is_binary(source),
        uniq: true,
        do: source
  end

  # A surface's derived sources' engine held by the page (spec/03 §3 stage 4), and its
  # readers of the sources it reads subscribed to their managers. A pane opening keeps the engine
  # it ran while closed.
  defp engine(%Page{derived: running} = page, name, held) do
    case held.env[:derived] do
      nil ->
        {page, MapSet.new()}

      _engine when is_map_key(running, name) ->
        {page, MapSet.new()}

      engine ->
        derived = %{
          engine: engine,
          outputs: Macaw.Data.Derived.Engine.outputs(engine),
          status: Macaw.Data.Derived.Engine.status(engine),
          timer: nil
        }

        Data.join_engine(%{page | derived: Map.put(page.derived, name, derived)}, name, held)
    end
  end

  # The page's live settings, taken from its first mount.
  defp configured(%Page{config: []} = page, env),
    do: %{
      page
      | config: Keyword.take(env, [:live, :clock, :tick, :timeout, :debounce, :event_budget])
    }

  defp configured(page, _env), do: page

  # Every cell built from its entry: before the socket connects, every cell proved;
  # connected, each contained cell's process started and the rest proved. Its controls'
  # legal values are read once for them all (spec/01 §5.3).
  defp built(held, fetched, chrome, now) do
    validated = held.validated
    legal = Legal.offer(held, validated.order, now, %{})

    {processes, rest} =
      if held.env[:mode] == :live,
        do: Enum.split_with(validated.order, &Render.contained?(validated, &1)),
        else: {[], validated.order}

    with {:ok, proved} <- Render.proved(held, fetched, rest, now, legal),
         {:ok, started} <- started(held, fetched, processes, now, legal) do
      cells = Map.new(proved ++ started, &{&1.name, &1})
      {:ok, %{held | cells: cells}, chrome}
    end
  end

  # The named contained cells of a connected mount, each with its process started on its
  # inputs and drawn `loading` until its first proved value (spec/02 §1).
  defp started(_held, _fetched, [], _now, _legal), do: {:ok, []}

  defp started(held, fetched, names, now, legal) do
    with {:ok, specs} <- Render.specs(held, fetched, names, now, true, legal) do
      {:ok,
       Enum.map(specs, fn spec ->
         inputs =
           Contained.inputs(held.validated, held.state, spec, Map.fetch!(fetched, spec.name))

         cell = %{
           Render.outcome(held, spec, {:ok, spec.assigns, nil})
           | drawn: :loading,
             run: Contained.run(inputs)
         }

         Contained.start(cell, held, Render.limit(held, spec.name))
       end)}
    end
  end
end
