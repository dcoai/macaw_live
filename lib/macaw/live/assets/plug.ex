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
  injected `<link>` (visualize D-297). Every other request passes on untouched, so a host
  mounts it after its own static files. Copied from visualize's `Visualize.Sheets.Plug`.
  """

  @behaviour Plug

  import Plug.Conn

  alias Macaw.Layers.Fault

  @immutable "public, max-age=31536000, immutable"

  @impl Plug
  @doc "Reads the options with `options!/1`: a bad option is the host's boot failing."
  def init(opts), do: options!(opts)

  @doc """
  The plug's options read (spec/06 §2.2): `live:`, the supervisor's name, and `registry:`,
  the host's `Macaw.Registry`, both required. `{:ok, options}`, or every fault at once:
  `{[key], :required}`, `{[:live], {:type, :atom}}`, `{[:registry], {:type, :registry}}`,
  `{[key], :unknown_key}`, and `{[], {:type, :keyword}}` for options that aren't a keyword
  list.
  """
  @spec options(term()) :: {:ok, map()} | {:error, [Fault.t(), ...]}
  def options(opts) do
    if is_list(opts) and Keyword.keyword?(opts) do
      faults =
        for({key, _value} <- opts, key not in [:live, :registry], do: {[key], :unknown_key}) ++
          live(Keyword.fetch(opts, :live)) ++ registry(Keyword.fetch(opts, :registry))

      case Fault.sort(faults) do
        [] -> {:ok, %{live: opts[:live], registry: opts[:registry]}}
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
                Enum.map_join(faults, "; ", &Fault.format(&1, root: "options"))
    end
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

  def call(conn, _options), do: conn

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
