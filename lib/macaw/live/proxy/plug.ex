defmodule Macaw.Live.Proxy.Plug do
  @moduledoc """
  The asset proxy's plug (spec/06 §1.1), which a host mounts once with its configuration
  built at boot:

      plug Macaw.Live.Proxy.Plug, Macaw.Live.Proxy.config!(live: MyApp.Macaw, origins: %{...})

  It answers `GET` and `HEAD` of `<at>/<component>/<route>/<digest>?<values>` as
  `Macaw.Live.Proxy.request/4` and `answer/4` decide, every step a status and never a
  raise; every request whose path isn't below `at` passes on untouched. The upstream
  request is built fresh, carrying none of the viewer's headers, and no redirect is
  followed. `HEAD` answers the headers without the body. Copied from visualize's
  `Visualize.TileProxy.Plug`.
  """

  @behaviour Plug

  import Plug.Conn

  alias Macaw.Live.Proxy

  @impl Plug
  @doc "A `%Macaw.Live.Proxy{}` as it is, or options for `Macaw.Live.Proxy.config!/1`."
  def init(%Proxy{} = config), do: config
  def init(opts), do: Proxy.config!(opts)

  @impl Plug
  @doc "Answers a request below `at`, halting; passes every other request on."
  def call(%Plug.Conn{} = conn, %Proxy{} = config) do
    case Proxy.request(config, conn.method, conn.path_info, conn.query_string) do
      :pass -> conn
      {:error, status} -> conn |> send_resp(status, "") |> halt()
      {:ok, upstream} -> serve(conn, config, upstream)
    end
  end

  defp serve(conn, config, upstream) do
    fetched = Proxy.fetch(config, upstream)

    fresh =
      case fetched do
        {:ok, %{headers: headers}} -> Proxy.freshness(headers)
        _other -> nil
      end

    {status, headers, body} = Proxy.answer(config, upstream.route, fetched, fresh)
    body = if upstream.method == "HEAD", do: "", else: body

    headers
    |> Enum.reduce(conn, fn {name, value}, conn -> put_resp_header(conn, name, value) end)
    |> send_resp(status, body)
    |> halt()
  end
end
