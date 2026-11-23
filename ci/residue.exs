# residue.exs — no editing script's text in the spec or the docs (macaw_live#101, #104).
# macaw_live's own check, not one of the family's vendored scripts: it goes where the residue
# was found.
#
#   elixir ci/residue.exs              # checks ./spec/**/*.md and the docs of ./lib
#   elixir ci/residue.exs DIR          # the same under DIR
#   elixir ci/residue.exs --self-test  # plants each residue in a scratch tree, expects it caught
#
# Twice an editing script's own text landed in the family's files. macaw#440 tracked empty
# files named after notes, made by a broken shell quote around `elixir -e`. macaw_live#98's
# commit, 2bd82e4, spliced script lines into spec/01 §3.4: a `~S'''` heredoc whose closing
# `'''` sat at the end of a text line, which doesn't close a heredoc, so the heredoc ran on
# through the next `rep.(...)` call and its text up to the next `'''` on a line of its own.
# Each passed review because a diff reads as prose. This check fails on that residue:
#
#   rep.(            the replace closure the family's editing scripts define
#   fn s, old, new   that closure's definition
#   '''  ~S"""       a heredoc's delimiter, in a document that is no Elixir source
#   s = f.(s, ...    a line rebinding the edited text through a call
#   File.read!(p)    the script reading or writing the file it edits
#
# It reads every Markdown file under spec/ whole, the code blocks included: a spec's Elixir
# shows signatures and types, never a heredoc or an editing closure. Under lib/ it reads only
# the docs (`@moduledoc`, `@doc`, `@typedoc`) from each file's syntax tree, since the code
# is the compiler's to judge and a heredoc there is legitimate.
#
# Exit 0 when no residue is found, 1 with one line per finding, 2 on bad arguments.

defmodule Residue do
  @patterns [
    {"rep.(", ~r/\brep\.\(/},
    {"fn s, old, new", ~r/\bfn\s+s,\s*old,\s*new\b/},
    {"'''", ~r/'''/},
    {"~S\"\"\"", ~r/~[sS]"""/},
    {"s = f.(s, ...)", ~r/^\s*s\s*=\s*[\w.]+\(s,/},
    {"File.read!(p)", ~r/\bFile\.(read|write)!?\(p\b/}
  ]

  @docs [:moduledoc, :doc, :typedoc]

  def main(["--self-test"]), do: self_test()
  def main([dir]), do: report(check(dir))
  def main([]), do: main(["."])

  def main(argv) do
    IO.puts(:stderr, "residue: unknown arguments #{inspect(argv)}")
    System.halt(2)
  end

  @doc """
  Every residue under `dir`: `[{file, line, name}]` in file and line order, with a file
  under lib/ that doesn't parse as `{file, line, :unparsed}`.
  """
  def check(dir) do
    specs =
      for file <- Path.wildcard(Path.join(dir, "spec/**/*.md")),
          finding <- text(File.read!(file), 1),
          do: located(dir, file, finding)

    docs =
      Enum.flat_map(Path.wildcard(Path.join(dir, "lib/**/*.{ex,exs}")), fn file ->
        case Code.string_to_quoted(File.read!(file),
               file: file,
               columns: false,
               token_metadata: true,
               literal_encoder: &{:ok, {:__block__, &2, [&1]}}
             ) do
          {:ok, ast} ->
            for {doc, line} <- docs(ast),
                finding <- text(doc, line),
                do: located(dir, file, finding)

          {:error, {meta, _message, _token}} ->
            [{Path.relative_to(file, dir), meta[:line], :unparsed}]
        end
      end)

    Enum.sort(specs ++ docs)
  end

  defp located(dir, file, {line, name}), do: {Path.relative_to(file, dir), line, name}

  @doc "The residue in a text whose first line is `first`: `[{line, name}]`."
  def text(text, first) do
    text
    |> String.split("\n")
    |> Enum.with_index(first)
    |> Enum.flat_map(fn {line, n} ->
      for {name, pattern} <- @patterns, Regex.match?(pattern, line), do: {n, name}
    end)
  end

  # Each doc's text with the file line its text starts on: an attribute's string or sigil,
  # whose heredoc's text starts on the line after its delimiter. A literal is parsed into a
  # `{:__block__, meta, [literal]}` carrying its line and delimiter.
  defp docs(ast) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {:@, _meta, [{kind, _, [value]}]} = node, acc when kind in @docs ->
          case string(value) do
            {:ok, text, meta} -> {node, [{text, first(meta)} | acc]}
            :none -> {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(found)
  end

  defp string({:__block__, meta, [text]}) when is_binary(text), do: {:ok, text, meta}

  defp string({sigil, meta, [{:<<>>, _, parts}, _mods]}) when sigil in [:sigil_S, :sigil_s],
    do: {:ok, joined(parts), meta}

  defp string({:<<>>, meta, parts}), do: {:ok, joined(parts), meta}
  defp string(_value), do: :none

  defp joined(parts), do: parts |> Enum.filter(&is_binary/1) |> Enum.join()

  defp first(meta) do
    case meta[:delimiter] do
      heredoc when heredoc in [~S("""), "'''"] -> meta[:line] + 1
      _inline -> meta[:line]
    end
  end

  defp report([]) do
    IO.puts("residue: no editing-script text in spec/ or lib/'s docs")
  end

  defp report(findings) do
    for {file, line, what} <- findings do
      case what do
        :unparsed -> IO.puts("#{file}:#{line}: does not parse")
        name -> IO.puts("#{file}:#{line}: editing-script residue `#{name}`")
      end
    end

    IO.puts("residue: #{length(findings)} found; remove the script's text, then review the diff")
    System.halt(1)
  end

  # Plants each pattern in a scratch spec/ and a scratch lib/ doc, and clean text beside them
  # that names the same things in prose and code, and expects exactly the planted lines.
  defp self_test do
    dir = Path.join(System.tmp_dir!(), "residue-self-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "spec"))
    File.mkdir_p!(Path.join(dir, "lib"))

    spec =
      Enum.join(
        [
          "# A spec",
          "- **The default memo**, `Macaw.Live.Renders.Memory`,''')",
          ~S|s = rep.(s, "@spec key(module()) :: :none\n", ~S'''|,
          "rep = fn s, old, new ->",
          "  String.replace(s, old, new)",
          "p = \"spec/01.md\"; s = File.read!(p)",
          ~S|~S"""|,
          "```elixir",
          "@spec key(module(), atom(), assigns :: map(), viewer :: term()) :: {:ok, key} | :none",
          "reductions.(pid) - before",
          "```",
          "A replay reads its sources' state: the reader's `fetch.(s)` and a `'single'` quote."
        ],
        "\n"
      )

    lib = """
    defmodule Planted do
      @moduledoc "A module; its doc ends here.'''"
      @doc ~S'''
      What it does, with a script line:
      s = rep.(s, "old", "new")
      '''
      def f(s), do: String.replace(s, "a", "b")

      @typedoc "A clean type."
      @type t :: term()
      def g, do: ~S'''
      code may hold a heredoc
      '''
    end
    """

    File.write!(Path.join(dir, "spec/01-planted.md"), spec)
    File.write!(Path.join(dir, "lib/planted.ex"), lib)
    found = check(dir)
    File.rm_rf!(dir)

    expected = [
      {"lib/planted.ex", 2, "'''"},
      {"lib/planted.ex", 5, "rep.("},
      {"lib/planted.ex", 5, "s = f.(s, ...)"},
      {"spec/01-planted.md", 2, "'''"},
      {"spec/01-planted.md", 3, "'''"},
      {"spec/01-planted.md", 3, "rep.("},
      {"spec/01-planted.md", 3, "s = f.(s, ...)"},
      {"spec/01-planted.md", 4, "fn s, old, new"},
      {"spec/01-planted.md", 6, "File.read!(p)"},
      {"spec/01-planted.md", 7, "~S\"\"\""}
    ]

    if Enum.sort(found) == Enum.sort(expected) do
      IO.puts(
        "residue self-test OK (#{length(expected)} planted residues caught, clean text passed)"
      )
    else
      IO.puts(:stderr, "residue self-test FAILED")
      IO.puts(:stderr, "  missed:     #{inspect(expected -- found)}")
      IO.puts(:stderr, "  unexpected: #{inspect(found -- expected)}")
      System.halt(1)
    end
  end
end

Residue.main(System.argv())
