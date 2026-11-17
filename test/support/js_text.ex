defmodule Macaw.Live.Test.JsText do
  @moduledoc false
  # The client's JavaScript read as text (spec/05 §1's gap): no Node runs here or in CI, so
  # the tests read the modules the runtime serves, as macaw_component's tests read its
  # client module, until the example app's browser CI drives them.

  @doc false
  # The live module's source, as macaw_live's application directory holds it.
  def live, do: File.read!(Application.app_dir(:macaw_live, Macaw.Live.Hooks.live_path()))

  @doc false
  # macaw_component's client module's source.
  def client,
    do: File.read!(Application.app_dir(:macaw_component, Macaw.Component.Client.module_path()))

  @doc false
  # The source without its comments, so a check reads code alone.
  def code(source),
    do: source |> String.replace(~r{/\*.*?\*/}s, "") |> String.replace(~r{^\s*//.*$}m, "")

  @doc false
  # Each `import … from "url"`: `{names, url}`, the names as written between the braces or
  # the default's name.
  def imports(source) do
    for [_, what, url] <- Regex.scan(~r/^import\s+(.+?)\s+from\s+"([^"]+)";/m, code(source)) do
      names =
        case Regex.run(~r/^\{(.*)\}$/, String.trim(what)) do
          [_, inner] -> inner |> String.split(",") |> Enum.map(&String.trim/1)
          nil -> [String.trim(what)]
        end

      {names, url}
    end
  end

  @doc false
  # The names a module exports: `export const|function NAME`, and `export { … }`.
  def exports(source) do
    code = code(source)

    declared =
      for [_, name] <- Regex.scan(~r/^export\s+(?:const|function)\s+(\w+)/m, code), do: name

    listed =
      for [_, inner] <- Regex.scan(~r/^export\s+\{([^}]*)\}/m, code),
          name <- String.split(inner, ","),
          do: String.trim(name)

    declared ++ listed
  end

  @doc false
  # The statements the module runs at load, at its top level: each call at column 0,
  # `name(…);`, in order.
  def top_calls(source),
    do: for([_, name] <- Regex.scan(~r/^(\w+)\([^)]*\);\s*$/m, code(source)), do: name)
end
