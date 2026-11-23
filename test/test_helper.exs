# The node's code loaded before any test runs, as a release in embedded mode boots: every
# supervisor a test starts then finds it loaded and loads nothing (spec/01 §3.3), where
# the suite's first async tests, starting theirs at once, would each load it cold
# (macaw_live#128).
:ok = Macaw.Live.Supervisor.loaded()

# `:tls` is the default fetcher over a real TLS server on localhost, opt-in: a test of the
# default suite opens no socket (macaw_live#49).
ExUnit.start(formatters: [ExUnit.CLIFormatter, Surfex.ExUnitFormatter], exclude: [:bench, :tls])

# The routed test LiveView logs each request at debug; the suite reads its own output.
Logger.configure(level: :info)

# The test host encodes the wire as spec/07 §10 recommends every host to, with OTP's :json
# through Elixir's JSON, set here as a host's config/config.exs sets it.
Application.put_env(:phoenix, :json_library, JSON)

# The PubSub the test endpoint names, under which a stream channel subscribes its topic
# (spec/05 §9).
{:ok, _} = Phoenix.PubSub.Supervisor.start_link(name: Macaw.Live.Test.PubSub)

# The test endpoint, started once, its settings given here and none in the application
# environment (Macaw.Live.Test.Endpoint). Phoenix logs that it found no configuration for it
# there, which is the point: that one expected line is captured, not printed.
{{:ok, _}, _log} =
  ExUnit.CaptureLog.with_log(fn ->
    Macaw.Live.Test.Endpoint.start_link(Macaw.Live.Test.Endpoint.settings())
  end)

# Where test components report their renders, each test under its own instance ids.
{:ok, _} = Registry.start_link(keys: :duplicate, name: Macaw.Live.Test.Reports.registry())
