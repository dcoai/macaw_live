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

  # A fresh cached answer of the filled URL, else a fetch, its answer cached for the
  # upstream's freshness (spec/06 §1.5).
  defp serve(conn, config, upstream) do
    {cache, arg} = Macaw.Live.Proxy.Cache.cache(config.live)
    now = Macaw.Data.Clock.now(config.clock) |> DateTime.to_unix(:millisecond)

    {status, headers, body} =
      case cache.get(arg, upstream.url, now) do
        {:ok, %{type: type} = entry} when is_binary(type) ->
          if type in upstream.route.types,
            do: cached(config, upstream, entry, now),
            else: fetched(config, upstream, {cache, arg}, now)

        _miss ->
          fetched(config, upstream, {cache, arg}, now)
      end

    body = if upstream.method == "HEAD", do: "", else: body

    headers
    |> Enum.reduce(conn, fn {name, value}, conn -> put_resp_header(conn, name, value) end)
    |> send_resp(status, body)
    |> halt()
  end

  # A fresh entry answered as a 200 of its type, its max-age the seconds it has left.
  defp cached(config, upstream, entry, now) do
    left = div(entry.fresh_until - now, 1000)
    fetched = {:ok, %{status: 200, headers: [{"content-type", entry.type}], body: entry.body}}
    Proxy.answer(config, upstream.route, fetched, left)
  end

  defp fetched(config, upstream, {cache, arg}, now) do
    fetched = Proxy.fetch(config, upstream)

    fresh =
      case fetched do
        {:ok, %{headers: headers}} -> Proxy.freshness(headers)
        _other -> nil
      end

    {status, headers, body} = Proxy.answer(config, upstream.route, fetched, fresh)

    if status == 200 and is_integer(fresh) and fresh > 0 do
      {"content-type", type} = List.keyfind(headers, "content-type", 0)
      :ok = cache.put(arg, upstream.url, %{type: type, body: body}, now + fresh * 1000)
    end

    {status, headers, body}
  end
end
