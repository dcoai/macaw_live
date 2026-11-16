defmodule Macaw.Live.Test.Label do
  @moduledoc false
  # A pure component with no slots: its label setting in a paragraph, or, as its `mode`
  # setting asks, a render that raises (with data in its message), throws, loops without
  # end, or grows its heap without bound. Every render reports itself to `report`, a pid
  # given as a setting's text through the registry-free `Macaw.Live.Test.Reports`.
  use Macaw.Component, name: "test.label", kinds: [:content]

  @impl true
  def parameters,
    do: %{
      "label" => %{type: :text, default: "Label", bindable: true},
      "mode" => %{type: :text, default: "ok", bindable: true}
    }

  @impl true
  def declarations(_settings), do: {:ok, events: ["pick"]}

  @impl true
  def render(:content, assigns) do
    Macaw.Live.Test.Reports.rendered(assigns.context.instance, assigns.settings)

    case assigns.settings["mode"] do
      "raise" -> raise ArgumentError, "secret row data"
      "throw" -> throw(:secret)
      "loop" -> loop(0)
      "grow" -> grow([])
      _ok -> {:safe, ["<p>", escape(assigns.settings["label"]), "</p>"]}
    end
  end

  defp loop(n), do: loop(n + 1)
  defp grow(list), do: grow([:crypto.strong_rand_bytes(8) | list])

  defp escape(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end

defmodule Macaw.Live.Test.Count do
  @moduledoc false
  # A pure component reading rows: how many it was delivered, under its label.
  use Macaw.Component, name: "test.count", kinds: [:content]

  @impl true
  def parameters, do: %{"label" => %{type: :text, default: "Rows"}}

  @impl true
  def declarations(_settings), do: {:ok, slots: %{"rows" => %{}}}

  @impl true
  def render(:content, %{drawn: :live} = assigns) do
    Macaw.Live.Test.Reports.rendered(assigns.context.instance, assigns.settings)
    rows = assigns.deliveries |> Map.fetch!("rows") |> Macaw.Data.Delivery.rows!()

    {:safe,
     ["<p>", assigns.settings["label"], ": ", Integer.to_string(length(rows)), " rows</p>"]}
  end

  def render(:content, assigns), do: Macaw.Component.Drawn.render(assigns.drawn, assigns.context)
end

defmodule Macaw.Live.Test.Keyed do
  @moduledoc false
  # A pure component that renders its rows as a keyed comprehension, each row under its
  # host, so LiveView's keyed diff sends only the rows that changed (spec/01 §3.2).
  use Macaw.Component, name: "test.keyed", kinds: [:content]
  use Phoenix.Component

  @impl true
  def declarations(_settings), do: {:ok, slots: %{"rows" => %{}}}

  @impl true
  def render(:content, %{drawn: :live} = assigns) do
    # Rendered with change tracking under a socket, and without (render/3) as a plain map.
    assigns =
      Phoenix.Component.assign(Map.put_new(assigns, :__changed__, nil),
        items: assigns.deliveries |> Map.fetch!("rows") |> Macaw.Data.Delivery.rows!()
      )

    ~H"""
    <ul><li :for={row <- @items} :key={row["host"]}>{row["host"]}={row["v"]}</li></ul>
    """
  end

  def render(:content, assigns), do: Macaw.Component.Drawn.render(assigns.drawn, assigns.context)
end

defmodule Macaw.Live.Test.Package do
  @moduledoc false
  def __members__, do: [Macaw.Live.Test.Label, Macaw.Live.Test.Count, Macaw.Live.Test.Keyed]
end

defmodule Macaw.Live.Test.Reports do
  @moduledoc false
  # Where a test component reports its renders: each test registers its own process under
  # the instance id it renders, in a Registry the test helper starts, so no two tests share
  # a report and nothing global is written.
  @registry Macaw.Live.Test.ReportsRegistry

  def registry, do: @registry

  def listen(instance), do: Registry.register(@registry, instance, nil)

  def rendered(instance, settings) do
    for {pid, _} <- Registry.lookup(@registry, instance),
        do: send(pid, {:rendered, instance, settings, self()})

    :ok
  end
end
