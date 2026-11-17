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
  def __members__, do: [Macaw.Live.Test.Styled]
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
