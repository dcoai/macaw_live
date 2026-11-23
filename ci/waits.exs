# waits.exs — no wait in the tests carries a clock of its own (macaw_live#88, #105, #109,
# spec/00 §4.4's rule 1). macaw_live's own check, not one of the family's vendored scripts.
#
#   elixir ci/waits.exs              # checks ./test
#   elixir ci/waits.exs DIR          # checks DIR/test
#   elixir ci/waits.exs --self-test  # plants each form in a scratch test/, expects it caught
#
# `assert_receive` waits 100 ms by default for its message, and any timeout given it is the
# same budget, only later: a loaded runner outlasts it, and a test that passed alone fails
# beside other suites (DrawnTest's held read, #88). A test here waits on a message certain
# to come with `Macaw.Live.Test.Host.await/1`, a receive with no `after`, and a message
# that never comes is ExUnit's timeout's to report. So every `assert_receive` under test/
# fails this check, in any form: called, with or without a timeout, qualified
# (`ExUnit.Assertions.assert_receive`) or captured. `assert_received`, which reads the
# mailbox as it is and never waits, is fine, and so is `refute_receive`, whose window
# states an absence.
#
# A round trip is the same clock hidden in a default (#109): `:sys.get_state/1` waits
# 5,000 ms for its answer and exits past them, and so do `GenServer.call/2`,
# `Agent.get/2`, `Task.await/1` and the runtime's own `Manager.info/1` and
# `Derived.info/1`. BenchTest's settle exited on `:sys.get_state/1`'s 5 s in 46 of 54
# stressed runs. A round trip a test makes is certain to be answered, so it waits with
# `:infinity`, and a process that never answers is the test's timeout's to report. Each
# call below is refused under test/ unless its timeout is the literal `:infinity`: with
# its default, or with any other timeout, a literal or a variable, since a variable's
# value can't be read here. A `receive`'s `after` is refused too, unless it is `after 0`,
# which reads the mailbox as it is and never waits. The manual clock, the test code lib/
# ships (`lib/macaw/live/clock/manual.ex`, as ci/rules_allowlist.exs names it), is checked
# as test/ is: every test's clock call goes through it.
#
# Exit 0 when the check holds, 1 with one line per finding, 2 on bad arguments.

defmodule Waits do
  # Each clocked call: `{module, function}` (a module as its alias's last part, so `Manager`
  # and `Macaw.Live.Manager` are one), the arity whose timeout is the default, and the
  # arity whose last argument is the timeout.
  @clocked [
    {{:sys, :get_state}, 1, 2},
    {{:sys, :get_status}, 1, 2},
    {{:sys, :replace_state}, 2, 3},
    {{:sys, :suspend}, 1, 2},
    {{:sys, :resume}, 1, 2},
    {{:GenServer, :call}, 2, 3},
    {{:Agent, :get}, 2, 3},
    {{:Agent, :update}, 2, 3},
    {{:Agent, :get_and_update}, 2, 3},
    {{:Task, :await}, 1, 2},
    {{:Task, :await_many}, 1, 2},
    {{:Task, :yield}, 1, 2},
    {{:Manager, :info}, 1, 2},
    {{:Derived, :info}, 1, 2}
  ]

  # The test code lib/ ships, checked as test/ is.
  @test_code "lib/macaw/live/clock/manual.ex"

  def main(["--self-test"]), do: self_test()
  def main([dir]), do: report(check(dir))
  def main([]), do: main(["."])

  def main(argv) do
    IO.puts(:stderr, "waits: unknown arguments #{inspect(argv)}")
    System.halt(2)
  end

  @doc """
  Every clocked wait under `dir/test` and in `dir`'s manual clock: `[{file, line, what}]`
  in file and line order,
  `what` the form found (`"assert_receive"`, `":sys.get_state/1"`, `"after"`), with a file
  that doesn't parse as `{file, line, :unparsed}`.
  """
  def check(dir) do
    (Path.wildcard(Path.join(dir, "test/**/*.{ex,exs}")) ++
       Path.wildcard(Path.join(dir, @test_code)))
    |> Enum.flat_map(fn file ->
      relative = Path.relative_to(file, dir)

      case Code.string_to_quoted(File.read!(file), file: file, columns: false) do
        {:ok, ast} -> for {line, what} <- sites(ast), do: {relative, line, what}
        {:error, {meta, _message, _token}} -> [{relative, meta[:line], :unparsed}]
      end
    end)
    |> Enum.sort()
  end

  defp sites(ast) do
    {_ast, found} = Macro.prewalk(ast, [], &site/2)
    found |> Enum.uniq() |> Enum.sort()
  end

  # `assert_receive`: a local or qualified call of any arity, or a capture.
  defp site({:assert_receive, meta, args} = node, acc) when is_list(args),
    do: {node, [{meta[:line], "assert_receive"} | acc]}

  defp site({{:., meta, [_module, :assert_receive]}, _call_meta, _args} = node, acc),
    do: {node, [{meta[:line], "assert_receive"} | acc]}

  defp site({:&, meta, [{:/, _, [{:assert_receive, _, _}, _arity]}]} = node, acc),
    do: {node, [{meta[:line], "assert_receive"} | acc]}

  # A clocked call, called with its default or a timeout other than `:infinity`; captured,
  # at any arity but the timeout's.
  defp site({{:., meta, [module, function]}, _call_meta, args} = node, acc) when is_list(args) do
    case clocked(module, function) do
      {name, default, timed} ->
        cond do
          length(args) == default ->
            {node, [{meta[:line], "#{name}/#{default}"} | acc]}

          length(args) == timed and List.last(args) != :infinity ->
            {node, [{meta[:line], "#{name}/#{timed}"} | acc]}

          true ->
            {node, acc}
        end

      nil ->
        {node, acc}
    end
  end

  defp site({:&, meta, [{:/, _, [{{:., _, [module, function]}, _, _}, arity]}]} = node, acc) do
    case clocked(module, function) do
      {name, default, _timed} when arity == default ->
        {node, [{meta[:line], "#{name}/#{arity}"} | acc]}

      _other ->
        {node, acc}
    end
  end

  # A receive's `after`, unless `after 0`.
  defp site(
         {:receive, meta, [[{:do, _clauses}, {:after, [{:->, _, [[timeout], _body]}]}]]} = node,
         acc
       )
       when timeout != 0,
       do: {node, [{meta[:line], "after"} | acc]}

  defp site(node, acc), do: {node, acc}

  # The clocked call `module.function` names, `{name, default arity, timed arity}`, or nil.
  defp clocked(module, function) do
    short =
      case module do
        {:__aliases__, _meta, parts} -> List.last(parts)
        atom when is_atom(atom) -> atom
        _other -> nil
      end

    Enum.find_value(@clocked, fn {{mod, fun}, default, timed} ->
      if mod == short and fun == function, do: {name(module, fun), default, timed}
    end)
  end

  defp name({:__aliases__, _meta, parts}, fun), do: "#{Enum.join(parts, ".")}.#{fun}"
  defp name(atom, fun), do: "#{inspect(atom)}.#{fun}"

  defp report([]), do: IO.puts("waits: no clocked wait under test/ or in the manual clock")

  defp report(findings) do
    for finding <- findings do
      case finding do
        {file, line, :unparsed} ->
          IO.puts("#{file}:#{line}: does not parse")

        {file, line, "assert_receive"} ->
          IO.puts(
            "#{file}:#{line}: assert_receive waits on a clock; wait with " <>
              "Macaw.Live.Test.Host.await/1, the test's timeout its only bound"
          )

        {file, line, "after"} ->
          IO.puts(
            "#{file}:#{line}: a receive's after waits on a clock; receive with no after " <>
              "(or after 0, to read the mailbox as it is)"
          )

        {file, line, call} ->
          IO.puts(
            "#{file}:#{line}: #{call} waits on a clock; give it :infinity, the test's " <>
              "timeout its only bound"
          )
      end
    end

    IO.puts("waits: #{length(findings)} found")
    System.halt(1)
  end

  # Plants each form in a scratch test/ beside the forms that stay, and expects exactly the
  # planted lines.
  defp self_test do
    dir = Path.join(System.tmp_dir!(), "waits-self-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "test/support"))

    test = """
    defmodule PlantedTest do
      use ExUnit.Case
      alias Macaw.Live.Manager
      test "waits" do
        assert_receive :bare
        assert_receive {:given, _}, 5_000
        ExUnit.Assertions.assert_receive :qualified
        wait = &assert_receive/1
        assert_received :received
        refute_receive :absent, 10
        await({:message, _})
        # assert_receive in a comment is no call
        _text = "assert_receive in a string is no call"
        :sys.get_state(pid)
        :sys.get_state(pid, 5_000)
        :sys.get_state(pid, :infinity)
        GenServer.call(pid, :ask)
        GenServer.call(pid, :ask, timeout)
        GenServer.call(pid, :ask, :infinity)
        Manager.info(pid)
        Macaw.Live.Derived.info(pid, :infinity)
        Agent.get(agent, & &1)
        Task.await(task, 60_000)
        :sys.suspend(pid)
        receive do
          :late -> :ok
        after
          100 -> :none
        end
        receive do
          :now -> :ok
        after
          0 -> :none
        end
        state = &:sys.get_state/1
        Process.info(pid, :messages)
        wait
      end
    end
    """

    support = """
    defmodule Planted.Support do
      defmacro waited(pattern) do
        quote do: assert_receive(unquote(pattern))
      end
    end
    """

    clock = """
    defmodule Planted.Clock do
      def advance(clock, ms), do: GenServer.call(clock, {:advance, ms})
      def now(clock), do: GenServer.call(clock, :now, :infinity)
    end
    """

    # Another lib/ file is the runtime's, never checked.
    runtime = """
    defmodule Planted.Runtime do
      def info(pid), do: GenServer.call(pid, :info)
    end
    """

    File.mkdir_p!(Path.join(dir, Path.dirname(@test_code)))
    File.write!(Path.join(dir, "test/planted_test.exs"), test)
    File.write!(Path.join(dir, "test/support/planted.ex"), support)
    File.write!(Path.join(dir, @test_code), clock)
    File.write!(Path.join(dir, "lib/macaw/live/planted.ex"), runtime)
    found = check(dir)
    File.rm_rf!(dir)

    expected = [
      {@test_code, 2, "GenServer.call/2"},
      {"test/planted_test.exs", 5, "assert_receive"},
      {"test/planted_test.exs", 6, "assert_receive"},
      {"test/planted_test.exs", 7, "assert_receive"},
      {"test/planted_test.exs", 8, "assert_receive"},
      {"test/planted_test.exs", 14, ":sys.get_state/1"},
      {"test/planted_test.exs", 15, ":sys.get_state/2"},
      {"test/planted_test.exs", 17, "GenServer.call/2"},
      {"test/planted_test.exs", 18, "GenServer.call/3"},
      {"test/planted_test.exs", 20, "Manager.info/1"},
      {"test/planted_test.exs", 22, "Agent.get/2"},
      {"test/planted_test.exs", 23, "Task.await/2"},
      {"test/planted_test.exs", 24, ":sys.suspend/1"},
      {"test/planted_test.exs", 25, "after"},
      {"test/planted_test.exs", 35, ":sys.get_state/1"},
      {"test/support/planted.ex", 3, "assert_receive"}
    ]

    if found == expected do
      IO.puts("waits self-test OK (#{length(expected)} planted waits caught, the others passed)")
    else
      IO.puts(:stderr, "waits self-test FAILED")
      IO.puts(:stderr, "  missed:     #{inspect(expected -- found)}")
      IO.puts(:stderr, "  unexpected: #{inspect(found -- expected)}")
      System.halt(1)
    end
  end
end

Waits.main(System.argv())
