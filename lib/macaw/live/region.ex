defmodule Macaw.Live.Region do
  @moduledoc """
  A persistent region's sticky LiveView (spec/04 §3, macaw spec/06 §4): a process of its
  own that survives live navigation between pages sharing the region, its components
  keeping their processes and state, and focus inside it kept.

  The page's template renders it, once per persistent region, with `live_render/2`:

      {Macaw.Live.Region.live_render(@socket, "sidebar")}

  which is `live_render(socket, Macaw.Live.Region, id: "mw-region-<name>", sticky: true,
  session: %{"mw_region" => name, "mw_live" => live})`. The session holds only the region's
  name and the supervisor's; the page's document and env reach the region from the page,
  never through the session, which is signed into the HTML.

    * **It holds its own `%Macaw.Live.Page{}`** of its surfaces, mounted as
      `Macaw.Live.mount/3` mounts them, with its own monitors, cells and pulses.
    * **It registers by its transport,** `{:region, transport_pid, name}` in the
      supervisor's `Registry`, as the page registers by its (`{:page, transport_pid}`).
      Each finds the other there and nowhere else, and tells the other it is there; the
      region then asks the page for its content (its surfaces as the page validated them,
      the env they mount with, the page's DAG and its path) and joins the page's edges:
      its `:page` state (`Macaw.Live.Scopes.join/5`) and the exports its mirrors read. The
      page joins the exports the region's surfaces publish to its own mirrors. Each
      watches the other.
    * **Its `:region` state lives here,** each surface's instance the region's name: two of
      its surfaces declaring one `:region` name hold one value. It applies an event to
      `:surface`, `:region` and `:viewer` state itself (`Macaw.Live.Scopes.held(:region)`)
      and sends a `:page` write to the page, a `:session` write to the visit and a
      `:shared` write to its owner, taking each back from its owner's publication.
    * **On live navigation** the old page ends and the next registers. The region reads
      the old page's `:DOWN` and keeps its mirrors' values, and takes the next page's
      content when it is told: each surface it keeps follows `Macaw.Region.kept(region,
      :navigate)` with `Macaw.State.follow/3`, its `:page` values back at their initial
      values under the next page's path, then joins the next page's edges and takes their
      values whole. Its `:surface` and `:region` state, its contained cells' processes and
      their values are untouched.
    * **When the next page fills the region differently,** the surfaces no longer in it are
      unmounted and the new ones mounted. A surface that returns starts from its old state
      as `Macaw.State.follow(old, Macaw.Region.kept(region, :refill), instances)` keeps it:
      its `:surface` and `:region` state gone with the content, and the values the scopes'
      owners hold (`:page`, `:session`, `:viewer`, `:shared`) taken again when it joins
      them.
    * **A crashed region** is LiveView's to rejoin: it mounts again, finds its page and
      joins its edges, its `:region` state starting at its initial values.

  Before the socket connects there is no transport to find the page by, so the region
  renders empty and fills once it connects.
  """

  use Phoenix.LiveView, log: false

  alias Macaw.Live.Page
  alias Macaw.Live.Page.Edges

  @doc """
  The page template's render of the persistent region `name`: a sticky
  `live_render/3` of this LiveView, its session the region's name and the page's
  supervisor. `socket` is the page's, mounted by `Macaw.Live.mount_page/3`.
  """
  @spec live_render(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Rendered.t()
  def live_render(%Phoenix.LiveView.Socket{} = socket, name) when is_binary(name) do
    %Page{place: %{live: live}} = Page.get(socket)

    Phoenix.Component.live_render(socket, __MODULE__,
      id: "mw-region-#{name}",
      sticky: true,
      session: %{"mw_region" => name, "mw_live" => live}
    )
  end

  @impl true
  def mount(_params, %{"mw_region" => name, "mw_live" => live}, socket) do
    socket = assign(socket, region: name, names: [], macaw: nil, faults: %{})

    if connected?(socket) and Macaw.Live.Supervisor.running?(live) do
      transport = socket.transport_pid
      registry = Macaw.Live.Supervisor.child(live, :registry)

      case Registry.register(registry, {:region, transport, name}, live) do
        {:ok, _owner} ->
          socket = Page.put(socket, %Page{place: Edges.region(name, live, transport)})

          # Asked of a page already there; a page that registers later tells the region.
          case Edges.whereis(live, transport, :page) do
            nil -> :ok
            pid -> send(pid, {:macaw_live, :region, name, self()})
          end

          {:ok, Edges.announce(socket)}

        {:error, {:already_registered, _other}} ->
          {:ok, socket}
      end
    else
      {:ok, socket}
    end
  end

  @impl true
  def handle_info({:macaw_live, :content, pid, content}, socket) when is_pid(pid),
    do: {:noreply, content(socket, pid, content)}

  # The runtime's messages before the region mounts its first surface, when its hook isn't
  # attached yet.
  def handle_info(message, socket) do
    case Page.get(socket) do
      %Page{hooks: hooks} when hooks != [] -> {:noreply, socket}
      %Page{} -> {:noreply, elem(Page.handle_info(message, socket), 1)}
      nil -> {:noreply, socket}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div data-mw-region={@region}>
      <Macaw.Live.surface :for={name <- @names} macaw={@macaw} name={name} />
    </div>
    """
  end

  # The page's content taken (spec/04 §3): its first, the next page's after a live
  # navigation, or the same page's again (nothing moves but the joins).
  defp content(socket, _pid, :none), do: socket

  defp content(socket, pid, content) do
    page = Page.get(socket)
    navigated? = page.place.path != nil and not match?(%{pid: ^pid}, page.place.page)
    first? = page.place.path == nil

    if navigated? or first? do
      refilled(socket, pid, content)
    else
      Edges.ready(socket)
    end
  end

  defp refilled(socket, pid, content) do
    page = Page.get(socket)
    region = content.region
    instances = %{page: content.env[:page] || content.path}
    # Its surfaces and their panes (spec/01 §8).
    wanted = Map.new(content.entries, &{&1.surface, &1.validated})

    # A surface stays when the next page holds it as this one did.
    {staying, leaving} =
      Enum.split_with(page.surfaces, fn {name, held} ->
        Map.get(wanted, name) == held.validated
      end)

    socket =
      Enum.reduce(leaving, socket, fn {name, held}, socket ->
        socket = Page.put(socket, Edges.gone(Page.get(socket), name, held.state))
        {:ok, socket} = Macaw.Live.unmount(socket, name)
        socket
      end)

    page = Edges.took(Page.get(socket), pid, content)
    socket = Page.put(socket, page)

    # The surfaces kept follow the region's navigation and join the next page's `:page`
    # edge; the `:page` edge is the next page's whatever surface reads it.
    socket =
      Macaw.Live.Page.Scopes.paged_region(
        socket,
        pid,
        Macaw.Region.kept(region, :navigate),
        instances
      )

    kept = Enum.map(staying, &elem(&1, 0))

    containers = Macaw.Live.Page.Panes.containers(content.entries)

    socket =
      Enum.reduce(content.entries, socket, fn entry, socket ->
        if entry.surface in kept,
          do: socket,
          else: mounted(socket, entry, content.env, containers, region, instances)
      end)

    names =
      for v <- content.surfaces,
          Map.has_key?(Page.get(socket).surfaces, v.surface.name),
          do: v.surface.name

    socket
    |> Macaw.Live.Page.Panes.remounted()
    |> assign(names: names)
    |> Edges.ready()
    |> Edges.announce()
  end

  # A surface mounted in the region: from its old state as a refill keeps it when it
  # returns, else from its initial values. A mount's faults leave it out, kept by name in
  # the `faults` assign.
  defp mounted(socket, entry, env, containers, region, instances) do
    name = entry.surface
    page = Page.get(socket)

    env =
      case Map.fetch(page.place.gone, name) do
        {:ok, old} ->
          {:ok, state, _changed} =
            Macaw.State.follow(old, Macaw.Region.kept(region, :refill), instances)

          Keyword.put(env, :state, state)

        :error ->
          env
      end

    case Macaw.Live.mount_entry(socket, entry, env, containers) do
      {:ok, socket} -> socket
      {:error, faults} -> assign(socket, faults: Map.put(socket.assigns.faults, name, faults))
    end
  end
end
