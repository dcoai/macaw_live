defmodule Macaw.Live.Test.Work do
  @moduledoc """
  The work a function does, counted rather than timed (spec/07 §0; visualize spec/12 §6, D-114).

  A cost claim in the default suite — a scroll costs its strip, not its window; a curve
  is built in work linear in its points — is a claim about the **algorithm**, and a
  wall-clock reading of it is a claim about the machine: a scheduler preemption during
  the cheaper of two timed runs flips a ratio, and an absolute bound moves with the box.
  Reductions are the BEAM's own count of the work a process executes: function calls and
  BIF work, which a preemption or a busy box does not add to.

  **The count is the run's execution, with no garbage collection in it** (visualize #703). A
  collection is charged to the process that pays for it, and that charge is not a
  property of the code: how many collections a run takes depends on the heap its process
  brings to it, and what each one is charged moves with the load of the machine. A run
  that mostly allocates counted 233,000 to 528,000 reductions over the same 43
  collections, idle and loaded; in CI two counts of one gallery render in fresh processes
  were 8.5 % apart. So the run is counted in a process whose heap already holds
  everything the run allocates, and it collects nothing: that run counted 200,007 every
  time, and a render's counts agree within 0.2 %, most to a few dozen reductions, idle
  or loaded (the residue is how a yielding BIF is charged against its time slice).

  The function runs at least twice, each time in a process of its own. The first run
  loads any module it calls first and measures the words it allocates, read from the
  collections traced in it. The second is spawned with a minimum heap of those words and
  a margin, and with a binary heap that does not trigger a collection either. The counted
  run is traced too, and a collection in it is an error that says so, rather than a count
  with the collection in it.

  **A counted run that a code purge crossed is run again** (visualize #1126, D-313). A purge
  anywhere in the VM sends every process system tasks — the code purger's check for old
  code, then the literal-area collector's request to copy out the literals it releases —
  and the BEAM charges a task's work to the process that runs it: one purge injected into
  the counted run above moved its count from 200,017 to as much as 200,766. Both cleaners
  are read before the counted process is spawned and once it is down; a run across which
  either did any work, or after which either is not waiting, is run again in the same
  heap. A cleaner walks the live process table as it sends, so it reaches the counted
  process only by working after that process exists.

  The function must do its work in the process it runs in — everything the suite
  measures this way is synchronous — and must not depend on the caller's process: its
  dictionary, its mailbox or `self()`. It must not wait on another process either: a
  `receive` that finds its message already queued costs fewer reductions than one that
  waits for it, so a wait's count is the race's and not the code's (visualize #1135, D-315).
  """

  # The counted heap's margin over what the first run allocated, and its floor in words.
  @margin 4
  @floor 100_000

  # A binary heap no run reaches, so binaries trigger no collection (words).
  @bin_vheap 1_000_000_000

  # The processes that send every process a system task when a module is purged, by
  # their initial calls, as `erts_internal` finds the collector (D-313).
  @cleaners [{:erts_code_purger, :start, 0}, {:erts_literal_area_collector, :start, 0}]

  @doc """
  The reductions one run of `fun` spends, its collections excluded, and its result.

  The function must be pure enough to run twice, and every caller passes one that is.
  The result comes back as a message, so a function that raises raises again in the
  caller, with its stack trace.

  `native: :elixir` runs it on macaw_data's Elixir path, the scope set in the counted
  process itself (`Macaw.Data.Native.enter/1`, as macaw_data's own counted run sets it),
  which ends with the run. Since macaw_data 0.14 `Macaw.Data.Native.elixir/1` runs its
  function in a process of its own, so one called inside `fun` would do the work out of
  the counted process and the count would see only its plumbing (visualize #1056).

      iex> {work, 6} = Macaw.Live.Test.Work.reductions(fn -> Enum.sum([1, 2, 3]) end)
      iex> work > 0
      true
  """
  @spec reductions((-> result), keyword()) :: {pos_integer(), result} when result: term()
  def reductions(fun, opts \\ []) when is_function(fun, 0) do
    scope = Keyword.get(opts, :native)
    %{words: words} = run(fun, scope, [])
    heap = words + div(words, @margin) + @floor
    counted(fun, scope, heap, words, cleaners(:erlang.processes(), @cleaners, []))
  end

  @doc """
  A gate's count (spec/07 §0): `fun` counted twice by `reductions/2`, the two counts
  required to agree within 0.5 %, and the higher answered with the result. A disagreement
  is not a property of the code, so it fails with both numbers rather than reading as a
  regression.
  """
  @spec gate((-> result), keyword()) :: {pos_integer(), result} when result: term()
  def gate(fun, opts \\ []) do
    {a, result} = reductions(fun, opts)
    {b, _result} = reductions(fun, opts)

    if abs(a - b) > 0.005 * max(a, b) do
      raise ExUnit.AssertionError,
        message: "two counts of one gate disagree by over 0.5 %: #{a} and #{b} (spec/07 §0)"
    end

    {max(a, b), result}
  end

  # The counted run, run again while a purge crosses it. Each cleaner's reductions are
  # read before the process is spawned; after it is down, a cleaner that is not waiting
  # or that spent any reductions may have sent it a task, whose work is in the count.
  # A crossed run is not judged by its collections either: the literal copy can force one.
  defp counted(fun, scope, heap, words, cleaners) do
    before = Enum.map(cleaners, &Process.info(&1, :reductions))
    counted = run(fun, scope, min_heap_size: heap, min_bin_vheap_size: @bin_vheap)

    cond do
      Enum.any?(Enum.zip(cleaners, before), &crossed?/1) ->
        counted(fun, scope, heap, words, cleaners)

      counted.collections == 0 ->
        {counted.work, counted.result}

      true ->
        raise "the counted run collected #{counted.collections} times in a heap of " <>
                "#{heap} words, sized for the #{words} its first run allocated: the " <>
                "function does not allocate the same on every run (Macaw.Live.Test.Work, visualize #703)"
    end
  end

  defp crossed?({cleaner, {:reductions, before}}),
    do: Process.info(cleaner, [:status, :reductions]) != [status: :waiting, reductions: before]

  # The cleaners' pids, found by walking the process table, where the runtime starts them
  # first.
  defp cleaners(_pids, [], found), do: found

  defp cleaners([pid | pids], wanted, found) do
    {:initial_call, call} = Process.info(pid, :initial_call) || {:initial_call, nil}

    if call in wanted,
      do: cleaners(pids, List.delete(wanted, call), [pid | found]),
      else: cleaners(pids, wanted, found)
  end

  defp cleaners([], wanted, _found),
    do: raise("no process runs #{inspect(wanted)}: the runtime starts them (D-313)")

  # `fun` run in a process spawned for it alone, with `options`, its collections traced to
  # this process: the reductions it spent, its result, how many times it collected and
  # how many words it allocated — each collection's young heap at its start, less what
  # the one before it left, and what the last one left against the heap at the end. The
  # process knows its callers as a task does, so a log it writes is captured with the
  # test's. Every wait is on a message, with no `after`: the test's own timeout bounds a
  # run that never ends (spec/07 §0).
  defp run(fun, scope, options) do
    parent = self()
    callers = [parent | Process.get(:"$callers", [])]
    tag = make_ref()

    {pid, monitor} =
      :erlang.spawn_opt(
        fn ->
          Process.put(:"$callers", callers)
          if scope, do: Macaw.Data.Native.enter(scope)
          receive do: (^tag -> :ok)
          {:reductions, before} = Process.info(self(), :reductions)
          result = fun.()
          {:reductions, after_} = Process.info(self(), :reductions)
          {:heap_size, heap} = Process.info(self(), :heap_size)
          send(parent, {tag, after_ - before, heap, result})
        end,
        [:monitor | options]
      )

    :erlang.trace(pid, true, [:garbage_collection])
    send(pid, tag)

    receive do
      {^tag, work, heap, result} ->
        receive do: ({:DOWN, ^monitor, :process, ^pid, _reason} -> :ok)
        delivered = :erlang.trace_delivered(pid)
        receive do: ({:trace_delivered, ^pid, ^delivered} -> :ok)
        {collections, words} = collections(pid, heap, 0, 0, 0)
        %{work: work, result: result, collections: collections, words: words}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        crashed(reason)
    end
  end

  # The collections traced from `pid`, all delivered: how many, and the words allocated.
  # `after 0` reads the mailbox as it stands, which `:erlang.trace_delivered/1` has made
  # complete.
  defp collections(pid, heap, left, words, n) do
    receive do
      {:trace, ^pid, start, info} when start in [:gc_minor_start, :gc_major_start] ->
        collections(pid, heap, left, words + info[:heap_size] + info[:mbuf_size] - left, n + 1)

      {:trace, ^pid, finish, info} when finish in [:gc_minor_end, :gc_major_end] ->
        collections(pid, heap, info[:heap_size], words, n)
    after
      0 -> {n, words + heap - left}
    end
  end

  defp crashed({exception, stacktrace}) when is_exception(exception),
    do: reraise(exception, stacktrace)

  defp crashed(reason), do: exit(reason)
end
