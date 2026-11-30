defmodule Macaw.Live.Page.Scopes do
  @moduledoc false
  # The page's side of the scopes past :surface and :shared (spec/04 §5):
  #
  #   * :session is the visit's (`Macaw.Live.Visit`): a connected mount of a surface
  #     declaring :session state joins its transport's visit, names the visit as the
  #     state's :session instance and puts its values before the first render; each
  #     publication is landed in every surface holding a changed name, its names marks at
  #     rank 0 of a pulse run at once (spec/03 §3); an event is forwarded to the visit,
  #     which alone applies its :session writes. Before the socket connects, the values
  #     are read from the host's carrier and nothing is started. A surface whose actions
  #     change a source's rows holds the visitor's overlay of it at :session too (macaw
  #     spec/13 §3.3), so it joins the visit as one declaring :session state does, and its
  #     `add`, `remove` and `reset: :all` writes are the visit's to apply.
  #   * :viewer is the page's: restored at mount and written after each change through the
  #     host's persistence (`viewer_persistence:`), the carrier its store answers kept for
  #     the next write.
  #   * :page is the page's, and its regions' by edge: a connected page registers by its
  #     transport (`{:page, transport_pid}`) and owns a `Macaw.Live.Scopes` of :page; a
  #     region joins it with its surface's state, forwards its :page writes, and takes the
  #     page's publication, sent to it directly.
  #   * A persistent region's side of :page (spec/04 §3): each surface declaring :page
  #     state joins the page's edge with its state (`Macaw.Live.Scopes.join/5`, the
  #     region's one call to its page), forwards its :page writes and lands the page's
  #     publications; after a live navigation it follows `Macaw.Region.kept/2` and joins
  #     the next page.
  #   * Two surfaces of one page declaring one name at :page or :viewer hold one value: the
  #     write applied on one is put into the other (macaw spec/03 §2.1); two of one region
  #     declaring one name at :region, the same. A :page write's others are read from the
  #     page DAG's index (`Macaw.Live.Scopes.sharers/3`, `Macaw.Page.Graph.sharing/2`),
  #     never a walk of the page's surfaces, for a surface `mount_page/3` placed; a surface
  #     `mount/3` mounted outside the page's DAG (all of them, on a page of none) is
  #     `unindexed`, put every :page write, and its own found by a walk.
  #
  # `page.scopes` holds `visit`, the visit's process, monitor, instance, mirror and the
  # surfaces joined; `owner`, the page's :page owner; `unindexed`, the page's own surfaces
  # holding :page state that its DAG doesn't hold; `page`, a region's mirror of its
  # page's :page edge, the page's pid and the surfaces joined; `registered`, `:yes` or the monitor
  # of the page process holding the transport's key before this one; `readers`, each
  # joined reader's monitor and surfaces; `carriers`, each surface's viewer carrier; and
  # `faults`, the faults of the readers' writes the page refused.

  alias Macaw.Data.Clock
  alias Macaw.Live.{Edge, Page, Pulse, Scopes, Visit}
  alias Macaw.Live.Edge.Mirror

  @doc false
  def new,
    do: %{
      visit: nil,
      owner: nil,
      unindexed: MapSet.new(),
      page: nil,
      registered: nil,
      readers: %{},
      carriers: %{},
      faults: []
    }

  @doc false
  # The instance keys a page gives `Macaw.State.new/2` (macaw spec/03 §2.1): the page's
  # path (`page:`, else the LiveView's module), and the viewer's (`viewer_id:`) when the
  # host knows the viewer, and the surface's region when a page or a region places it.
  # The visit's is named once the page joins it.
  @spec instances(keyword(), Phoenix.LiveView.Socket.t(), String.t() | nil) :: map()
  def instances(env, socket, region \\ nil) do
    page = env[:page] || inspect(socket.view)

    instances =
      if env[:viewer_id], do: %{page: page, viewer: env[:viewer_id]}, else: %{page: page}

    if region, do: Map.put(instances, :region, region), else: instances
  end

  @doc false
  # A surface's state as the page mounts it, with the values each scope's owner holds:
  # its :viewer values restored from the host's carrier; its :session values the visit's
  # (connected) or the carrier's (before the socket connects); and, connected, its :page
  # values the page's. `{page, state}`; `page` holds the visit joined and the carrier.
  @spec mounted(Page.t(), String.t(), Macaw.State.t(), keyword(), Phoenix.LiveView.Socket.t()) ::
          {Page.t(), Macaw.State.t()}
  def mounted(page, surface, state, env, socket) do
    connected? = Phoenix.LiveView.connected?(socket)
    scopes = page.scopes
    {scopes, state} = viewer(scopes, surface, state, env)

    {scopes, state} =
      case Scopes.held(state, :session) do
        none when none == %{} -> {scopes, state}
        _names when connected? -> visited(scopes, surface, state, env, socket.transport_pid)
        _names -> {scopes, carried(state, env[:session_persistence])}
      end

    # Only a page holding :page state owns the edge, so a page of none registers nothing;
    # a region's surface joins its page's.
    {scopes, state} =
      cond do
        not connected? or Macaw.State.values(state, :page) == %{} ->
          {scopes, state}

        Macaw.Live.Page.Edges.role(page) == :region ->
          region_paged(scopes, surface, state)

        true ->
          paged(scopes, surface, state, env, socket.transport_pid, graph(page))
      end

    {%{page | scopes: scopes}, state}
  end

  defp viewer(scopes, surface, state, env) do
    case env[:viewer_persistence] do
      nil ->
        {scopes, state}

      persistence ->
        module = Keyword.fetch!(persistence, :module)
        carrier = Keyword.get(persistence, :carrier)
        {state, _dropped} = Scopes.restore(state, [:viewer], module, carrier)
        {%{scopes | carriers: Map.put(scopes.carriers, surface, {module, carrier})}, state}
    end
  end

  defp carried(state, nil), do: state

  defp carried(state, persistence) do
    {state, _dropped} =
      Scopes.restore(
        state,
        [:session],
        Keyword.fetch!(persistence, :module),
        Keyword.get(persistence, :carrier)
      )

    state
  end

  # The transport's visit found or started and joined for the surface, its instance named
  # and its values landed. An unreachable visit leaves the state at its own values, the
  # entry waiting for a restarted one.
  defp visited(scopes, surface, state, env, transport) do
    entry =
      scopes.visit ||
        %{
          live: env[:live],
          transport: transport,
          pid: nil,
          ref: nil,
          id: nil,
          mirror: Mirror.new(Visit.key(transport), {:ok, 0, %{}}),
          surfaces: [],
          opts: [persistence: env[:session_persistence]]
        }

    entry = %{entry | surfaces: Enum.uniq(entry.surfaces ++ [surface])}
    {entry, state} = joined(entry, surface, state)
    {%{scopes | visit: entry}, state}
  end

  defp joined(entry, surface, state) do
    with {:ok, pid} <- visit(entry),
         {:ok, %{id: id, seq: seq, values: values}} <- Visit.join(pid, surface, state, self()) do
      {:ok, state, _changed} =
        Macaw.State.follow(state, Macaw.State.held_scopes(), %{session: id})

      {mirror, _moved} = Mirror.whole(entry.mirror, {:ok, seq, values})

      {mirror, state, _changed} =
        Mirror.land(mirror, state, Scopes.scoped(state, :session, values))

      ref = if entry.pid == pid and entry.ref, do: entry.ref, else: Process.monitor(pid)
      {%{entry | pid: pid, ref: ref, id: id, mirror: mirror}, state}
    else
      {:error, _reason} -> {%{entry | pid: nil, ref: nil}, state}
    end
  end

  defp visit(%{pid: pid}) when is_pid(pid), do: {:ok, pid}
  defp visit(entry), do: Visit.ensure(entry.live, entry.transport, entry.opts)

  # The page registered by its transport and its :page owner made, once; the surface's
  # :page values joined to the owner's, a name it brings first published to the readers;
  # the surface noted `unindexed` when the page's DAG doesn't hold its :page state.
  defp paged(scopes, surface, state, env, transport, graph) do
    scopes = registered(scopes, env[:live], transport, graph)
    {owner, state, publication} = Scopes.adopt(scopes.owner, state)
    :ok = published(scopes, publication)
    names = Map.keys(Macaw.State.values(state, :page))

    unindexed =
      if Enum.all?(names, &Scopes.indexed?(graph, surface, &1)),
        do: scopes.unindexed,
        else: MapSet.put(scopes.unindexed, surface)

    {%{scopes | owner: owner, unindexed: unindexed}, state}
  end

  # The page DAG of a page `mount_page/3` placed, else `nil`.
  defp graph(%Page{place: %{graph: %Macaw.Page.Graph{} = graph}}), do: graph
  defp graph(%Page{}), do: nil

  @doc false
  # A page registered by its transport with its :page owner made, whether or not a
  # surface holds :page state yet: a page whose persistent regions find it this way
  # (`Macaw.Live.mount_page/3`).
  @spec register_page(Page.t(), atom(), pid()) :: Page.t()
  def register_page(page, live, transport),
    do: %{page | scopes: registered(page.scopes, live, transport, graph(page))}

  # The owner fans its writes out by the page's DAG, when it has one.
  defp registered(%{owner: nil} = scopes, live, transport, graph) do
    scopes = %{scopes | owner: Scopes.new(:page, {:page, transport}, graph: graph)}
    register(scopes, live, transport)
  end

  defp registered(scopes, _live, _transport, _graph), do: scopes

  # The transport's key taken, or the page holding it (the old page of a live navigation,
  # still ending) watched, the key taken when it ends.
  defp register(scopes, live, transport) do
    registry = Macaw.Live.Supervisor.child(live, :registry)

    case Registry.register(registry, {:page, transport}, live) do
      {:ok, _owner} -> %{scopes | registered: :yes}
      {:error, {:already_registered, other}} -> %{scopes | registered: Process.monitor(other)}
    end
  end

  # A region's surface joining its page's :page edge, its values landed: the surface's
  # state, with the entry noting it. With no page joined yet, the state as it is.
  defp region_paged(%{page: %{pid: pid} = entry} = scopes, surface, state) when is_pid(pid) do
    {:page, transport} = entry.mirror.key

    case Macaw.Live.Scopes.join(pid, transport, surface, state, self()) do
      {:ok, seq, values} ->
        {mirror, _moved} = Mirror.whole(entry.mirror, {:ok, seq, values})

        {mirror, state, _changed} =
          Mirror.land(mirror, state, Scopes.scoped(state, :page, values))

        entry = %{entry | mirror: mirror, surfaces: Enum.uniq(entry.surfaces ++ [surface])}
        {%{scopes | page: entry}, state}

      {:error, _reason} ->
        {scopes, state}
    end
  end

  defp region_paged(scopes, _surface, state), do: {scopes, state}

  @doc false
  # A region taking a page (its first, or the next after a live navigation, spec/04 §3):
  # the page's :page edge to be joined by each surface declaring :page state. On a
  # navigation each surface held follows the region's `Macaw.Region.kept/2`, its :page
  # values back at their initial values under the new page's path, then joins the new
  # page and takes its values; each whose values moved is a pulse at once.
  @spec paged_region(Phoenix.LiveView.Socket.t(), pid(), [atom()], map()) ::
          Phoenix.LiveView.Socket.t()
  def paged_region(socket, pid, kept, instances) do
    page = Page.get(socket)
    transport = page.place.transport
    mirror = Mirror.new({:page, transport}, {:ok, 0, %{}})
    scopes = %{page.scopes | page: %{pid: pid, mirror: mirror, surfaces: []}}
    page = %{page | scopes: scopes}

    {scopes, surfaces, moved} =
      Enum.reduce(page.surfaces, {scopes, page.surfaces, []}, fn {name, held},
                                                                 {scopes, surfaces, moved} ->
        {:ok, state, _changed} = Macaw.State.follow(held.state, kept, instances)

        {scopes, state} =
          if Macaw.State.values(state, :page) == %{},
            do: {scopes, state},
            else: region_paged(scopes, name, state)

        changed =
          for {k, v} <- Macaw.State.values(state),
              Map.get(Macaw.State.values(held.state), k, :none) !== v,
              do: k

        {scopes, Map.put(surfaces, name, %{held | state: state}),
         [{name, Enum.sort(changed)} | moved]}
      end)

    socket = Page.put(socket, %{page | scopes: scopes, surfaces: surfaces})
    now = Clock.now(Keyword.get(page.config, :clock, {Clock.System, nil}))

    moved
    |> Enum.reverse()
    |> Enum.reduce(socket, fn
      {_name, []}, socket -> socket
      {name, changed}, socket -> Pulse.event(socket, name, changed, now)
    end)
  end

  @doc false
  # The page's :page publication at a region: the next sequence landed in every surface
  # holding a changed name, each a pulse at once; a repeat ignored; a gap joined again by
  # each surface, the answer taken whole.
  @spec page_received(Phoenix.LiveView.Socket.t(), integer(), map()) ::
          Phoenix.LiveView.Socket.t()
  def page_received(socket, seq, values) do
    page = Page.get(socket)
    entry = page.scopes.page

    case Mirror.take(entry.mirror, seq, values) do
      {:applied, mirror, changed} -> page_landed(socket, %{entry | mirror: mirror}, changed)
      :repeat -> socket
      :gap -> page_rejoined(socket, entry)
    end
  end

  defp page_landed(socket, entry, values) do
    page = Page.get(socket)

    {entry, pulses, surfaces} =
      Enum.reduce(entry.surfaces, {entry, [], page.surfaces}, fn name,
                                                                 {entry, pulses, surfaces} ->
        case Map.fetch(surfaces, name) do
          {:ok, held} ->
            mine = Scopes.scoped(held.state, :page, values)
            {mirror, state, changed} = Mirror.land(entry.mirror, held.state, mine)
            surfaces = Map.put(surfaces, name, %{held | state: state})
            {%{entry | mirror: mirror}, [{name, changed} | pulses], surfaces}

          :error ->
            {entry, pulses, surfaces}
        end
      end)

    socket =
      Page.put(socket, %{page | surfaces: surfaces, scopes: %{page.scopes | page: entry}})

    now = Clock.now(Keyword.fetch!(page.config, :clock))

    pulses
    |> Enum.reverse()
    |> Enum.reduce(socket, fn
      {_name, []}, socket -> socket
      {name, changed}, socket -> Pulse.event(socket, name, changed, now)
    end)
  end

  defp page_rejoined(socket, entry) do
    page = Page.get(socket)
    scopes = %{page.scopes | page: %{entry | surfaces: []}}

    {scopes, surfaces, moved} =
      Enum.reduce(entry.surfaces, {scopes, page.surfaces, []}, fn name,
                                                                  {scopes, surfaces, moved} ->
        held = Map.fetch!(surfaces, name)
        {scopes, state} = region_paged(scopes, name, held.state)

        changed =
          for {k, v} <- Macaw.State.values(state),
              Map.get(Macaw.State.values(held.state), k, :none) !== v,
              do: k

        {scopes, Map.put(surfaces, name, %{held | state: state}),
         [{name, Enum.sort(changed)} | moved]}
      end)

    socket = Page.put(socket, %{page | scopes: scopes, surfaces: surfaces})
    now = Clock.now(Keyword.fetch!(page.config, :clock))

    moved
    |> Enum.reverse()
    |> Enum.reduce(socket, fn
      {_name, []}, socket -> socket
      {name, changed}, socket -> Pulse.event(socket, name, changed, now)
    end)
  end

  defp published(_scopes, nil), do: :ok

  defp published(scopes, publication),
    do: Enum.each(scopes.readers, fn {pid, _reader} -> send(pid, publication) end)

  @doc false
  # An event applied by the page to its own scopes, forwarded to the visit only when it
  # writes the surface's :session state (spec/04 §5): when its cell's actions on its name
  # set a :session name, whatever the value and whether or not it equals the page's copy,
  # so the visit judges it (a refused value its fault to report) and applies it in arrival
  # order. The page's copy is the visit's last publication, which another page's newer
  # write still on its way leaves stale, so a local diff would lose this write. An event
  # that sets no :session name never crosses processes. `writes` are the event's
  # (`Macaw.State.writes/2`, read once by the page), and `legal` the values the page read
  # for them, carried so the owner judges a `values_from` write as the page would.
  @spec forward(Page.t(), String.t(), Macaw.Data.Event.t(), list(), map()) :: :ok
  def forward(%Page{} = page, surface, event, writes, legal) do
    scopes = for {scope, _instance, _name} <- writes, uniq: true, do: scope
    :ok = forward_session(page, surface, {event, legal}, :session in scopes)
    forward_page(page, surface, {event, legal}, :page in scopes)
  end

  defp forward_session(
         %Page{scopes: %{visit: %{pid: pid, surfaces: surfaces}}},
         surface,
         {event, legal},
         true
       )
       when is_pid(pid) do
    if surface in surfaces, do: Visit.apply(pid, surface, event, legal), else: :ok
  end

  defp forward_session(_page, _surface, _event, _writes?), do: :ok

  # A region's :page write, the page's to apply (spec/04 §5), sent whatever the value, as
  # a :session write is.
  defp forward_page(
         %Page{scopes: %{page: %{pid: pid, mirror: mirror}}},
         surface,
         {event, legal},
         true
       )
       when is_pid(pid),
       do: Scopes.forward(pid, mirror.key, surface, event, legal)

  defp forward_page(_page, _surface, _event, _writes?), do: :ok

  @doc false
  # What an event changed on one surface carried to the scopes' other holders: a :page or
  # :viewer name put into every other surface of the page declaring it, each a pulse at
  # once; the :page values published to the page's readers; each surface whose :viewer
  # values changed written through the host's persistence.
  @spec changed(Phoenix.LiveView.Socket.t(), String.t(), [String.t()], DateTime.t()) ::
          Phoenix.LiveView.Socket.t()
  def changed(socket, surface, changed, now) do
    page = Page.get(socket)
    held = Map.fetch!(page.surfaces, surface)
    paged = Map.take(Macaw.State.values(held.state, :page), changed)
    viewed = Map.take(Macaw.State.values(held.state, :viewer), changed)
    regioned = Map.take(Macaw.State.values(held.state, :region), changed)
    socket = written(socket, surface, viewed)

    if paged == %{} and viewed == %{},
      do: socket,
      else:
        socket
        |> spread(paged, viewed, surface, now)
        |> owned(paged, surface)
        |> regioned(regioned, surface, held.state.instances[:region], now)
  end

  # :region values put into every other surface of the same region the process holds,
  # each judging them by its own declaration, a pulse at once.
  defp regioned(socket, none, _surface, _region, _now) when none == %{}, do: socket

  defp regioned(socket, values, surface, region, now) do
    page = Page.get(socket)

    Enum.reduce(page.surfaces, socket, fn
      {^surface, _held}, socket ->
        socket

      {name, held}, socket ->
        if held.state.instances[:region] == region do
          case Macaw.State.put(held.state, Scopes.scoped(held.state, :region, values)) do
            {:ok, _state, [], _dropped} ->
              socket

            {:ok, state, changed, _dropped} ->
              page = Page.get(socket)
              held = %{held | state: state}
              socket = Page.put(socket, %{page | surfaces: Map.put(page.surfaces, name, held)})
              Pulse.event(socket, name, changed, now)
          end
        else
          socket
        end
    end)
  end

  # :page and :viewer values written on `from` put into the page's other surfaces holding
  # them, each judging them by its own declaration; each that changed is a pulse at once
  # and writes its viewer state. A :page write's others are the DAG's sharers the page
  # holds and its unindexed surfaces; a :viewer write's, which macaw indexes nowhere,
  # every surface's, and a write from a surface the DAG doesn't hold, the same.
  defp spread(socket, paged, viewed, from, now) do
    page = Page.get(socket)

    targets =
      case viewed == %{} && Scopes.sharers(graph(page), from, Map.keys(paged)) do
        {:ok, sharers} ->
          unindexed = for s <- page.scopes.unindexed, s != from, do: {s, paged}

          for(
            {name, names} <- sharers,
            Map.has_key?(page.surfaces, name),
            do: {name, Map.take(paged, names)}
          ) ++ unindexed

        _walk ->
          values = Map.merge(paged, viewed)
          for {name, _held} <- page.surfaces, name != from, do: {name, values}
      end

    Enum.reduce(targets, socket, fn {name, values}, socket ->
      put_spread(socket, name, values, now)
    end)
  end

  defp put_spread(socket, name, values, now) do
    page = Page.get(socket)
    held = Map.fetch!(page.surfaces, name)

    mine =
      Map.merge(
        Scopes.scoped(held.state, :page, values),
        Scopes.scoped(held.state, :viewer, values)
      )

    case Macaw.State.put(held.state, mine) do
      {:ok, _state, [], _dropped} ->
        socket

      {:ok, state, changed, _dropped} ->
        held = %{held | state: state}
        socket = Page.put(socket, %{page | surfaces: Map.put(page.surfaces, name, held)})
        viewed = Map.take(Macaw.State.values(state, :viewer), changed)

        socket
        |> written(name, viewed)
        |> Pulse.event(name, changed, now)
    end
  end

  # The :page values published on the page's edge and put into its readers' states.
  defp owned(socket, values, except) do
    page = Page.get(socket)

    case page.scopes.owner do
      nil ->
        socket

      owner ->
        {owner, publication} = Scopes.put(owner, values, except)
        :ok = published(page.scopes, publication)
        Page.put(socket, %{page | scopes: %{page.scopes | owner: owner}})
    end
  end

  defp written(socket, _surface, none) when none == %{}, do: socket

  defp written(socket, surface, _viewed) do
    page = Page.get(socket)

    case Map.fetch(page.scopes.carriers, surface) do
      {:ok, {module, carrier}} ->
        held = Map.fetch!(page.surfaces, surface)
        carrier = Scopes.persist(held.state, [:viewer], module, carrier)
        carriers = Map.put(page.scopes.carriers, surface, {module, carrier})
        Page.put(socket, %{page | scopes: %{page.scopes | carriers: carriers}})

      :error ->
        socket
    end
  end

  @doc false
  # A reader's call to the page: its join of the :page edge with its surface's state.
  @spec called(Phoenix.LiveView.Socket.t(), term()) :: {term(), Phoenix.LiveView.Socket.t()}
  def called(socket, {:join, key, pid, surface, %Macaw.State{} = state}) do
    page = Page.get(socket)

    case page.scopes.owner do
      %Scopes{edge: %Edge{key: ^key}} = owner ->
        {owner, _state, publication} = Scopes.register(owner, surface, state)
        :ok = published(page.scopes, publication)

        readers =
          Map.update(
            page.scopes.readers,
            pid,
            %{ref: Process.monitor(pid), surfaces: [surface]},
            &%{&1 | surfaces: Enum.uniq(&1.surfaces ++ [surface])}
          )

        scopes = %{page.scopes | owner: owner, readers: readers}
        {Edge.current(owner.edge), Page.put(socket, %{page | scopes: scopes})}

      _other ->
        {{:error, :unknown_key}, socket}
    end
  end

  def called(socket, _request), do: {{:error, :unknown_call}, socket}

  @doc false
  # A reader's :page write, forwarded from a region: applied with `scopes: [:page]` to the
  # state it registered, judged against the legal values the region read for it, put into
  # the page's surfaces (each a pulse at once) and published to every reader, the sender
  # among them; its faults change nothing and are kept for `info/1`.
  @spec applied(Phoenix.LiveView.Socket.t(), term(), String.t(), Macaw.Data.Event.t(), map()) ::
          Phoenix.LiveView.Socket.t()
  def applied(socket, key, surface, event, legal) do
    page = Page.get(socket)

    with %Scopes{edge: %Edge{key: ^key}} = owner <- page.scopes.owner,
         {:ok, owner, values, publication} <- Scopes.apply(owner, surface, event, legal) do
      :ok = published(page.scopes, publication)
      socket = Page.put(socket, %{page | scopes: %{page.scopes | owner: owner}})
      spread(socket, values, %{}, surface, Clock.now(Keyword.fetch!(page.config, :clock)))
    else
      {:error, faults} ->
        Page.put(socket, %{page | scopes: %{page.scopes | faults: page.scopes.faults ++ [faults]}})

      _other ->
        socket
    end
  end

  @doc false
  # A reader leaving the page's edge.
  @spec left(Phoenix.LiveView.Socket.t(), pid()) :: Phoenix.LiveView.Socket.t()
  def left(socket, pid) do
    page = Page.get(socket)

    case Map.pop(page.scopes.readers, pid) do
      {nil, _readers} ->
        socket

      {reader, readers} ->
        Process.demonitor(reader.ref, [:flush])
        owner = Enum.reduce(reader.surfaces, page.scopes.owner, &Scopes.drop(&2, &1))
        Page.put(socket, %{page | scopes: %{page.scopes | owner: owner, readers: readers}})
    end
  end

  @doc false
  # The visit's publication (spec/04 §1): the next sequence landed in every surface holding
  # a changed name, each a pulse at once; a repeat ignored; a gap joined again and taken
  # whole.
  @spec received(Phoenix.LiveView.Socket.t(), integer(), map()) :: Phoenix.LiveView.Socket.t()
  def received(socket, seq, values) do
    page = Page.get(socket)
    entry = page.scopes.visit

    case Mirror.take(entry.mirror, seq, values) do
      {:applied, mirror, changed} -> landed(socket, %{entry | mirror: mirror}, changed)
      :repeat -> socket
      :gap -> rejoined(socket, entry)
    end
  end

  defp landed(socket, entry, values) do
    page = Page.get(socket)
    now = Clock.now(Keyword.fetch!(page.config, :clock))

    {entry, pulses, surfaces} =
      Enum.reduce(entry.surfaces, {entry, [], page.surfaces}, fn name,
                                                                 {entry, pulses, surfaces} ->
        held = Map.fetch!(surfaces, name)
        mine = Scopes.scoped(held.state, :session, values)
        {mirror, state, changed} = Mirror.land(entry.mirror, held.state, mine)
        surfaces = Map.put(surfaces, name, %{held | state: state})
        {%{entry | mirror: mirror}, [{name, changed} | pulses], surfaces}
      end)

    socket =
      Page.put(socket, %{page | surfaces: surfaces, scopes: %{page.scopes | visit: entry}})

    pulses
    |> Enum.reverse()
    |> Enum.reduce(socket, fn
      {_name, []}, socket -> socket
      {name, changed}, socket -> Pulse.event(socket, name, changed, now)
    end)
  end

  # A gap or the visit's end: every surface joined again, the restarted visit found or
  # started, and its answer taken whole.
  defp rejoined(socket, entry) do
    if entry.ref, do: Process.demonitor(entry.ref, [:flush])
    entry = %{entry | pid: nil, ref: nil}
    page = Page.get(socket)
    before = Map.new(entry.surfaces, &{&1, Map.fetch!(page.surfaces, &1).state})

    {entry, surfaces} =
      Enum.reduce(entry.surfaces, {entry, page.surfaces}, fn name, {entry, surfaces} ->
        held = Map.fetch!(surfaces, name)
        {entry, state} = joined(entry, name, held.state)
        {entry, Map.put(surfaces, name, %{held | state: state})}
      end)

    socket =
      Page.put(socket, %{page | surfaces: surfaces, scopes: %{page.scopes | visit: entry}})

    now = Clock.now(Keyword.fetch!(page.config, :clock))

    Enum.reduce(entry.surfaces, socket, fn name, socket ->
      state = Map.fetch!(surfaces, name).state
      old = Map.fetch!(before, name)
      changed = for {k, v} <- Macaw.State.values(state), Map.get(old.values, k) != v, do: k

      moved =
        for {source, overlay} <- state.overlays,
            Map.get(old.overlays, source) != overlay,
            do: {:overlay, source}

      case changed do
        [] when moved == [] -> socket
        changed -> Pulse.event(socket, name, Enum.sort(moved) ++ Enum.sort(changed), now)
      end
    end)
  end

  @doc false
  # A `:DOWN` the scopes hold: the visit's (rejoined), a reader's (left), or the page that
  # held the transport's key before this one (the key taken); `:error` for another.
  @spec down(Phoenix.LiveView.Socket.t(), reference(), pid()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | :error
  def down(socket, ref, pid) do
    page = Page.get(socket)
    scopes = page.scopes

    cond do
      match?(%{ref: ^ref}, scopes.visit) ->
        {:ok, rejoined(socket, scopes.visit)}

      match?(%{ref: ^ref}, Map.get(scopes.readers, pid)) ->
        {:ok, left(socket, pid)}

      scopes.registered == ref ->
        live = Keyword.fetch!(page.config, :live)
        {:page, transport} = scopes.owner.edge.key
        socket = Page.put(socket, %{page | scopes: register(scopes, live, transport)})
        {:ok, Macaw.Live.Page.Edges.announce(socket)}

      true ->
        :error
    end
  end

  @doc false
  # A surface unmounted: the visit left when no surface of the page holds :session state
  # any more, and its viewer carrier dropped.
  @spec leave(Page.t(), String.t()) :: Page.t()
  def leave(page, surface) do
    scopes = %{
      page.scopes
      | carriers: Map.delete(page.scopes.carriers, surface),
        unindexed: MapSet.delete(page.scopes.unindexed, surface)
    }

    scopes =
      case scopes.page do
        %{surfaces: surfaces} = entry ->
          %{scopes | page: %{entry | surfaces: List.delete(surfaces, surface)}}

        nil ->
          scopes
      end

    visit =
      case scopes.visit do
        %{surfaces: surfaces} = entry ->
          case List.delete(surfaces, surface) do
            [] ->
              if is_pid(entry.pid), do: Visit.leave(entry.pid, self())
              if entry.ref, do: Process.demonitor(entry.ref, [:flush])
              nil

            rest ->
              %{entry | surfaces: rest}
          end

        nil ->
          nil
      end

    %{page | scopes: %{scopes | visit: visit}}
  end

  @doc false
  # The edges' sequences the scopes hold, for `info/1`: the visit's, the page's own, and a
  # region's mirror of its page's.
  @spec info(Page.t()) :: map()
  def info(%Page{scopes: scopes}) do
    visit = if scopes.visit, do: %{scopes.visit.mirror.key => scopes.visit.mirror.seq}, else: %{}
    owner = if scopes.owner, do: %{scopes.owner.edge.key => scopes.owner.edge.seq}, else: %{}
    page = if scopes.page, do: %{scopes.page.mirror.key => scopes.page.mirror.seq}, else: %{}
    visit |> Map.merge(owner) |> Map.merge(page)
  end

  @doc false
  # The values the page's visit mirror dropped, and the readers' writes it refused.
  @spec dropped(Page.t()) :: map()
  def dropped(%Page{scopes: scopes}) do
    visit =
      case scopes.visit do
        %{mirror: %{dropped: [_ | _] = d, key: key}} -> %{key => d}
        _none -> %{}
      end

    case scopes.faults do
      [] -> visit
      faults -> Map.put(visit, :page, faults)
    end
  end
end
