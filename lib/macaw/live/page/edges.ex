defmodule Macaw.Live.Page.Edges do
  @moduledoc false
  # A page's place in its page DAG across processes (spec/04 §2, §3, §6, §7): the page that
  # `Macaw.Live.mount_page/3` mounted, or a persistent region's `Macaw.Live.Region`. The
  # graph is macaw's (`Macaw.Page.Graph`, built and validated whole by
  # `Macaw.Page.validate/3`); this module never builds or walks one of its own, it only
  # reads which bindings cross and which stay in the process.
  #
  #   * **Holders.** Each process is one holder of the graph: `:page`, or `{:region, name}`
  #     for a persistent region. They find each other by transport and nothing else, in
  #     the supervisor's `Registry` (`{:page, transport}`, `{:region, transport, name}`),
  #     and announce themselves to each other when they register
  #     (`{:macaw_live, :registered, holder, pid}`).
  #   * **Only exports cross.** Each holder owns one `Macaw.Live.Edge`, keyed
  #     `{:exports, transport, holder}`, of the exports its surfaces publish to another
  #     holder's mirrors, by `{surface, export}`. A reader of it keeps a
  #     `Macaw.Live.Edge.Mirror` and lands each changed export in the mirror states its
  #     `:mirror` bindings name, with `Macaw.State.put/2`, a pulse at once. An export read in
  #     its own process is put into its mirror directly, no edge.
  #   * **Joins are messages, never calls,** so a page and a region joining each other at
  #     once never wait on each other: `{:macaw_live, :join, key, pid}` answered by
  #     `{:macaw_live, :whole, key, owner, seq, values}`, taken whole. The owner monitors
  #     the joiner. A region's content is asked the same way (`{:macaw_live, :region,
  #     name, pid}` answered by `{:macaw_live, :content, page, content}`); the region's
  #     join of the page's `:page` edge is its one call, and a page never calls a region.
  #   * **State changes only at events.** A publication is made only when a state an export
  #     names changed in a pulse an event or a fetch started; landing a mirror changes the
  #     mirror, and what reads it, never the export landed.
  #
  # `page.place` holds: `holder`; `live`; `transport`; `graph`; `homes`, each surface's
  # region; `validated` and `env` (the page's), the page's `regions` joined (name to pid and
  # monitor); `region` (a region's `%Macaw.Region{}`), `page` (the page it joined, pid and
  # monitor) and `path`, its path; `owner`, the holder's exports edge; `readers`, each
  # joined reader's monitor; `sources`, by holder, each exports edge it reads, with the
  # owner's pid and monitor, its mirror, the bindings it carries, and whether a join is
  # waiting; `gone`, the states of surfaces a refill took out of a region; `dropped`, the
  # faults of mirror values a reader's declaration refused.

  alias Macaw.Data.Clock
  alias Macaw.Live.{Edge, Page, Pulse}
  alias Macaw.Live.Edge.Mirror
  alias Macaw.Page.Graph

  @doc false
  # The page's place, from its validated page and env; `transport` the LiveView's
  # transport pid, or `nil` before the socket connects.
  @spec page(Macaw.Page.Validated.t(), keyword(), pid() | nil) :: map()
  def page(validated, env, transport) do
    # Each surface's region, a pane's its container's (macaw spec/05 §5.1).
    homes =
      for %{surface: name, at: [:regions, region | _]} <- validated.surfaces,
          into: %{},
          do: {name, region}

    place(:page, env[:live], transport)
    |> Map.merge(%{
      graph: validated.graph,
      homes: homes,
      validated: validated,
      env: env,
      path: validated.page.path
    })
  end

  @doc false
  # A persistent region's place before it holds content.
  @spec region(String.t(), atom(), pid()) :: map()
  def region(name, live, transport), do: place({:region, name}, live, transport)

  defp place(holder, live, transport) do
    %{
      holder: holder,
      live: live,
      transport: transport,
      graph: nil,
      homes: %{},
      validated: nil,
      env: nil,
      regions: %{},
      region: nil,
      page: nil,
      path: nil,
      owner: if(transport, do: Edge.new({:exports, transport, holder})),
      readers: %{},
      sources: %{},
      gone: %{},
      dropped: []
    }
  end

  @doc false
  # The role whose scopes the process applies itself (`Macaw.Live.Scopes.held/1`).
  @spec role(Page.t()) :: :page | :region
  def role(%Page{place: %{holder: {:region, _name}}}), do: :region
  def role(%Page{}), do: :page

  @doc false
  # The region a surface the page mounts is in, the instance of its `:region` state.
  @spec region_of(Page.t(), String.t()) :: String.t() | nil
  def region_of(%Page{place: %{holder: {:region, name}}}, _surface), do: name
  def region_of(%Page{place: %{homes: homes}}, surface), do: Map.get(homes, surface)
  def region_of(%Page{}, _surface), do: nil

  @doc false
  # The holder's pid on the transport, found in the supervisor's `Registry`, or `nil`.
  @spec whereis(atom(), pid(), Graph.holder()) :: pid() | nil
  def whereis(live, transport, holder) do
    registry = Macaw.Live.Supervisor.child(live, :registry)

    key =
      case holder do
        :page -> {:page, transport}
        {:region, name} -> {:region, transport, name}
      end

    case Registry.lookup(registry, key) do
      [{pid, _value}] -> pid
      [] -> nil
    end
  end

  # -- ready and announced -----------------------------------------------------------------

  @doc false
  # A connected holder's surfaces mounted (the page's at its mount, a region's at each
  # content): every export its own mirrors read put into them, its exports edge holding
  # the value of each export another holder reads (published when one moved), and each
  # holder whose exports it reads joined.
  @spec ready(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def ready(socket) do
    page = Page.get(socket)
    now = Clock.now(Keyword.get(page.config, :clock, {Clock.System, nil}))

    socket =
      Enum.reduce(page.surfaces, socket, fn {name, held}, socket ->
        carry(socket, name, Map.values(held.validated.exports), now)
      end)

    page = Page.get(socket)
    place = page.place
    {owner, publication} = Edge.publish(place.owner, owned(page, place))
    :ok = published(place, publication)
    socket = Page.put(socket, %{page | place: %{place | owner: owner}})
    Enum.reduce(read_from(place), socket, fn {holder, _edges}, socket -> join(socket, holder) end)
  end

  # Each export of this holder's surfaces a mirror of another holder reads, by `{surface,
  # export}`, at its value now.
  defp owned(page, %{graph: %Graph{} = graph, holder: holder}) do
    for %{from: {:export, s, e}, via: :mirror, crosses: {^holder, _to}} <- Graph.crossing(graph),
        held = Map.get(page.surfaces, s),
        held != nil,
        into: %{},
        do: {{s, e}, export_value(held, e)}
  end

  defp owned(_page, _place), do: %{}

  # The `:mirror` bindings this holder reads from each other holder.
  defp read_from(%{graph: %Graph{} = graph, holder: holder}) do
    graph
    |> Graph.crossing()
    |> Enum.filter(&match?(%{via: :mirror, crosses: {_from, ^holder}}, &1))
    |> Enum.group_by(&elem(&1.crosses, 0))
  end

  defp read_from(_place), do: %{}

  defp export_value(held, export),
    do: Map.get(Macaw.State.values(held.state), Map.fetch!(held.validated.exports, export))

  @doc false
  # The holder registered: every other holder of the transport it knows told, so a reader
  # joins its exports and a region asks the page for its content. The page knows its
  # persistent regions from its stack; a region knows the page, and the other regions
  # once its content holds the graph.
  @spec announce(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def announce(socket) do
    page = Page.get(socket)

    case page.place do
      %{transport: transport} = place when is_pid(transport) ->
        for holder <- holders(place) -- [place.holder],
            pid = whereis(place.live, transport, holder),
            is_pid(pid),
            do: send(pid, {:macaw_live, :registered, place.holder, self()})

        socket

      _other ->
        socket
    end
  end

  defp holders(%{holder: :page, validated: validated}) do
    regions =
      for {name, %Macaw.Region{persistent: true}} <- validated.stack.regions,
          do: {:region, name}

    [:page | regions]
  end

  defp holders(%{graph: %Graph{} = graph}) do
    homes = for {_node, home} <- graph.homes, match?({:region, _}, home), uniq: true, do: home
    [:page | homes]
  end

  defp holders(_place), do: [:page]

  @doc false
  # Another holder of the transport registered (`{:macaw_live, :registered, holder,
  # pid}`): a region asks the page for its content, and a holder reading its exports
  # joins them.
  @spec registered(Phoenix.LiveView.Socket.t(), Graph.holder(), pid()) ::
          Phoenix.LiveView.Socket.t()
  def registered(socket, holder, pid) do
    place = Page.get(socket).place

    case {place.holder, holder} do
      {{:region, name}, :page} -> send(pid, {:macaw_live, :region, name, self()})
      _other -> :ok
    end

    if Map.has_key?(read_from(place), holder), do: join(socket, holder, pid), else: socket
  end

  # -- reading another holder's exports ----------------------------------------------------

  # The holder's exports edge joined, unless it is joined already with that owner: a join
  # sent and the owner watched, the mirror kept until the owner's whole answer replaces
  # it.
  defp join(socket, holder, pid \\ nil) do
    page = Page.get(socket)
    place = page.place
    edges = Map.fetch!(read_from(place), holder)
    entry = Map.get(place.sources, holder, %{pid: nil, ref: nil, mirror: nil, joining: false})
    pid = pid || whereis(place.live, place.transport, holder)

    entry =
      cond do
        pid == nil ->
          entry

        pid == entry.pid ->
          entry

        true ->
          if entry.ref, do: Process.demonitor(entry.ref, [:flush])
          send(pid, {:macaw_live, :join, {:exports, place.transport, holder}, self()})
          %{entry | pid: pid, ref: Process.monitor(pid), joining: true}
      end

    sources = Map.put(place.sources, holder, Map.put(entry, :edges, edges))
    Page.put(socket, %{page | place: %{place | sources: sources}})
  end

  @doc false
  # A reader's join of this holder's exports edge: watched, and answered whole.
  @spec joined(Phoenix.LiveView.Socket.t(), term(), pid()) :: Phoenix.LiveView.Socket.t()
  def joined(socket, key, pid) do
    page = Page.get(socket)

    case page.place do
      %{owner: %Edge{key: ^key} = owner} = place ->
        readers = Map.put_new_lazy(place.readers, pid, fn -> Process.monitor(pid) end)
        {:ok, seq, values} = Edge.current(owner)
        send(pid, {:macaw_live, :whole, key, self(), seq, values})
        Page.put(socket, %{page | place: %{place | readers: readers}})

      _other ->
        socket
    end
  end

  @doc false
  # An owner's whole answer: taken whole by the mirror, every export that differs from
  # the one held landed. An answer from an owner the reader no longer joins is dropped.
  @spec whole(Phoenix.LiveView.Socket.t(), term(), pid(), integer(), map()) ::
          Phoenix.LiveView.Socket.t()
  def whole(socket, {:exports, _transport, holder} = key, pid, seq, values) do
    place = Page.get(socket).place

    case Map.fetch(place.sources, holder) do
      {:ok, %{pid: ^pid} = entry} ->
        {mirror, changed} =
          case entry.mirror do
            nil -> {Mirror.new(key, {:ok, seq, values}), values}
            mirror -> Mirror.whole(mirror, {:ok, seq, values})
          end

        landed(socket, holder, %{entry | mirror: mirror, joining: false}, changed)

      _other ->
        socket
    end
  end

  @doc false
  # An owner's publication (spec/04 §1): the next sequence landed; a repeat ignored; a gap
  # joined again, its whole answer taken; any publication while a join waits ignored, the
  # whole answer holding it.
  @spec received(Phoenix.LiveView.Socket.t(), term(), integer(), map()) ::
          Phoenix.LiveView.Socket.t()
  def received(socket, {:exports, _transport, holder}, seq, values) do
    page = Page.get(socket)
    place = page.place

    case Map.fetch(place.sources, holder) do
      {:ok, %{joining: false, mirror: %Mirror{} = mirror} = entry} ->
        case Mirror.take(mirror, seq, values) do
          {:applied, mirror, changed} ->
            landed(socket, holder, %{entry | mirror: mirror}, changed)

          :repeat ->
            socket

          :gap ->
            send(entry.pid, {:macaw_live, :join, mirror.key, self()})
            sources = Map.put(place.sources, holder, %{entry | joining: true})
            Page.put(socket, %{page | place: %{place | sources: sources}})
        end

      _other ->
        socket
    end
  end

  # Changed exports put into the mirror states their bindings name, each surface's put
  # judged by its declaration (a refused value dropped and kept), and each surface whose
  # mirrors changed a pulse at once.
  defp landed(socket, holder, entry, values) do
    page = Page.get(socket)

    by_surface =
      for %{from: {:export, s, e}, to: {:state, reader, name}} <- entry.edges,
          Map.has_key?(values, {s, e}),
          Map.has_key?(page.surfaces, reader),
          reduce: %{} do
        acc ->
          Map.update(acc, reader, %{name => values[{s, e}]}, &Map.put(&1, name, values[{s, e}]))
      end

    {entry, pulses, surfaces} =
      Enum.reduce(by_surface, {entry, [], page.surfaces}, fn {reader, put},
                                                             {entry, pulses, surfaces} ->
        held = Map.fetch!(surfaces, reader)
        {mirror, state, changed} = Mirror.land(entry.mirror, held.state, put)
        surfaces = Map.put(surfaces, reader, %{held | state: state})
        {%{entry | mirror: mirror}, [{reader, changed} | pulses], surfaces}
      end)

    place = %{page.place | sources: Map.put(page.place.sources, holder, entry)}
    socket = Page.put(socket, %{page | surfaces: surfaces, place: place})
    pulsed(socket, Enum.reverse(pulses))
  end

  defp pulsed(socket, pulses) do
    Enum.reduce(pulses, socket, fn
      {_reader, []}, socket ->
        socket

      {reader, changed}, socket ->
        held = Map.fetch!(Page.get(socket).surfaces, reader)
        Pulse.event(socket, reader, changed, Clock.now(held.env[:clock]))
    end)
  end

  # -- carrying a surface's exports --------------------------------------------------------

  @doc false
  # A surface's state changed by `changed` (an event, an owner's value landed): each export
  # naming a changed state put into the mirrors its own process holds, and published on
  # the holder's edge when another holder reads it. A change that moves no export reaches
  # nothing.
  @spec carry(Phoenix.LiveView.Socket.t(), String.t(), [String.t()], DateTime.t()) ::
          Phoenix.LiveView.Socket.t()
  def carry(socket, surface, changed, now) do
    page = Page.get(socket)

    with %{graph: %Graph{} = graph} <- page.place,
         {:ok, held} <- Map.fetch(page.surfaces, surface),
         [_ | _] = moved <-
           for({e, st} <- held.validated.exports, st in changed, do: {e, export_value(held, e)}) do
      socket = direct(socket, graph, surface, moved, now)
      publish(socket, surface, moved)
    else
      _nothing -> socket
    end
  end

  # An export read in its own process: put into each mirror reading it, a pulse at once.
  defp direct(socket, graph, surface, moved, now) do
    page = Page.get(socket)

    puts =
      for {e, value} <- moved,
          %{via: :mirror, crosses: nil, to: {:state, reader, name}} <-
            Graph.readers(graph, {:export, surface, e}),
          Map.has_key?(page.surfaces, reader),
          reduce: %{} do
        acc -> Map.update(acc, reader, %{name => value}, &Map.put(&1, name, value))
      end

    Enum.reduce(puts, socket, fn {reader, values}, socket ->
      page = Page.get(socket)
      held = Map.fetch!(page.surfaces, reader)
      {:ok, state, changed, dropped} = Macaw.State.put(held.state, values)
      place = %{page.place | dropped: page.place.dropped ++ dropped}

      page = %{
        page
        | place: place,
          surfaces: Map.put(page.surfaces, reader, %{held | state: state})
      }

      socket = Page.put(socket, page)

      case changed do
        [] -> socket
        changed -> Pulse.event(socket, reader, changed, now)
      end
    end)
  end

  # The holder's exports another holder reads, published once on its edge.
  defp publish(socket, surface, moved) do
    page = Page.get(socket)

    case page.place.owner do
      %Edge{values: held} = owner ->
        values =
          for {e, value} <- moved,
              Map.has_key?(held, {surface, e}),
              into: %{},
              do: {{surface, e}, value}

        {owner, publication} = Edge.publish(owner, values)
        :ok = published(page.place, publication)
        Page.put(socket, %{page | place: %{page.place | owner: owner}})

      nil ->
        socket
    end
  end

  defp published(_place, nil), do: :ok

  defp published(place, publication),
    do: Enum.each(place.readers, fn {pid, _ref} -> send(pid, publication) end)

  # -- the page's side of its regions ------------------------------------------------------

  @doc false
  # A region's ask for its content (`{:macaw_live, :region, name, pid}`): the page answers
  # its persistent region's surfaces as the page validated them, the env they mount with,
  # the graph and the page's path, and watches the region. A name that is no persistent
  # region of its stack is answered with no content.
  @spec asked(Phoenix.LiveView.Socket.t(), String.t(), pid()) :: Phoenix.LiveView.Socket.t()
  def asked(socket, name, pid) do
    page = Page.get(socket)

    case page.place do
      %{holder: :page, validated: validated} = place ->
        content =
          case Map.fetch(validated.stack.regions, name) do
            {:ok, %Macaw.Region{persistent: true} = region} ->
              %{
                region: region,
                surfaces: Map.get(validated.regions, name, []),
                # Its surfaces with their panes, in page order (macaw spec/05 §5.1).
                entries: for(%{at: [:regions, ^name | _]} = e <- validated.surfaces, do: e),
                validated: validated,
                env: place.env,
                graph: place.graph,
                path: place.path
              }

            _other ->
              :none
          end

        send(pid, {:macaw_live, :content, self(), content})

        regions =
          case Map.fetch(place.regions, name) do
            {:ok, %{pid: ^pid}} ->
              place.regions

            {:ok, %{ref: ref}} ->
              Process.demonitor(ref, [:flush])
              Map.put(place.regions, name, %{pid: pid, ref: Process.monitor(pid)})

            :error ->
              Map.put(place.regions, name, %{pid: pid, ref: Process.monitor(pid)})
          end

        Page.put(socket, %{page | place: %{place | regions: regions}})

      _other ->
        socket
    end
  end

  # -- a region's side of its page ---------------------------------------------------------

  @doc false
  # A region's place taking the page's content: the page watched (an earlier one
  # unwatched), and the graph, the region and the path the content holds.
  @spec took(Page.t(), pid(), map()) :: Page.t()
  def took(%Page{place: place} = page, pid, content) do
    page_ref =
      case place.page do
        %{pid: ^pid, ref: ref} ->
          ref

        %{ref: ref} ->
          Process.demonitor(ref, [:flush])
          Process.monitor(pid)

        nil ->
          Process.monitor(pid)
      end

    %{
      page
      | place:
          %{
            place
            | page: %{pid: pid, ref: page_ref},
              graph: content.graph,
              region: content.region,
              path: content.path,
              # The page validated, whose `navigate` actions its cells' steps read.
              validated: content.validated
          }
          |> Map.put(
            :panes,
            Macaw.Live.Page.Panes.parents(Macaw.Live.Page.Panes.containers(content.entries))
          )
    }
  end

  @doc false
  # A surface a refill took out of the region: its state kept, so its content returning
  # starts from it as `Macaw.State.follow/3` keeps it (macaw spec/06 §4).
  @spec gone(Page.t(), String.t(), Macaw.State.t()) :: Page.t()
  def gone(%Page{place: place} = page, surface, state),
    do: %{page | place: %{place | gone: Map.put(place.gone, surface, state)}}

  # -- ends ---------------------------------------------------------------------------------

  @doc false
  # A `:DOWN` the place holds: a reader's (dropped), an owner's whose exports it reads (its
  # values kept, joined again when the next one registers), a region's at the page, or the
  # page's at a region (its values kept until the next page announces itself); `:error`
  # for another.
  @spec down(Phoenix.LiveView.Socket.t(), reference(), pid()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | :error
  def down(socket, ref, pid) do
    page = Page.get(socket)

    case page.place do
      %{} = place -> down(socket, page, place, ref, pid)
      nil -> :error
    end
  end

  defp down(socket, page, place, ref, pid) do
    source = Enum.find(place.sources, fn {_holder, entry} -> entry.ref == ref end)
    region = Enum.find(place.regions, fn {_name, entry} -> entry.ref == ref end)

    place =
      cond do
        Map.get(place.readers, pid) == ref ->
          %{place | readers: Map.delete(place.readers, pid)}

        source != nil ->
          {holder, entry} = source
          %{place | sources: Map.put(place.sources, holder, %{entry | pid: nil, ref: nil})}

        region != nil ->
          %{place | regions: Map.delete(place.regions, elem(region, 0))}

        match?(%{ref: ^ref}, place.page) ->
          %{place | page: nil}

        true ->
          nil
      end

    case place do
      nil -> :error
      place -> {:ok, Page.put(socket, %{page | place: place})}
    end
  end

  @doc false
  # The place's edges for `info/1`: its exports edge's sequence and each it reads.
  @spec info(Page.t()) :: map()
  def info(%Page{place: nil}), do: %{}

  def info(%Page{place: place}) do
    own = if place.owner, do: %{place.owner.key => place.owner.seq}, else: %{}

    for {_holder, %{mirror: %Mirror{key: key, seq: seq}}} <- place.sources,
        into: own,
        do: {key, seq}
  end

  @doc false
  # The mirror values the place's readers refused, by edge, for `info/1`.
  @spec dropped(Page.t()) :: map()
  def dropped(%Page{place: nil}), do: %{}

  def dropped(%Page{place: place}) do
    sources =
      for {_holder, %{mirror: %Mirror{key: key, dropped: [_ | _] = d}}} <- place.sources,
          into: %{},
          do: {key, d}

    if place.dropped == [], do: sources, else: Map.put(sources, :exports, place.dropped)
  end
end
