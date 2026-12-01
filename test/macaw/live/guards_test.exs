defmodule Macaw.Live.GuardsTest do
  # The package's shape, checked from its sources: what it depends on, what it may
  # reference, what it never carries over from visualize, and that it is pure Elixir
  # (spec/00 §1, §3; spec/08).
  use ExUnit.Case, async: true

  @lib Path.wildcard("lib/**/*.ex")

  # The adopters and the packages beside or above macaw_live it may never depend on
  # (spec/00 §3).
  @forbidden_deps ~w(visualize metresis collpa macaw_frame macaw_edit)a

  # The Macaw namespaces lib/ may name: its own, the core's surfaces, state (a visitor's
  # overlay among it, macaw spec/13 §3), registry, pages and regions, and the libraries
  # under it, macaw_base among them. A component's or a source's package is never named
  # (spec/00 §1); the core's built-ins are components too.
  @allowed ~w(Macaw.Live Macaw.Surface Macaw.State Macaw.Overlay Macaw.Registry Macaw.Page Macaw.Region
              Macaw.Container Macaw.Component Macaw.Data Macaw.Layers Macaw.Base)

  # Every module a source file names, by alias or remote call: [Macaw.Data.Table, ...].
  defp modules(file) do
    {:ok, ast} = file |> File.read!() |> Code.string_to_quoted()

    {_, found} =
      Macro.prewalk(ast, MapSet.new(), fn
        {:__aliases__, _, parts} = node, acc when is_list(parts) ->
          if Enum.all?(parts, &is_atom/1),
            do: {node, MapSet.put(acc, Module.concat(parts))},
            else: {node, acc}

        {{:., _, [mod, _fun]}, _, _} = node, acc when is_atom(mod) ->
          {node, MapSet.put(acc, mod)}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp under?(mod, prefix) do
    name = inspect(mod)
    name == prefix or String.starts_with?(name, prefix <> ".")
  end

  # Every package the build reaches, its own and through its dependencies.
  defp reached do
    lock = File.read!("mix.lock")

    locked =
      for [_line, name] <- Regex.scan(~r/^  "([a-z0-9_]+)":/m, lock), do: String.to_atom(name)

    locked ++ Enum.map(Mix.Project.config()[:deps], &elem(&1, 0))
  end

  defp script(name) do
    System.cmd("elixir", [Path.join("ci", name)], stderr_to_stdout: true)
  end

  @tag verifies: ["spec/00-overview.md#live-overview-deps"]
  test "the dependency check finds no edge from macaw_live to an adopter or to macaw_frame; ci/json_edge.exs passes with an empty allowlist; ci/raises.exs finds no raise outside the bang twins" do
    assert Enum.filter(reached(), &(&1 in @forbidden_deps)) == []

    for file <- @lib, mod <- modules(file), name = inspect(mod) do
      refute name =~ ~r/\A(Visualize|Metresis|Collpa|Macaw\.Frame|Macaw\.Draw|Macaw\.Edit)\b/,
             "#{file} names #{name}"
    end

    json_edge = File.read!("ci/json_edge.exs")
    assert json_edge =~ "@allowlist %{}\n"
    assert {out, 0} = script("json_edge.exs")
    assert out =~ "json edge OK"

    assert {out, 0} = script("raises.exs")
    assert out =~ "OK" or out =~ "ok"
    {allowed, _binding} = Code.eval_file("ci/raises_allowlist.exs")
    assert Enum.all?(allowed, &(&1.class == :bang))
  end

  @tag verifies: ["spec/00-overview.md#live-overview-generic"]
  test "no module under lib/ names a module of a component or source package; the runtime's suite passes with only the test components of test/support and macaw's built-ins" do
    named =
      for file <- @lib,
          mod <- modules(file),
          name = inspect(mod),
          String.starts_with?(name, "Macaw."),
          not Enum.any?(@allowed, &under?(mod, &1)),
          do: {file, name}

    assert named == []

    # The core's built-in components are components: lib/ never names one.
    for file <- @lib, mod <- modules(file) do
      refute under?(mod, "Macaw.Builtin"), "#{file} names #{inspect(mod)}"
    end

    # The suite's only component packages are test/support's and macaw's built-ins: the
    # family it reaches is the core and the libraries under it (spec/00 §3).
    family = reached() |> Enum.filter(&(Atom.to_string(&1) =~ ~r/\Amacaw/)) |> Enum.uniq()

    assert Enum.sort(family) == [
             :macaw,
             :macaw_base,
             :macaw_component,
             :macaw_data,
             :macaw_format,
             :macaw_layers,
             :macaw_units
           ]
  end

  @tag verifies: ["spec/08-not-carried-over.md#live-carried-none"]
  test "no module of macaw_live is named after or calls a visualize board, feed, sync, interaction, sheets or tile proxy module; the runtime's suite runs with no visualize dependency" do
    names = ~w(Board Feed VirtualSource Interaction TileProxy Sheets Sync SyncGroup Snapshot)

    hits =
      for file <- @lib,
          mod <- modules(file),
          # An Erlang module (:math) has no Elixir parts to name a mechanism.
          String.starts_with?(Atom.to_string(mod), "Elixir."),
          part <- Module.split(mod),
          part in names or part == "Visualize",
          do: {file, mod}

    assert hits == []
    refute :visualize in reached()
  end

  test "pure Elixir: no native toolchain the library ships with, no NIF loaded, no native switch" do
    # lazy_html, a test-only reader of LiveView's renders, is the one precompiled native
    # package the build reaches, and it never ships with the library.
    lock = File.read!("mix.lock")

    for native <- ~w(rustler zigler nx exla) do
      refute lock =~ ~s("#{native}"), "mix.lock names #{native}"
    end

    shipped =
      for {name, _req, opts} <- Enum.filter(Mix.Project.config()[:deps], &(tuple_size(&1) == 3)),
          Keyword.get(opts, :only) in [nil],
          do: name

    refute :lazy_html in shipped

    for file <- @lib do
      source = File.read!(file)
      refute source =~ "load_nif", "#{file} loads a NIF"
      refute source =~ "@on_load", "#{file} has an on_load hook"
    end

    refute File.read!("mix.exs") =~ "NATIVE"
    refute File.read!(".gitlab-ci.yml") =~ ~r/zig|rustc|cargo/i
  end

  test "no file under lib/ uses try, catch or rescue" do
    for file <- @lib do
      {:ok, ast} = file |> File.read!() |> Code.string_to_quoted()

      {_, found} =
        Macro.prewalk(ast, [], fn
          {:try, _, _} = node, acc -> {node, [:try | acc]}
          {key, _} = node, acc when key in [:rescue, :catch] -> {node, [key | acc]}
          node, acc -> {node, acc}
        end)

      assert found == [], "#{file} uses try, catch or rescue"
    end
  end
end
