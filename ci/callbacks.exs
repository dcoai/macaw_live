# Refuses a bare `function_exported?/3` in lib/ (macaw_layers spec/01 §9; copied from
# macaw_layers for macaw_live, dco-tek/macaw/macaw_live#7): it answers false for a module not loaded yet, which skips an optional
# callback silently. Ask `Callback.exported?/3` instead, macaw_base's since the package
# split (dco-tek/macaw/macaw#478 step 3, macaw_live#141).
#
#   elixir ci/callbacks.exs [DIR]

dir = List.first(System.argv(), "lib")
# macaw_live has no module of its own allowed one: it asks macaw_base's Callback.
allowed = nil

found =
  for file <- Path.wildcard(Path.join(dir, "**/*.ex")),
      file != allowed,
      {line, n} <- file |> File.read!() |> String.split("\n") |> Enum.with_index(1),
      String.contains?(line, "function_exported?("),
      do: "#{file}:#{n}: #{String.trim(line)}"

case found do
  [] ->
    IO.puts("callbacks OK — no bare function_exported? in #{dir}")

  _ ->
    IO.puts(
      :stderr,
      "a bare function_exported? skips an optional callback of a module not loaded yet; use Macaw.Base.Callback.exported?/3:"
    )

    Enum.each(found, &IO.puts(:stderr, "  " <> &1))
    System.halt(1)
end
