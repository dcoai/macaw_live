defmodule Macaw.Live do
  @moduledoc """
  Macaw's LiveView runtime (spec/00): a runtime around Macaw's pure values, never a second
  state model. `Macaw.State` stays the state, `Macaw.Surface.fetch/2` and `render/3` stay
  the fetch and the render, and a contained component stays a pure value with transitions;
  `macaw_live` decides only where these run and how changes travel (spec/00 §1).

  A host adds one `Macaw.Live.Supervisor` to its tree and **mounts a surface with one call**
  in its LiveView's `mount/3` (spec/01 §2), writing no `handle_event/3` and no
  `handle_info/2` for it:

      def mount(_params, _session, socket) do
        Macaw.Live.mount(socket, surface,
          live: MyApp.Macaw,
          sources: %{"services" => {%MyApp.Services{}, nil}},
          registry: MyApp.registry(),
          ceiling: 5_000
        )
      end

  This module also carries the host's calls on a mounted surface (spec/01 §6). Each takes
  a socket the runtime mounted; one it didn't is a wrong call.
  """

  alias Macaw.Live.{Clock, Env, Mounted, Page}
  alias Macaw.Surface

  @doc """
  Mounts a surface in a LiveView (spec/01 §2): `{:ok, socket}` with `socket.assigns.macaw`
  the `%Macaw.Live.Mounted{}` and the runtime's `%Macaw.Live.Page{}` in the socket's
  private data, or `{:error, faults}` with nothing started, attached or assigned.

  `surface` is what `Macaw.Surface.show/2` takes: a surface, a pipe from `new/1` or
  `build/2`, or attrs. `env` is `show/2`'s, less `now:` and `mode:` (the clock and the
  socket decide them), plus the runtime's keys: `live:` (required, the supervisor's name),
  `host:`, `persistence:`, `clock:`, `debounce:`, `tick:`, `stale_after:`, `first_wait:`,
  `max_heap:`, `cell_timeout:`, `render_timeout:`, `render_reductions:`, `navigation:` and
  `shared_key:`.

  What it does, in order: reads `env`; builds and validates the surface against the
  registry and sources; builds the state (`state:`, else `Macaw.State.new/2` with `host:`);
  fetches once with `Macaw.Surface.fetch/2` at the clock's now and builds each cell; attaches
  its hooks, once per socket however many surfaces it mounts (`:handle_event`,
  `:handle_info`, and `:handle_params` when a surface's persistence is `Url`), each halting
  on what is the runtime's and continuing on everything else.

  Its faults, every one at once, in this order: `show/2`'s for the first argument and the
  `env` keys it shares, as `show/2` words them; the runtime's keys (`{[:live], :required}`,
  `{[:live], {:not_running, name}}`, `{[key], {:type, :pos_integer}}`, `{[:debounce], {:type,
  :non_neg_integer}}`, `{[:clock], {:type, :clock}}`, `{[:navigation], {:type,
  :navigation}}`, `{[:persistence, :module], {:type, :persistence}}`, `{[:persistence, :to],
  :not_a_function}`, `{[:host], {:type, :map}}`, and `{[:persistence, :module], :not_routed}`
  for `Url` persistence in a LiveView not mounted at the router, where no `handle_params`
  runs); validation's, unchanged; then
  `Macaw.State.new/2`'s; then `{[:surface], {:mounted, name}}` for a name this socket
  already mounts. It never raises on a document, a source map or an env value.
  """
  @spec mount(Phoenix.LiveView.Socket.t(), surface, keyword()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | {:error, [Macaw.Layers.Fault.t(), ...]}
        when surface: Surface.t() | {:ok, Surface.t()} | {:error, list()} | keyword() | map()
  def mount(%Phoenix.LiveView.Socket{} = socket, surface, env) do
    page = Page.get(socket) || %Page{}

    with {:ok, surface, env} <- read(socket, surface, env),
         {:ok, validated} <- validate(surface, env),
         {:ok, state} <- state(validated, env),
         :ok <- unmounted(page, surface.name),
         {:ok, held, chrome} <- build(validated, state, env, Phoenix.LiveView.connected?(socket)) do
      name = surface.name
      page = page |> Page.put_surface(name, held) |> Map.put(:now, held.now)
      mounted = socket.assigns[:macaw] || %Mounted{}

      entry = %{
        chrome: chrome,
        cells: Enum.map(held.order, &mounted_cell(Map.fetch!(held.cells, &1)))
      }

      {socket, page} = hooks(socket, page, env)

      {:ok,
       socket
       |> Page.put(page)
       |> Phoenix.Component.assign(:macaw, %{
         mounted
         | surfaces: Map.put(mounted.surfaces, name, entry)
       })}
    end
  end

  @doc """
  `mount/3`, raising its faults as an `ArgumentError` for a host at boot: the socket, or
  the raise.
  """
  @spec mount!(Phoenix.LiveView.Socket.t(), term(), keyword()) :: Phoenix.LiveView.Socket.t()
  def mount!(socket, surface, env) do
    case mount(socket, surface, env) do
      {:ok, socket} ->
        socket

      {:error, faults} ->
        raise ArgumentError,
              "Macaw.Live.mount!/3: " <>
                Enum.map_join(faults, "; ", &Macaw.Layers.Fault.format(&1, root: "env"))
    end
  end

  # The first argument and the env, every fault of both at once: the surface's own (as
  # show/2 answers them for attrs or a pipe), then the env's.
  defp read(socket, surface, env) do
    {surface, s} =
      case surface do
        %Surface{} = surface -> {surface, []}
        {:ok, %Surface{} = surface} -> {surface, []}
        {:error, faults} when is_list(faults) and faults != [] -> {nil, faults}
        attrs -> built(Surface.new(attrs))
      end

    case {s, routed(socket, Env.judge(env))} do
      {[], {:ok, env}} -> {:ok, surface, env}
      {s, {:ok, _env}} -> {:error, s}
      {s, {:error, e}} -> {:error, s ++ e}
    end
  end

  # URL persistence restores through `handle_params`, which LiveView runs only for a view
  # mounted at the router: one that isn't can't persist in the URL, a fault, not a raise.
  defp routed(%Phoenix.LiveView.Socket{router: nil}, {:ok, env}) do
    if url?(env),
      do: {:error, [{[:persistence, :module], :not_routed}]},
      else: {:ok, env}
  end

  defp routed(_socket, judged), do: judged

  defp url?(env), do: Keyword.get(env[:persistence] || [], :module) == Macaw.State.Persistence.Url

  defp built({:ok, surface}), do: {surface, []}
  defp built({:error, faults}), do: {nil, faults}

  defp validate(surface, env),
    do: Surface.validate(surface, env[:registry], env[:sources])

  # `state:` when given, of this surface; else every source at its initial value with the
  # host's values.
  defp state(validated, env) do
    case env[:state] do
      nil -> Macaw.State.new(validated, host: env[:host])
      state -> Macaw.State.resolve(validated, state)
    end
  end

  defp unmounted(page, name) do
    if Map.has_key?(page.surfaces, name),
      do: {:error, [{[:surface], {:mounted, name}}]},
      else: :ok
  end

  # The surface fetched once at the clock's now, its readers and chrome, and each cell
  # built in reading order.
  defp build(validated, state, env, connected?) do
    now = Clock.now(env[:clock])
    mode = if connected?, do: :live, else: :socketless
    fetch_env = fetch_env(env, state, now)

    with {:ok, readers} <- Surface.readers(validated, fetch_env),
         {:ok, chrome} <- Surface.chrome(validated, render_env(env, state, now, mode)),
         fetched = Surface.fetch(validated, fetch_env),
         {:ok, specs} <- Surface.cells(validated, fetched, render_env(env, state, now, mode)) do
      cells = Map.new(specs, &{&1.name, cell(&1)})

      {:ok,
       %{
         validated: validated,
         state: state,
         env: Keyword.put(env, :mode, mode),
         readers: readers,
         order: validated.order,
         cells: cells,
         now: now
       }, chrome}
    end
  end

  @doc false
  # What fetch/2 and readers/2 read of a mounted surface's env.
  @spec fetch_env(keyword(), Macaw.State.t(), DateTime.t()) :: keyword()
  def fetch_env(env, state, now) do
    env
    |> Keyword.take([:sources, :ceiling, :viewer, :width, :row_height, :timeout])
    |> Keyword.merge(now: now, state: state)
  end

  @doc false
  # What cells/3 and chrome/2 read: the mode the socket gives, and links only without one.
  @spec render_env(keyword(), Macaw.State.t(), DateTime.t(), :live | :socketless) :: keyword()
  def render_env(env, state, now, mode) do
    env
    |> Keyword.take([:theme, :heading_level, :width, :row_height])
    |> Keyword.merge(now: now, state: state, mode: mode)
    |> then(fn rendered ->
      if mode == :socketless and env[:links],
        do: Keyword.put(rendered, :links, env[:links]),
        else: rendered
    end)
  end

  defp cell(spec) do
    %{
      name: spec.name,
      instance: spec.instance,
      module: spec.module,
      kind: spec.kind,
      classes: spec.classes,
      assigns: spec.assigns,
      drawn: :ok,
      seq: 0,
      pending: nil,
      pid: nil,
      restarts: 0
    }
  end

  defp mounted_cell(cell) do
    %{
      instance: cell.instance,
      classes: cell.classes,
      init: %{
        module: cell.module,
        kind: cell.kind,
        assigns: cell.assigns,
        seq: cell.seq,
        drawn: cell.drawn
      }
    }
  end

  # The runtime's hooks, attached once per socket: events and messages always, params once
  # a surface persists in the URL.
  defp hooks(socket, page, env) do
    wanted = [:handle_event, :handle_info] ++ if(url?(env), do: [:handle_params], else: [])

    Enum.reduce(wanted -- page.hooks, {socket, page}, fn stage, {socket, page} ->
      {Phoenix.LiveView.attach_hook(socket, :macaw_live, stage, hook(stage)),
       %{page | hooks: [stage | page.hooks]}}
    end)
  end

  defp hook(:handle_event), do: &Page.handle_event/3
  defp hook(:handle_info), do: &Page.handle_info/2
  defp hook(:handle_params), do: &Page.handle_params/3
end
