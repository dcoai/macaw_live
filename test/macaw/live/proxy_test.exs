defmodule Macaw.Live.ProxyTest do
  # The asset proxy (spec/06 §1.1-§1.4): its configuration, its routes registered at mount,
  # the steps of a request and the checked answer. Every fetch goes to a fetcher of the
  # test's own, so nothing here reaches the network.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Macaw.Live.Test.Host

  alias Macaw.Live.{Assets, Proxy}
  alias Macaw.Live.Test.Total

  doctest Macaw.Live.Proxy

  setup :start_live

  @types ["image/png", "image/webp"]

  defp route(url), do: %{name: "tiles", url: url, types: @types}
  defp osm, do: route("https://tiles.example/{z}/{x}/{y}.png")

  defp digest(route) do
    {:ok, digest} = Macaw.Component.Proxy.digest(route)
    digest
  end

  defp config(live, opts \\ []) do
    Proxy.config!(
      Keyword.merge(
        [
          live: live,
          origins: %{
            "https://tiles.example" => [headers: [{"Authorization", "Bearer host"}]],
            "https://alt.example" => [],
            "https://a.tiles.example" => []
          },
          max_bytes: 16,
          fetcher: {Macaw.Live.Test.Fetcher, self()}
        ],
        opts
      )
    )
  end

  defp call(config, method, path, headers \\ []) do
    conn =
      Enum.reduce(headers, Plug.Test.conn(method, path), fn {k, v}, c ->
        Plug.Conn.put_req_header(c, k, v)
      end)

    Proxy.Plug.call(conn, Proxy.Plug.init(config))
  end

  defp path(route, query), do: "/macaw/proxy/test.mapped/tiles/#{digest(route)}?#{query}"

  # live-assets-proxy-config-rule
  @tag verifies: ["spec/06-assets.md#live-assets-proxy-config-rule"]
  test "config/1 builds the enabled origins lower-cased, and refuses a non-origin, a wildcard, an http origin, a bad header, a bad bound and an unknown option, every fault at once; config!/1 raises them; with no origins every request is refused",
       context do
    proxy_config(context)
  end

  defp proxy_config(context) do
    {:ok, proxy} =
      Proxy.config(
        live: context.live,
        origins: %{
          "HTTPS://Tiles.Example:443" => [headers: [{"Authorization", "Bearer x"}]],
          "https://img.example:8443/" => []
        },
        fetcher: {Macaw.Live.Test.Fetcher, self()}
      )

    assert proxy.origins == %{
             "https://tiles.example" => %{headers: [{"authorization", "Bearer x"}]},
             "https://img.example:8443" => %{headers: []}
           }

    assert {proxy.at, proxy.max_bytes, proxy.timeout} == {"/macaw/proxy", 1_048_576, 10_000}

    # Closed by default; the default fetcher is OTP's httpc.
    {:ok, closed} = Proxy.config(live: context.live)
    assert closed.origins == %{}
    assert closed.fetcher == {Macaw.Live.Proxy.Fetcher.Httpc, []}

    {:error, faults} =
      Total.assert_total(&Proxy.config/1, [
        [
          live: "x",
          origins: %{
            "https://a.example/tiles" => [],
            "https://a.example?k=v" => [],
            "https://user@a.example" => [],
            "http://a.example" => [],
            "ftp://a.example" => [],
            "https://*.a.example" => [],
            "https://{s}.a.example" => [],
            "a.example" => [],
            :atom => [],
            "https://ok.example" => [headers: [{"a", 1}, {"b", "c"}, :x], other: 1],
            "https://kw.example" => :nope
          },
          at: "relative",
          max_bytes: 0,
          timeout: -1,
          fetcher: {String, nil},
          nope: 1
        ]
      ])

    expected = [
      {[:live], {:type, :atom}},
      {[:origins, "https://a.example/tiles"], :origin},
      {[:origins, "https://a.example?k=v"], :origin},
      {[:origins, "https://user@a.example"], :origin},
      {[:origins, "http://a.example"], :origin},
      {[:origins, "ftp://a.example"], :origin},
      {[:origins, "https://*.a.example"], :origin},
      {[:origins, "https://{s}.a.example"], :origin},
      {[:origins, "a.example"], :origin},
      {[:origins, :atom], :origin},
      {[:origins, "https://ok.example", :other], :unknown_key},
      {[:origins, "https://ok.example", :headers, 0], {:type, :header}},
      {[:origins, "https://ok.example", :headers, 2], {:type, :header}},
      {[:origins, "https://kw.example"], {:type, :keyword}},
      {[:at], {:type, :path}},
      {[:max_bytes], {:type, :pos_integer}},
      {[:timeout], {:type, :pos_integer}},
      {[:fetcher], {:type, :fetcher}},
      {[:nope], :unknown_key}
    ]

    assert Enum.sort(faults) == Enum.sort(expected)
    assert Proxy.config(:nope) == {:error, [{[], {:type, :keyword}}]}
    assert Proxy.config([]) == {:error, [{[:live], :required}]}
    assert Proxy.config(live: :l, origins: []) == {:error, [{[:origins], {:type, :map}}]}

    error = assert_raise ArgumentError, fn -> Proxy.config!(live: :l, max_bytes: 0) end
    assert error.message =~ "max_bytes"
    assert_raise ArgumentError, fn -> Proxy.Plug.init(live: :l, nope: 1) end

    # With no origins every request is refused, a registered route included, and nothing
    # is fetched.
    {:ok, _digest} = Assets.put_route(context.live, "test.mapped", osm())
    closed = Proxy.config!(live: context.live, fetcher: {Macaw.Live.Test.Fetcher, self()})

    for query <- ["x=1&y=ok&z=2", "x=0&y=0&z=0"] do
      conn = call(closed, :get, path(osm(), query))
      assert conn.halted and conn.status == 403
    end

    refute_received {:fetched, _url, _headers, _opts}
    assert call(config(context.live), :get, path(osm(), "x=1&y=ok&z=2")).status == 200
  end

  # live-assets-proxy-routes-rule
  @tag verifies: ["spec/06-assets.md#live-assets-proxy-routes-rule"]
  test "a mounted cell's routes are registered before its first render, under their component, name and digest; two placements declaring one route name with different templates get two routes; a request for a route never registered is refused; the store drops its oldest past its limit and a later mount registers the route again",
       context do
    routes(context)
  end

  defp routes(context) do
    # Before the socket and after it, each cell found its route as it rendered.
    html = static(context, [{:mapped, []}])
    assert length(Regex.scan(~r/data-held="yes"/, html)) == 4
    refute html =~ ~s(data-held="no")
    {:ok, _view, html} = visit(context, [{:mapped, []}])
    assert length(Regex.scan(~r/data-held="yes"/, html)) == 4

    # Its path is Proxy.path/3's, under the component, the name and the digest.
    {:ok, src} =
      Macaw.Component.Proxy.path("test.mapped", osm(), %{"x" => "1", "y" => "1", "z" => "1"})

    assert html =~ ~s(src="#{String.replace(src, "&", "&amp;")}")

    # Two placements, one name, two templates: two routes, two digests.
    alt = route("https://alt.example/{z}/{x}/{y}.png")
    refute digest(alt) == digest(osm())
    assert Assets.route(context.live, "test.mapped", "tiles", digest(osm())) == {:ok, osm()}
    assert Assets.route(context.live, "test.mapped", "tiles", digest(alt)) == {:ok, alt}

    proxy = config(context.live)
    assert call(proxy, :get, path(osm(), "x=1&y=ok&z=2")).status == 200
    assert_received {:fetched, "https://tiles.example/2/1/ok.png", _headers, _opts}
    assert call(proxy, :get, path(alt, "x=1&y=ok&z=2")).status == 200
    assert_received {:fetched, "https://alt.example/2/1/ok.png", _headers, _opts}

    # A route never registered is refused, whatever its template: a request can't create one.
    never = route("https://tiles.example/{z}/{x}/{y}.webp")

    for p <- [
          path(never, "x=1&y=ok&z=2"),
          "/macaw/proxy/test.other/tiles/#{digest(osm())}?x=1&y=ok&z=2",
          "/macaw/proxy/test.mapped/other/#{digest(osm())}?x=1&y=ok&z=2"
        ] do
      conn = call(proxy, :get, p)
      assert conn.halted and conn.status == 404, p
    end

    refute_received {:fetched, _url, _headers, _opts}

    # Faults of registering are values.
    assert Assets.put_route(context.live, 3, osm()) ==
             {:error, [{[:component], {:type, :string}}]}

    assert {:error, [{[:route, :url], :not_https}]} =
             Assets.put_route(context.live, "c", route("http://a.example/{z}"))

    assert {:error, [{[:route], {:not_a_map, :x}}]} = Assets.put_route(context.live, "c", :x)

    assert Total.assert_total(&Assets.put_route/3, [:nope, "c", osm()]) ==
             {:error, [{[:live], {:not_running, :nope}}]}

    assert Assets.route(:nope, "test.mapped", "tiles", digest(osm())) == :error

    # A store of six entries: the mount's layout, theme and four routes, pushed out by six
    # sheets, so its route is refused, and registered again by the next mount.
    small = :"Elixir.Macaw.Live.ProxyTest.S#{System.unique_integer([:positive])}"

    start_supervised!(
      {Macaw.Live.Supervisor, name: small, assets: {Assets.Store.Memory, limit: 6}},
      id: small
    )

    small_context = %{context | live: small}
    {:ok, _view, _html} = visit(small_context, [{:mapped, []}])
    small_proxy = config(small)
    assert call(small_proxy, :get, path(osm(), "x=1&y=ok&z=2")).status == 200

    for i <- 1..6, do: {:ok, _} = Assets.put_stylesheet(small, ".mw-push-#{i}{opacity:1}")

    assert call(small_proxy, :get, path(osm(), "x=1&y=ok&z=2")).status == 404
    {:ok, _view, _html} = visit(small_context, [{:mapped, []}])
    assert call(small_proxy, :get, path(osm(), "x=1&y=ok&z=2")).status == 200
  end

  # live-assets-proxy-request-rule
  @tag verifies: ["spec/06-assets.md#live-assets-proxy-request-rule"]
  test "over generated paths, methods and queries the plug answers a status and never raises; a declared route filled with good values on an enabled origin is fetched, a wrong method, a bad path, an unknown route, wrong or extra placeholders and a value too long are refused with their statuses; a value cannot change the filled url's origin or add a segment; no header of the viewer's reaches the fetcher and the origin's configured headers do",
       context do
    requests(context)
  end

  defp requests(context) do
    sub = route("https://{s}.tiles.example/{z}/{x}/{y}.png")
    evil = route("https://evil.example/{z}/{x}/{y}.png")
    for r <- [osm(), sub, evil], do: {:ok, _} = Assets.put_route(context.live, "test.mapped", r)
    proxy = config(context.live)

    # Generated requests: a status below `at`, untouched elsewhere, never a raise.
    segment =
      one_of([
        member_of(["macaw", "proxy", "test.mapped", "tiles", digest(osm()), "", ".."]),
        string(:printable, max_length: 12)
      ])

    query =
      one_of([
        member_of([
          "x=1&y=ok&z=2",
          "x=1&y=ok",
          "x=%zz&y=1&z=2",
          "x=1&x=2&y=1&z=2",
          "",
          "&&=",
          "y"
        ]),
        string(:printable, max_length: 40)
      ])

    method = member_of(~w(GET HEAD POST PUT DELETE OPTIONS PATCH))

    check all(
            prefix <- member_of([["macaw", "proxy"], ["macaw"], []]),
            rest <- list_of(segment, max_length: 5),
            query <- query,
            method <- method,
            max_runs: 300
          ) do
      conn = %{
        Plug.Test.conn(:get, "/")
        | method: method,
          path_info: prefix ++ rest,
          query_string: query
      }

      {:value, conn} = Total.answer(&Proxy.Plug.call/2, [conn, proxy])

      if match?(["macaw", "proxy" | _], prefix ++ rest) do
        assert conn.halted and conn.status in [200, 400, 403, 404, 405, 502]
      else
        refute conn.halted
      end
    end

    flush()

    # A declared route, good values, an enabled origin: fetched.
    good = path(osm(), "x=1&y=ok&z=2")
    assert call(proxy, :get, good).status == 200
    assert_received {:fetched, "https://tiles.example/2/1/ok.png", _headers, opts}
    assert opts == [max_bytes: 16, timeout: 10_000]

    # Each refusal, with its status, fetching nothing.
    long = String.duplicate("a", 257)

    for {method, p, status} <- [
          {:post, good, 405},
          {:put, good, 405},
          {:delete, good, 405},
          {:get, "/macaw/proxy/test.mapped/tiles", 404},
          {:get, "/macaw/proxy/test.mapped/tiles/#{digest(osm())}/x?x=1&y=ok&z=2", 404},
          {:get, "/macaw/proxy", 404},
          {:get, "/macaw/proxy/test.mapped/tiles/0000000000000000?x=1&y=ok&z=2", 404},
          {:get, path(osm(), "x=1&y=ok"), 400},
          {:get, path(osm(), "x=1&y=ok&z=2&w=3"), 400},
          {:get, path(osm(), "x=1&x=2&y=ok&z=2"), 400},
          {:get, path(osm(), "x=&y=ok&z=2"), 400},
          {:get, path(osm(), "x=#{long}&y=ok&z=2"), 400},
          {:get, path(osm(), "x=%zz&y=ok&z=2"), 400},
          {:get, path(osm(), "x&y=ok&z=2"), 400},
          {:get, path(evil, "x=1&y=ok&z=2"), 403},
          {:get, path(sub, "s=b&x=1&y=ok&z=2"), 403},
          {:get, path(sub, "s=evil.example%2Fx&x=1&y=ok&z=2"), 403},
          {:get, path(sub, "s=x%40evil.example&x=1&y=ok&z=2"), 403}
        ] do
      conn = call(proxy, method, p)
      assert conn.halted and conn.status == status, "#{method} #{p}"
      assert conn.resp_body == ""
    end

    refute_received {:fetched, _url, _headers, _opts}

    # A value of 256 bytes is accepted; a placeholder host filled with an enabled one is.
    assert call(proxy, :get, path(osm(), "x=#{String.duplicate("a", 256)}&y=ok&z=2")).status ==
             200

    assert_received {:fetched, _url, _headers, _opts}
    assert call(proxy, :get, path(sub, "s=a&x=1&y=ok&z=2")).status == 200
    assert_received {:fetched, "https://a.tiles.example/2/1/ok.png", _headers, _opts}

    # A value can't change the origin or add a segment: each is one encoded segment.
    for x <- ["../../evil", "a/b", "a?b=c", "a@evil.example", "a#b", "%2F"] do
      encoded = URI.encode_www_form(x)
      call(proxy, :get, path(osm(), "x=#{encoded}&y=ok&z=2"))
      assert_received {:fetched, url, _headers, _opts}
      assert Proxy.origin(url) == "https://tiles.example", x
      assert length(String.split(URI.parse(url).path, "/")) == 4, url
      refute url =~ "?" or url =~ "#", url
    end

    # The viewer's headers never reach the fetcher; the origin's configured ones do.
    viewer = [
      {"cookie", "session=viewer"},
      {"authorization", "Bearer viewer"},
      {"x-forwarded-for", "10.0.0.1"},
      {"x-forwarded-host", "page.example"},
      {"referer", "https://page.example/secret"},
      {"user-agent", "Viewer/1.0"},
      {"accept-language", "fr"}
    ]

    call(proxy, :get, good, viewer)
    assert_received {:fetched, _url, headers, _opts}
    assert headers == [{"user-agent", "macaw-live-proxy"}, {"authorization", "Bearer host"}]

    call(proxy, :get, path(sub, "s=a&x=1&y=ok&z=2"), viewer)
    assert_received {:fetched, _url, headers, _opts}
    assert headers == [{"user-agent", "macaw-live-proxy"}]

    # Every other path passes on, whatever its method.
    for {method, p} <- [
          {:get, "/elsewhere"},
          {:post, "/macaw/other"},
          {:get, "/macaw/proxyx/a/b/c"}
        ] do
      refute call(proxy, method, p).halted
    end
  end

  # live-assets-proxy-answer-rule
  @tag verifies: ["spec/06-assets.md#live-assets-proxy-answer-rule"]
  test "a declared type within the cap is answered 200 with its type, nosniff, a sandboxing policy and the freshness left; another type, a body over the cap, a non-200, a redirect and a timeout are 502 with no body; no upstream set-cookie or other header is passed",
       context do
    answers(context)
  end

  defp answers(context) do
    {:ok, _} = Assets.put_route(context.live, "test.mapped", osm())
    proxy = config(context.live, clock: {Macaw.Data.Clock.Manual, context.clock})
    tile = fn y, method -> call(proxy, method, path(osm(), "x=1&y=#{y}&z=2")) end
    header = &Plug.Conn.get_resp_header/2

    for {y, type, body, cache} <- [
          {"ok", "image/png", "PNG", "no-store"},
          {"webp", "image/webp", "WEBP", "no-store"},
          {"full", "image/png", String.duplicate("x", 16), "no-store"},
          {"fresh", "image/png", "PNG", "public, max-age=60"}
        ] do
      conn = tile.(y, :get)
      assert conn.status == 200 and conn.resp_body == body, y
      assert header.(conn, "content-type") == [type]
      assert header.(conn, "x-content-type-options") == ["nosniff"]
      assert header.(conn, "content-security-policy") == ["default-src 'none'; sandbox"]
      assert header.(conn, "cache-control") == [cache]
    end

    # HEAD: the headers, no body.
    conn = tile.("fresh", :head)
    assert conn.status == 200 and conn.resp_body == ""
    assert header.(conn, "content-type") == ["image/png"]
    assert header.(conn, "cache-control") == ["public, max-age=60"]

    # Anything else is 502 with an empty body and none of the checked headers.
    for y <- ~w(svg html untyped big over gone moved slow down) do
      conn = tile.(y, :get)
      assert conn.halted and conn.status == 502 and conn.resp_body == "", y
      assert header.(conn, "content-type") == []
      assert header.(conn, "location") == []
    end

    # No upstream header passes but the checked type: set-cookie above all.
    conn = tile.("cookie", :get)
    assert conn.status == 200

    assert Enum.sort(Enum.map(conn.resp_headers, &elem(&1, 0))) ==
             Enum.sort(
               ~w(content-type cache-control x-content-type-options content-security-policy)
             )

    assert header.(conn, "cache-control") == ["public, max-age=30"]

    # The answer and the freshness as values.
    assert Proxy.answer(proxy, osm(), {:error, :timeout}) == {502, [], ""}
    assert Proxy.answer(proxy, osm(), :nonsense) == {502, [], ""}

    for {headers, fresh} <- [
          {[{"cache-control", "max-age=60"}], 60},
          {[{"Cache-Control", "public, s-maxage=10, max-age=60"}], 10},
          {[{"cache-control", "no-store, max-age=60"}], nil},
          {[{"cache-control", "no-cache"}], nil},
          {[{"cache-control", "max-age=abc"}], nil},
          {[
             {"expires", "Sun, 06 Nov 1994 08:50:37 GMT"},
             {"date", "Sun, 06 Nov 1994 08:49:37 GMT"}
           ], 60},
          {[{"expires", "0"}, {"date", "Sun, 06 Nov 1994 08:49:37 GMT"}], nil},
          {[], nil},
          {:nope, nil}
        ],
        do: assert(Proxy.freshness(headers) == fresh, inspect(headers))
  end

  # live-assets-proxy-cache-rule
  @tag verifies: ["spec/06-assets.md#live-assets-proxy-cache-rule"]
  test "a response with max-age is answered from the cache until it expires and fetched after, on the manual clock; no-store, private, no-cache and no freshness are never stored; the memory cache drops its least recently used entry past its entry and byte bounds",
       context do
    cache(context)
  end

  defp cache(context) do
    alias Macaw.Data.Clock.Manual
    alias Macaw.Live.Proxy.Cache.Memory

    {:ok, _} = Assets.put_route(context.live, "test.mapped", osm())
    proxy = config(context.live, clock: {Manual, context.clock})
    tile = fn y -> call(proxy, :get, path(osm(), "x=1&y=#{y}&z=2")) end
    cache_control = &Plug.Conn.get_resp_header(&1, "cache-control")

    # max-age=60: fetched once, then answered from the cache with the seconds it has left,
    # and fetched again once it has expired.
    assert cache_control.(tile.("fresh")) == ["public, max-age=60"]
    assert_received {:fetched, _url, _headers, _opts}

    conn = tile.("fresh")
    assert conn.status == 200 and conn.resp_body == "PNG"
    assert cache_control.(conn) == ["public, max-age=60"]
    assert Plug.Conn.get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    refute_received {:fetched, _url, _headers, _opts}

    Manual.advance(context.clock, 45_000)
    assert cache_control.(tile.("fresh")) == ["public, max-age=15"]
    refute_received {:fetched, _url, _headers, _opts}

    Manual.advance(context.clock, 15_000)
    assert cache_control.(tile.("fresh")) == ["public, max-age=60"]
    assert_received {:fetched, _url, _headers, _opts}

    # Expires less Date: twenty seconds.
    assert cache_control.(tile.("expires")) == ["public, max-age=20"]
    assert_received {:fetched, _url, _headers, _opts}
    tile.("expires")
    refute_received {:fetched, _url, _headers, _opts}

    # Never stored: no-store, private, no-cache and no freshness, each fetched every time.
    for y <- ~w(nostore private nocache ok) do
      for _twice <- 1..2 do
        assert cache_control.(tile.(y)) == ["no-store"], y
        assert_received {:fetched, _url, _headers, _opts}
      end
    end

    # A refusal is never cached either.
    for _twice <- 1..2 do
      assert tile.("gone").status == 502
      assert_received {:fetched, _url, _headers, _opts}
    end

    # The memory cache: least recently used dropped past two entries, and past 10 bytes.
    name = :"Elixir.Macaw.Live.ProxyTest.C#{System.unique_integer([:positive])}"
    start_supervised!({Memory, name: name, entries: 2, bytes: 10}, id: name)
    arg = [name: name]
    entry = fn body -> %{type: "image/png", body: body} end

    :ok = Memory.put(arg, "a", entry.("1"), 1_000)
    :ok = Memory.put(arg, "b", entry.("2"), 1_000)
    assert {:ok, %{body: "1", fresh_until: 1_000}} = Memory.get(arg, "a", 0)
    :ok = Memory.put(arg, "c", entry.("3"), 1_000)
    assert Memory.get(arg, "b", 0) == :miss
    assert {:ok, _} = Memory.get(arg, "a", 0)
    assert {:ok, _} = Memory.get(arg, "c", 0)

    :ok = Memory.put(arg, "d", entry.("123456"), 1_000)
    :ok = Memory.put(arg, "e", entry.("789"), 1_000)
    # c (1 byte) went for the entry bound; d and e are 9 bytes; a was dropped first.
    assert Memory.get(arg, "a", 0) == :miss
    :ok = Memory.put(arg, "f", entry.("xy"), 1_000)
    assert Memory.get(arg, "d", 0) == :miss
    assert {:ok, %{body: "xy"}} = Memory.get(arg, "f", 0)

    # A body over the byte bound is never held; a stale entry is a miss.
    :ok = Memory.put(arg, "g", entry.(String.duplicate("z", 11)), 1_000)
    assert Memory.get(arg, "g", 0) == :miss
    assert Memory.get(arg, "f", 1_000) == :miss

    assert Memory.start_link(entries: 0, bytes: :x) ==
             {:error,
              [
                {[:name], :required},
                {[:entries], {:type, :pos_integer}},
                {[:bytes], {:type, :pos_integer}}
              ]}

    # The supervisor's default cache is this one, owned by the supervisor.
    assert {Memory, arg} = Macaw.Live.Proxy.Cache.cache(context.live)
    assert {arg[:entries], arg[:bytes]} == {10_000, 268_435_456}
    owner = arg[:name]

    assert owner == Macaw.Live.Supervisor.child(context.live, :proxy_cache)
    assert :ets.info(owner, :owner) == Process.whereis(owner)
  end

  # live-assets-proxy-fetcher-rule
  # The fetcher's I/O is its transport's (`Macaw.Live.Proxy.Fetcher.Httpc.Transport`): this
  # test gives it one of its own, so everything the fetcher decides is checked and no socket
  # opens. A real handshake on localhost made the test depend on the machine's load: its
  # first fetch outlasted its 5 s timeout under the stress run (macaw_live#49). The real
  # stack is the opt-in `:tls` test below.
  @tag verifies: ["spec/06-assets.md#live-assets-proxy-fetcher-rule"]
  test "over a recording transport and no socket, the default fetcher asks the peer verified by roots and hostname, no redirect and exact headers, keeps no cookie and stops at the byte cap and timeout; the proxy suite uses a test fetcher and no network",
       context do
    traced_fetcher(context)
  end

  defp traced_fetcher(context) do
    {:ok, calls} = Macaw.Live.Test.Sockets.traced(fn -> fetcher(context) end)
    assert calls == []
  end

  defp fetcher(context) do
    alias Macaw.Live.Proxy.Fetcher.Httpc

    base = "https://tiles.example"
    roots = ["a root of the test's own"]
    transport = {Macaw.Live.Test.Transport, self()}
    arg = [cacerts: roots, transport: transport]
    opts = [max_bytes: 1_000, timeout: 5_000]
    headers = [{"user-agent", "macaw-live-proxy"}, {"authorization", "Bearer host"}]

    # Fetched, the answer streamed, with exactly the headers given.
    assert {:ok, %{status: 200, body: "PNG", headers: answered}} =
             Httpc.fetch(arg, base <> "/ok.png", headers, opts)

    assert {"content-type", "image/png"} in answered
    assert_received {:transport, :request, _ref, {url, sent}, http, options}
    assert url == ~c"https://tiles.example/ok.png"
    assert sent == [{~c"user-agent", ~c"macaw-live-proxy"}, {~c"authorization", ~c"Bearer host"}]
    assert options == [sync: false, stream: :self, body_format: :binary]

    # The peer is verified against the roots given, with the hostname check for the URL's
    # host; no redirect is followed; the request is bounded by the timeout.
    assert http[:ssl] == [
             verify: :verify_peer,
             cacerts: roots,
             server_name_indication: ~c"tiles.example",
             customize_hostname_check: [
               match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
             ]
           ]

    assert http[:autoredirect] == false
    assert {http[:timeout], http[:connect_timeout]} == {5_000, 5_000}

    # With no roots given, the system's.
    {:ok, _} = Httpc.fetch([transport: transport], base <> "/ok.png", headers, opts)
    assert_received {:transport, :request, _ref, _request, http, _options}
    assert http[:ssl][:cacerts] == :public_key.cacerts_get()

    # No cookie is kept: after an answer that set one, the next request carries exactly
    # the headers given.
    {:ok, _} = Httpc.fetch(arg, base <> "/ok.png", headers, opts)
    assert_received {:transport, :request, _ref, {_url, ^sent}, _http, _options}

    # A peer that fails verification is an error.
    assert {:error, {:failed_connect, _}} = Httpc.fetch(arg, base <> "/unverified", headers, opts)
    assert_received {:transport, :request, _ref, _request, _http, _options}

    # No redirect is followed: the 302 is answered as it came, and nothing else is asked.
    assert {:ok, %{status: 302}} = Httpc.fetch(arg, base <> "/redirect", headers, opts)
    assert_received {:transport, :request, _ref, _request, _http, _options}
    refute_received {:transport, :request, _ref, _request, _http, _options}

    # It stops reading at the byte cap: the request canceled, and what it had sent dropped.
    assert Httpc.fetch(arg, base <> "/big.png", headers, opts) == {:error, :too_large}
    assert_received {:transport, :request, ref, _request, _http, _options}
    assert_received {:transport, :cancel, ^ref}
    refute_received {:http, {^ref, _message}}
    refute_received {:http, {^ref, _message, _more}}

    # It answers within its timeout, the request canceled.
    assert Httpc.fetch(arg, base <> "/hang", headers, max_bytes: 1_000, timeout: 1) ==
             {:error, :timeout}

    assert_received {:transport, :request, ref, _request, http, _options}
    assert {http[:timeout], http[:connect_timeout]} == {1, 1}
    assert_received {:transport, :cancel, ^ref}

    # Through the proxy: the tile, and its redirect and oversized body refused.
    route = %{name: "tiles", url: base <> "/{y}", types: ["image/png"]}
    {:ok, _} = Assets.put_route(context.live, "test.mapped", route)

    proxy =
      Proxy.config!(
        live: context.live,
        origins: %{base => []},
        fetcher: {Httpc, arg},
        max_bytes: 1_000,
        clock: {Macaw.Data.Clock.Manual, context.clock}
      )

    conn = call(proxy, :get, path(route, "y=ok.png"))
    assert conn.status == 200 and conn.resp_body == "PNG"
    assert Plug.Conn.get_resp_header(conn, "set-cookie") == []
    assert call(proxy, :get, path(route, "y=redirect")).status == 502
    assert call(proxy, :get, path(route, "y=big.png")).status == 502

    # Every other test of the proxy passes a fetcher of its own, and this one the default
    # fetcher over a transport of its own: none reaches the network.
    source = File.read!(__ENV__.file)
    [before, others] = String.split(source, "defp fetcher(context) do", parts: 2)
    [_this, real] = String.split(others, "defp real_tls(context) do", parts: 2)
    assert before =~ "fetcher: {Macaw.Live.Test.Fetcher, self()}"
    refute before =~ "Httpc.fetch("
    refute before =~ "fetcher: {Macaw.Live.Proxy.Fetcher.Httpc"
    assert others =~ "fetcher: {Httpc, arg}"
    assert real =~ "transport: {Macaw.Live.Proxy.Fetcher.Httpc.Transport.Inets, nil}"
    :ok
  end

  # The default transport, OTP's `:httpc`, against a real TLS server on localhost: opt-in
  # (`mix test --include tls`), since a handshake and its sockets depend on the machine's
  # load and network stack (macaw_live#49); the default suite excludes it.
  @tag :tls
  @tag :capture_log
  @tag verifies: ["spec/06-assets.md#live-assets-proxy-fetcher"]
  test "with --include tls, the default fetcher over OTP's httpc refuses a peer the roots don't know or of another name, follows no redirect and stops at the byte cap against a real TLS server on localhost",
       context do
    real_tls(context)
  end

  defp real_tls(_context) do
    alias Macaw.Live.Proxy.Fetcher.Httpc
    alias Macaw.Live.Test.Https

    server = Https.start()
    base = "https://localhost:#{server.port}"
    inets = {Macaw.Live.Proxy.Fetcher.Httpc.Transport.Inets, nil}
    trusted = [cacerts: server.cacerts, transport: inets]
    opts = [max_bytes: 1_000, timeout: 5_000]
    headers = [{"user-agent", "macaw-live-proxy"}]

    assert {:ok, %{status: 200, body: "PNG"}} =
             Httpc.fetch(trusted, base <> "/ok.png", headers, opts)

    assert_received {:hit, "/ok.png", _head}

    # A server of its own for each refusal: httpc keeps a verified connection alive, so
    # each is shown on a connection never opened.
    fresh = Https.start()

    assert {:error, _reason} =
             Httpc.fetch(
               [transport: inets],
               "https://localhost:#{fresh.port}/ok.png",
               headers,
               opts
             )

    other = Https.start("other.example")

    assert {:error, _reason} =
             Httpc.fetch(
               [cacerts: other.cacerts, transport: inets],
               "https://localhost:#{other.port}/ok.png",
               headers,
               opts
             )

    refute_received {:hit, _path, _head}

    assert {:ok, %{status: 302}} = Httpc.fetch(trusted, base <> "/redirect", headers, opts)
    assert Httpc.fetch(trusted, base <> "/big.png", headers, opts) == {:error, :too_large}
  end

  defp flush do
    receive do
      {:fetched, _url, _headers, _opts} -> flush()
    after
      0 -> :ok
    end
  end
end
