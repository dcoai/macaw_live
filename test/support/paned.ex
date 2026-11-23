defmodule Macaw.Live.Test.Paned do
  @moduledoc false
  # Pages with a container and navigate actions (spec/01 §8, §9), on `Macaw.Live.Test.Site`
  # (`main` in the page's process, `sidebar` a persistent region of its own):
  #
  #   * `home` in main: its `focus` set by `picker`'s pick, which then navigates to `twin`
  #     with the picked value as `service`; `away`'s pick navigates to `detail`; `noted`
  #     mirrors the `logs_pane` export `level`; `views`, tabs over two panes, `overview`
  #     (the surface `overview_pane`, shown first) and `logs` (`logs_pane`, whose `tally`
  #     is contained);
  #   * `side_note` in the sidebar;
  #   * pages: `home` (`/home`), `twin` (`/twin/:service`, the same surfaces, so the same
  #     plan) and `detail` (`/detail/:service`, `overview_pane` alone, another plan);
  #     `wide` (`/wide/:service`, `wide(n)`'s n surfaces of five cells each) is a target
  #     as large as a test asks; `{:sharing, n}` (`/sharing`) mounts `sharing(n)`'s n
  #     surfaces in main, the first three sharing the `:page` state `zoom`.
  #
  # The host validates its targets once with `Macaw.Live.validate_pages/1` (`pages/2`) and
  # passes them to each mount as `pages:`.

  alias Macaw.Surface

  defp label(name, settings), do: {"test.label", name: name, settings: settings}

  def home do
    Surface.build!("home",
      state: %{
        "focus" => %{type: :text, initial: "none"},
        "noted" => %{type: :text, from: {:export, "logs_pane", "level"}}
      },
      cells: [
        label("shown_focus", %{"label" => {:state, "focus"}}),
        label("shown_noted", %{"label" => {:state, "noted"}}),
        {"test.label",
         name: "picker",
         actions: [
           %{on: "pick", set: "focus", value: {:event, [:value, "v"]}},
           %{on: "pick", navigate: "twin", params: %{"service" => {:event, [:value, "v"]}}}
         ]},
        {"test.label",
         name: "away",
         actions: [
           %{on: "pick", navigate: "detail", params: %{"service" => {:event, [:value, "v"]}}}
         ]},
        {"macaw.tabs",
         name: "views",
         settings: %{"label" => "Views"},
         panes: [
           %{name: "overview", label: "Overview", surface: "overview_pane"},
           %{name: "logs", label: "Logs", surface: "logs_pane"}
         ]}
      ]
    )
  end

  def overview,
    do: Surface.build!("overview_pane", cells: [label("hello", %{"label" => "Overview here"})])

  # `level` at `scope`, `:surface` unless a test restores it through the viewer's carrier.
  def logs(scope \\ :surface) do
    Surface.build!("logs_pane",
      state: %{"level" => %{type: :text, initial: "warn", scope: scope}},
      exports: %{"level" => "level"},
      cells: [
        label("shown_level", %{"label" => {:state, "level"}}),
        {"test.label",
         name: "picker_level",
         actions: [%{on: "pick", set: "level", value: {:event, [:value, "v"]}}]},
        {"test.tally",
         name: "tally", source: "services", settings: %{"label" => {:state, "level"}}}
      ]
    )
  end

  # A theme switch beside tabs over the overview and logs panes (spec/06 §2.4): the
  # viewer's theme reaches the panes the container shows, at the `:themed` page.
  def themed_home do
    Surface.build!("themed_home",
      cells: [
        {"macaw.theme_switch",
         name: "theme",
         kind: :control,
         actions: [%{on: "theme", set: "theme", value: {:event, :value}}]},
        {"macaw.tabs",
         name: "views",
         settings: %{"label" => "Views"},
         panes: [
           %{name: "overview", label: "Overview", surface: "overview_pane"},
           %{name: "logs", label: "Logs", surface: "logs_pane"}
         ]}
      ]
    )
  end

  # The pages' registry with the theme `house_blend` of its own (macaw spec/12 §1.1).
  def themed_registry,
    do:
      Macaw.Registry.new!(
        [
          Macaw.Builtin,
          Macaw.Live.Test.Package,
          Macaw.Live.Test.ContainedPackage,
          Macaw.Live.Test.SitePackage
        ],
        themes: [Macaw.Layers.Theme.new!(name: :house_blend)]
      )

  def side_note,
    do:
      Surface.build!("side_note",
        state: %{"note" => %{type: :text, initial: "kept", scope: :region}},
        cells: [label("shown_note", %{"label" => {:state, "note"}})]
      )

  # Two surfaces whose mirrors read each other's exports, both in main: a cycle.
  def loop(name, other),
    do:
      Surface.build!(name,
        state: %{"x" => %{type: :text, from: {:export, other, "out"}}},
        exports: %{"out" => "x"},
        cells: [label("shown_x", %{"label" => {:state, "x"}})]
      )

  # `n` surfaces of five labels each, `wide_1` to `wide_<n>`.
  def wide(n) do
    for i <- 1..n do
      Surface.build!("wide_#{i}",
        state: %{"note" => %{type: :text, initial: "w#{i}"}},
        cells: for(j <- 1..5, do: label("shown_#{j}", %{"label" => {:state, "note"}}))
      )
    end
  end

  # `n` surfaces, `share_1` to `share_<n>`, at least 4: the first three declare `zoom` at
  # `:page`, so they hold one value (macaw spec/03 §2.1); the fourth declares `other` at
  # `:page`, shared by none; each declares its own `note`, and a label and a picker show
  # and set each of its states.
  def sharing(n) when n >= 4 do
    for i <- 1..n do
      paged =
        cond do
          i <= 3 -> %{"zoom" => %{type: :text, initial: "all", scope: :page}}
          i == 4 -> %{"other" => %{type: :text, initial: "all", scope: :page}}
          true -> %{}
        end

      state = Map.put(paged, "note", %{type: :text, initial: "s#{i}"})

      Surface.build!("share_#{i}",
        state: state,
        cells:
          for(s <- Map.keys(state), do: label("shown_#{s}", %{"label" => {:state, s}})) ++
            for(
              s <- Map.keys(state),
              do:
                {"test.label",
                 name: "picker_#{s}",
                 actions: [%{on: "pick", set: s, value: {:event, [:value, "v"]}}]}
            )
      )
    end
  end

  def surfaces(scope \\ :surface),
    do: Map.new([home(), overview(), logs(scope), side_note()], &{&1.name, &1})

  # The host's targets, validated once: the named pages, each with `extra` surfaces beside
  # the fixture's.
  def pages(pages, extra \\ [], scope \\ :surface) do
    {:ok, validated} =
      Macaw.Live.validate_pages(
        pages: Map.new(pages, &{&1.name, &1}),
        surfaces: Map.merge(surfaces(scope), Map.new(extra, &{&1.name, &1})),
        sources: Macaw.Live.Test.Fixtures.sources(),
        registry: Macaw.Live.Test.Regions.registry()
      )

    validated
  end

  def page(:home), do: page("home", "/home", ["home"], %{})
  def page(:twin), do: page("twin", "/twin/:service", ["home"], %{"service" => %{type: :text}})

  def page(:detail),
    do: page("detail", "/detail/:service", ["overview_pane"], %{"service" => %{type: :text}})

  def page({:wide, n}),
    do:
      page("wide", "/wide/:service", Enum.map(1..n, &"wide_#{&1}"), %{
        "service" => %{type: :text}
      })

  def page(:themed), do: page("themed", "/themed", ["themed_home"], %{})

  def page({:sharing, n}),
    do: page("sharing", "/sharing", Enum.map(1..n, &"share_#{&1}"), %{})

  def page(:cycle) do
    {:ok, page} =
      Macaw.Page.new(
        name: "cycle",
        path: "/cycle",
        title: "Cycle",
        h1: "Cycle",
        template: ["site"],
        regions: %{"main" => ["loop_a", "loop_b"]}
      )

    page
  end

  defp page(name, path, main, params) do
    {:ok, page} =
      Macaw.Page.new(
        name: name,
        path: path,
        title: name,
        h1: name,
        template: ["site"],
        regions: %{"main" => main, "sidebar" => ["side_note"]},
        params: params
      )

    page
  end

  # A page's mount: its document and the env `Macaw.Live.mount_page/3` takes. The override
  # `wide: n` adds the target `wide` of n surfaces, which a session's cookie can't carry;
  # `level: scope` declares `logs_pane`'s `level` at that scope.
  def mount(key, live, overrides) do
    {n, overrides} = Keyword.pop(overrides, :wide)
    {scope, overrides} = Keyword.pop(overrides, :level, :surface)
    extra = if n, do: wide(n), else: []
    targets = [page(:twin), page(:detail)] ++ if(n, do: [page({:wide, n})], else: [])

    surfaces =
      case key do
        :cycle ->
          %{"loop_a" => loop("loop_a", "loop_b"), "loop_b" => loop("loop_b", "loop_a")}

        {:sharing, n} ->
          Map.merge(surfaces(scope), Map.new(sharing(n), &{&1.name, &1}))

        :themed ->
          Map.put(surfaces(scope), "themed_home", themed_home())

        _key ->
          Map.merge(surfaces(scope), Map.new(extra, &{&1.name, &1}))
      end

    env =
      [
        live: live,
        sources: Macaw.Live.Test.Fixtures.sources(),
        registry:
          if(key == :themed, do: themed_registry(), else: Macaw.Live.Test.Regions.registry()),
        ceiling: 1_000,
        surfaces: surfaces,
        pages: pages(targets, extra, scope)
      ]
      |> Keyword.merge(overrides)

    {page(key), env}
  end
end

defmodule Macaw.Live.Test.Refusing do
  @moduledoc false
  # A navigation behavior refusing every step, with its argument as the fault's reason.
  @behaviour Macaw.Live.Navigation

  @impl true
  def navigate(reason, _socket, target, _params), do: {:error, [{[:navigate, target], reason}]}
end

defmodule Macaw.Live.Test.PageLive do
  @moduledoc false
  # A host LiveView mounting a page with `Macaw.Live.mount_page/3` (spec/01 §8): its main
  # region's surface rendered and its persistent region rendered with
  # `Macaw.Live.Region.live_render/2`, as a host's page template does. Its session names the
  # supervisor (`"live"`), the page's key and overrides (`"page"`, see
  # `Macaw.Live.Test.Paned`) and the test (`"test"`), sent each navigation step its
  # handle_info takes, `{:navigated, target, params}`.
  use Phoenix.LiveView, log: false

  alias Macaw.Live.Test.Paned

  @impl true
  def mount(_params, session, socket) do
    {key, overrides} = session["page"]
    {page, env} = Paned.mount(key, session["live"], overrides)
    socket = assign(socket, test: session["test"])

    case Macaw.Live.mount_page(socket, page, env) do
      {:ok, socket} ->
        {:ok, assign(socket, names: Enum.map(page.regions["main"], & &1.surface), faults: [])}

      {:error, faults} ->
        {:ok, assign(socket, names: [], faults: faults, macaw: nil)}
    end
  end

  @impl true
  def handle_info({:macaw_live, :navigate, target, params}, socket) do
    send(socket.assigns.test, {:navigated, target, params})
    {:noreply, socket}
  end

  def handle_info({:reply, to, fun}, socket) when is_function(fun, 1) do
    send(to, {:replied, fun.(socket)})
    {:noreply, socket}
  end

  def handle_info({:run, to, fun}, socket) when is_function(fun, 1) do
    {answer, socket} = fun.(socket)
    send(to, {:ran, answer})
    {:noreply, socket}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <main><Macaw.Live.surface :for={name <- @names} macaw={@macaw} name={name} /></main>
    {@macaw && Macaw.Live.Region.live_render(@socket, "sidebar")}
    <ul id="faults"><li :for={fault <- @faults}>{inspect(fault)}</li></ul>
    """
  end
end
