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
  # its Elixir path here. macaw brings macaw_component, macaw_data and macaw_layers.
  defp deps do
    [
      # git until macaw releases readers/2, cells/3, cell/4, affected/2 indexed, the
      # selection and its move onto macaw_data 0.18 and macaw_component 0.12 (macaw !142),
      # and the seven state scopes with instances:, values/2, identity/2, held_scopes/0,
      # Macaw.Region and follow/3 (macaw#365), Macaw.Page, templates with persistent regions,
      # exports, mirrors and the page DAG (macaw#366-#368, macaw_live#33), and containers
      # with their panes (macaw#369, macaw_live#34), writes/2 (macaw#397, macaw_live#52),
      # and Graph.sharing/2 with the `:page` fan-out in Pulse.apply/4 (macaw#416, #426,
      # macaw_live#62), and the pulse learning what ran from the engine (macaw#433; main at
      # dc2edc1, in its second performance review); Hex `~>` then.
      {:macaw,
       git: "git@gitlab.conet.yarina.org:dco-tek/macaw/macaw.git",
       ref: "dc2edc1064f78fa18001f083ae8ba24caa783b9c"},
      # The contained-value callbacks the cell drives (init/4 with the replaced value,
      # tick_interval/1 and tick/2, request/2, clock/2, the context ratio and motion, budget/4
      # and reducer/4 taking the context, spec/02).
      # git until they release what macaw reads from them (macaw_component's many-row
      # events and the context's selection, macaw_data's packed-column reads and the fault
      # for rows with no names); Hex `~>` then. macaw_component at the commit macaw pins.
      # CI fetches both with the job's token, which each project's job token allowlist must
      # name this project for.
      {:macaw_component,
       git: "git@gitlab.conet.yarina.org:dco-tek/macaw/macaw_component.git",
       ref: "3cbf8a4f53e1f5dd05ece2a82863b0c88612ef81"},
      # macaw_data past macaw's pin (f409d4d): the push holding's identity index built
      # lazily and off the heap (macaw_data#373), which keeps a turn's copy of a monitor
      # independent of the rows held (spec/03, spec/07). macaw pins another commit and
      # macaw_component asks for Hex ~> 0.18.0, so the resolver needs `override: true`.
      {:macaw_data,
       git: "git@gitlab.conet.yarina.org:dco-tek/macaw/macaw_data.git",
       ref: "7a435970e4357f4592f79bf2b80036cc90ebc69a",
       override: true},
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
