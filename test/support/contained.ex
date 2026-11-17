defmodule Macaw.Live.Test.Tally do
  @moduledoc false
  # A contained component over one slot (spec/02): its value holds the latest of each input
  # it was given and the log of every transition in the order it ran, so a test reads both
  # what the value is and how it got there. Each transition reports itself to the
  # instance's listeners (`Macaw.Live.Test.Reports`) with the process it ran in, and waits
  # while a test holds the instance's gate. Its `fail` setting (not bindable) makes `init`,
  # a delivery, a size or the render raise, with data in the message; its bound `mode`
  # makes a bound transition raise (`"raise"`), grow its heap without end (`"grow"`) or
  # never return (`"hang"`), or the render raise (`"render"`). Its slot's budget is its
  # `budget` setting.
  use Macaw.Component, name: "test.tally", kinds: [:content]

  alias Macaw.Live.Test.Reports

  @impl true
  def parameters,
    do: %{
      "label" => %{type: :text, default: "Tally", bindable: true},
      "mode" => %{type: :text, default: "ok", bindable: true},
      "fail" => %{type: :text, default: "none"},
      "budget" => %{type: :number, default: 1_000, bindable: true}
    }

  @impl true
  def budget(_slot, settings, _size, _context), do: trunc(settings["budget"])

  @impl true
  def declarations(_settings),
    do: {:ok, slots: %{"rows" => %{}}, events: ["pick"], isolation: :contained}

  @impl true
  def init(settings, context) do
    if settings["fail"] == "init", do: raise(ArgumentError, "secret row data")
    Reports.transitioned(context.instance, :init)
    Reports.wait(context.instance, :init)

    %{
      instance: context.instance,
      fail: settings["fail"],
      rows: nil,
      bound: %{},
      size: nil,
      log: [:init]
    }
  end

  @impl true
  def delivery(value, slot, delivery) do
    if value.fail == "delivery", do: raise(ArgumentError, "secret row data")
    Reports.transitioned(value.instance, {:delivery, slot})
    Reports.wait(value.instance, :delivery)
    rows = delivery |> Macaw.Data.Delivery.rows!() |> Enum.map(&Map.take(&1, ["host", "v"]))
    %{value | rows: rows, log: value.log ++ [{:delivery, slot, length(rows)}]}
  end

  @impl true
  def bound(value, name, new) do
    if name == "mode" and new == "raise", do: raise(ArgumentError, "secret row data")
    if name == "mode" and new == "grow", do: grow([])
    if name == "mode" and new == "hang", do: receive(do: (:never -> :ok))
    Reports.transitioned(value.instance, {:bound, name})
    %{value | bound: Map.put(value.bound, name, new), log: value.log ++ [{:bound, name, new}]}
  end

  @impl true
  def size(value, size) do
    if value.fail == "size", do: raise(ArgumentError, "secret row data")
    Reports.transitioned(value.instance, {:size, size})
    %{value | size: size, log: value.log ++ [{:size, size}]}
  end

  @impl true
  def render(:content, assigns) do
    Macaw.Live.Test.Reports.rendered(assigns.context.instance, assigns.settings)
    value = assigns.value

    if value.fail == "render" or assigns.settings["mode"] == "render",
      do: raise(ArgumentError, "secret row data")

    rows = if value.rows, do: Integer.to_string(length(value.rows)), else: "no"

    {:safe,
     [
       "<p>",
       escape(assigns.settings["label"]),
       ": ",
       rows,
       " rows at ",
       escape(inspect(assigns.context.now)),
       "</p>"
     ]}
  end

  defp escape(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  defp grow(list), do: grow([:crypto.strong_rand_bytes(8) | list])
end

defmodule Macaw.Live.Test.Pieces do
  @moduledoc false
  # A contained component whose value keeps its drawing as binaries (spec/02 §4): a bound
  # `bytes` setting sets how many bytes each of its pieces holds, so a test measures the
  # value's crossing against the bytes it draws.
  use Macaw.Component, name: "test.pieces", kinds: [:content]

  @impl true
  def parameters, do: %{"bytes" => %{type: :number, default: 100, bindable: true}}

  @impl true
  def declarations(_settings), do: {:ok, slots: %{"rows" => %{}}, isolation: :contained}

  @impl true
  def init(settings, _context), do: pieces(settings["bytes"])

  @impl true
  def delivery(value, _slot, _delivery), do: value

  @impl true
  def bound(_value, "bytes", bytes), do: pieces(bytes)
  def bound(value, _name, _new), do: value

  @impl true
  def size(value, _size), do: value

  @impl true
  def render(:content, assigns),
    do: {:safe, ["<p>", Integer.to_string(length(assigns.value.pieces)), " pieces</p>"]}

  defp pieces(bytes) do
    n = trunc(bytes)
    %{pieces: for(i <- 1..8, do: :binary.copy(<<rem(i, 256)>>, n))}
  end
end

defmodule Macaw.Live.Test.ContainedPackage do
  @moduledoc false
  def __members__, do: [Macaw.Live.Test.Tally, Macaw.Live.Test.Pieces]
end
