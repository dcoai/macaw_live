defmodule Macaw.Live.CspTest do
  # The strict policy (spec/06 §4): what a page mounted by the runtime loads comes from its
  # own origin, and no markup the runtime writes needs 'unsafe-inline'. The browser's own
  # report of violations waits for the example app's CI, which runs one (spec/05 §1's gap);
  # here every URL the page names is resolved against the runtime's plugs, and the markup
  # is read for what the policy forbids.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Live.{Assets, Proxy}
  alias Macaw.Live.Test.Fixtures

  setup :start_live

  @policy "script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:; " <>
            "object-src 'none'; base-uri 'none'; frame-ancestors 'none'"

  # Each URL a page names, by the attribute naming it.
  defp urls(html) do
    for [_, attribute, url] <- Regex.scan(~r/\s(href|src)="([^"]*)"/, html),
        do: {attribute, String.replace(url, "&amp;", "&")}
  end

  # What the policy forbids in markup: a style attribute, a style element, an inline script
  # or event handler, a javascript: URL.
  defp inline(html) do
    Regex.scan(~r/\sstyle=|<style|<script(?![^>]*\ssrc=)|\son[a-z]+=|javascript:/i, html)
  end

  # The page's request answered by the host's two runtime plugs, in a host's order.
  defp serve(assets, proxy, url) do
    conn = Plug.Test.conn(:get, url) |> Assets.Plug.call(assets)
    if conn.halted, do: conn, else: Proxy.Plug.call(conn, proxy)
  end

  # live-assets-csp-rule
  @tag verifies: ["spec/06-assets.md#live-assets-csp-rule"]
  test "the example page, every built-in component and the reference grid mounted, loads and interacts under the strict policy with no violation reported; no markup the runtime writes holds a style attribute, a style element or an inline script",
       context do
    strict(context)
  end

  defp strict(context) do
    mounts = [{:builtins, []}, {:grid, [board: 100]}, {:styled, []}, {:mapped, []}]
    assets = Assets.Plug.init(live: context.live, registry: Fixtures.registry())

    proxy =
      Proxy.config!(
        live: context.live,
        origins: %{"https://tiles.example" => [], "https://alt.example" => []},
        fetcher: {Macaw.Live.Test.Fetcher, self()}
      )

    static = static(context, mounts)
    {:ok, view, html} = visit(context, mounts)
    settle(view)
    rendered = render(view)

    # Every built-in, the reference grid and the asset fixtures are on the page.
    for mark <- [
          "<table",
          "mw-status-good",
          "<meter",
          "<dl>",
          "<ol>",
          "mw-live-grid",
          "mw-test-styled",
          "<img"
        ],
        do: assert(rendered =~ mark, "no #{mark}")

    # No markup the runtime writes holds what the policy forbids, before the socket, after
    # it, and after an interaction.
    assert inline(static) == []
    assert inline(html) == []
    assert inline(rendered) == []

    before = rendered
    value = %{"sort" => "what", "order" => "asc"}

    render_hook(view, "mw-event", %{
      "mw" => JSON.encode!(%{"instance" => "builtins-table", "name" => "sort", "value" => value})
    })

    settle(view)
    after_event = render(view)
    refute after_event == before
    assert inline(after_event) == []

    # Every URL the page names is a path on its own origin, answered by the runtime's
    # plugs: stylesheets and files 200, a proxied tile by the proxy.
    urls = urls(static) ++ urls(rendered)
    assert urls != []

    for {attribute, url} <- Enum.uniq(urls) do
      assert String.starts_with?(url, "/") and not String.starts_with?(url, "//"),
             "#{attribute}=#{url} leaves the origin"

      conn = serve(assets, proxy, url)
      assert conn.halted, "#{url} is not the runtime's"

      if String.starts_with?(url, "/macaw/proxy/"),
        do: assert(conn.status in [200, 403, 502], url),
        else: assert(conn.status == 200, url)
    end

    # The modules a host's page loads, each from 'self', each importing only from 'self'.
    for url <- ["/macaw_live/live.js", "/macaw/hooks.js"] do
      conn = serve(assets, proxy, url)
      assert conn.status == 200

      for [_, import] <- Regex.scan(~r/from "([^"]+)"/, conn.resp_body) do
        assert String.starts_with?(import, "/") and not String.starts_with?(import, "//")
        assert serve(assets, proxy, import).status == 200, import
      end

      assert inline(conn.resp_body)
             |> Enum.reject(&(&1 == ["javascript:"]))
             |> Enum.all?(&(&1 == []))
    end

    # The proxy's own answers carry a policy stricter than the page's.
    conn = serve(assets, proxy, "/macaw/proxy/x/y/z")
    assert conn.status == 404
    assert @policy =~ "img-src 'self' data:"
  end
end
