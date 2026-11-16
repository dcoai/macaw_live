# json_edge.exs — JSON is read and written only at macaw's edges (dco-tek/macaw/macaw#292),
# copied from macaw for macaw_live (spec/00 §3, dco-tek/macaw/macaw_live#7). macaw_live calls
# no JSON module: the wire's inbound edge is Macaw.State's and its outbound edge
# macaw_component's Client, so its allowlist is empty.
#
#   elixir ci/json_edge.exs              # checks ./lib against the allowlist below
#   elixir ci/json_edge.exs DIR          # checks DIR/lib
#   elixir ci/json_edge.exs --self-test  # plants calls in a scratch lib/ and expects each caught
#
# JSON is a representation, so macaw converts between it and terms only where the browser
# or a stored document meets it. Everything inside works on terms. The check reads every
# file in lib/ and fails on a call into a JSON module (`JSON`, `Jason`, `:json`) from any
# module the allowlist doesn't name with its reason. The surface document's JSON form goes
# through macaw_layers' adapter (`Macaw.Layers.Form`), which is its edge, so no macaw
# module calls a JSON module for it.

defmodule JsonEdge do
  @allowlist %{}

  @json [[:JSON], [:Jason]]

  def main(["--self-test"]), do: self_test()
  def main([dir]), do: report(check(dir, @allowlist))
  def main([]), do: main(["."])

  def check(dir, allowlist) do
    files = Path.wildcard(Path.join(dir, "lib/**/*.{ex,exs}")) |> Enum.sort()

    found =
      Enum.flat_map(files, fn file ->
        case Code.string_to_quoted(File.read!(file), columns: true, file: file) do
          {:ok, ast} -> calls(ast, file)
          {:error, reason} -> [{:unparsed, file, reason}]
        end
      end)

    outside =
      for {:call, file, line, module, call} <- found,
          not Map.has_key?(allowlist, module),
          do: {file, line, module, call}

    unparsed = for {:unparsed, file, reason} <- found, do: {file, reason}
    used = for {:call, _file, _line, module, _call} <- found, uniq: true, do: module
    unused = for {module, _why} <- allowlist, module not in used, do: module

    %{
      files: length(files),
      outside: outside,
      unparsed: unparsed,
      unused: unused,
      calls: length(found)
    }
  end

  # Each call into a JSON module, attributed to the innermost defmodule around it.
  defp calls(ast, file), do: walk(ast, nil, file)

  defp walk({:defmodule, _meta, [{:__aliases__, _, parts}, [do: body]]}, outer, file) do
    module = Module.concat(if(outer, do: Module.split(outer), else: []) ++ parts)
    walk(body, module, file)
  end

  defp walk({{:., meta, [{:__aliases__, _, parts}, fun]}, _, args} = _node, module, file)
       when parts in @json do
    [
      {:call, file, meta[:line], module, "#{Enum.join(parts, ".")}.#{fun}"}
      | walk(args, module, file)
    ]
  end

  defp walk({{:., meta, [:json, fun]}, _, args}, module, file),
    do: [{:call, file, meta[:line], module, ":json.#{fun}"} | walk(args, module, file)]

  defp walk({left, _meta, right}, module, file),
    do: walk(left, module, file) ++ walk(right, module, file)

  defp walk({left, right}, module, file),
    do: walk(left, module, file) ++ walk(right, module, file)

  defp walk(list, module, file) when is_list(list),
    do: Enum.flat_map(list, &walk(&1, module, file))

  defp walk(_leaf, _module, _file), do: []

  defp report(%{outside: [], unparsed: [], unused: []} = result) do
    IO.puts(
      "json edge OK: #{result.calls} JSON call(s) in #{result.files} files, every one at an allowed edge"
    )
  end

  defp report(result) do
    for {file, line, module, call} <- result.outside,
        do:
          IO.puts(
            "#{file}:#{line}: #{call} in #{inspect(module)}, which is no JSON edge (ci/json_edge.exs)"
          )

    for {file, reason} <- result.unparsed,
        do: IO.puts("#{file}: doesn't parse: #{inspect(reason)}")

    for module <- result.unused,
        do: IO.puts("allowlist: #{inspect(module)} calls no JSON module; remove its entry")

    System.halt(1)
  end

  defp self_test do
    dir =
      Path.join(System.tmp_dir!(), "json_edge_self_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(dir, "lib"))

    File.write!(Path.join(dir, "lib/edge.ex"), """
    defmodule Edge do
      def read(text), do: JSON.decode(text)
    end
    """)

    File.write!(Path.join(dir, "lib/inside.ex"), """
    defmodule Inside do
      defmodule Nested do
        def a(x), do: Jason.encode!(x)
      end

      def b(x), do: :json.encode(x)
      def c(x), do: {:ok, JSON.encode!(x)}
      # JSON. in a comment, and "JSON.decode" in a string, are not calls.
      def d, do: "JSON.decode"
    end
    """)

    result = check(dir, %{Edge => "planted edge", Gone => "planted stale entry"})
    File.rm_rf!(dir)

    caught = for {_file, _line, module, call} <- result.outside, do: {module, call}

    expected = [
      {Inside.Nested, "Jason.encode!"},
      {Inside, ":json.encode"},
      {Inside, "JSON.encode!"}
    ]

    if Enum.sort(caught) == Enum.sort(expected) and result.unused == [Gone] and
         result.unparsed == [] do
      IO.puts(
        "json_edge self-test OK (#{length(expected)} planted calls and 1 stale entry caught, the edge allowed)"
      )
    else
      IO.puts(
        "json_edge self-test FAILED: caught #{inspect(caught)}, unused #{inspect(result.unused)}"
      )

      System.halt(1)
    end
  end
end

JsonEdge.main(System.argv())
