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
  def parameters, do: %{"label" => %{type: :text, default: "Rows", bindable: true}}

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

  # A gate on one step of an instance's transitions (`:init` or `:delivery`): each waits,
  # telling the test, until it sends :go.
  def gate(instance, step \\ :delivery), do: Registry.register(@registry, instance, {:gate, step})

  # A gate held for `test` by a process of its own: a socketless proof waiting at it goes
  # on at once, and a contained cell's process waiting at it is told to `test` as
  # `{:waiting, instance, pid}`, held until the test sends it `:go`. Stopping the keeper
  # opens the gate for every later transition.
  def gatekeeper(instance, step \\ :delivery, test \\ self()) do
    parent = self()

    keeper =
      spawn(fn ->
        gate(instance, step)
        send(parent, {:gated, self()})
        keep(instance, test)
      end)

    receive do: ({:gated, ^keeper} -> keeper)
  end

  defp keep(gated, test) do
    receive do
      {:waiting, instance, pid} ->
        if cell?(pid), do: send(test, {:waiting, instance, pid}), else: send(pid, :go)
        keep(gated, test)

      :stop ->
        # The gate opened before the keeper ends (macaw_live#37): a registration is
        # dropped after its process's `:DOWN` reaches the registry, so a transition
        # looking it up meanwhile waited on a keeper already gone, for good. Unregistered
        # here, at once, then each transition already waiting let go.
        Registry.unregister(@registry, gated)
        let_go()
    end
  end

  defp let_go do
    receive do
      {:waiting, _instance, pid} ->
        send(pid, :go)
        let_go()
    after
      0 -> :ok
    end
  end

  def ungate(keeper) do
    ref = Process.monitor(keeper)
    send(keeper, :stop)
    receive do: ({:DOWN, ^ref, :process, ^keeper, _reason} -> :ok)
  end

  defp cell?(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> dictionary[:"$initial_call"] == {Macaw.Live.Cell, :init, 1}
      nil -> false
    end
  end

  def rendered(instance, settings) do
    for {pid, _} <- Registry.lookup(@registry, instance),
        do: send(pid, {:rendered, instance, settings, self()})

    :ok
  end

  def transitioned(instance, what) do
    for {pid, nil} <- Registry.lookup(@registry, instance),
        do: send(pid, {:transitioned, instance, what, self()})

    :ok
  end

  def wait(instance, step) do
    for {pid, {:gate, ^step}} <- Registry.lookup(@registry, instance) do
      # A gate whose holder ended is open: the lookup can find it after its keeper has
      # gone, before the registry has dropped it.
      ref = Process.monitor(pid)
      send(pid, {:waiting, instance, self()})

      receive do
        :go -> Process.demonitor(ref, [:flush])
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      end
    end

    :ok
  end
end
