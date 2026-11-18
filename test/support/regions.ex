defmodule Macaw.Live.Test.Site do
  @moduledoc false
  # A template with a persistent region (spec/04 §3, macaw spec/06 §4): `main` in the
  # page's process, `sidebar` a sticky region of its own.
  use Macaw.Template

  template :site do
    region(:main, role: :main, fillable: true)
    region(:sidebar, role: :complementary, persistent: true, fillable: true)
  end
end

defmodule Macaw.Live.Test.SitePackage do
  @moduledoc false
  def __members__, do: [Macaw.Live.Test.Site]
end

defmodule Macaw.Live.Test.Regions do
  @moduledoc false
  # The pages of a visit through a persistent region (spec/04 §2, §3, §6, §7), by key:
  #
  #   * `:one`, `health` and `echo` in main and `side` in the sidebar: `side` and `echo`
  #     mirror health's export `service` (its state `filter`), `side` reads the page's
  #     `zoom`, and health mirrors side's export `shown` (its `:region` state `pick`);
  #   * `:two`, the same with health's `zoom` starting `"far"`, so a region joining it takes
  #     the next page's `:page` state;
  #   * `:three`, the sidebar filled with `notes` instead, health without its mirror;
  #   * `:renamed`, `:one` with health's state behind its export renamed;
  #   * `:wall`, `:one` with a wall display (a `:shared` pick) in the sidebar beside side;
  #   * `:cycle`, two surfaces whose mirrors read each other's exports across the region.

  alias Macaw.Surface

  def registry,
    do:
      Macaw.Registry.new!([
        Macaw.Builtin,
        Macaw.Live.Test.Package,
        Macaw.Live.Test.ContainedPackage,
        Macaw.Live.Test.SitePackage
      ])

  # A label showing each state, and a picker per state setting it from its event's `v`.
  defp cells(shown, picked) do
    for(s <- shown, do: {"test.label", name: "shown_#{s}", settings: %{"label" => {:state, s}}}) ++
      for(
        s <- picked,
        do:
          {"test.label",
           name: "picker_#{s}", actions: [%{on: "pick", set: s, value: {:event, [:value, "v"]}}]}
      )
  end

  def health(opts \\ []) do
    filter = Keyword.get(opts, :filter, "filter")
    mirror = Keyword.get(opts, :mirror, true)

    state =
      %{
        filter => %{type: :text, initial: "all"},
        "internal" => %{type: :text, initial: "x"},
        "zoom" => %{type: :text, initial: Keyword.get(opts, :zoom, "all"), scope: :page}
      }

    state =
      if mirror,
        do: Map.put(state, "noted", %{type: :text, from: {:export, "side", "shown"}}),
        else: state

    Surface.build!("health",
      state: state,
      exports: %{"service" => filter},
      cells:
        cells(
          [filter, "zoom"] ++ if(mirror, do: ["noted"], else: []),
          [filter, "internal", "zoom"]
        )
    )
  end

  def side do
    Surface.build!("side",
      state: %{
        "service" => %{type: :text, from: {:export, "health", "service"}},
        "pick" => %{type: :text, initial: "none", scope: :region},
        "menu" => %{type: :text, initial: "closed", scope: :session},
        "zoom" => %{type: :text, initial: "all", scope: :page},
        "note" => %{type: :text, initial: "none"}
      },
      exports: %{"shown" => "pick"},
      cells:
        cells(["service", "pick", "menu", "zoom", "note"], ["pick", "menu", "zoom", "note"]) ++
          [
            {"test.tally",
             name: "tally", source: "services", settings: %{"label" => {:state, "service"}}}
          ]
    )
  end

  # A surface in the page's own process mirroring health's export: read directly, no edge.
  def echo,
    do:
      Surface.build!("echo",
        state: %{"service" => %{type: :text, from: {:export, "health", "service"}}},
        cells: cells(["service"], [])
      )

  def notes,
    do:
      Surface.build!("notes",
        state: %{"pick" => %{type: :text, initial: "none", scope: :region}},
        cells: cells(["pick"], ["pick"])
      )

  def loop(name, other, export) do
    Surface.build!(name,
      state: %{"x" => %{type: :text, from: {:export, other, export}}},
      exports: %{"out" => "x"},
      cells: cells(["x"], [])
    )
  end

  # `{page, surfaces}` of a key.
  def page(key) do
    {sidebar, surfaces} =
      case key do
        :one -> {["side"], [health(), echo(), side()]}
        :two -> {["side"], [health(zoom: "far"), echo(), side()]}
        :three -> {["notes"], [health(mirror: false), notes()]}
        :renamed -> {["side"], [health(filter: "flt"), echo(), side()]}
        :wall -> {["side", "wall"], [health(), side(), Macaw.Live.Test.Fixtures.surface(:wall)]}
        :cycle -> {["loop_b"], [loop("loop_a", "loop_b", "out"), loop("loop_b", "loop_a", "out")]}
      end

    main = for s <- surfaces, s.name not in sidebar, do: s.name

    {:ok, page} =
      Macaw.Page.new(
        name: "p_#{key}",
        path: "/#{key}",
        title: "Page #{key}",
        h1: "Page #{key}",
        template: ["site"],
        regions: %{"main" => main, "sidebar" => sidebar}
      )

    {page, Map.new(surfaces, &{&1.name, &1})}
  end

  # A page's mount: its document and the env `Macaw.Live.mount_page/3` takes.
  def mount(key, live, overrides) do
    {page, surfaces} = page(key)

    env =
      [
        live: live,
        sources: Macaw.Live.Test.Fixtures.sources(),
        registry: registry(),
        ceiling: 1_000,
        surfaces: surfaces
      ]
      |> Keyword.merge(overrides)

    {page, env}
  end

  # The surfaces a page's own process mounts: those of its regions that aren't persistent.
  def names(page), do: Map.get(page.regions, "main", [])
end

defmodule Macaw.Live.Test.RegionsLive do
  @moduledoc false
  # A visit of several pages sharing a persistent region over one transport (spec/04 §3):
  # the page shown is a child LiveView, `Macaw.Live.Test.RegionPageLive`, mounting its page
  # with `Macaw.Live.mount_page/3`, and the region is `Macaw.Live.Region` beside it. A
  # navigation replaces the page child with the next one's while the region stays, as a
  # live navigation ends one page and joins the next with the sticky region kept. Its
  # session names the supervisor (`"live"`) and each page's key and overrides (`"pages"`);
  # with `"inline"` the page renders the region itself, with `Macaw.Live.Region.live_render/2`,
  # as a host's page template does.
  use Phoenix.LiveView, log: false

  @impl true
  def mount(_params, session, socket),
    do:
      {:ok,
       assign(socket,
         live: session["live"],
         pages: session["pages"],
         inline: session["inline"] == true,
         page: 1
       )}

  @impl true
  def handle_info({:navigate, page}, socket), do: {:noreply, assign(socket, page: page)}

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      {live_render(@socket, Macaw.Live.Test.RegionPageLive,
        id: "page-#{@page}",
        session: %{"live" => @live, "page" => Map.fetch!(@pages, @page), "inline" => @inline}
      )}
      {!@inline &&
        live_render(@socket, Macaw.Live.Region,
        id: "mw-region-sidebar",
        session: %{"mw_region" => "sidebar", "mw_live" => @live}
      )}
    </div>
    """
  end
end

defmodule Macaw.Live.Test.RegionPageLive do
  @moduledoc false
  # One page of `Macaw.Live.Test.RegionsLive`'s visit: its page mounted with
  # `Macaw.Live.mount_page/3`, its main region's surfaces rendered, answering the test's
  # asks.
  use Phoenix.LiveView, log: false

  alias Macaw.Live.Test.Regions

  @impl true
  def mount(_params, session, socket) do
    {key, overrides} = session["page"]
    {page, env} = Regions.mount(key, session["live"], overrides)

    case Macaw.Live.mount_page(socket, page, env) do
      {:ok, socket} ->
        {:ok, assign(socket, names: Regions.names(page), faults: [], inline: session["inline"])}

      {:error, faults} ->
        {:ok, assign(socket, names: [], faults: faults, macaw: nil, inline: false)}
    end
  end

  @impl true
  def handle_info({:reply, to, fun}, socket) when is_function(fun, 1) do
    send(to, {:replied, fun.(socket)})
    {:noreply, socket}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <main><Macaw.Live.surface :for={name <- @names} macaw={@macaw} name={name} /></main>
    {@inline && Macaw.Live.Region.live_render(@socket, "sidebar")}
    """
  end
end
