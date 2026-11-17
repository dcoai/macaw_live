defmodule Macaw.Live.Test.Styled do
  @moduledoc false
  # A component declaring a generated stylesheet (spec/06 §2): its `css` setting, a
  # document's motion. Its render reads the asset store of the supervisor its `live`
  # setting names and says whether its sheet was held when it rendered, so a test shows the
  # sheet was registered before the cell's first render.
  # It also ships two static assets (spec/06 §3).
  use Macaw.Component,
    name: "test.styled",
    kinds: [:content],
    assets: ["test/support/assets/pin.svg", "test/support/assets/pins.json"]

  @impl true
  def parameters,
    do: %{
      "css" => %{type: :text, default: ".mw-test-styled{opacity:1}"},
      "live" => %{type: :text, default: ""}
    }

  @impl true
  def declarations(settings), do: {:ok, stylesheets: [settings["css"]]}

  @impl true
  def render(:content, assigns) do
    css = assigns.settings["css"]
    hex = :crypto.hash(:sha256, css) |> Base.encode16(case: :lower)

    held =
      case assigns.settings["live"] do
        "" ->
          "unknown"

        live ->
          if match?(
               {:ok, ^css},
               Macaw.Live.Assets.stylesheet(String.to_existing_atom("Elixir." <> live), hex)
             ), do: "yes", else: "no"
      end

    {:safe, [~s(<p class="mw-test-styled" data-held="), held, ~s(">Styled</p>)]}
  end
end

defmodule Macaw.Live.Test.AssetsPackage do
  @moduledoc false
  def __members__, do: [Macaw.Live.Test.Styled, Macaw.Live.Test.Mapped]
end

defmodule Macaw.Live.Test.Unlisted do
  @moduledoc false
  # A component of a package no test registry enables: its asset is never served.
  use Macaw.Component,
    name: "test.unlisted",
    kinds: [:content],
    assets: ["test/support/assets/secret.svg"]

  @impl true
  def render(:content, _assigns), do: {:safe, "<p>Unlisted</p>"}
end

defmodule Macaw.Live.Test.UnlistedPackage do
  @moduledoc false
  def __members__, do: [Macaw.Live.Test.Unlisted]
end

defmodule Macaw.Live.Test.Mapped do
  @moduledoc false
  # A component declaring a proxy route (spec/06 §1.2), its template a setting, as a tile
  # layer's provider is. Its render writes the route's same-origin path for one tile, and
  # says whether the route was registered when it rendered, read back from the
  # supervisor its `live` setting names.
  use Macaw.Component, name: "test.mapped", kinds: [:content]

  @types ["image/png", "image/webp"]

  @impl true
  def parameters,
    do: %{
      "url" => %{type: :text, default: "https://tiles.example/{z}/{x}/{y}.png"},
      "live" => %{type: :text, default: ""}
    }

  @impl true
  def declarations(settings),
    do: {:ok, proxy_routes: [%{name: "tiles", url: settings["url"], types: @types}]}

  @impl true
  def render(:content, assigns) do
    [route] = assigns.declarations.proxy_routes
    values = Map.new(Macaw.Component.Proxy.placeholders(route), &{&1, "1"})
    {:ok, path} = Macaw.Component.Proxy.path("test.mapped", route, values)
    {:ok, digest} = Macaw.Component.Proxy.digest(route)

    held =
      case assigns.settings["live"] do
        "" ->
          "unknown"

        live ->
          live = String.to_existing_atom("Elixir." <> live)

          if Macaw.Live.Assets.route(live, "test.mapped", "tiles", digest) == {:ok, route},
            do: "yes",
            else: "no"
      end

    {:safe, ~s(<img alt="" src="#{path}" data-held="#{held}">)}
  end
end

defmodule Macaw.Live.Test.Fetcher do
  @moduledoc false
  # A fetcher of the test's own (spec/06 §1.6): it reaches no network. Its argument is the
  # test's pid, sent `{:fetched, url, headers, opts}` for each fetch; it answers by the
  # URL's last segment, less its extension.
  @behaviour Macaw.Live.Proxy.Fetcher

  @impl true
  def fetch(pid, url, headers, opts) do
    send(pid, {:fetched, url, headers, opts})
    max = Keyword.fetch!(opts, :max_bytes)

    case url |> URI.parse() |> Map.fetch!(:path) |> Path.basename() |> Path.rootname() do
      "ok" ->
        {:ok, %{status: 200, headers: [{"content-type", "IMAGE/PNG; q=1"}], body: "PNG"}}

      "webp" ->
        {:ok, %{status: 200, headers: [{"Content-Type", "image/webp"}], body: "WEBP"}}

      "svg" ->
        {:ok, %{status: 200, headers: [{"content-type", "image/svg+xml"}], body: "<svg/>"}}

      "html" ->
        {:ok, %{status: 200, headers: [{"content-type", "text/html"}], body: "<p>"}}

      "untyped" ->
        {:ok, %{status: 200, headers: [], body: "PNG"}}

      "big" ->
        {:error, :too_large}

      "full" ->
        {:ok,
         %{status: 200, headers: [{"content-type", "image/png"}], body: :binary.copy("x", max)}}

      "over" ->
        {:ok,
         %{
           status: 200,
           headers: [{"content-type", "image/png"}],
           body: :binary.copy("x", max + 1)
         }}

      "gone" ->
        {:ok, %{status: 404, headers: [{"content-type", "image/png"}], body: "nope"}}

      "moved" ->
        {:ok,
         %{
           status: 302,
           headers: [{"location", "https://evil.example/x.png"}, {"content-type", "image/png"}],
           body: ""
         }}

      "slow" ->
        {:error, :timeout}

      "fresh" ->
        {:ok,
         %{
           status: 200,
           headers: [{"content-type", "image/png"}, {"cache-control", "public, max-age=60"}],
           body: "PNG"
         }}

      "cookie" ->
        {:ok,
         %{
           status: 200,
           headers: [
             {"content-type", "image/png"},
             {"set-cookie", "session=upstream"},
             {"x-upstream", "1"},
             {"access-control-allow-origin", "*"},
             {"cache-control", "public, max-age=30"}
           ],
           body: "PNG"
         }}

      _other ->
        {:error, :econnrefused}
    end
  end
end
