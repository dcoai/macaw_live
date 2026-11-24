defmodule Macaw.Live.Test.Fixtures do
  @moduledoc false
  # The fixture surfaces the suite mounts, each with its sources and env. Every fixture is
  # of pure cells (spec/00 §6 step 1), over the test components of test/support and
  # macaw's built-in table.

  alias Macaw.Live.Test.Rows
  alias Macaw.Surface

  @now ~U[2026-11-16 12:00:00Z]
  @params %{"agg" => %{type: :category, values: ["max", "mean"], default: "mean"}}

  def now, do: @now

  @packages [
    Macaw.Builtin,
    Macaw.Live.Test.Package,
    Macaw.Live.Test.ContainedPackage,
    Macaw.Live.Test.GridPackage,
    Macaw.Live.Test.HookedPackage,
    Macaw.Live.Test.AssetsPackage
  ]

  def registry, do: Macaw.Registry.new!(@packages)

  # The registry with a theme of its own, `house_blend`, which a viewer's `theme`
  # preference names (macaw spec/03 §1.7.3).
  def themed_registry,
    do: Macaw.Registry.new!(@packages, themes: [Macaw.Layers.Theme.new!(name: :house_blend)])

  # The fixtures' sources with the reference grid's board of `n` items (spec/07 §1).
  def board_sources(n, changes \\ %{}, opts \\ []),
    do: Map.put(sources(), "board", {Macaw.Live.Test.Board.new(n, changes, opts), nil})

  def rows,
    do:
      for(
        {host, v} <- [{"b", 1.0}, {"c", 3.0}, {"a", 2.0}],
        do: %{"t" => @now, "v" => v, "host" => host}
      )

  # The fixtures' two sources. `notify:` reports their fetches; `gate:` holds metrics'
  # fetches; `push: false` makes both pulled; `fail:` makes metrics fail (`:error`) or
  # raise (`:raise`); `metrics:` is how many rows metrics holds (4); `services:`, an Agent
  # holding services' rows, lets a test change them, and `stream:`, an Agent holding a
  # position, says where services' stream is (`Macaw.Live.Test.Rows`).
  def sources(opts \\ []) do
    push = Keyword.get(opts, :push, true)

    %{
      "happenings" => {%Macaw.Live.Test.Events{}, nil},
      "hosts" => {%Macaw.Live.Test.Hosts{}, nil},
      "sorted" => {%Macaw.Live.Test.Events{}, nil},
      "services" =>
        {%Rows{
           rows: rows(),
           held: opts[:services],
           stream: opts[:stream],
           notify: opts[:notify],
           name: "services",
           push: push
         }, nil},
      "events" =>
        {%Rows{rows: Rows.rows(2), notify: opts[:notify], name: "events", push: push}, nil},
      "shared" =>
        {%Rows{
           rows: Rows.rows(5),
           notify: opts[:notify],
           gate: opts[:shared_gate],
           name: "shared",
           push: push,
           independent: true
         }, nil},
      "plain" =>
        {%Rows{
           rows: Rows.rows(2_000),
           notify: opts[:notify],
           name: "plain",
           push: push,
           budget: false,
           switch: opts[:switch]
         }, nil},
      "metrics" =>
        {%Rows{
           rows: Rows.rows(Keyword.get(opts, :metrics, 4)),
           params: @params,
           notify: opts[:notify],
           gate: opts[:gate],
           name: "metrics",
           push: push,
           fail: opts[:fail],
           switch: opts[:switch]
         }, nil}
    }
  end

  @source_options [
    :notify,
    :gate,
    :shared_gate,
    :push,
    :fail,
    :metrics,
    :switch,
    :services,
    :stream
  ]

  # The fixtures' sources answering as told (`Macaw.Live.Test.Answer`), by name, each
  # pushing unless its answer is `{:pulled, answer}`.
  def answers(answers) do
    for {name, answer} <- answers, into: %{} do
      {push, answer} =
        case answer do
          {:pulled, answer} -> {false, answer}
          answer -> {true, answer}
        end

      {name, {%Macaw.Live.Test.Answer{answer: answer, name: name, push: push}, nil}}
    end
  end

  # The surface each fixture names, by its name.
  def name({fixture, name}) when is_atom(fixture), do: name
  def name(fixture), do: Atom.to_string(fixture)

  def surface({fixture, name}), do: surface(fixture, name)
  def surface(fixture), do: surface(fixture, Atom.to_string(fixture))

  # A count of the time series (`Macaw.Live.Test.Series`) over the surface's window, and a
  # picker setting it (spec/07 §11).
  def surface(:series, name) do
    Surface.build!(name,
      cells: [
        {"test.count", name: "count", source: "series", settings: %{"label" => "Series"}},
        {"test.label",
         name: "picker",
         actions: [%{on: "pick", set: "window", value: {:event, [:value, "window"]}}]}
      ]
    )
  end

  # A table sorted by a state, a label bound to another, a count whose request is bound to
  # a third, and a count bound to nothing.
  def surface(:status, name) do
    Surface.build!(name,
      title: "Service status",
      state: %{
        "sort" => %{type: :text, initial: "v"},
        "label" => %{type: :text, initial: "Hello"},
        "agg" => %{type: :category, values: ["max", "mean"], initial: "mean"}
      },
      cells: [
        {"macaw.table",
         source: "services",
         settings: %{"sort" => {:state, "sort"}},
         actions: [%{on: "sort", set: "sort", value: {:event, [:value, "sort"]}}]},
        {"test.label",
         settings: %{"label" => {:state, "label"}},
         actions: [
           %{on: "pick", set: "label", value: {:event, [:value, "label"]}},
           %{on: "pick", set: "agg", value: {:event, [:value, "agg"]}}
         ]},
        {"test.count",
         source: "metrics", settings: %{"label" => "Metrics"}, params: %{"agg" => {:state, "agg"}}},
        {"test.count", source: "services", settings: %{"label" => "Services"}}
      ]
    )
  end

  # A count over each of three sources, and a count whose label and request are each bound
  # to a state a picker sets.
  def surface(:three, name) do
    Surface.build!(name,
      state: %{
        "label" => %{type: :text, initial: "Bound"},
        "agg" => %{type: :category, values: ["max", "mean"], initial: "mean"}
      },
      cells: [
        {"test.count", name: "services", source: "services", settings: %{"label" => "Services"}},
        {"test.count", name: "metrics", source: "metrics", settings: %{"label" => "Metrics"}},
        {"test.count", name: "events", source: "events", settings: %{"label" => "Events"}},
        {"test.count",
         name: "bound",
         source: "metrics",
         settings: %{"label" => {:state, "label"}},
         params: %{"agg" => {:state, "agg"}}},
        {"test.label",
         name: "picker",
         actions: [
           %{on: "pick", set: "label", value: {:event, [:value, "label"]}},
           %{on: "pick", set: "agg", value: {:event, [:value, "agg"]}}
         ]}
      ]
    )
  end

  # Counts over two derived sources, one reading services and metrics, one reading it.
  def surface(:derived, name) do
    Surface.build!(name,
      cells: [
        {"test.count", name: "both", source: "both"},
        {"test.count", name: "total", source: "total"},
        {"test.count", name: "services", source: "services"}
      ]
    )
  end

  # A contained tally over a viewer-independent source (spec/03 §6), its budget bound to a
  # state, a count over a viewer-dependent one, and a picker setting the budget and the
  # standard window.
  def surface(:independent, name) do
    Surface.build!(name,
      state: %{"budget" => %{type: :number, initial: 2}},
      cells: [
        {"test.tally",
         name: "tally", source: "shared", settings: %{"budget" => {:state, "budget"}}},
        {"test.count", name: "own", source: "services"},
        {"test.label",
         name: "picker",
         actions: [
           %{on: "pick", set: "budget", value: {:event, [:value, "budget"]}},
           %{on: "pick", set: "window", value: {:event, [:value, "window"]}}
         ]}
      ]
    )
  end

  # A wall display (spec/04 §4): its `pick` is `:shared`, one value for every viewer, its
  # `note` the viewer's own; a label shows each, and a picker's pick sets both. `:wall2` is
  # a second version of it, one more cell.
  def surface(:wall, name), do: wall(name, [])

  # A surface of the scopes past :shared (spec/04 §5): `menu` the visit's, `filter` the
  # page's, `unit` the viewer's, `note` the surface's own, and `hover` the browser's alone;
  # a label shows each held one, and a picker per held one sets it from its event's `v`.
  def surface(:scoped, name) do
    held = [{"menu", :session}, {"filter", :page}, {"unit", :viewer}, {"note", :surface}]

    Surface.build!(name,
      state: %{
        "menu" => %{type: :text, values: ["closed", "open"], initial: "closed", scope: :session},
        "filter" => %{type: :text, initial: "all", scope: :page},
        "unit" => %{
          type: :text,
          values: ["metric", "imperial"],
          initial: "metric",
          scope: :viewer
        },
        "note" => %{type: :text, initial: "none"},
        "hover" => %{type: :time, scope: :local}
      },
      cells:
        for(
          {state, _scope} <- held,
          do: {"test.label", name: "shown_#{state}", settings: %{"label" => {:state, state}}}
        ) ++
          for(
            {state, _scope} <- held,
            do:
              {"test.label",
               name: "picker_#{state}",
               actions: [%{on: "pick", set: state, value: {:event, [:value, "v"]}}]}
          )
    )
  end

  def surface(:wall2, name),
    do: wall(name, [{"test.label", name: "extra", settings: %{"label" => "v2"}}])

  # A count over services, and a picker setting the standard window, which a sliding
  # window (`%{last: seconds}`) moves with the page's now (spec/03 §2).
  def surface(:sliding, name) do
    Surface.build!(name,
      cells: [
        {"test.count", name: "count", source: "services"},
        {"test.label",
         name: "picker",
         actions: [%{on: "pick", set: "window", value: {:event, [:value, "window"]}}]}
      ]
    )
  end

  # Two contained tallies whose budgets follow their width, one over a source honoring a
  # budget (metrics, its `metrics:` rows) and one over one that doesn't (plain), and a count
  # over plain.
  def surface(:sized, name) do
    Surface.build!(name,
      cells: [
        {"test.tally", name: "honors", source: "metrics", settings: %{"per" => 0.5}},
        {"test.tally", name: "finishes", source: "plain", settings: %{"per" => 0.5}},
        {"test.count", name: "count", source: "plain", settings: %{"label" => "Plain"}}
      ]
    )
  end

  # A count reading a state source, one reading a source, and a picker setting the state.
  def surface(:stated, name) do
    Surface.build!(name,
      state: %{"label" => %{type: :text, initial: "Hello"}},
      cells: [
        {"test.count", name: "stated", source: {:state, "label"}},
        {"test.count", name: "fetched", source: "services"},
        {"test.label",
         name: "picker",
         actions: [%{on: "pick", set: "label", value: {:event, [:value, "label"]}}]}
      ]
    )
  end

  # States whose legal values come from the data (`values_from`, macaw spec/07 §2.2), each
  # set by a picker from its event's `v`: `host` the surface's, from the services' hosts
  # (a fetch: b, c, a), `menu` the visit's from the same, and `kind` from the hosts
  # source's declared values (a, b, c, no fetch); and four the pickers never write, each
  # over another source, which an event must not read.
  def surface(:legal, name), do: legal(name, true)

  # `:legal` without the four states no picker writes.
  def surface(:legal_alone, name), do: legal(name, false)

  # A theme switch (macaw spec/05 §6.7) writing the viewer's `theme` preference, beside a
  # label whose `pick` writes `mood`, a state no cell reads, mounted with `themed: true`,
  # on `themed_registry/0`.
  def surface(:themed, name) do
    Surface.build!(name,
      state: %{"mood" => %{type: :text}},
      cells: [
        {"macaw.theme_switch",
         name: "theme",
         kind: :control,
         actions: [%{on: "theme", set: "theme", value: {:event, :value}}]},
        {"test.label",
         name: "note",
         settings: %{"label" => "themed"},
         actions: [%{on: "pick", set: "mood", value: {:event, [:value, "v"]}}]}
      ]
    )
  end

  # The declared view controls (macaw spec/05 §6.7) offering states from the data: a
  # filter of `host`, from the services' hosts (a fetch), one of `kind`, from the hosts
  # source's declared values (no fetch), and a sort over closed values, which reads no
  # source; and the services' table, whose reader a change of the services reaches.
  def surface(:controls, name) do
    Surface.build!(name,
      state: %{
        "host" => %{type: :category, values_from: "services.host"},
        "kind" => %{type: :category, values_from: "hosts.host"},
        "services.sort" => %{type: :text, values: ["host", "v"], initial: "host"},
        "services.order" => %{type: :category, values: ["asc", "desc"], initial: "asc"}
      },
      cells: [
        {"macaw.filter",
         name: "host",
         kind: :control,
         actions: [%{on: "filter", set: "host", value: {:event, :value}}]},
        {"macaw.filter",
         name: "kind",
         kind: :control,
         actions: [%{on: "filter", set: "kind", value: {:event, :value}}]},
        {"macaw.sort",
         name: "sort",
         kind: :control,
         actions: [
           %{on: "sort", set: "services.sort", value: {:event, [:value, "sort"]}},
           %{on: "sort", set: "services.order", value: {:event, [:value, "order"]}}
         ]},
        {"macaw.table", name: "services", source: "services"}
      ]
    )
  end

  # A visitor's changes to the services' rows (macaw spec/13 §3, #94): an add form adding
  # to them, the table with a remove control in each row, the reset control taking every
  # change back, and a label reading nothing, which no change renders. Its host's policy is
  # the mount's `overlays:` override, built by `mount/4`.
  def surface(:changes, name) do
    Surface.build!(name,
      cells: [
        {"macaw.add_form", name: "add", kind: :control, actions: [%{on: "add", add: "services"}]},
        {"macaw.table",
         name: "services",
         source: "services",
         settings: %{"identity" => "host", "remove" => "Remove"},
         actions: [%{on: "remove", remove: "services"}]},
        {"macaw.reset",
         name: "start_over", kind: :control, actions: [%{on: "press", reset: :all}]},
        {"test.label", name: "other", settings: %{"label" => "untouched"}}
      ]
    )
  end

  # Components that raise, throw, loop and grow their heap in render, beside one that draws.
  def surface(:crash, name) do
    Surface.build!(name,
      state: %{"mode" => %{type: :text, initial: "raise"}},
      cells: [
        {"test.label", name: "raises", settings: %{"mode" => {:state, "mode"}}},
        {"test.label", name: "throws", settings: %{"mode" => "throw"}},
        {"test.label", name: "loops", settings: %{"mode" => "loop"}},
        {"test.label", name: "grows", settings: %{"mode" => "grow"}},
        {"test.label",
         name: "draws",
         settings: %{"label" => "Still here"},
         actions: [%{on: "pick", set: "mode", value: {:event, [:value, "mode"]}}]},
        {"macaw.table", source: "services"}
      ]
    )
  end

  # A keyed comprehension over the rows.
  def surface(:keyed, name), do: Surface.build!(name, cells: [{"test.keyed", source: "services"}])

  # A table of every row of `plain` (2,000 rows, reduced by the runtime to the table's budget),
  # sorted by a state its sort buttons set: a sort re-renders the whole table (spec/07 §10).
  def surface(:big_table, name) do
    Surface.build!(name,
      state: %{"sort" => %{type: :text, initial: "v"}},
      cells: [
        {"macaw.table",
         name: "table",
         source: "plain",
         settings: %{"sort" => {:state, "sort"}, "identity" => "host"},
         actions: [%{on: "sort", set: "sort", value: {:event, [:value, "sort"]}}]}
      ]
    )
  end

  # Many cells, one bound to a state.
  def surface(:wide, name) do
    Surface.build!(name,
      state: %{"label" => %{type: :text, initial: "zero"}},
      cells:
        [
          {"test.label",
           name: "bound",
           settings: %{"label" => {:state, "label"}},
           actions: [%{on: "pick", set: "label", value: {:event, [:value, "label"]}}]}
        ] ++
          for(i <- 1..9, do: {"test.label", name: "c#{i}", settings: %{"label" => "cell #{i}"}})
    )
  end

  # Two contained cells, one bound to two states and one bound to none, beside a pure cell
  # whose pick sets them.
  def surface(:contained, name) do
    Surface.build!(name,
      state: %{
        "label" => %{type: :text, initial: "Hello"},
        "mode" => %{type: :text, initial: "ok"}
      },
      cells: [
        {"test.tally",
         name: "tally",
         source: "services",
         settings: %{"label" => {:state, "label"}, "mode" => {:state, "mode"}}},
        {"test.tally", name: "other", source: "metrics", settings: %{"label" => "Other"}},
        {"test.label",
         name: "picker",
         settings: %{"label" => {:state, "label"}},
         actions: [
           %{on: "pick", set: "label", value: {:event, [:value, "label"]}},
           %{on: "pick", set: "mode", value: {:event, [:value, "mode"]}}
         ]}
      ]
    )
  end

  # A contained cell whose slot's budget is bound to a state a pure cell's pick sets.
  def surface(:budgeted, name) do
    Surface.build!(name,
      state: %{"budget" => %{type: :number, initial: 10}},
      cells: [
        {"test.tally",
         name: "tally", source: "services", settings: %{"budget" => {:state, "budget"}}},
        {"test.label",
         name: "picker",
         actions: [%{on: "pick", set: "budget", value: {:event, [:value, "budget"]}}]}
      ]
    )
  end

  # A value that ticks, its interval bound to a state, beside one that doesn't, and a
  # pure cell whose pick sets the interval.
  def surface(:ticking, name) do
    Surface.build!(name,
      state: %{"interval" => %{type: :number, initial: 50}},
      cells: [
        {"test.ticker",
         name: "ticker", source: "services", settings: %{"interval" => {:state, "interval"}}},
        {"test.tally", name: "tally", source: "metrics"},
        {"test.label",
         name: "picker",
         actions: [%{on: "pick", set: "interval", value: {:event, [:value, "interval"]}}]}
      ]
    )
  end

  # A value whose deliveries are server work, beside a pure cell with an event.
  def surface(:warm, name) do
    Surface.build!(name,
      state: %{"label" => %{type: :text, initial: "Hello"}},
      cells: [
        {"test.warm", name: "warm", source: "services"},
        {"test.label",
         name: "picker",
         settings: %{"label" => {:state, "label"}},
         actions: [%{on: "pick", set: "label", value: {:event, [:value, "label"]}}]}
      ]
    )
  end

  # Two components with static hooks sharing one local key (spec/05 §2, §3).
  def surface(:hooked, name),
    do:
      Surface.build!(name, cells: [{"test.cards", name: "cards"}, {"test.atlas", name: "atlas"}])

  # Three cells declaring generated stylesheets, two of them one sheet (spec/06 §2), and a
  # built-in table, whose static sheet the page links too. Each styled cell reads its sheet
  # back from the supervisor `live` names (`styled/2`, which mount/4 calls).
  def surface(:styled, name), do: styled(name, "")

  # A component offering page-wide shortcuts (spec/05 §6), its `n` clashing with Cards'
  # unless `clash` is off.
  def surface(:keys, name),
    do: Surface.build!(name, cells: [{"test.keys", name: "keys"}])

  def surface(:keys_apart, name),
    do: Surface.build!(name, cells: [{"test.keys", name: "keys", settings: %{"clash" => "no"}}])

  # The reference grid on a surface with nine other cells (spec/07 §1), and the same
  # surface with the counting component in its place, whose own work is nothing.
  def surface(:grid, name), do: board(name, "test.grid", %{})
  def surface(:grid_counting, name), do: board(name, "test.counting", %{})

  # The reference streaming component in the grid's place (spec/05 §9, spec/07 §9).
  def surface(:canvas, name), do: board(name, "test.canvas", %{})
  def surface(:canvas_bad, name), do: board(name, "test.canvas", %{"mode" => "bad"})

  # The reference grid whose segments each hold 400 more bytes (spec/07 §5).
  def surface(:grid_padded, name), do: board(name, "test.grid", %{"pad" => 400})

  # The board read by a pure count and a contained cell keeping nothing of its rows, and a
  # pushing source by a contained tally keeping them (spec/03 §2.2).
  def surface(:held, name) do
    Surface.build!(name,
      cells: [
        {"test.count", name: "count", source: "board", settings: %{"label" => "Board"}},
        {"test.counting", name: "counting", source: "board"},
        {"test.tally", name: "tally", source: "services"}
      ]
    )
  end

  # A contained component keeping its drawing as binaries, their size bound to a state.
  def surface(:pieces, name) do
    Surface.build!(name,
      state: %{"bytes" => %{type: :number, initial: 100}},
      cells: [
        {"test.pieces",
         name: "pieces", source: "services", settings: %{"bytes" => {:state, "bytes"}}}
      ]
    )
  end

  # Contained components raising in init, a delivery, a size and the render, beside one
  # that draws.
  def surface(:contained_crash, name) do
    Surface.build!(name,
      cells:
        for(
          fail <- ~w(init delivery size render),
          do: {"test.tally", name: fail, source: "services", settings: %{"fail" => fail}}
        ) ++ [{"test.tally", name: "draws", source: "services", settings: %{"label" => "Still"}}]
    )
  end

  defp wall(name, more) do
    Surface.build!(name,
      state: %{
        "pick" => %{type: :text, values: ["none", "x", "y", "z"], initial: "none", scope: :shared},
        "note" => %{type: :text, initial: "mine"}
      },
      cells:
        [
          {"test.label", name: "shown", settings: %{"label" => {:state, "pick"}}},
          {"test.label", name: "noted", settings: %{"label" => {:state, "note"}}},
          {"test.label",
           name: "picker",
           actions: [
             %{on: "pick", set: "pick", value: {:event, [:value, "pick"]}},
             %{on: "pick", set: "note", value: {:event, [:value, "note"]}}
           ]}
        ] ++ more
    )
  end

  defp board(name, component, settings) do
    Surface.build!(name,
      cells:
        [{component, name: "grid", source: "board", settings: settings}] ++
          for(i <- 1..9, do: {"test.label", name: "c#{i}", settings: %{"label" => "cell #{i}"}})
    )
  end

  # `{surface, env}` for a host's mount: the fixture's surface, its sources and registry,
  # the supervisor named, at the fixtures' instant on a manual clock when the overrides give
  # one, and the overrides last.
  def mount(fixture, live, _params, overrides) do
    # A board of `n` items is named in the session, which a cookie carries, and built here.
    sources =
      case {Keyword.fetch(overrides, :board), Keyword.fetch(overrides, :answers)} do
        # The time series of `rows:` rows (spec/07 §11).
        _series when fixture == :series or elem(fixture, 0) == :series ->
          %{
            "series" =>
              {%Macaw.Live.Test.Series{
                 n: Keyword.get(overrides, :rows, 1_000_000),
                 notify: overrides[:notify]
               }, nil}
          }

        {{:ok, n}, _answers} ->
          board_sources(n)

        {:error, {:ok, answers}} ->
          answers(answers)

        {:error, :error} ->
          sources(Keyword.take(overrides, @source_options))
      end

    env =
      [live: live, sources: sources, registry: registry(), ceiling: 1_000]
      |> Keyword.merge(
        Keyword.drop(overrides, [:board, :answers, :rows, :window | @source_options])
      )
      |> persistence()

    # The themed registry is built here: a session's cookie can't carry a registry.
    env =
      if env[:themed],
        do: env |> Keyword.delete(:themed) |> Keyword.put(:registry, themed_registry()),
        else: env

    # An engine is built here: a session carries the overrides as data.
    env = if env[:derived] == :engine, do: Keyword.put(env, :derived, engine()), else: env

    # The changes fixture's policy is built here too, its row rules a function: the
    # session names its other keys (`write:`, `held:`, `max:`).
    env =
      case env[:overlays] do
        opts when is_list(opts) ->
          policy = [rules: &__MODULE__.rules/1, filters: %{}] ++ opts
          Keyword.put(env, :overlays, %{"services" => policy})

        _other ->
          env
      end

    # A counting surface of `cells:` cells is built here too, and a pooled one of
    # `readers:` contained readers of the board.
    {surface, env} =
      case {Keyword.pop(env, :cells), Keyword.pop(env, :readers)} do
        {{nil, env}, {nil, _env}} -> {fixture_surface(fixture, live), env}
        {{n, env}, {nil, _env}} -> {counting(name(fixture), n), env}
        {{nil, _env}, {n, env}} -> {pooled(name(fixture), n), env}
      end

    # A series surface mounted at a window (`window:`), so its first read is that window's,
    # not the whole series: the state the mount starts from, its window put.
    env =
      case Keyword.fetch(overrides, :window) do
        {:ok, window} ->
          {:ok, validated} = Surface.validate(surface, env[:registry], env[:sources])
          {:ok, state} = Macaw.State.new(validated)
          {:ok, state, _changed, []} = Macaw.State.put(state, %{"window" => window})
          Keyword.put(env, :state, state)

        :error ->
          env
      end

    {surface, env}
  end

  defp legal(name, others?) do
    written = [
      {"kind", "hosts.host", :surface},
      {"host", "services.host", :surface},
      {"menu", "services.host", :session}
    ]

    unwritten =
      if others?,
        do:
          for(
            source <- ~w(events metrics plain shared),
            do: {"of_#{source}", "#{source}.host", :surface}
          ),
        else: []

    Surface.build!(name,
      state:
        Map.new(written ++ unwritten, fn {state, from, scope} ->
          {state, %{type: :category, values_from: from, scope: scope}}
        end),
      cells:
        for {state, _from, _scope} <- written do
          {"test.label",
           name: "picker_#{state}",
           actions: [%{on: "pick", set: state, value: {:event, [:value, "v"]}}]}
        end
    )
  end

  def styled(name, live) do
    css = ".mw-test-#{name}{opacity:1}"

    Surface.build!(name,
      cells: [
        {"test.styled", name: "a", settings: %{"css" => css, "live" => live}},
        {"macaw.table", name: "t", source: "services"},
        {"test.styled", name: "b", settings: %{"css" => css <> ".b{opacity:0}", "live" => live}},
        {"test.styled", name: "c", settings: %{"css" => css, "live" => live}}
      ]
    )
  end

  # Placements of one component declaring one route name with different templates
  # (spec/06 §1.2): two enabled origins, a host that is a placeholder, and an origin no
  # proxy enables. Each reads its route back from the supervisor `live` names.
  def mapped(name, live) do
    Surface.build!(name,
      cells:
        for(
          {cell, url} <- [
            {"osm", "https://tiles.example/{z}/{x}/{y}.png"},
            {"alt", "https://alt.example/{z}/{x}/{y}.png"},
            {"sub", "https://{s}.tiles.example/{z}/{x}/{y}.png"},
            {"evil", "https://evil.example/{z}/{x}/{y}.png"}
          ],
          do: {"test.mapped", name: cell, settings: %{"url" => url, "live" => live}}
        )
    )
  end

  # Every built-in component on one surface, over sources each can read (spec/06 §4). The
  # table sorts by an event, so it reads a source of its own: a sorted request leaving a
  # pool shared with the feed crashes the turn in macaw_data 0.18 (Monitor.fetch?/2 on a
  # pool with no push merge), reported apart from this test.
  def builtins(name) do
    Surface.build!(name,
      cells: [
        {"macaw.table", name: "table", source: "sorted"},
        {"macaw.status_grid",
         name: "grid", source: "happenings", fields: %{"name" => "host", "status" => "how"}},
        {"macaw.stat", name: "stat", source: "happenings", fields: %{"value" => "n"}},
        {"macaw.meter",
         name: "meter", source: "happenings", settings: %{"max" => 10}, fields: %{"value" => "n"}},
        {"macaw.record", name: "record", source: "happenings", settings: %{"identity" => "h1"}},
        {"macaw.feed", name: "feed", source: "happenings", fields: %{"title" => "what"}}
      ]
    )
  end

  defp fixture_surface(fixture, live) do
    case fixture do
      :mapped -> mapped("mapped", inspect(live))
      :builtins -> builtins("builtins")
      :styled -> styled("styled", inspect(live))
      {:styled, name} -> styled(name, inspect(live))
      fixture -> surface(fixture)
    end
  end

  # A persistence named by an atom, as a session carries it: the URL to /host, or the session.
  defp persistence(env) do
    case env[:persistence] do
      :url -> Keyword.put(env, :persistence, module: Macaw.State.Persistence.Url, to: &href/1)
      :session -> Keyword.put(env, :persistence, module: Macaw.State.Persistence.Session)
      _other -> env
    end
  end

  def href(params), do: "/host?" <> Plug.Conn.Query.encode(params)

  # The changes fixture's row rules (macaw spec/13 §3.1): a negative `v` is refused at its
  # field in the host's own words.
  def rules(%{"v" => v}) when is_number(v) and v < 0, do: {:error, [{["v"], "can't be negative"}]}
  def rules(_row), do: :ok

  # The derived sources of the `:derived` fixture: `both`, a row per services and metrics
  # row, failing while services holds more than five rows; `total`, a row per `both` row.
  def engine do
    both =
      Macaw.Data.Derived.new!(
        id: :both,
        from: [services: nil, metrics: nil],
        schema: %{n: %{type: :number}},
        elixir: ~S'''
        fn %{services: s, metrics: m} ->
          if Enum.count(s) > 5,
            do: [%{n: 1 / (Enum.count(s) - Enum.count(s))}],
            else: Enum.map(Enum.to_list(s) ++ Enum.to_list(m), fn _row -> %{n: 1} end)
        end
        '''
      )

    total =
      Macaw.Data.Derived.new!(
        id: :total,
        from: [both: nil],
        schema: %{n: %{type: :number}},
        elixir: "fn %{both: b} -> Enum.map(b, fn _row -> %{n: 1} end) end"
      )

    {:ok, engine} =
      Macaw.Data.Derived.Engine.new(%{["both"] => both, ["total"] => total},
        sources: ["services", "metrics"],
        debounce: 0
      )

    engine
  end

  # A surface of `n` contained counting cells reading the board with one request
  # (spec/03 §5): one pool of its monitor, its delivery handed to every reader.
  def pooled(name, n) do
    Surface.build!(name,
      cells: for(i <- 1..n, do: {"test.counting", name: "r#{i}", source: "board"})
    )
  end

  # A surface of `n` cells for the per-event costs (spec/07 §2, §3, §6): a pure counting
  # cell whose label is bound to a state, a count whose request is bound to another, a
  # contained counting cell and a contained value ignoring its deliveries bound to
  # nothing, a picker setting both states, and pure counting cells with literal labels to
  # make `n`.
  def counting(name, n) do
    Surface.build!(name,
      state: %{
        "label" => %{type: :text, initial: "zero"},
        "agg" => %{type: :category, values: ["max", "mean"], initial: "mean"}
      },
      cells:
        [
          {"test.counting_pure", name: "bound", settings: %{"label" => {:state, "label"}}},
          {"test.count", name: "fetched", source: "metrics", params: %{"agg" => {:state, "agg"}}},
          {"test.counting", name: "boxed", source: "services"},
          {"test.pieces", name: "pieces", source: "services"},
          {"test.label",
           name: "picker",
           actions: [
             %{on: "pick", set: "label", value: {:event, [:value, "label"]}},
             %{on: "pick", set: "agg", value: {:event, [:value, "agg"]}}
           ]}
        ] ++
          for(
            i <- 1..(n - 5),
            do: {"test.counting_pure", name: "c#{i}", settings: %{"label" => "c#{i}"}}
          )
    )
  end
end
