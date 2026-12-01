defmodule Macaw.Live.Assets.Plug do
  @moduledoc """
  The plug that serves every file the runtime and its components load from the page's own
  origin (spec/06 §2.2, §3), mounted once:

      plug Macaw.Live.Assets.Plug, live: MyApp.Macaw, registry: registry

  `GET /assets/<hex>.css` answers the stylesheet registered under that name
  (`Macaw.Live.Assets.put_stylesheet/2`) as `text/css` with `cache-control: public,
  max-age=31536000, immutable`, since its name is its content; a name not registered, or a
  path of another shape below `/assets`, is `404`. **The URL never carries content**: no
  route reflects CSS from a request, which would defeat `style-src 'self'` against an
  injected `<link>` (visualize D-297).

  **Static files** (spec/06 §3): at start it builds its index from the registry
  (`Macaw.Live.Assets.index/1`), each enabled component's declared `hooks:` and `assets:`,
  each read once and digested, and answers `GET /macaw/static/<app>/<path>` with the file,
  the type its extension names and an immutable cache, its URL's `v=` its digest
  (`Macaw.Live.Assets.url/2`). A path not in the index is `404`, so nothing outside a
  declaration is reachable: a file no component declares, a disabled package's file and a
  traversal alike.

  **It also serves the runtime's modules,** each read or generated once at start: the live
  module at `/macaw_live/live.js`, the generated hooks module at `/macaw/hooks.js`
  (`Macaw.Live.Hooks.module/1` of the registry), macaw_component's client module at
  `/macaw_component/client.js` and its drawn-state sheet at `/macaw_component/drawn.css`.
  Their URLs carry no version, so they are answered `cache-control: no-cache`: a browser
  revalidates them, and a deploy that changes them is seen at once.

  Every other request passes on untouched, so a host mounts it after its own static files.
  Copied from visualize's `Visualize.Sheets.Plug`.
  """

  @behaviour Plug

  import Plug.Conn

  alias Macaw.Base.Fault

  @immutable "public, max-age=31536000, immutable"

  @impl Plug
  @doc "Reads the options with `options!/1`: a bad option is the host's boot failing."
  def init(opts), do: options!(opts)

  @doc """
  The plug's options read (spec/06 §2.2): `live:`, the supervisor's name, and `registry:`,
  the host's `Macaw.Registry`, both required, with the registry's static files indexed
  and the runtime's modules read. `{:ok, options}`, or every fault at once:
  `{[key], :required}`, `{[:live], {:type, :atom}}`, `{[:registry], {:type, :registry}}`,
  `{[key], :unknown_key}`, and `{[], {:type, :keyword}}` for options that aren't a keyword
  list; then `Macaw.Live.Assets.index/1`'s, `Macaw.Live.Hooks.module/1`'s, and `{[:files,
  url], {:unreadable, path}}` for a runtime module its package doesn't hold.
  """
  @spec options(term()) :: {:ok, map()} | {:error, [Fault.t(), ...]}
  def options(opts) do
    if is_list(opts) and Keyword.keyword?(opts) do
      faults =
        for({key, _value} <- opts, key not in [:live, :registry], do: {[key], :unknown_key}) ++
          live(Keyword.fetch(opts, :live)) ++ registry(Keyword.fetch(opts, :registry))

      case Fault.sort(faults) do
        [] -> served(opts[:live], opts[:registry])
        faults -> {:error, faults}
      end
    else
      {:error, [{[], {:type, :keyword}}]}
    end
  end

  @doc "`options/1`, raising its faults as an `ArgumentError` for a host at boot."
  @spec options!(term()) :: map()
  def options!(opts) do
    case options(opts) do
      {:ok, options} ->
        options

      {:error, faults} ->
        raise ArgumentError,
              "Macaw.Live.Assets.Plug: " <>
                Enum.map_join(faults, "; ", fn fault ->
                  Fault.format(fault, root: "options", words: &Macaw.Layers.Words.words/1)
                end)
    end
  end

  # The files it serves, read once: the index and the runtime's modules, by path.
  defp served(live, registry) do
    {index, i} = ok(Macaw.Live.Assets.index(registry), %{})
    {hooks, h} = ok(Macaw.Live.Hooks.module(registry), "")

    {modules, m} =
      Enum.reduce(runtime(), {%{}, []}, fn {url, app, path, type}, {modules, faults} ->
        case File.read(Path.join(Application.app_dir(app), path)) do
          {:ok, bytes} -> {Map.put(modules, url, {type, bytes}), faults}
          {:error, _reason} -> {modules, faults ++ [{[:files, url], {:unreadable, path}}]}
        end
      end)

    case i ++ h ++ m do
      [] ->
        {:ok,
         %{
           live: live,
           index: index,
           modules: Map.put(modules, Macaw.Live.Hooks.url(), {"text/javascript", hooks})
         }}

      faults ->
        {:error, faults}
    end
  end

  defp ok({:ok, value}, _empty), do: {value, []}
  defp ok({:error, faults}, empty), do: {empty, faults}

  defp runtime do
    [
      {Macaw.Live.Hooks.live_url(), :macaw_live, Macaw.Live.Hooks.live_path(), "text/javascript"},
      {Macaw.Component.Client.module_url(), :macaw_component,
       Macaw.Component.Client.module_path(), "text/javascript"},
      {Macaw.Component.Drawn.stylesheet_url(), :macaw_component,
       Macaw.Component.Drawn.stylesheet_path(), "text/css"}
    ]
  end

  defp live({:ok, live}) when is_atom(live) and live not in [nil, true, false], do: []
  defp live({:ok, _other}), do: [{[:live], {:type, :atom}}]
  defp live(:error), do: [{[:live], :required}]

  defp registry({:ok, %Macaw.Registry{}}), do: []
  defp registry({:ok, _other}), do: [{[:registry], {:type, :registry}}]
  defp registry(:error), do: [{[:registry], :required}]

  @impl Plug
  @doc "Answers what is the runtime's, halting; passes every other request on."
  def call(%Plug.Conn{method: "GET", path_info: ["assets" | rest]} = conn, options),
    do: sheet(conn, rest, options.live)

  def call(%Plug.Conn{method: "GET", path_info: ["macaw", "static", app | path]} = conn, options),
    do: static(conn, Map.get(options.index, {app, Enum.join(path, "/")}))

  def call(%Plug.Conn{method: "GET", path_info: ["macaw", "static" | _]} = conn, _options),
    do: not_found(conn)

  def call(%Plug.Conn{method: "GET", request_path: request_path} = conn, options) do
    case Map.fetch(options.modules, request_path) do
      {:ok, {type, bytes}} -> answer(conn, type, "no-cache", bytes)
      :error -> conn
    end
  end

  def call(conn, _options), do: conn

  defp static(conn, %{type: type, bytes: bytes}), do: answer(conn, type, @immutable, bytes)
  defp static(conn, nil), do: not_found(conn)

  defp answer(conn, type, cache, bytes) do
    conn
    |> put_resp_content_type(type, nil)
    |> put_resp_header("cache-control", cache)
    |> put_resp_header("x-content-type-options", "nosniff")
    |> send_resp(200, bytes)
    |> halt()
  end

  defp sheet(conn, [file], live) do
    with [_, hex] <- Regex.run(~r/\A([0-9a-f]{64})\.css\z/, file),
         {:ok, css} <- Macaw.Live.Assets.stylesheet(live, hex) do
      conn
      |> put_resp_content_type("text/css")
      |> put_resp_header("cache-control", @immutable)
      |> send_resp(200, css)
      |> halt()
    else
      _missing -> not_found(conn)
    end
  end

  defp sheet(conn, _other, _live), do: not_found(conn)

  defp not_found(conn), do: conn |> send_resp(404, "") |> halt()
end
