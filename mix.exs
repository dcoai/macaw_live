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
      # macaw_live#62), the pulse learning what ran from the engine (macaw#433), and
      # `Macaw.Surface.Reader`, the reader fetch/2, legal/2 and check/3 read a source manager
      # through (macaw#443, for macaw_live#74, with its live table's row range and keyed
      # rows, macaw#434, #440), legal/3 reading only the named states (macaw#456, #458,
      # macaw_live#82), the declared view controls (macaw#460) and a control a reader of
      # its own states, with its form ids (macaw#464, for macaw_live#90), and a visitor's row
      # changes, the overlay, `submit/4` and `overlays:` (macaw#462, for macaw_live#94), and
      # the table taking the rows a runtime holds, by macaw_component's `held` assign
      # (macaw#465, #466, for macaw_live#103; !206 at a58a80a);
      # Hex `~>` then.
      {:macaw,
       git: "git@gitlab.conet.yarina.org:dco-tek/macaw/macaw.git",
       ref: "a58a80a3a1b26ef8e5b7240dfd8361409cebfb21"},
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
       ref: "d4c26480ff3778ea2fa6999da127fbc524329624"},
      # macaw_data at its v0.19.0 release commit (b4b1c9a), by git until 0.19.0 is on Hex:
      # the source manager (dco-tek/macaw/macaw#108), `Macaw.Data.Source.Manager` with its
      # subscriptions, read planner, publication and reads, the change notice and the
      # detectors (macaw_data#396 to #399), which macaw_live's manager processes run
      # (spec/03 §2, macaw_live#74), and the gap closed by a snapshot read and the served
      # facts kept per slot range (macaw_data#412, #413, #434), so the manager process
      # bridges neither (macaw_live#134). macaw pins another commit and macaw_component asks
      # for Hex ~> 0.18.0, so the resolver needs `override: true`; Hex `~>` then.
      {:macaw_data,
       git: "git@gitlab.conet.yarina.org:dco-tek/macaw/macaw_data.git",
       ref: "b4b1c9a1efbe7e4bb5242755863d03b4a4249971",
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
