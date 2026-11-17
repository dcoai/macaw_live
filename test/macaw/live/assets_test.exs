defmodule Macaw.Live.AssetsTest do
  # Generated stylesheets (spec/06 §2): registered at mount before a cell renders, served by
  # the assets plug at their content paths, and linked once each in order.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Component.Stylesheet
  alias Macaw.Live.Assets
  alias Macaw.Live.Assets.Store.Memory
  alias Macaw.Live.Test.{Fixtures, Total}

  setup :start_live

  defp get(live, path, method \\ :get) do
    method
    |> Plug.Test.conn(path)
    |> Assets.Plug.call(Assets.Plug.init(live: live, registry: Fixtures.registry()))
  end

  defp hex("/assets/" <> file), do: Path.rootname(file)

  defp hrefs(html) do
    for [_, href] <- Regex.scan(~r/<link rel="stylesheet" href="([^"]+)"/, html), do: href
  end

  # live-assets-stylesheets-rule
  @tag verifies: [
         "spec/06-assets.md#live-assets-stylesheets-rule",
         "spec/06-assets.md#live-assets-register"
       ]
  test "a mounted cell's generated stylesheet is registered before its render and served at its content path as immutable text/css; an unregistered hex and another path shape are 404; the same css registers once; a stylesheet dropped past the store's limit is served again after the next mount that declares it",
       context do
    stylesheets(context)
  end

  defp stylesheets(context) do
    css = ".mw-test-styled{opacity:1}"
    path = Stylesheet.path(css)

    # Registered before the first render: each cell read its sheet back as it rendered,
    # before the socket and after it.
    html = static(context, [{:styled, []}])
    assert html =~ ~s(data-held="yes")
    refute html =~ ~s(data-held="no")
    {:ok, _view, html} = visit(context, [{:styled, []}])
    assert html =~ ~s(data-held="yes")
    refute html =~ ~s(data-held="no")

    # Served at its content path, immutable text/css.
    conn = get(context.live, path)
    assert conn.halted and conn.status == 200 and conn.resp_body == css
    assert Plug.Conn.get_resp_header(conn, "content-type") == ["text/css; charset=utf-8"]

    assert Plug.Conn.get_resp_header(conn, "cache-control") == [
             "public, max-age=31536000, immutable"
           ]

    # An unregistered hex and every other shape below /assets are 404; the URL never
    # carries content.
    for bad <- [
          "/assets/" <> String.duplicate("0", 64) <> ".css",
          "/assets/" <> String.upcase(hex(path)) <> ".css",
          "/assets/" <> hex(path) <> ".js",
          "/assets/" <> hex(path),
          "/assets/x/" <> hex(path) <> ".css",
          "/assets/" <> binary_part(hex(path), 0, 16) <> ".css",
          "/assets",
          "/assets/.mw-x%7Bcolor:red%7D.css"
        ] do
      conn = get(context.live, bad)
      assert conn.halted and conn.status == 404 and conn.resp_body == "", bad
    end

    # Another method or path passes on.
    for conn <- [get(context.live, path, :post), get(context.live, "/elsewhere/a.css")] do
      refute conn.halted
      assert conn.status == nil
    end

    # The same css registers once: one entry, one path.
    table = Macaw.Live.Supervisor.child(context.live, :assets)
    size = :ets.info(table, :size)
    assert Assets.put_stylesheet(context.live, css) == {:ok, path}
    assert Assets.put_stylesheet(context.live, css) == {:ok, path}
    assert :ets.info(table, :size) == size

    # Its faults are values.
    assert Assets.put_stylesheet(context.live, 3) == {:error, [{[:css], :not_a_string}]}

    assert Assets.put_stylesheet(context.live, "@import url(https://x.example/a.css);") ==
             {:error, [{[:css], :origin}]}

    assert Total.assert_total(&Assets.put_stylesheet/2, [:nope, css]) ==
             {:error, [{[:live], {:not_running, :nope}}]}

    assert Assets.stylesheet(:nope, hex(path)) == :error
    assert Assets.stylesheet(context.live, 3) == :error

    assert Memory.start_link(limit: 0) ==
             {:error, [{[:name], :required}, {[:limit], {:type, :pos_integer}}]}

    # A store of six entries: the page's five sheets pushed out by six others, so its sheet
    # is 404, and served again once the next mount registers it.
    small = :"Elixir.Macaw.Live.AssetsTest.S#{System.unique_integer([:positive])}"
    start_supervised!({Macaw.Live.Supervisor, name: small, assets: {Memory, limit: 6}}, id: small)
    small_context = %{context | live: small}
    {:ok, _view, _html} = visit(small_context, [{:styled, []}])
    assert get(small, path).status == 200
    assert :ets.info(Macaw.Live.Supervisor.child(small, :assets), :size) == 5

    for i <- 1..6, do: {:ok, _} = Assets.put_stylesheet(small, ".mw-other-#{i}{opacity:1}")

    assert get(small, path).status == 404
    {:ok, _view, html} = visit(small_context, [{:styled, []}])
    assert html =~ ~s(data-held="yes")
    assert get(small, path).status == 200
  end

  # live-assets-links-rule
  @tag verifies: ["spec/06-assets.md#live-assets-links-rule"]
  test "the stylesheets component links the drawn-state sheet, each surface's layout sheet, the theme's and each cell's generated sheets once each in the stated order, and is unchanged by events",
       context do
    links(context)
  end

  defp links(context) do
    {:ok, view, html} = visit(context, [{{:styled, "one"}, []}, {:status, []}])
    page = page(view)
    layout = fn name -> page.surfaces[name].validated |> Macaw.Surface.stylesheet() |> elem(0) end
    {:ok, theme} = Macaw.Layers.Theme.Sheet.rule(Macaw.Layers.Theme.default())
    one = ".mw-test-one{opacity:1}"

    expected =
      Enum.uniq([
        Macaw.Component.Drawn.stylesheet_url(),
        layout.("one"),
        layout.("status"),
        Stylesheet.path(theme),
        # "one" in reading order: a, the table's static sheet, b; c is a's sheet again.
        Stylesheet.path(one),
        Macaw.Builtin.Table.stylesheet_path(),
        Stylesheet.path(one <> ".b{opacity:0}"),
        # "status": its table's sheet, already linked.
        Macaw.Builtin.Table.stylesheet_path()
      ])

    assert hrefs(html) == expected
    assert hrefs(render(view)) == expected
    assert Assets.stylesheets(ask(view, & &1.assigns.macaw)) == expected

    # Every linked generated sheet is served from 'self'.
    for path <- tl(expected), do: assert(get(context.live, path).status == 200, path)

    # An event changes no link and leaves @macaw's sheets as they were.
    sheets = ask(view, & &1.assigns.macaw.sheets)
    before = render(view)
    value = %{"sort" => "host", "order" => "asc"}

    render_hook(view, "mw-event", %{
      "mw" =>
        JSON.encode!(%{"instance" => "status-table_services", "name" => "sort", "value" => value})
    })

    settle(view)
    assert render(view) != before
    assert hrefs(render(view)) == expected
    assert ask(view, & &1.assigns.macaw.sheets) == sheets

    # Unmounting a surface drops its sheets; the others stay, in order.
    :ok =
      run(view, fn socket ->
        {:ok, socket} = Macaw.Live.unmount(socket, "one")
        {:ok, socket}
      end)

    assert hrefs(render(view)) ==
             [
               Macaw.Component.Drawn.stylesheet_url(),
               layout.("status"),
               Stylesheet.path(theme),
               Macaw.Builtin.Table.stylesheet_path()
             ]
  end

  # live-assets-static-rule
  @tag verifies: ["spec/06-assets.md#live-assets-static-rule"]
  test "every declared hook and asset of the enabled packages is served at its url with its type and an immutable cache, its version its digest; a path no component declares, a disabled package's file and a traversal are 404; the live module, the hooks module and the client module are served",
       context do
    static_files(context)
  end

  defp static_files(context) do
    registry = Fixtures.registry()
    {:ok, index} = Assets.index(registry)

    # Every declared hook and asset of the enabled packages, and nothing else.
    declared =
      for package <- Macaw.Registry.packages(registry),
          {:ok, components} = Macaw.Component.Package.components(package),
          c <- components,
          path <- Enum.uniq(Map.values(c.hooks) ++ c.assets),
          uniq: true,
          do: {"macaw_live", path}

    assert Enum.sort(Map.keys(index)) == Enum.sort(declared)
    assert {"macaw_live", "test/support/assets/pin.svg"} in declared
    assert {"macaw_live", "test/support/hooks/cards.js"} in declared

    types = %{
      ".svg" => "image/svg+xml",
      ".json" => "application/json",
      ".js" => "text/javascript"
    }

    for {"macaw_live", path} <- declared do
      bytes = File.read!(path)
      hex = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower) |> binary_part(0, 16)
      {:ok, url} = Assets.url(Macaw.Live.Test.Styled, path)
      assert url == "/macaw/static/macaw_live/#{path}?v=#{hex}"

      conn = get(context.live, url)
      assert conn.halted and conn.status == 200 and conn.resp_body == bytes, path
      assert Plug.Conn.get_resp_header(conn, "content-type") == [types[Path.extname(path)]]

      assert Plug.Conn.get_resp_header(conn, "cache-control") == [
               "public, max-age=31536000, immutable"
             ]
    end

    # The hooks module names each hook by the same URL.
    {:ok, hooks} = Macaw.Live.Hooks.module(registry)
    {:ok, cards} = Assets.url(Macaw.Live.Test.Cards, "test/support/hooks/cards.js")
    assert hooks =~ ~s(import Cards from "#{cards}";)

    # Undeclared, disabled and traversing paths are 404, whatever exists on disk.
    for bad <- [
          "/macaw/static/macaw_live/mix.exs",
          "/macaw/static/macaw_live/test/support/assets/secret.svg",
          "/macaw/static/macaw_live/test/support/assets/../../../mix.exs",
          "/macaw/static/macaw_live/test/support/assets/%2e%2e/%2e%2e/%2e%2e/mix.exs",
          "/macaw/static/macaw_live/../macaw_live/test/support/assets/pin.svg",
          "/macaw/static/macaw_component/test/support/assets/pin.svg",
          "/macaw/static/macaw_live",
          "/macaw/static"
        ] do
      conn = get(context.live, bad)
      assert conn.halted and conn.status == 404 and conn.resp_body == "", bad
    end

    {:ok, unlisted} = Assets.url(Macaw.Live.Test.Unlisted, "test/support/assets/secret.svg")
    assert get(context.live, unlisted).status == 404

    # The runtime's modules: the live module, the generated hooks module, macaw_component's
    # client module and drawn-state sheet.
    for {url, body, type} <- [
          {"/macaw_live/live.js", File.read!("priv/static/macaw_live/live.js"),
           "text/javascript"},
          {"/macaw/hooks.js", hooks, "text/javascript"},
          {"/macaw_component/client.js",
           File.read!(
             Path.join(
               Application.app_dir(:macaw_component),
               "priv/static/macaw_component/client.js"
             )
           ), "text/javascript"},
          {"/macaw_component/drawn.css",
           File.read!(
             Path.join(
               Application.app_dir(:macaw_component),
               "priv/static/macaw_component/drawn.css"
             )
           ), "text/css"}
        ] do
      conn = get(context.live, url)
      assert conn.halted and conn.status == 200 and conn.resp_body == body, url
      assert Plug.Conn.get_resp_header(conn, "content-type") == [type]
    end

    # Another method, and another path, pass on.
    refute get(context.live, "/macaw/hooks.js", :post).halted
    refute get(context.live, "/macaw/other.js").halted

    # Faults are values; init/1 raises them at a host's boot.
    assert Assets.url("x", 3) ==
             {:error, [{[:module], {:type, :atom}}, {[:path], {:type, :string}}]}

    assert Assets.url(Macaw.Live.Test.Styled, "nope.svg") ==
             {:error, [{[], {:unreadable, "nope.svg"}}]}

    assert Assets.url(:no_such_module, "a.svg") ==
             {:error, [{[], {:no_application, :no_such_module}}]}

    assert Assets.index(:nope) == {:error, [{[], {:type, :registry}}]}

    assert Assets.Plug.options(live: "x", registry: nil, other: 1) ==
             {:error,
              [
                {[:live], {:type, :atom}},
                {[:other], :unknown_key},
                {[:registry], {:type, :registry}}
              ]}

    assert Assets.Plug.options(:nope) == {:error, [{[], {:type, :keyword}}]}
    assert Assets.Plug.options([]) == {:error, [{[:live], :required}, {[:registry], :required}]}

    squatted = Macaw.Registry.new!([Macaw.Live.Test.SquatterPackage])

    assert {:error, [{[], {:reserved_hook, "MacawSurface"}}]} =
             Assets.Plug.options(live: context.live, registry: squatted)

    assert_raise ArgumentError, ~r/registry/, fn -> Assets.Plug.init(live: context.live) end
  end
end
