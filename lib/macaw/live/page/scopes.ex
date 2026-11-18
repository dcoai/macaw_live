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
  #     are read from the host's carrier and nothing is started.
  #   * :viewer is the page's: restored at mount and written after each change through the
  #     host's persistence (`viewer_persistence:`), the carrier its store answers kept for
  #     the next write.
  #   * :page is the page's, and its regions' by edge: a connected page registers by its
  #     transport (`{:page, transport_pid}`) and owns a `Macaw.Live.Scopes` of :page; a
  #     region joins it with its surface's state, forwards its :page writes, and takes the
  #     page's publication, sent to it directly.
  #   * Two surfaces of one page declaring one name at :page or :viewer hold one value: the
  #     write applied on one is put into the other (macaw spec/03 §2.1).
  #
  # `page.scopes` holds `visit`, the visit's process, monitor, instance, mirror and the
  # surfaces joined; `owner`, the page's :page owner; `registered`, `:yes` or the monitor
  # of the page process holding the transport's key before this one; `readers`, each
  # joined reader's monitor and surfaces; `carriers`, each surface's viewer carrier; and
  # `faults`, the faults of the readers' writes the page refused.

  alias Macaw.Live.{Clock, Edge, Page, Pulse, Scopes, Visit}
  alias Macaw.Live.Edge.Mirror

  @doc false
  def new,
    do: %{visit: nil, owner: nil, registered: nil, readers: %{}, carriers: %{}, faults: []}

  @doc false
  # The instance keys a page gives `Macaw.State.new/2` (macaw spec/03 §2.1): the page's
  # path (`page:`, else the LiveView's module), and the viewer's (`viewer_id:`) when the
  # host knows the viewer. The visit's is named once the page joins it.
  @spec instances(keyword(), Phoenix.LiveView.Socket.t()) :: map()
  def instances(env, socket) do
    page = env[:page] || inspect(socket.view)
    if env[:viewer_id], do: %{page: page, viewer: env[:viewer_id]}, else: %{page: page}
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
      case Macaw.State.values(state, :session) do
        none when none == %{} -> {scopes, state}
        _names when connected? -> visited(scopes, surface, state, env, socket.transport_pid)
        _names -> {scopes, carried(state, env[:session_persistence])}
      end

    # Only a page holding :page state owns the edge, so a page of none registers nothing.
    {scopes, state} =
      if connected? and Macaw.State.values(state, :page) != %{},
        do: paged(scopes, state, env, socket.transport_pid),
        else: {scopes, state}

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
  # :page values joined to the owner's, a name it brings first published to the readers.
  defp paged(scopes, state, env, transport) do
    scopes = registered(scopes, env[:live], transport)
    {owner, state, publication} = Scopes.adopt(scopes.owner, state)
    :ok = published(scopes, publication)
    {%{scopes | owner: owner}, state}
  end

  defp registered(%{owner: nil} = scopes, live, transport) do
    scopes = %{scopes | owner: Scopes.new(:page, {:page, transport})}
    register(scopes, live, transport)
  end

  defp registered(scopes, _live, _transport), do: scopes

  # The transport's key taken, or the page holding it (the old page of a live navigation,
  # still ending) watched, the key taken when it ends.
  defp register(scopes, live, transport) do
    registry = Macaw.Live.Supervisor.child(live, :registry)

    case Registry.register(registry, {:page, transport}, live) do
      {:ok, _owner} -> %{scopes | registered: :yes}
      {:error, {:already_registered, other}} -> %{scopes | registered: Process.monitor(other)}
    end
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
  # that sets no :session name never crosses processes.
  @spec forward(Page.t(), String.t(), Macaw.Data.Event.t()) :: :ok
  def forward(%Page{scopes: %{visit: %{pid: pid, surfaces: surfaces}}} = page, surface, event)
      when is_pid(pid) do
    if surface in surfaces and session_write?(Map.fetch!(page.surfaces, surface).state, event),
      do: Visit.apply(pid, surface, event),
      else: :ok
  end

  def forward(_page, _surface, _event), do: :ok

  # The names an event's actions set (macaw spec/03 §1.3), read from the cell's declared
  # actions the state holds by instance id, one of them at :session.
  defp session_write?(state, event) do
    session = Macaw.State.values(state, :session)

    case Map.fetch(state.cells, event.instance) do
      {:ok, %{actions: actions}} ->
        Enum.any?(actions, fn
          %{on: on, set: set} -> on == event.name and Map.has_key?(session, set)
          _other -> false
        end)

      _none ->
        false
    end
  end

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
    socket = written(socket, surface, viewed)

    case Map.merge(paged, viewed) do
      none when none == %{} -> socket
      values -> socket |> spread(values, surface, now) |> owned(paged, nil)
    end
  end

  # Values put into every surface of the page but `except`, each judging them by its own
  # declaration; each that changed is a pulse at once and writes its viewer state.
  defp spread(socket, values, except, now) do
    page = Page.get(socket)

    Enum.reduce(page.surfaces, socket, fn
      {^except, _held}, socket ->
        socket

      {name, held}, socket ->
        mine =
          Map.merge(
            Scopes.scoped(held.state, :page, values),
            Scopes.scoped(held.state, :viewer, values)
          )

        case Macaw.State.put(held.state, mine) do
          {:ok, _state, [], _dropped} ->
            socket

          {:ok, state, changed, _dropped} ->
            page = Page.get(socket)
            held = %{held | state: state}
            socket = Page.put(socket, %{page | surfaces: Map.put(page.surfaces, name, held)})
            viewed = Map.take(Macaw.State.values(state, :viewer), changed)

            socket
            |> written(name, viewed)
            |> Pulse.event(name, changed, now)
        end
    end)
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
  # state it registered, put into the page's surfaces (each a pulse at once) and published
  # to every reader, the sender among them; its faults change nothing and are kept for
  # `info/1`.
  @spec applied(Phoenix.LiveView.Socket.t(), term(), String.t(), Macaw.Data.Event.t()) ::
          Phoenix.LiveView.Socket.t()
  def applied(socket, key, surface, event) do
    page = Page.get(socket)

    with %Scopes{edge: %Edge{key: ^key}} = owner <- page.scopes.owner,
         {:ok, owner, values, publication} <- Scopes.apply(owner, surface, event) do
      :ok = published(page.scopes, publication)
      socket = Page.put(socket, %{page | scopes: %{page.scopes | owner: owner}})
      spread(socket, values, nil, Clock.now(Keyword.fetch!(page.config, :clock)))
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

      case changed do
        [] -> socket
        changed -> Pulse.event(socket, name, Enum.sort(changed), now)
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
        {:ok, Page.put(socket, %{page | scopes: register(scopes, live, transport)})}

      true ->
        :error
    end
  end

  @doc false
  # A surface unmounted: the visit left when no surface of the page holds :session state
  # any more, and its viewer carrier dropped.
  @spec leave(Page.t(), String.t()) :: Page.t()
  def leave(page, surface) do
    scopes = %{page.scopes | carriers: Map.delete(page.scopes.carriers, surface)}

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
  # The edges' sequences the scopes hold, for `info/1`: the visit's and the page's own.
  @spec info(Page.t()) :: map()
  def info(%Page{scopes: scopes}) do
    visit = if scopes.visit, do: %{scopes.visit.mirror.key => scopes.visit.mirror.seq}, else: %{}
    owner = if scopes.owner, do: %{scopes.owner.edge.key => scopes.owner.edge.seq}, else: %{}
    Map.merge(visit, owner)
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
