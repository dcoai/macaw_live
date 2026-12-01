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

  **The wire is encoded with OTP's `:json`** (spec/07 §10): a host configures Elixir's
  `JSON`, which has the three functions Phoenix asks of its JSON library, as Phoenix's
  JSON library, where Jason costs about four times the reductions on every viewer's every
  diff. `info/1` reports the library in use.

      # config/config.exs
      config :phoenix, :json_library, JSON

  **A page holds no rows** (spec/03 §2.2): its readers' rows are their source managers'
  tables', so an idle page's process is its state and its reads. LiveView hibernates a page
  idle for its endpoint's `hibernate_after` (15,000 ms by default), which compacts its
  heap; a host keeping many idle pages may lower it:

      # config/config.exs
      config :my_app, MyAppWeb.Endpoint, live_view: [hibernate_after: 5_000]

  **A live table's scroll is its state** (spec/05 §10): the surface's hook moves a live
  table's range with the table's own `range` event, which sets its `<cell>.first` state as
  its sort sets `sort`. A host persisting that state persists the scroll position with it:
  persisted in the URL (`Macaw.State.Persistence.Url`), the address carries the first row
  shown, so a reload or a shared link opens the table where it was. That is the host's
  choice, made with its persistence's names.

  This module also carries the host's calls on a mounted surface (spec/01 §6). Each takes
  a socket the runtime mounted; one it didn't is a wrong call.
  """

  import Kernel, except: [apply: 3]

  alias Macaw.Data.Clock
  alias Macaw.Live.{Env, Mounted, Page}
  alias Macaw.Surface

  @doc """
  Mounts a surface in a LiveView (spec/01 §2): `{:ok, socket}` with `socket.assigns.macaw`
  the `%Macaw.Live.Mounted{}` and the runtime's `%Macaw.Live.Page{}` in the socket's
  private data, or `{:error, faults}` with nothing started, attached or assigned.

  `surface` is what `Macaw.Surface.show/2` takes: a surface, a pipe from `new/1` or
  `build/2`, or attrs. `env` is `show/2`'s, less `now:` and `mode:` (the clock and the
  socket decide them), plus the runtime's keys: `live:` (required, the supervisor's name),
  `host:`, `persistence:`, `clock:`, `debounce:`, `tick:`, `stale_after:`, `first_wait:`,
  `max_heap:`, `cell_timeout:`, `render_timeout:`, `render_reductions:`, `navigation:`,
  `shared_key:`, `page:` and `viewer_id:` (the instances of the `:page` and `:viewer`
  scopes), `session_persistence:` and `viewer_persistence:` (each `[module: module,
  carrier: carrier]`, the host's persistence of `:session` and `:viewer` state, spec/04
  §5), and `derived:`, a `Macaw.Data.Derived.Engine` whose sources, each by the
  name of its one-element path, the surface binds as any other source and the page runs in
  its pulses (spec/03 §3 stage 4), `event_budget:`, the visit's event budget
  (`[per_second: 20, burst: 40]` unless given, or `:unlimited`; spec/01 §5.1,
  `Macaw.Live.Visit.Budget`), and `overlays:`, the host's policy for each source the
  surface's `add` and `remove` actions change (`Macaw.State.new/2`'s, macaw spec/13 §3.1;
  `%{}` unless given): its row rules, whether this viewer may write, where the changes
  are held (`:visit` or `:session`), its params' filters and its cap. The visit holds the
  changes (spec/01 §5.4, spec/04 §5); a URL never carries them.

  What it does, in order: reads `env`; builds and validates the surface against the
  registry and sources; builds the state (`state:`, else `Macaw.State.new/2` with `host:`,
  `overlays:` and `instances:`); puts its `:viewer` values from the host's carrier, its `:session`
  values from its transport's `Macaw.Live.Visit` (or the carrier, before the socket
  connects) and, connected, its `:page` values the page's (spec/04 §5);
  fetches once with `Macaw.Surface.fetch/2` at the clock's now and builds each cell; attaches
  its hooks, once per socket however many surfaces it mounts (`:handle_event`,
  `:handle_info`, and `:handle_params` when a surface's persistence is `Url`), each halting
  on what is the runtime's and continuing on everything else.

  Its faults, every one at once, in this order: `show/2`'s for the first argument and the
  `env` keys it shares, as `show/2` words them; the runtime's keys (`{[:live], :required}`,
  `{[:live], {:not_running, name}}`, `{[key], {:type, :pos_integer}}`, `{[:debounce], {:type,
  :non_neg_integer}}`, `{[:clock], {:type, :clock}}`, `{[:navigation], {:type,
  :navigation}}`, `{[:persistence, :module], {:type, :persistence}}`, `{[:persistence, :to],
  :not_a_function}`, `{[:host], {:type, :map}}`, `{[:derived], {:type, :engine}}`, `{[:event_budget], {:type,
  :event_budget}}`, `{[:event_budget, key], :unknown_key}`, `{[:event_budget, key], {:type,
  :pos_integer}}`, and
  `{[:persistence, :module], :not_routed}`
  for `Url` persistence in a LiveView not mounted at the router, where no `handle_params`
  runs); validation's, unchanged; then
  `Macaw.State.new/2`'s; then `{[:surface], {:mounted, name}}` for a name this socket
  already mounts; then the asset store's, `{[:assets], {:store, reason}}`, or a hand-built
  theme's name, `{[:theme, :name], {:type, :word}}` (every stylesheet of the surface's
  layout, theme and cells is registered before its first render, spec/06 §2.1); then
  `{[:shortcuts, key], {:duplicate_shortcut, key, [id, id]}}` for a key two shortcuts
  share across the page's mounted cells (spec/05 §6). It never raises on a document, a
  source map or an env value.
  """
  @spec mount(Phoenix.LiveView.Socket.t(), surface, keyword()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | {:error, [Macaw.Base.Fault.t(), ...]}
        when surface: Surface.t() | {:ok, Surface.t()} | {:error, list()} | keyword() | map()
  def mount(%Phoenix.LiveView.Socket{} = socket, surface, env),
    do: mount_surface(socket, surface, env, [])

  # A surface mounted: by mount/3, or as a page's (`mount_page/3`) with `opts`:
  # `containers:`, its container cells' panes; `closed: true` for a pane its container
  # doesn't show, its state held and nothing built (spec/01 §8); `listed: false` for a
  # pane, which reaches the template through its container's cell, not `@macaw`'s
  # surfaces.
  defp mount_surface(socket, surface, env, opts) do
    with {:ok, page, held} <- held(socket, Page.get(socket) || %Page{}, surface, env, opts),
         do: built(socket, page, held, opts)
  end

  # A surface's mount up to its state (spec/01 §2): read, validated and its state as it
  # first renders, its scopes' owners' values put (spec/04 §4, §5). `{:ok, page, held}`,
  # the page holding what the scopes joined, or the mount's faults.
  defp held(socket, page, surface, env, opts) do
    with {:ok, surface, env} <- read(socket, surface, env),
         env = Keyword.put(env, :containers, Keyword.get(opts, :containers, %{})),
         {:ok, validated} <- validate(surface, env),
         name = validated.surface.name,
         {:ok, state} <- initial_state(validated, env, socket, page),
         :ok <- unmounted(page, name),
         # Its :viewer, :session and :page owners' values, put before the first render
         # (spec/04 §5).
         {page, state} = Macaw.Live.Page.Scopes.mounted(page, name, state, env, socket),
         # Its `:shared` owner's values, put before the first render (spec/04 §4).
         {state, shared} =
           Macaw.Live.Page.Mirrors.joined(
             validated,
             state,
             env,
             Phoenix.LiveView.connected?(socket)
           ) do
      {:ok, page, %{name: name, validated: validated, env: env, state: state, shared: shared}}
    end
  end

  # A surface's mount from its state on (spec/01 §2 steps 3-5): its sheets, shortcuts,
  # cells and hooks, the surface held by the page and listed in `@macaw` unless `opts` say
  # not.
  defp built(socket, page, %{name: name, validated: validated, env: env} = held, opts) do
    %{state: state, shared: shared} = held

    with {:ok, sheets} <- Macaw.Live.Assets.register(env[:live], validated, env, state),
         {:ok, shortcuts} <-
           shortcuts(
             page.shortcuts,
             Map.put(page.shortcuts.declared, name, declared(validated))
           ),
         {:ok, page, held, chrome} <-
           build(page, validated, state, env, Phoenix.LiveView.connected?(socket), opts) do
      page = page |> Page.put_surface(name, held) |> Map.put(:now, held.now)
      page = Macaw.Live.Page.Mirrors.put(page, shared)
      page = %{page | shortcuts: shortcuts}
      mounted = socket.assigns[:macaw] || %Mounted{}

      surfaces =
        if Keyword.get(opts, :listed, true),
          do:
            Map.put(mounted.surfaces, name, %{
              chrome: chrome,
              cells: Macaw.Live.Page.Panes.cells(page, held)
            }),
          else: mounted.surfaces

      {socket, page} = hooks(socket, page, env)
      page = stream(socket, page)

      {:ok,
       socket
       |> Page.put(page)
       |> Phoenix.Component.assign(:macaw, %{
         mounted
         | surfaces: surfaces,
           shortcuts: listed(shortcuts),
           sheets: mounted.sheets ++ [{name, sheets}],
           stream: page.stream && Map.take(page.stream, [:topic, :token])
       })}
    end
  end

  @doc """
  Mounts a page (spec/01 §8): `{:ok, socket}`, or `{:error, faults}` with nothing kept.
  `page` is a `%Macaw.Page{}`; `env` is `mount/3`'s, plus `surfaces:` (required, the
  surfaces its regions may name, by name) and `pages:` (the pages its `navigate` actions
  may name, `%{}` by default), the host's pages as `validate_pages/1` validated them once,
  at boot or load. The page's path is the `:page` instance unless `page:` gives one.

  What it does, in order: judges `env` as `mount/3` does; validates the page with
  `Macaw.Page.validate/3`, which builds its DAG across every process the runtime will
  place its nodes in and refuses a cycle, a cycle through a persistent region among them,
  naming it (`{:cycle, nodes}`, macaw spec/03 §6.2); connected, registers the page by its
  transport in the supervisor's `Registry` (spec/04 §3); mounts every surface of each
  region that isn't persistent in this process, panes among them, in page order
  (`Macaw.Page.surfaces/1`), by `mount/3`'s steps, a pane its container doesn't show
  mounted closed: its state held and its exports published, no cell built until it opens
  (spec/01 §8); then, connected, puts each export its own mirrors read into them, opens its
  exports edge to the persistent regions' mirrors, joins the exports of each persistent
  region it reads, and tells each persistent region of the transport that it is there.

  A persistent region is a `Macaw.Live.Region` of its own process, which the page's
  template renders with `Macaw.Live.Region.live_render/2`; it asks the page for its content
  and joins its edges (spec/04 §3). Only exports cross processes (spec/04 §6). A pane
  reaches the template through its container's cell, never as a surface of `@macaw`. Each
  `navigate` step a cell's event takes goes to the `navigation:` behavior after the
  event's renders (spec/01 §9, `Macaw.Live.Navigation`).

  Its faults, every one at once: `{[], {:type, :keyword}}` for an `env` that isn't a keyword
  list, `{[:page], {:type, :page}}` for a page that isn't one; `mount/3`'s for the env, with
  `{[:pages], {:type, :map}}` for `pages:` that aren't a map and `{[:pages, name], {:type,
  :validated_page}}` for one that isn't `validate_pages/1`'s under its own name; then
  `Macaw.Page.validate/3`'s; then `{[:page], :mounted}` for a socket that mounts a page
  already; then each surface's `mount/3` faults at `[:regions, region, i | path]`.
  """
  @spec mount_page(Phoenix.LiveView.Socket.t(), term(), term()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | {:error, [Macaw.Base.Fault.t(), ...]}
  def mount_page(%Phoenix.LiveView.Socket{} = socket, page, env) do
    with {:ok, page, given, judged, env, pages} <- page_env(page, env),
         {:ok, validated} <- Macaw.Page.validate(page, judged[:registry], given),
         :ok <- unplaced(socket) do
      # Each surface mounts with the env as given, which mount/3 judges.
      env = if env[:page], do: env, else: Keyword.put(env, :page, page.path)
      transport = if Phoenix.LiveView.connected?(socket), do: socket.transport_pid
      held = Page.get(socket) || %Page{}
      place = Macaw.Live.Page.Edges.page(validated, env, transport)
      # The host's validated targets, which `Macaw.Live.Navigation.follow/3` reads.
      place = Map.put(place, :pages, pages)
      held = %{held | place: place}

      held =
        if transport,
          do: Macaw.Live.Page.Scopes.register_page(held, env[:live], transport),
          else: held

      case mount_regions(Page.put(socket, held), validated, env) do
        {:ok, socket} when is_pid(transport) ->
          {:ok, socket |> Macaw.Live.Page.Edges.ready() |> Macaw.Live.Page.Edges.announce()}

        {:ok, socket} ->
          {:ok, socket}

        {:error, faults} ->
          if transport,
            do:
              Registry.unregister(
                Macaw.Live.Supervisor.child(env[:live], :registry),
                {:page, transport}
              )

          {:error, faults}
      end
    end
  end

  # The page judged and the env split: the keys `Macaw.Page.validate/3` takes, with the
  # env's sources and the validated targets' pages, the rest, judged as mount/3 judges it
  # and as given, and the validated targets.
  defp page_env(page, env) do
    page_faults = if match?(%Macaw.Page{}, page), do: [], else: [{[:page], {:type, :page}}]

    if is_list(env) and Keyword.keyword?(env) do
      {given, rest} = Keyword.split(env, [:surfaces, :pages])
      {pages, pages_faults} = targets(Keyword.get(given, :pages, %{}))

      case {page_faults ++ pages_faults, Env.judge(rest)} do
        {[], {:ok, judged}} ->
          given =
            given
            |> Keyword.put(:pages, Map.new(pages, fn {name, v} -> {name, v.page} end))
            |> Keyword.put(:sources, judged[:sources])

          {:ok, page, given, judged, rest, pages}

        {faults, {:ok, _rest}} ->
          {:error, faults}

        {faults, {:error, more}} ->
          {:error, faults ++ more}
      end
    else
      {:error, [{[], {:type, :keyword}}] ++ page_faults}
    end
  end

  # A mount's `pages:`, `validate_pages/1`'s answer: each a validated page under its name.
  defp targets(%{} = pages) when not is_struct(pages) do
    faults =
      for {name, value} <- Enum.sort(pages),
          not match?(%Macaw.Page.Validated{page: %Macaw.Page{name: ^name}}, value),
          do: {[:pages, name], {:type, :validated_page}}

    {pages, faults}
  end

  defp targets(_other), do: {%{}, [{[:pages], {:type, :map}}]}

  @doc """
  The host's pages validated once (spec/01 §9), at boot or when they load, for
  `mount_page/3`'s `pages:`: `{:ok, %{name => %Macaw.Page.Validated{}}}`, or `{:error,
  faults}`, every page's at once. A host holds the answer and passes it to each mount, so
  no navigation validates a page again (`Macaw.Live.Navigation.follow/3`), and nothing of
  it is global.

  `env` holds `pages:` (required, a map of name to `%Macaw.Page{}`, each under its own
  name), `surfaces:` (required, the surfaces their regions may name, by name), `sources:`
  (required) and `registry:` (the built-in registry unless given), as `mount_page/3` takes
  them. Each page is validated with `Macaw.Page.validate/3` against the others as its
  `navigate` targets, as macaw spec/07 §2 validates a document when it loads.

  Its faults: `{[], {:type, :keyword}}` for an `env` that isn't a keyword list; `{[key],
  :required}` and `{[key], {:type, :map}}` for `pages:`, `surfaces:` and `sources:`;
  `{[:registry], {:type, :registry}}`; `{[key], :unknown_key}` for any other key; then each
  page's validation faults at `[:pages, name | path]`.
  """
  @spec validate_pages(term()) ::
          {:ok, %{String.t() => Macaw.Page.Validated.t()}}
          | {:error, [Macaw.Base.Fault.t(), ...]}
  def validate_pages(env) do
    with {:ok, pages, given, registry} <- pages_env(env) do
      Enum.reduce(Enum.sort(pages), {%{}, []}, fn {name, page}, {done, faults} ->
        case Macaw.Page.validate(page, registry, given) do
          {:ok, validated} ->
            {Map.put(done, name, validated), faults}

          {:error, more} ->
            {done, faults ++ for({path, reason} <- more, do: {[:pages, name | path], reason})}
        end
      end)
      |> case do
        {validated, []} -> {:ok, validated}
        {_validated, faults} -> {:error, faults}
      end
    end
  end

  @pages_env [:pages, :surfaces, :sources, :registry]

  defp pages_env(env) do
    if is_list(env) and Keyword.keyword?(env) do
      unknown = for {key, _value} <- env, key not in @pages_env, do: {[key], :unknown_key}
      maps = for key <- [:pages, :surfaces, :sources], fault <- map(env, key), do: fault

      registry =
        case Keyword.fetch(env, :registry) do
          {:ok, %Macaw.Registry{} = registry} -> {:ok, registry}
          {:ok, _other} -> {:error, [{[:registry], {:type, :registry}}]}
          :error -> {:ok, Macaw.Registry.from_config!([])}
        end

      case {unknown ++ maps, registry} do
        {[], {:ok, registry}} ->
          given = Keyword.take(env, [:pages, :surfaces, :sources])
          {:ok, env[:pages], given, registry}

        {faults, {:ok, _registry}} ->
          {:error, Macaw.Base.Fault.sort(faults)}

        {faults, {:error, more}} ->
          {:error, Macaw.Base.Fault.sort(faults ++ more)}
      end
    else
      {:error, [{[], {:type, :keyword}}]}
    end
  end

  defp map(env, key) do
    case Keyword.fetch(env, key) do
      {:ok, %{} = map} when not is_struct(map) -> []
      {:ok, _other} -> [{[key], {:type, :map}}]
      :error -> [{[key], :required}]
    end
  end

  defp unplaced(socket) do
    case Page.get(socket) do
      %Page{place: %{}} -> {:error, [{[:page], :mounted}]}
      _other -> :ok
    end
  end

  # Every surface of each region that isn't persistent mounted in this process, panes
  # among them, in page order (`Macaw.Page.surfaces/1`), so a container's surface is
  # held before its panes; a pane its container doesn't show mounted closed (spec/01 §8).
  # On a surface's faults, every surface mounted before it is unmounted again.
  defp mount_regions(socket, validated, env) do
    persistent =
      for {name, %Macaw.Region{persistent: true}} <- validated.stack.regions, do: name

    entries =
      for %{at: [:regions, region | _]} = e <- validated.surfaces, region not in persistent, do: e

    containers = Macaw.Live.Page.Panes.containers(entries)
    page = Page.get(socket)

    socket =
      Page.put(socket, %{
        page
        | place: Map.put(page.place, :panes, Macaw.Live.Page.Panes.parents(containers))
      })

    if Phoenix.LiveView.connected?(socket),
      do: mount_entries(socket, entries, &mount_entry(&1, &2, env, containers)),
      else: socketless(socket, validated, entries, env, containers)
  end

  # Each entry mounted in turn by `mount`, mount/3's steps; on an entry's faults, every
  # surface mounted before it is unmounted again.
  defp mount_entries(socket, entries, mount) do
    Enum.reduce_while(entries, {:ok, socket, []}, fn entry, {:ok, socket, done} ->
      case mount.(socket, entry) do
        {:ok, socket} ->
          {:cont, {:ok, socket, [entry.surface | done]}}

        {:error, faults} ->
          # Their cells stopped and their edges left; the socket itself is dropped.
          Enum.reduce(done, socket, fn name, socket -> elem(unmount(socket, name), 1) end)
          {:halt, {:error, for({path, reason} <- faults, do: {entry.at ++ path, reason})}}
      end
    end)
    |> case do
      {:ok, socket, _done} -> {:ok, Macaw.Live.Page.Panes.remounted(socket)}
      {:error, faults} -> {:error, faults}
    end
  end

  # The page's surfaces before the socket connects (spec/01 §8): every entry's state built
  # first, as its mount builds it, the page's pulse run once over them
  # (`Macaw.Page.Pulse.new/3`), a persistent region's surfaces at their initial values,
  # and each entry then built from the state the pulse answers, so every mirror holds its
  # export's value in the first render. Nothing runs that a connected mount would start.
  defp socketless(socket, validated, entries, env, containers) do
    with {:ok, page, held} <- states(socket, entries, env, containers),
         {:ok, filled} <- pulsed(socket, page, validated, held, env) do
      held =
        Map.new(held, fn {_entry, h} -> {h.name, %{h | state: Map.fetch!(filled, h.name)}} end)

      mount = fn socket, entry -> built_entry(socket, entry, Map.fetch!(held, entry.surface)) end
      mount_entries(Page.put(socket, page), entries, mount)
    end
  end

  # Each entry's state as its mount builds it, the page threaded through, or the first
  # entry's faults at its path.
  defp states(socket, entries, env, containers) do
    Enum.reduce_while(entries, {:ok, Page.get(socket), []}, fn entry, {:ok, page, done} ->
      opts = [containers: Map.get(containers, entry.surface, %{})]

      case held(socket, page, entry.validated, env, opts) do
        {:ok, page, held} ->
          {:cont, {:ok, page, done ++ [{entry, held}]}}

        {:error, faults} ->
          {:halt, {:error, for({path, reason} <- faults, do: {entry.at ++ path, reason})}}
      end
    end)
  end

  # The page's pulse run once over its surfaces' states (macaw spec/03 §6.3): this
  # process's, and each persistent region's surface at its initial values, as the region
  # holds nothing until the socket connects. Each state as the pulse answers it, by name.
  defp pulsed(socket, page, validated, held, env) do
    own = Map.new(held, fn {_entry, h} -> {h.name, h.state} end)
    others = for %{surface: name} = e <- validated.surfaces, not Map.has_key?(own, name), do: e

    with {:ok, judged} <- Env.judge(env),
         {:ok, states} <- initial_states(others, judged, socket, page, own),
         {:ok, pulse} <- Macaw.Page.Pulse.new(validated, states) do
      {:ok, Macaw.Page.Pulse.states(pulse)}
    end
  end

  # Each entry's initial state, as its own mount would start it, added to `states`.
  defp initial_states([], _env, _socket, _page, states), do: {:ok, states}

  defp initial_states([entry | entries], env, socket, page, states) do
    with {:ok, state} <- initial_state(entry.validated, env, socket, page),
         do: initial_states(entries, env, socket, page, Map.put(states, entry.surface, state))
  end

  @doc false
  # One surface of a page's (`Macaw.Page.surfaces/1`'s entry) mounted by mount/3's steps
  # in a holder whose place names its panes' containers (`place.panes`): with its own
  # containers' panes, closed when its container doesn't show it, and listed in `@macaw`'s
  # surfaces only when it is a region's, a pane reaching the template through its
  # container's cell (spec/01 §8). The page's own regions and a persistent region's
  # content mount by it.
  @spec mount_entry(Phoenix.LiveView.Socket.t(), map(), keyword(), map()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | {:error, [Macaw.Base.Fault.t(), ...]}
  def mount_entry(socket, entry, env, containers) do
    page = Page.get(socket)
    name = entry.surface

    opts = [
      containers: Map.get(containers, name, %{}),
      closed: not Macaw.Live.Page.Panes.open?(page, page.place.panes, name),
      listed: entry.container == nil
    ]

    mount_surface(socket, entry.validated, env, opts)
  end

  # An entry whose state is built already (`socketless/5`): built from it, its page the
  # socket's, by mount_entry/4's options.
  defp built_entry(socket, entry, held) do
    page = Page.get(socket)

    opts = [
      closed: not Macaw.Live.Page.Panes.open?(page, page.place.panes, entry.surface),
      listed: entry.container == nil
    ]

    built(socket, page, held, opts)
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
                Enum.map_join(faults, "; ", fn fault ->
                  Macaw.Base.Fault.format(fault, root: "env", words: &Macaw.Layers.Words.words/1)
                end)
    end
  end

  @doc """
  The function component a template renders a mounted surface with (spec/01 §3.1),
  `Macaw.Live.Surface.render/1`: attributes `macaw` (the `%Macaw.Live.Mounted{}`) and
  `name` (a mounted surface's name), both required.

      <Macaw.Live.surface macaw={@macaw} name="status" />
  """
  @spec surface(map()) :: Phoenix.LiveView.Rendered.t()
  defdelegate surface(assigns), to: Macaw.Live.Surface, as: :render

  @doc """
  The page's stylesheet links (spec/06 §2.3), `Macaw.Live.Assets.links/1`, placed once by
  the host in its layout: attribute `macaw` (the `%Macaw.Live.Mounted{}`), required.

      <Macaw.Live.stylesheets macaw={@macaw} />
  """
  @spec stylesheets(map()) :: Phoenix.LiveView.Rendered.t()
  defdelegate stylesheets(assigns), to: Macaw.Live.Assets, as: :links

  @doc """
  The page's shortcuts dialog (spec/05 §6), `Macaw.Live.Shortcuts.dialog/1`, placed once
  by the host: attribute `macaw` (the `%Macaw.Live.Mounted{}`), required.

      <Macaw.Live.shortcuts macaw={@macaw} />
  """
  @spec shortcuts(map()) :: Phoenix.LiveView.Rendered.t()
  defdelegate shortcuts(assigns), to: Macaw.Live.Shortcuts, as: :dialog

  @doc """
  The mounted surface's state (spec/01 §6): `{:ok, %Macaw.State{}}`, or `:error` for a name
  not mounted.
  """
  @spec state(Phoenix.LiveView.Socket.t(), String.t()) :: {:ok, Macaw.State.t()} | :error
  def state(%Phoenix.LiveView.Socket{} = socket, surface) do
    case Map.fetch((Page.get(socket) || %Page{}).surfaces, surface) do
      {:ok, held} -> {:ok, held.state}
      :error -> :error
    end
  end

  @doc """
  A host's or the system's `%Macaw.Data.Event{}` (initiator `:system`) applied to a mounted
  surface by the event path from its step 3 (spec/01 §5, §6): applied, persisted, and only
  what it affects rendered. `{:ok, socket}`, or `{:error, faults}` with nothing changed:
  `{[:surface], {:not_mounted, name}}` for a name not mounted, `{[:event], {:type, :event}}`
  for what isn't an event, and the state's faults.
  """
  @spec apply(Phoenix.LiveView.Socket.t(), String.t(), term()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | {:error, [Macaw.Base.Fault.t(), ...]}
  def apply(%Phoenix.LiveView.Socket{} = socket, surface, event) do
    with {:ok, held} <- mounted(socket, surface),
         {:ok, event} <- event(event) do
      Page.apply_event(socket, surface, event, Clock.now(held.env[:clock]))
    end
  end

  defp event(%Macaw.Data.Event{} = event), do: {:ok, event}
  defp event(_other), do: {:error, [{[:event], {:type, :event}}]}

  @doc """
  The mounted surface's sources replaced (spec/01 §6): its readers rebuilt, and only the
  cells reading a source whose entry changed fetched again, a slot whose source is gone or
  malformed drawn `invalid` as `Macaw.Surface.fetch/2` draws it. `{:ok, socket}`, or
  `{:error, faults}`: `{[:surface], {:not_mounted, name}}`, `{[:sources], {:type, :map}}`.
  """
  @spec put_sources(Phoenix.LiveView.Socket.t(), String.t(), term()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | {:error, [Macaw.Base.Fault.t(), ...]}
  def put_sources(%Phoenix.LiveView.Socket{} = socket, surface, sources) do
    with {:ok, held} <- mounted(socket, surface),
         :ok <- sources(sources) do
      old = held.env[:sources]

      moved =
        for name <- Enum.uniq(Map.keys(old) ++ Map.keys(sources)),
            old[name] != sources[name],
            do: name

      env = Keyword.put(held.env, :sources, sources)
      page = Page.get(socket)
      now = page.now || held.now

      readers =
        case Surface.readers(held.validated, Page.fetch_env(env, held.state, now)) do
          {:ok, readers} -> readers
          {:error, _faults} -> Enum.flat_map(held.order, &Map.get(held.readers, &1, []))
        end

      cells =
        for {_cell, entries} <- held.readers,
            %{cell: cell} = reader <- entries ++ readers,
            reads?(reader, moved),
            uniq: true,
            do: cell

      socket =
        Page.put(socket, %{
          page
          | surfaces: Map.put(page.surfaces, surface, %{held | env: env})
        })

      {:ok,
       socket
       |> Macaw.Live.Pulse.resourced(surface, held, readers)
       |> Page.limits(surface)
       |> Macaw.Live.Pulse.ask(surface, cells)}
    end
  end

  defp sources(%{} = sources) when not is_struct(sources), do: :ok
  defp sources(_other), do: {:error, [{[:sources], {:type, :map}}]}

  defp reads?(%{reader: {kind, name, _request}}, moved) when kind in [:source, :derived],
    do: name in moved

  defp reads?(%{reader: {:invalid, _faults}}, _moved), do: true
  defp reads?(_reader, _moved), do: false

  @doc """
  A mounted surface unmounted (spec/01 §6): its cells stopped, its readers removed, its
  edges left and its entry removed from `%Macaw.Live.Mounted{}`. `{:ok, socket}`, or
  `{:error, [{[:surface], {:not_mounted, name}}]}`; every other surface runs on.
  """
  @spec unmount(Phoenix.LiveView.Socket.t(), String.t()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | {:error, [Macaw.Base.Fault.t(), ...]}
  def unmount(%Phoenix.LiveView.Socket{} = socket, surface) do
    with {:ok, _held} <- mounted(socket, surface) do
      page = Page.drop_surface(Page.get(socket), surface)

      # Fewer shortcuts never clash.
      {:ok, shortcuts} = shortcuts(page.shortcuts, Map.delete(page.shortcuts.declared, surface))
      page = %{page | shortcuts: shortcuts}
      mounted = socket.assigns.macaw

      {:ok,
       socket
       |> Page.put(page)
       |> Phoenix.Component.assign(:macaw, %{
         mounted
         | surfaces: Map.delete(mounted.surfaces, surface),
           shortcuts: listed(shortcuts),
           sheets: List.keydelete(mounted.sheets, surface, 0)
       })}
    end
  end

  @doc """
  Announces that a source's data changed (spec/03 §7), by the name the host maps it under
  in its `sources:`, the one name a writer and a page share: every source manager of the
  supervisor `live` of that name reads again what `what` names, once for a burst, and
  tells the pages whose windows the read changes.

      :ok = Macaw.Live.notify(MyApp.Macaw, "services")
      :ok = Macaw.Live.notify(MyApp.Macaw, "readings", {:range, from, to})
      :ok = Macaw.Live.notify(MyApp.Macaw, "services", {:identities, [42]})

  `what` is a change notice's (macaw_data's `Macaw.Data.Source.Change`): `{:range, from,
  to}`, the window field's values from `from` up to but not including `to`, either `nil`
  for open; `{:identities, ids}`, the rows of those identities wherever they lie; or
  `:all`, everything held (the default).

  `:ok`, or `{:error, faults}`, every fault at once: `{[:live], {:not_running, live}}`,
  `{[:name], {:type, :string}}`, `Change.new/2`'s faults of `what` (`{[:what], ...}`), or
  `{[:notify], {:broadcast, reason}}` for a transport that answered an error.
  """
  @spec notify(atom(), String.t(), Macaw.Data.Source.Change.what()) ::
          :ok | {:error, [Macaw.Base.Fault.t(), ...]}
  def notify(live, name, what \\ :all) do
    faults =
      if(Macaw.Live.Supervisor.running?(live), do: [], else: [{[:live], {:not_running, live}}]) ++
        if(is_binary(name), do: [], else: [{[:name], {:type, :string}}]) ++
        case Macaw.Data.Source.Change.new(name, what) do
          {:ok, _change} -> []
          {:error, faults} -> faults
        end

    case faults do
      [] ->
        topic = Macaw.Live.Notify.topic(live, :source, name)

        case Macaw.Live.Notify.broadcast(live, topic, {:macaw_data, :changed, name, what}) do
          :ok -> :ok
          {:error, reason} -> {:error, [{[:notify], {:broadcast, reason}}]}
        end

      faults ->
        {:error, faults}
    end
  end

  @doc """
  The runtime's present state (spec/01 §6): per surface its state values, whether it is
  shown (a closed pane isn't, spec/01 §8), its last navigation step's faults (spec/01 §9),
  its last theme relink's faults (`theme`, spec/06 §2.4),
  and per cell its drawn state, crash reason, process, restarts and last sequence; the
  readers' statuses by source and reader (`sources`); the turns' state; the edges'
  sequences, and the values a mirror dropped (spec/04 §1); `budget`, the visit's event
  budget as the page holds it, `:unlimited` or its rate, burst, the events it dropped,
  whether the last was dropped and the last one's fault (spec/01 §5.1); and `json_library`, the module Phoenix encodes the wire
  with (`Phoenix.json_library/0`), `JSON` as spec/07 §10 recommends.
  """
  @spec info(Phoenix.LiveView.Socket.t()) :: map()
  def info(%Phoenix.LiveView.Socket{} = socket),
    do:
      (Page.get(socket) || %Page{})
      |> Page.info()
      |> Map.put(:json_library, Phoenix.json_library())

  @doc """
  Asks the page's announcer to speak for a mounted instance (spec/05 §4): the request is
  built by `Macaw.Component.Announcement.new/2` against the instance's declarations and
  pushed as `"mw:announce"`. `Macaw.Live.Client.announce/3`, whose faults it answers.
  """
  @spec announce(Phoenix.LiveView.Socket.t(), String.t(), keyword() | map()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | {:error, [Macaw.Base.Fault.t(), ...]}
  defdelegate announce(socket, instance, attrs), to: Macaw.Live.Client

  @doc """
  Moves the viewer's focus to the element of an id (spec/05 §5), pushed as `"mw:focus"`.
  `Macaw.Live.Client.focus/2`, whose faults it answers.
  """
  @spec focus(Phoenix.LiveView.Socket.t(), String.t()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | {:error, [Macaw.Base.Fault.t(), ...]}
  defdelegate focus(socket, id), to: Macaw.Live.Client

  defp mounted(socket, surface) do
    case Map.fetch((Page.get(socket) || %Page{}).surfaces, surface) do
      {:ok, held} -> {:ok, held}
      :error -> {:error, [{[:surface], {:not_mounted, surface}}]}
    end
  end

  # The first argument and the env, every fault of both at once: the surface's own (as
  # show/2 answers them for attrs or a pipe), then the env's.
  defp read(socket, surface, env) do
    {surface, s} =
      case surface do
        %Surface{} = surface -> {surface, []}
        {:ok, %Surface{} = surface} -> {surface, []}
        %Surface.Validated{} = validated -> {validated, []}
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

  # A surface a page validated (`mount_page/3`, a region's content) is mounted as it is.
  defp validate(%Surface.Validated{} = validated, _env), do: {:ok, validated}

  defp validate(surface, env),
    do: Surface.validate(surface, env[:registry], env[:sources])

  # `state:` when given, of this surface; else every source at its initial value with the
  # host's values, and the instance of each scope the page knows (spec/04 §5).
  defp initial_state(validated, env, socket, page) do
    case env[:state] do
      nil ->
        region = Macaw.Live.Page.Edges.region_of(page, validated.surface.name)

        Macaw.State.new(validated,
          host: env[:host],
          overlays: env[:overlays],
          instances: Macaw.Live.Page.Scopes.instances(env, socket, region)
        )

      state ->
        Macaw.State.resolve(validated, state)
    end
  end

  defp unmounted(page, name) do
    if Map.has_key?(page.surfaces, name),
      do: {:error, [{[:surface], {:mounted, name}}]},
      else: :ok
  end

  # The surface fetched once at the clock's now, its readers and chrome, and each cell
  # built and proved in reading order (spec/01 §2 step 4, §3.3).
  defp build(page, validated, state, env, connected?, opts) do
    now = Clock.now(env[:clock])
    env = Keyword.put(env, :mode, if(connected?, do: :live, else: :socketless))

    if Keyword.get(opts, :closed, false) do
      {:ok, page, held} = Macaw.Live.Page.Mount.closed(page, validated, state, env, now)
      {:ok, page, held, nil}
    else
      Page.build(page, validated, state, env, now)
    end
  end

  # The page's shortcuts with a surface's added or removed (spec/05 §6): every mounted
  # cell's declarations by surface, the registry built from them, and the preference kept.
  # Two shortcuts on one key across the page refuse the mount.
  defp shortcuts(held, declared) do
    entries = for {_surface, instances} <- declared, entry <- instances, do: entry

    with {:ok, registry} <- Macaw.Live.Shortcuts.build(entries),
         do: {:ok, %{held | declared: declared, registry: registry}}
  end

  # Each cell's declared shortcuts by its instance, `"<surface>-<cell>"` as
  # `Macaw.Surface.cells/3` names it, for the cells declaring any.
  defp declared(validated) do
    for {name, %{declarations: %{shortcuts: [_ | _] = shortcuts}}} <- validated.cells,
        do: {"#{validated.surface.name}-#{name}", shortcuts}
  end

  # The dialog's listing of a page's shortcuts (`Macaw.Live.Mounted`).
  @doc false
  @spec listed(map()) :: %{active: list(), off: list()}
  def listed(%{registry: registry, preference: preference}),
    do: %{
      active: Macaw.Live.Shortcuts.active(registry, preference),
      off: Macaw.Live.Shortcuts.off(registry, preference)
    }

  # The runtime's hooks, attached once per socket: events and messages always, params once
  # a surface persists in the URL.
  defp hooks(socket, page, env) do
    wanted = [:handle_event, :handle_info] ++ if(url?(env), do: [:handle_params], else: [])

    Enum.reduce(wanted -- page.hooks, {socket, page}, fn stage, {socket, page} ->
      {Phoenix.LiveView.attach_hook(socket, :macaw_live, stage, hook(stage)),
       %{page | hooks: [stage | page.hooks]}}
    end)
  end

  # A connected page's binary stream, offered once (spec/05 §9.3): its topic and the token
  # its hook joins with. Before the socket connects there is none.
  defp stream(socket, %Page{stream: nil} = page) do
    if Phoenix.LiveView.connected?(socket) do
      id = socket.id

      %{
        page
        | stream: %{
            topic: Macaw.Live.Stream.topic(id),
            token: Macaw.Live.Stream.token(socket.endpoint, id, self()),
            pid: nil,
            ref: nil
          }
      }
    else
      page
    end
  end

  defp stream(_socket, page), do: page

  defp hook(:handle_event), do: &Page.handle_event/3
  defp hook(:handle_info), do: &Page.handle_info/2
  defp hook(:handle_params), do: &Page.handle_params/3
end
