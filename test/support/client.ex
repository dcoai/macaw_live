defmodule Macaw.Live.Test.Hooked do
  @moduledoc false
  # The rendering of the components with static hooks of the client's tests (spec/05 §2,
  # §3): each renders its hook on its element in `:live` and `:socketless`, never in
  # `:neutral` or `:print`, with the attributes its hook reads
  # (`Macaw.Component.Client.attributes/2`).
  def render(hook, declarations, context) do
    attributes = Macaw.Component.Client.attributes(declarations, context)
    hooked = if context.mode in [:live, :socketless], do: [{"phx-hook", hook}], else: []
    id = [{"id", context.instance <> "-hook"}]
    {:safe, attrs} = Phoenix.HTML.attributes_escape(id ++ hooked ++ attributes)
    {:safe, ["<div", attrs, "></div>"]}
  end
end

defmodule Macaw.Live.Test.Cards do
  @moduledoc false
  use Macaw.Component,
    name: "test.cards",
    kinds: [:content],
    hooks: %{"Cards" => "test/support/hooks/cards.js"}

  @impl true
  def declarations(_settings),
    do:
      {:ok,
       local: %{"hover" => :time},
       announces: ["count"],
       shortcuts: [%{key: "n", action: "next", description: "Next card"}]}

  @impl true
  def render(:content, assigns),
    do: Macaw.Live.Test.Hooked.render("Cards", assigns.declarations, assigns.context)
end

defmodule Macaw.Live.Test.Atlas do
  @moduledoc false
  use Macaw.Component,
    name: "test.atlas",
    kinds: [:content],
    hooks: %{"Atlas" => "test/support/hooks/atlas.js"}

  @impl true
  def declarations(_settings), do: {:ok, local: %{"hover" => :time}}

  @impl true
  def render(:content, assigns),
    do: Macaw.Live.Test.Hooked.render("Atlas", assigns.declarations, assigns.context)
end

defmodule Macaw.Live.Test.Cards2 do
  @moduledoc false
  # A second component declaring a hook named Cards: two of one name across packages.
  use Macaw.Component,
    name: "test.cards2",
    kinds: [:content],
    hooks: %{"Cards" => "test/support/hooks/atlas.js"}

  @impl true
  def render(:content, assigns),
    do: Macaw.Live.Test.Hooked.render("Cards", assigns.declarations, assigns.context)
end

defmodule Macaw.Live.Test.Squatter do
  @moduledoc false
  # A component whose hook takes the live module's name.
  use Macaw.Component,
    name: "test.squatter",
    kinds: [:content],
    hooks: %{"MacawSurface" => "test/support/hooks/atlas.js"}

  @impl true
  def render(:content, assigns),
    do: Macaw.Live.Test.Hooked.render("MacawSurface", assigns.declarations, assigns.context)
end

defmodule Macaw.Live.Test.Keys do
  @moduledoc false
  # A component offering page-wide shortcuts (spec/05 §6): `n` and `j`, single characters
  # the viewer controls, and `Home`, a named key the viewer doesn't. Its `n` clashes with
  # Cards' on one page.
  use Macaw.Component, name: "test.keys", kinds: [:content]

  @impl true
  def parameters, do: %{"clash" => %{type: :category, values: ["yes", "no"], default: "yes"}}

  @impl true
  def declarations(settings) do
    first = if settings["clash"] == "yes", do: "n", else: "m"

    {:ok,
     shortcuts: [
       %{key: first, action: "jump", description: "Jump to the next item"},
       %{key: "j", action: "down", description: "Move down"},
       %{key: "Home", action: "first", description: "Go to the first item"}
     ]}
  end

  @impl true
  def render(:content, assigns),
    do: {:safe, [~s(<p id="), assigns.context.instance, ~s(-keys">keys</p>)]}
end

defmodule Macaw.Live.Test.HookedPackage do
  @moduledoc false
  def __members__, do: [Macaw.Live.Test.Cards, Macaw.Live.Test.Atlas, Macaw.Live.Test.Keys]
end

defmodule Macaw.Live.Test.ClashPackage do
  @moduledoc false
  def __members__, do: [Macaw.Live.Test.Cards2]
end

defmodule Macaw.Live.Test.SquatterPackage do
  @moduledoc false
  def __members__, do: [Macaw.Live.Test.Squatter]
end
