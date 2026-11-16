defmodule Macaw.Live.Test.Host do
  @moduledoc false
  # What a test of the host LiveView sets up: its own supervisor, a manual clock at the
  # fixtures' instant, and helpers to visit /host, ask the page what it holds, and read
  # which cell a diff's component is.

  import ExUnit.Callbacks, only: [start_supervised!: 2]
  import Phoenix.LiveViewTest
  import Phoenix.ConnTest, only: [get: 2]

  @endpoint Macaw.Live.Test.Endpoint

  alias Macaw.Live.Clock.Manual
  alias Macaw.Live.Test.{Fixtures, Pages}

  @doc false
  # `setup :start_live` — a supervisor of the test's own and a manual clock.
  def start_live(_context) do
    live = :"Elixir.Macaw.Live.Test.Host.L#{System.unique_integer([:positive])}"
    start_supervised!({Macaw.Live.Supervisor, name: live}, id: live)
    {:ok, clock} = Manual.start_link(at: Fixtures.now())
    %{live: live, clock: clock}
  end

  @doc false
  # The session that mounts `mounts` (`[{fixture, overrides}]`), each on the test's clock.
  def session(%{live: live, clock: clock}, mounts) do
    %{
      "live" => live,
      "mounts" =>
        for(
          {fixture, overrides} <- mounts,
          do: {fixture, Keyword.put_new(overrides, :clock, {Manual, clock})}
        )
    }
  end

  @doc false
  # A visit to /host, connected: `{:ok, view, html}`.
  def visit(context, mounts, path \\ "/host"),
    do: live(Pages.conn(session(context, mounts)), path)

  @doc false
  # The first render of the HTTP request, before any socket connects.
  def static(context, mounts, path \\ "/host"), do: Pages.static(session(context, mounts), path)

  @doc false
  # What `fun` answers of the view's socket, run in the view's process.
  def ask(view, fun) do
    send(view.pid, {:reply, self(), fun})

    receive do
      {:replied, answer} -> answer
    end
  end

  @doc false
  # A host's call run in the view's process: `fun` answers `{answer, socket}`, the socket is
  # kept, and the answer returned.
  def run(view, fun) do
    send(view.pid, {:run, self(), fun})

    receive do
      {:ran, answer} -> answer
    end
  end

  @doc false
  # The view settled: every turn it runs answered and every update it sent its components
  # applied and pushed, so the next render(view) shows them. Each step is a round trip to
  # the view's process, never a sleep: a running turn is asked again until it has answered.
  def settle(view), do: settle(view, 10_000)

  defp settle(view, 0), do: raise("#{inspect(view.pid)} never settled")

  defp settle(view, n) do
    case ask(view, &Macaw.Live.Page.get(&1).turn) do
      nil ->
        # Its updates to components are in its mailbox ahead of this round trip.
        _ = :sys.get_state(view.pid)
        :ok

      _turn ->
        settle(view, n - 1)
    end
  end

  @doc false
  # The page the view holds.
  def page(view), do: ask(view, &Macaw.Live.Page.get/1)

  @doc false
  # Each cell's component id in the view's render: `%{instance => cid}`.
  def cids(view) do
    html = render(view)

    for [_match, cid, id] <- Regex.scan(~r/data-phx-component="(\d+)"[^>]* id="([^"]+)"/, html),
        into: %{},
        do: {id, String.to_integer(cid)}
  end
end
