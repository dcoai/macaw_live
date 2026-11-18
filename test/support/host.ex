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
  # A visit to `path` with a session of the test's own, connected: `{:ok, view, html}`.
  def visit_with(session, path), do: live(Pages.conn(session), path)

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
  # next render(view) shows them.
  #
  # Each wait is on a message, never a count of round trips or a sleep (macaw_live#37): the
  # view is asked what it is busy with, and the test waits for each of those processes to
  # finish: a turn's `:DOWN`, a busy cell's answer to a system message queued behind its
  # batch. Then the view is asked again, since a turn's answer can start another. A count
  # of round trips was a wall-clock budget in disguise (100,000 asks were about 2 s), which
  # a turn running beside a loaded suite outlasted, and its spinning was half that load. A
  # process that never finishes is the test's timeout's to report.
  def settle(view) do
    case ask(view, &busy(Macaw.Live.Page.get(&1))) do
      [] ->
        # Its updates to components are in its mailbox ahead of this round trip, and what
        # it pushed in the test client's ahead of the next: that client forwards a pushed
        # event to the test (`assert_push_event`) as it takes it, which a loaded suite had
        # put past assert_push_event's 100 ms (macaw_live#37).
        _ = :sys.get_state(view.pid)
        {_ref, _topic, client} = view.proxy
        _ = :sys.get_state(client)
        :ok

      busy ->
        Enum.each(busy, &finished/1)
        settle(view)
    end
  end

  @doc false
  # Until `holds?` answers true, asked again after each yield, never a sleep: for a state
  # held in another process (a pool, a shared owner, a cell restarting) that sends the
  # test nothing to wait on. No count bounds it (macaw_live#37): a count of round trips
  # is a wall-clock budget a loaded suite outlasts. A state that never comes is the test's
  # timeout's to report.
  def until(holds?) do
    if holds?.() do
      :ok
    else
      :erlang.yield()
      until(holds?)
    end
  end

  @doc false
  # The view's turns answered, with its contained cells left as they are.
  def settle_turns(view) do
    case ask(view, &turns(Macaw.Live.Page.get(&1))) do
      [] ->
        _ = :sys.get_state(view.pid)
        :ok

      busy ->
        Enum.each(busy, &finished/1)
        settle_turns(view)
    end
  end

  # What the page waits on: each turn running, and each contained cell's process with a
  # batch in flight.
  defp busy(page) do
    cells =
      for {_name, held} <- page.surfaces,
          {_cell_name, cell} <- held.cells,
          is_pid(cell.pid) and match?(%{run: %{inflight: seq}} when seq != nil, cell),
          do: {:cell, cell.pid}

    turns(page) ++ cells
  end

  # Each turn running, and each turn's task of this page's still ending after the page took
  # its answer: its exit signals the page (the task's monitor of it goes), which costs the
  # page reductions once the test has moved on (the perf test's idle page, macaw_live#37).
  # Asked in the page's process, so `self()` is the page.
  defp turns(page) do
    running = for {_key, turn} <- page.turn, do: {:turn, turn.pid}

    ending =
      case Keyword.fetch(page.config, :live) do
        {:ok, live} ->
          for pid <- Task.Supervisor.children(Macaw.Live.Supervisor.child(live, :tasks)),
              caller(pid) == self(),
              do: {:turn, pid}

        :error ->
          []
      end

    Enum.uniq(running ++ ending)
  end

  # The process a task was started for: the first of its `$callers`, which a task names
  # once it runs, as every task ending has.
  defp caller(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> dictionary |> Keyword.get(:"$callers", []) |> List.first()
      nil -> nil
    end
  end

  # A turn's task finished: it sends the page its answer, then ends. Its `:DOWN` comes
  # after that answer was sent, so the view's next round trip finds it taken.
  defp finished({:turn, pid}) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    end
  end

  # A cell answered the batch in flight: a system message (`:sys`'s get_state, sent by hand
  # so a cell that dies meanwhile is a `:DOWN`, not an exit) is answered after every
  # message ahead of it, the batch among them, whose answer the page then holds.
  defp finished({:cell, pid}) do
    ref = Process.monitor(pid)
    send(pid, {:system, {self(), ref}, :get_state})

    receive do
      {^ref, _state} -> Process.demonitor(ref, [:flush])
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    end

    :ok
  end

  @doc false
  # A monitor of `pid`, in place when this answers: its ref. `Process.monitor/1` only sends
  # the request, and the BEAM keeps signals in order between one sender and one receiver,
  # never across senders (macaw_live#40). A test that monitors a cell, then ends its page,
  # sends the request to the cell and the kill to the page; the page's `:DOWN` reaches the
  # cell from a third process and can land first, under load, so the cell ends `:normal`
  # before the request arrives and the monitor reads `:noproc`. `Process.info/2` of
  # another process is a signal from this one too, handled after the monitor's request, so
  # its answer naming this process proves the monitor is in place. A process already
  # ended answers nil, and the `:DOWN` the monitor sent carries why.
  def watch(pid) when is_pid(pid) do
    ref = Process.monitor(pid)

    case Process.info(pid, :monitored_by) do
      {:monitored_by, by} ->
        if self() in by,
          do: ref,
          else: ExUnit.Assertions.flunk("#{inspect(pid)} doesn't list this monitor")

      nil ->
        ref
    end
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
