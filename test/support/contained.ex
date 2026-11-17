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
  # `budget` setting, or with `per` set, `per` rows a pixel of its width.
  use Macaw.Component, name: "test.tally", kinds: [:content]

  alias Macaw.Live.Test.Reports

  @impl true
  def parameters,
    do: %{
      "label" => %{type: :text, default: "Tally", bindable: true},
      "mode" => %{type: :text, default: "ok", bindable: true},
      "fail" => %{type: :text, default: "none"},
      "budget" => %{type: :number, default: 1_000, bindable: true},
      "per" => %{type: :number, default: 0}
    }

  @impl true
  def budget(_slot, %{"per" => per}, {width, _height}, _context) when per > 0,
    do: max(trunc(width * per), 1)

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

defmodule Macaw.Live.Test.Ticker do
  @moduledoc false
  # A contained component that steps itself on ticks (spec/02 §2.1): it wants `steps`
  # ticks at its bound `interval` after each delivery, keeps the ms of each tick it took,
  # and answers nil once it has taken them. Its ticks wait while a test holds the
  # instance's `:tick` gate, so a test makes it slower than its pace. It eases on its
  # clock: each batch's ms is kept as `clock`. It answers a request `"echo"` with the
  # payload and the ticks it took so far.
  use Macaw.Component, name: "test.ticker", kinds: [:content]

  alias Macaw.Live.Test.Reports

  @impl true
  def parameters,
    do: %{
      "interval" => %{type: :number, default: 50, bindable: true},
      "steps" => %{type: :number, default: 3}
    }

  @impl true
  def declarations(_settings),
    do: {:ok, slots: %{"rows" => %{}}, requests: ["echo"], isolation: :contained}

  @impl true
  def init(settings, context) do
    %{
      instance: context.instance,
      steps: trunc(settings["steps"]),
      remaining: 0,
      interval: trunc(settings["interval"]),
      ticks: [],
      clock: nil,
      log: []
    }
  end

  @impl true
  def delivery(value, _slot, _delivery) do
    Reports.wait(value.instance, :delivery)
    %{value | remaining: value.steps, log: value.log ++ [:delivery]}
  end

  @impl true
  def bound(value, "interval", interval),
    do: %{value | interval: trunc(interval), log: value.log ++ [:interval]}

  def bound(value, _name, _new), do: value

  @impl true
  def size(value, _size), do: %{value | log: value.log ++ [:size]}

  @impl true
  def tick_interval(%{remaining: 0}), do: nil
  def tick_interval(value), do: value.interval

  @impl true
  def tick(value, ms) do
    Reports.wait(value.instance, :tick)

    %{
      value
      | ticks: value.ticks ++ [ms],
        remaining: max(value.remaining - 1, 0),
        log: value.log ++ [{:tick, ms}]
    }
  end

  @impl true
  def clock(value, ms), do: %{value | clock: ms}

  @impl true
  def request(value, {"echo", payload}),
    do:
      {%{"payload" => payload, "ticks" => length(value.ticks)},
       %{value | log: value.log ++ [:echo]}}

  @impl true
  def render(:content, assigns),
    do: {:safe, ["<p>", Integer.to_string(length(assigns.value.ticks)), " ticks</p>"]}
end

defmodule Macaw.Live.Test.Warm do
  @moduledoc false
  # A contained component whose delivery is server work (spec/02 §8): it runs a layout of
  # many reductions, and carries its positions across deliveries, each row starting where
  # it settled before (visualize's carry/2) and moving three halvings toward its value.
  # Each delivery reports the process it ran in, and waits while a test holds the
  # instance's gate.
  use Macaw.Component, name: "test.warm", kinds: [:content]

  alias Macaw.Live.Test.Reports

  @impl true
  def declarations(_settings), do: {:ok, slots: %{"rows" => %{}}, isolation: :contained}

  @impl true
  def init(_settings, context),
    do: %{instance: context.instance, positions: %{}, layouts: 0, cost: 0}

  @impl true
  def delivery(value, _slot, delivery) do
    Reports.transitioned(value.instance, :delivery)
    Reports.wait(value.instance, :delivery)
    rows = Macaw.Data.Delivery.rows!(delivery)

    positions =
      Map.new(rows, fn row ->
        start = Map.get(value.positions, row["host"], 0.0)
        {row["host"], settle(start, row["v"], 3)}
      end)

    %{value | positions: positions, layouts: value.layouts + 1, cost: cost(200_000)}
  end

  # The layout's work: many reductions, whose answer the value keeps.
  defp cost(n), do: Enum.reduce(1..n, 0, &(&1 + &2))

  # A layout's iterations: each moves the position halfway to its target.
  defp settle(position, _target, 0), do: position
  defp settle(position, target, n), do: settle(position + (target - position) / 2, target, n - 1)

  @impl true
  def bound(value, _name, _new), do: value

  @impl true
  def size(value, _size), do: value

  @impl true
  def render(:content, assigns),
    do: {:safe, ["<p>", Integer.to_string(map_size(assigns.value.positions)), " placed</p>"]}
end

defmodule Macaw.Live.Test.ContainedPackage do
  @moduledoc false
  def __members__,
    do: [
      Macaw.Live.Test.Tally,
      Macaw.Live.Test.Pieces,
      Macaw.Live.Test.Ticker,
      Macaw.Live.Test.Warm
    ]
end
