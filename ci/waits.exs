# waits.exs — no wait in the tests carries a clock of its own (macaw_live#88, #105, spec/00
# §4.4's rule 1). macaw_live's own check, not one of the family's vendored scripts.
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
# Exit 0 when the check holds, 1 with one line per finding, 2 on bad arguments.

defmodule Waits do
  @banned :assert_receive

  def main(["--self-test"]), do: self_test()
  def main([dir]), do: report(check(dir))
  def main([]), do: main(["."])

  def main(argv) do
    IO.puts(:stderr, "waits: unknown arguments #{inspect(argv)}")
    System.halt(2)
  end

  @doc """
  Every `assert_receive` under `dir/test`: `[{file, line}]` in file and line order, with a
  file that doesn't parse as `{file, line, :unparsed}`.
  """
  def check(dir) do
    dir
    |> Path.join("test/**/*.{ex,exs}")
    |> Path.wildcard()
    |> Enum.flat_map(fn file ->
      relative = Path.relative_to(file, dir)

      case Code.string_to_quoted(File.read!(file), file: file, columns: false) do
        {:ok, ast} -> for line <- sites(ast), do: {relative, line}
        {:error, {meta, _message, _token}} -> [{relative, meta[:line], :unparsed}]
      end
    end)
    |> Enum.sort()
  end

  # The lines of each use: a local or qualified call of any arity, or a capture.
  defp sites(ast) do
    {_ast, lines} =
      Macro.prewalk(ast, [], fn
        {@banned, meta, args} = node, acc when is_list(args) ->
          {node, [meta[:line] | acc]}

        {{:., meta, [_module, @banned]}, _call_meta, _args} = node, acc ->
          {node, [meta[:line] | acc]}

        {:&, meta, [{:/, _, [{@banned, _, _}, _arity]}]} = node, acc ->
          {node, [meta[:line] | acc]}

        node, acc ->
          {node, acc}
      end)

    lines |> Enum.uniq() |> Enum.sort()
  end

  defp report([]), do: IO.puts("waits: no assert_receive under test/")

  defp report(findings) do
    for finding <- findings do
      case finding do
        {file, line, :unparsed} ->
          IO.puts("#{file}:#{line}: does not parse")

        {file, line} ->
          IO.puts(
            "#{file}:#{line}: assert_receive waits on a clock; wait with " <>
              "Macaw.Live.Test.Host.await/1, the test's timeout its only bound"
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

    File.write!(Path.join(dir, "test/planted_test.exs"), test)
    File.write!(Path.join(dir, "test/support/planted.ex"), support)
    found = check(dir)
    File.rm_rf!(dir)

    expected = [
      {"test/planted_test.exs", 4},
      {"test/planted_test.exs", 5},
      {"test/planted_test.exs", 6},
      {"test/planted_test.exs", 7},
      {"test/support/planted.ex", 3}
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
