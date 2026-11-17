defmodule Macaw.Live.Test.Styled do
  @moduledoc false
  # A component declaring a generated stylesheet (spec/06 §2): its `css` setting, a
  # document's motion. Its render reads the asset store of the supervisor its `live`
  # setting names and says whether its sheet was held when it rendered, so a test shows the
  # sheet was registered before the cell's first render.
  use Macaw.Component, name: "test.styled", kinds: [:content]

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
