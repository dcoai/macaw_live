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
  # A visit in two steps: the HTTP request's render, then `between.()`, then the socket's
  # connection: `{:ok, view, html}`. A test holds a gate or takes the static render's
  # messages between them.
  def connect(context, mounts, between, path \\ "/host") do
    conn = get(Pages.conn(session(context, mounts)), path)
    between.()
    live(conn)
  end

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
  # The view settled: every turn it runs answered, every batch in flight to a contained
  # cell answered, and every update it sent its components applied and pushed, so the
  # next render(view) shows them. Each step is a round trip to the view's process, never a
  # sleep: a running turn or a busy cell is asked again until it has answered.
  def settle(view), do: settle(view, 100_000)

  # As settle/1, asking at most `n` times: a 50,000-item value takes longer to build.
  def settle(view, 0), do: raise("#{inspect(view.pid)} never settled")

  def settle(view, n) do
    if ask(view, &busy?(Macaw.Live.Page.get(&1))) do
      settle(view, n - 1)
    else
      # Its updates to components are in its mailbox ahead of this round trip.
      _ = :sys.get_state(view.pid)
      :ok
    end
  end

  @doc false
  # The view's turns answered, with its contained cells left as they are.
  def settle_turns(view), do: settle_turns(view, 100_000)

  defp settle_turns(view, 0), do: raise("#{inspect(view.pid)} never settled")

  defp settle_turns(view, n) do
    case ask(view, &Macaw.Live.Page.get(&1).turn) do
      turns when turns == %{} -> _ = :sys.get_state(view.pid)
      _turns -> settle_turns(view, n - 1)
    end

    :ok
  end

  # A turn running, or a contained cell's process with a batch in flight.
  defp busy?(page) do
    page.turn != %{} or
      Enum.any?(page.surfaces, fn {_name, held} ->
        Enum.any?(held.cells, fn {_name, cell} ->
          is_pid(cell.pid) and match?(%{run: %{inflight: seq}} when seq != nil, cell)
        end)
      end)
  end

  @doc false
  # The cell process of `instance` the view's page holds.
  def cell_pid(view, instance) do
    page = page(view)
    {surface, name} = Map.fetch!(page.instances, instance)
    page.surfaces[surface].cells[name].pid
  end

  @doc false
  # The page's cell of `instance`.
  def cell(view, instance) do
    page = page(view)
    {surface, name} = Map.fetch!(page.instances, instance)
    page.surfaces[surface].cells[name]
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
