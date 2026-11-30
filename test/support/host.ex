defmodule Macaw.Live.Test.Host do
  @moduledoc false
  # What a test of the host LiveView sets up: its own supervisor, a manual clock at the
  # fixtures' instant, and helpers to visit /host, ask the page what it holds, and read
  # which cell a diff's component is.

  import ExUnit.Callbacks, only: [start_supervised!: 2]
  import Phoenix.LiveViewTest
  import Phoenix.ConnTest, only: [get: 2]

  @endpoint Macaw.Live.Test.Endpoint

  alias Macaw.Data.Clock.Manual
  alias Macaw.Live.Test.{Fixtures, Pages}

  @doc false
  # `setup :start_live` — a supervisor of the test's own and a manual clock.
  def start_live(_context) do
    live = :"Elixir.Macaw.Live.Test.Host.L#{System.unique_integer([:positive])}"
    # The clock first, so it stops last: the source managers outlive the test's pages and
    # arm their linger on it as the pages end.
    clock = start_supervised!({Manual, at: Fixtures.now()}, id: {:clock, live})
    start_supervised!({Macaw.Live.Supervisor, name: live}, id: live)
    %{live: live, clock: clock}
  end

  @doc false
  # A supervisor of the test's own started with `opts` (its `renders:`, say), and a manual
  # clock, as `start_live/1` starts them.
  def start_live_with(opts) do
    live = :"Elixir.Macaw.Live.Test.Host.L#{System.unique_integer([:positive])}"
    clock = start_supervised!({Manual, at: Fixtures.now()}, id: {:clock, live})
    start_supervised!({Macaw.Live.Supervisor, Keyword.put(opts, :name, live)}, id: live)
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
  # `fun`'s answer, run while the view's page collects nothing (macaw_live#115). A page's
  # reductions count its collections too, and whether one falls inside a cost window, and
  # what it costs, is its heap's history, which a loaded suite moves: eight counts of one
  # keyed placement ranged from 48,094 to 59,503 unloaded. So the page's heap is sized to
  # `words` (`min_heap_size`) and collected before `fun` runs, its collections are traced
  # meanwhile, and its minimum is restored after. A collection inside fails the test, so a
  # heap sized too small says so rather than miscounting. Traced from this process, as
  # `Macaw.Live.Test.Diffs.during/2` traces the page's sends.
  def uncollected(view, words, fun) do
    pid = view.pid
    minimum = run(view, fn socket -> {Process.flag(:min_heap_size, words), socket} end)
    _ = run(view, fn socket -> {:erlang.garbage_collect(), socket} end)
    :erlang.trace(pid, true, [:garbage_collection])
    result = fun.()
    # A round trip after it: every collection it caused is traced before this answers.
    _ = :sys.get_state(pid, :infinity)
    :erlang.trace(pid, false, [:garbage_collection])
    _ = run(view, fn socket -> {Process.flag(:min_heap_size, minimum), socket} end)

    case collections(pid, []) do
      [] ->
        result

      collected ->
        ExUnit.Assertions.flunk(
          "the page collected inside the window (#{Enum.join(collected, ", ")}): " <>
            "size its heap past #{words} words"
        )
    end
  end

  defp collections(pid, acc) do
    receive do
      {:trace, ^pid, kind, _info} when kind in [:gc_minor_start, :gc_major_start] ->
        collections(pid, [kind | acc])

      {:trace, ^pid, kind, _info} when kind in [:gc_minor_end, :gc_major_end] ->
        collections(pid, acc)
    after
      0 -> Enum.reverse(acc)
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
    # The page's own work asked in its process; its managers' asked from here, so a
    # manager busy draining never holds the page in this helper's call.
    # Its managers first, then the page: whatever an idle manager sent is in the page's
    # mailbox ahead of the page's answer.
    sources = ask(view, &Macaw.Live.Page.get(&1).sources)
    derived = ask(view, &Macaw.Live.Page.get(&1).derived)

    busy =
      case derived(derived) ++ managers(sources) do
        [] -> ask(view, &busy(Macaw.Live.Page.get(&1)))
        busy -> busy
      end

    case busy do
      [] ->
        # Its updates to components are in its mailbox ahead of this round trip, and what
        # it pushed in the test client's ahead of the next: that client forwards a pushed
        # event to the test (`assert_push_event`) as it takes it, which a loaded suite had
        # put past assert_push_event's 100 ms (macaw_live#37). Each waits with no clock:
        # `:sys.get_state/1`'s default 5 s exited a loaded bench (macaw_live#109), and a
        # process that never answers is the test's timeout's to report.
        _ = :sys.get_state(view.pid, :infinity)
        {_ref, _topic, client} = view.proxy
        _ = :sys.get_state(client, :infinity)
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
  # The first message matching `pattern` (a guard allowed, `pattern when guard`), its
  # variables bound in the caller as `assert_receive` binds them: a wait on a message that
  # is certain to come, with no clock (macaw_live#88). `assert_receive`'s timeout, 100 ms
  # by default, was a wall-clock budget a loaded suite outlasted, and any longer one is
  # the same budget, only later. A message that never comes is the test's timeout's to
  # report, as `settle/1`'s wait is; ci/waits.exs keeps `assert_receive` out of test/.
  defmacro await(pattern) do
    {match, guard} =
      case pattern do
        {:when, _meta, [match, guard]} -> {match, guard}
        match -> {match, true}
      end

    vars = bound(match)

    quote do
      {message, unquote(vars)} =
        receive do
          unquote(match) = message when unquote(guard) -> {message, unquote(vars)}
        end

      message
    end
  end

  # The variables a pattern binds: neither pinned, nor `_`-prefixed.
  defp bound(match) do
    {_ast, vars} =
      Macro.prewalk(match, [], fn
        {:^, _meta, [_pinned]}, acc ->
          {:pinned, acc}

        {name, _meta, context} = var, acc when is_atom(name) and is_atom(context) ->
          if String.starts_with?(Atom.to_string(name), "_"),
            do: {var, acc},
            else: {var, [var | acc]}

        node, acc ->
          {node, acc}
      end)

    vars |> Enum.reverse() |> Enum.uniq_by(fn {name, _meta, context} -> {name, context} end)
  end

  @doc false
  # Every source manager of the test's supervisor `live` lingered out: its linger armed on
  # the manual clock, the clock moved past it, and each ended (macaw_live#88). A manager
  # arms its linger when it takes its last reader's leaving, a message of its own, so a
  # test that only moves the clock can move it before the linger is armed, and the
  # manager it meant to end is read warm. Each manager is asked first: its answer comes
  # after every subscribe and leave the test's process sent it, a socketless render's
  # among them, so its last reader has left and no later subscribe re-arms the linger
  # once the clock has moved (a render's cell whose window wasn't held subscribes again
  # after the first leave). Then waits on the armed timer, moves the clock, and waits for
  # each `:DOWN`.
  def linger_out(%{live: live, clock: clock}, managers) do
    watched = for pid <- managers, do: {pid, Process.monitor(pid)}

    until(fn ->
      left? =
        Enum.all?(managers, fn pid ->
          match?({:ok, %{readers: r}} when r == %{}, Macaw.Data.Manager.info(pid, :infinity))
        end)

      armed =
        for {_due, pid, {:macaw_data, :timer, :linger, _token}} <- Manual.pending(clock), do: pid

      left? and Enum.all?(managers, &(&1 in armed))
    end)

    Manual.advance(clock, 5_000)

    for {pid, ref} <- watched do
      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      end
    end

    # Its Registry entry goes a moment after it ends: gone, so a mount starts afresh.
    until(fn -> Enum.all?(managers, &(&1 not in source_managers(live))) end)
  end

  @doc false
  # The pids of every source manager the test's supervisor `live` has registered.
  def source_managers(live) do
    managers = Macaw.Live.Supervisor.child(live, :managers)

    Registry.select(Macaw.Data.Manager.Supervisor.child(managers, :registry), [
      {{{:manager, :_}, :"$1", :_}, [], [:"$1"]}
    ])
  end

  @doc false
  # The view's turns answered, with its contained cells left as they are.
  def settle_turns(view) do
    sources = ask(view, &Macaw.Live.Page.get(&1).sources)
    derived = ask(view, &Macaw.Live.Page.get(&1).derived)

    busy =
      case derived(derived) ++ managers(sources) do
        [] -> ask(view, &turns(Macaw.Live.Page.get(&1)))
        busy -> busy
      end

    case busy do
      [] ->
        _ = :sys.get_state(view.pid, :infinity)
        :ok

      busy ->
        Enum.each(busy, &finished/1)
        settle_turns(view)
    end
  end

  # What the page waits on: each turn running, each contained cell's process with a batch
  # in flight, and each source manager it reads with a turn running or work waiting.
  defp busy(page), do: turns(page) ++ cells(page)

  # Each contained cell's process with a batch in flight.
  defp cells(page) do
    for {_name, held} <- page.surfaces,
        {_cell_name, cell} <- held.cells,
        is_pid(cell.pid) and match?(%{run: %{inflight: seq}} when seq != nil, cell),
        do: {:cell, cell.pid}
  end

  @doc false
  # A LiveView that answers no ask (a region beside its page) settled as `settle/1` settles
  # a page, its page value read from its process's state: its managers' work, its turns
  # and each contained cell's batch in flight answered and taken (macaw_live#91). A cell
  # answering its batch late, after the test moved on, is a message the view receives in
  # the test's next window.
  def settle_held(pid) do
    page = Macaw.Live.Page.get(:sys.get_state(pid, :infinity).socket)
    running = for {_key, turn} <- page.reading, do: {:turn, turn.pid}

    case managers(page.sources) ++ running ++ cells(page) do
      [] ->
        :ok

      busy ->
        Enum.each(busy, &finished/1)
        settle_held(pid)
    end
  end

  # Each derived process the page joined that is busy, and its inputs' managers: its turn,
  # its inputs' turns and work, or itself while a change it was told of waits for its
  # step. A step armed on the clock waits for the test's advance, so it is not busy.
  defp derived(derived) do
    for {_surface, %{pid: pid}} <- derived,
        {:ok, info} <- [Macaw.Live.Derived.info(pid, :infinity)],
        busy <-
          Enum.map(info.turns, &{:turn, &1}) ++
            managers(for {_source, input} <- info.inputs, do: {nil, %{pid: input}}),
        do: busy
  end

  # Each manager the page reads that is busy: its turns, or itself while work waits.
  defp managers(sources) do
    for {_key, %{pid: pid}} <- sources,
        {:ok, info} <- [Macaw.Data.Manager.info(pid, :infinity)],
        busy <-
          if(info.turns != [],
            do: Enum.map(info.turns, &{:turn, &1}),
            else: if(info.work, do: [{:manager, pid}], else: [])
          ),
        do: busy
  end

  # Each turn running, and each turn's task of this page's still ending after the page took
  # its answer: its exit signals the page (the task's monitor of it goes), which costs the
  # page reductions once the test has moved on (the perf test's idle page, macaw_live#37).
  # Asked in the page's process, so `self()` is the page.
  defp turns(page) do
    running = for {_key, turn} <- page.reading, do: {:turn, turn.pid}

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

  # A manager's work taken: its info asked again, after the work in its mailbox.
  defp finished({:manager, pid}) do
    _ = Macaw.Data.Manager.info(pid, :infinity)
    :ok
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
  # The delivery a cell's held read stands for, read again from its manager's table as the
  # cell's proof or process reads it (spec/03 §2.2); a delivery is its own.
  def delivered(%Macaw.Live.Manager.Read{} = read) do
    {:ok, delivery} = Macaw.Live.Manager.Read.resolve(read)
    delivery
  end

  def delivered(delivery), do: delivery

  @doc false
  # The source managers the view's page reads of `source`, each `{pid, info}`.
  def managers(view, source) do
    page = page(view)

    inputs =
      for {_surface, %{pid: derived}} <- page.derived,
          {:ok, %{inputs: inputs}} <- [Macaw.Live.Derived.info(derived, :infinity)],
          {^source, pid} <- inputs,
          do: pid

    for pid <-
          Enum.uniq(for({{^source, _, _, _}, %{pid: pid}} <- page.sources, do: pid) ++ inputs),
        {:ok, info} <- [Macaw.Data.Manager.info(pid, :infinity)],
        do: {pid, info}
  end

  @doc false
  # A push to every manager the view's page reads of `source`, as the source sends one to
  # each subscriber, each numbered after the last its holding is at (`gap` more), taken
  # by the manager and its answer by the page before this returns.
  def push(view, source, delivery, gap \\ 0) do
    for {pid, info} <- managers(view, source) do
      send(
        pid,
        Macaw.Data.Source.Push.increment_message(info.ref, info.position + 1 + gap, delivery)
      )

      # The push, then the work it asked, then this.
      {:ok, _info} = Macaw.Data.Manager.info(pid, :infinity)
      {:ok, _info} = Macaw.Data.Manager.info(pid, :infinity)
    end

    _ = :sys.get_state(view.pid, :infinity)
    :ok
  end

  @doc false
  # Each cell's component id in the view's render: `%{instance => cid}`.
  def cids(view) do
    html = render(view)

    for [_match, cid, id] <- Regex.scan(~r/data-phx-component="(\d+)"[^>]* id="([^"]+)"/, html),
        into: %{},
        do: {id, String.to_integer(cid)}
  end
end
