defmodule Macaw.Live.MixProject do
  use Mix.Project

  @source_url "https://github.com/dcoai/macaw_live"
  @version "0.1.0-dev"

  # The extla models (spec/00 §3): the contained cell's batch protocol, the turn's replay
  # and the edge protocol, each added by the step that builds its process (#2, #3, #6).
  @models [Macaw.Live.Specs.Batch, Macaw.Live.Specs.Turn, Macaw.Live.Specs.Edge]

  # The bench's scenarios are the suite's support's (spec/07 §8): it runs in the test env.
  def cli, do: [preferred_envs: ["macaw_live.bench": :test]]

  def project do
    [
      app: :macaw_live,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      # A Hex package is built only from the clean, pushed release tag (dco-tek/macaw/macaw#190).
      aliases: [
        "hex.publish": ["cmd elixir ci/release_guard.exs #{@version}", "hex.publish"],
        "live.verify": &verify_models/1
      ],
      description:
        "Macaw's LiveView runtime: mounting surfaces in a LiveView, proving each cell's render " <>
          "in a process of its own, and carrying events to the cells they change.",
      source_url: @source_url,
      package: package(),
      docs: [main: "readme", extras: ["README.md", "CHANGELOG.md"], source_ref: "v#{@version}"]
    ]
  end

  # The library starts no process of its own (spec/01 §1): no application callback. OTP's
  # :inets and :ssl carry the asset proxy's default fetcher (spec/06 §1).
  def application, do: [extra_applications: [:logger, :crypto, :inets, :ssl]]

  # `specs/` holds the extla models, dev and test only, never shipped; `test/support` the
  # test components and harnesses.
  defp elixirc_paths(:test), do: ["lib", "specs", "test/support"]
  defp elixirc_paths(:dev), do: ["lib", "specs"]
  defp elixirc_paths(_), do: ["lib"]

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib priv spec mix.exs README.md LICENSE CHANGELOG.md .formatter.exs)
    ]
  end

  # Pure Elixir (spec/00 §3): no native dependency, no native-build switch; macaw_data runs
  # its Elixir path here. macaw brings macaw_units and macaw_format, which this project does
  # not call.
  defp deps do
    [
      # git until macaw releases readers/2, cells/3, cell/4, affected/2 indexed, the
      # selection and its move onto macaw_data 0.18 and macaw_component 0.12 (macaw !142),
      # and the seven state scopes with instances:, values/2, identity/2, held_scopes/0,
      # Macaw.Region and follow/3 (macaw#365), Macaw.Page, templates with persistent regions,
      # exports, mirrors and the page DAG (macaw#366-#368, macaw_live#33), and containers
      # with their panes (macaw#369, macaw_live#34), writes/2 (macaw#397, macaw_live#52),
      # and Graph.sharing/2 with the `:page` fan-out in Pulse.apply/4 (macaw#416, #426,
      # macaw_live#62), the pulse learning what ran from the engine (macaw#433), and
      # `Macaw.Surface.Reader`, the reader fetch/2, legal/2 and check/3 read a source manager
      # through (macaw#443, for macaw_live#74, with its live table's row range and keyed
      # rows, macaw#434, #440), legal/3 reading only the named states (macaw#456, #458,
      # macaw_live#82), the declared view controls (macaw#460) and a control a reader of
      # its own states, with its form ids (macaw#464, for macaw_live#90), and a visitor's row
      # changes, the overlay, `submit/4` and `overlays:` (macaw#462, for macaw_live#94), and
      # the table taking the rows a runtime holds, by macaw_component's `held` assign
      # (macaw#465, #466, for macaw_live#103), and the package split's moves: `:color` its
      # own type, a surface's `colors:`, the definition readers, and macaw_base, the new
      # macaw_layers, macaw_data, macaw_units and macaw_format (macaw#479, #480, #483, #486,
      # #489, at 8f4e57c); Hex `~>` then.
      {:macaw,
       git: "git@gitlab.conet.yarina.org:dco-tek/macaw/macaw.git",
       ref: "8f4e57ca4ab935c3c99d8b575def926f9626be2e"},
      # The family below is pinned by commit, each at the commit macaw pins, until the
      # family's coordinated release (dco-tek/macaw/macaw#478 step 9); Hex `~>` then. CI
      # fetches them with the job's token, which each one's job token allowlist names this
      # project for. They all ask for the same sources, so none needs an override.
      # Names, faults and their formatter, the canonical encoding and digest and the
      # optional-callback check (#141, #140), at macaw_base#1's merge.
      {:macaw_base,
       git: "git@gitlab.conet.yarina.org:dco-tek/macaw/macaw_base.git",
       ref: "3da126d35435f7a44625d5063780258964c8bec1"},
      # The document kernel and themes, on macaw_base: it words its own fault reasons
      # (`Macaw.Layers.Words`, macaw_layers#69), which this project's fault messages pass.
      {:macaw_layers,
       git: "git@gitlab.conet.yarina.org:dco-tek/macaw/macaw_layers.git",
       ref: "4fe244fd89e825001786fc1ef31d84672c77156b"},
      # The contained-value callbacks the cell drives (init/4 with the replaced value,
      # tick_interval/1 and tick/2, request/2, clock/2, the context ratio and motion, budget/4
      # and reducer/4 taking the context, spec/02), at macaw_component#110's merge.
      {:macaw_component,
       git: "git@gitlab.conet.yarina.org:dco-tek/macaw/macaw_component.git",
       ref: "4e557772ab52478b78c49d96caca91f922c9ba08"},
      # The source managers and the runtime clock, which run here: `Macaw.Data.Manager.*`
      # with its supervisor and `Macaw.Data.Clock` (dco-tek/macaw/macaw_data#450, #460,
      # #461, macaw#478 decision 6a, #137, #138), over the source manager's values
      # (`Macaw.Data.Source.Manager`, macaw#108), at macaw_data#469's merge, on macaw_base
      # and macaw_units without macaw_layers (macaw_data#467, #469).
      {:macaw_data,
       git: "git@gitlab.conet.yarina.org:dco-tek/macaw/macaw_data.git",
       ref: "6cd29cbce985d450be41d2a20265a05425fc27af"},
      {:phoenix_live_view, "~> 1.2"},
      {:plug, "~> 1.16"},
      {:stream_data, "~> 1.1", only: :test},
      # The wire's encode is measured against Jason's, the library a host on Phoenix's default
      # uses (spec/07 §10).
      {:jason, "~> 1.4", only: [:dev, :test]},
      # LiveView's test renders are read with it.
      {:lazy_html, "~> 0.1", only: :test},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      # Spec, tests and code kept aligned (macaw spec/00 §4.1); dev/test only.
      {:surfex, "~> 0.13.0", only: [:dev, :test], runtime: false},
      # The models of the processes whose correctness depends on message order (spec/00 §3).
      {:extla, "~> 0.6.0", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
    ]
  end

  defp verify_models(_args), do: Enum.each(@models, &Mix.Task.rerun("extla.check", [&1]))
end
