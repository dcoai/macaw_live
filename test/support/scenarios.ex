defmodule Macaw.Live.Test.Scenarios do
  @moduledoc false
  # The bench scenarios of spec/07 §1, §4 and §5 (`Macaw.Live.Bench`, §8), over the moves the
  # tests pin their bounds on (`Macaw.Live.Test.Moves`). Each scenario's setup mounts what
  # it measures under a supervisor and a manual clock of its own, starting the test
  # endpoint and the reports registry when no suite has, so `mix macaw_live.bench` runs
  # them outside ExUnit's run.

  alias Macaw.Live.Clock.Manual
  alias Macaw.Live.Test.{Endpoint, Fixtures, Moves, Reports}

  @doc false
  # What a scenario mounts in: `%{live:, clock:}`, as the suite's `start_live/1` gives it.
  def context do
    # Phoenix says once that the application environment holds no settings for it.
    if Process.whereis(Endpoint) == nil,
      do: {:ok, _pid} = Endpoint.start_link(Endpoint.settings())

    if Process.whereis(Reports.registry()) == nil,
      do: {:ok, _pid} = Registry.start_link(keys: :duplicate, name: Reports.registry())

    live = :"Elixir.Macaw.Live.Test.Scenarios.L#{System.unique_integer([:positive])}"
    {:ok, _pid} = Macaw.Live.Supervisor.start_link(name: live)
    {:ok, clock} = Manual.start_link(at: Fixtures.now())
    %{live: live, clock: clock}
  end

  @doc false
  # A different item for each measured move, so every run moves something.
  def item(n), do: rem(System.unique_integer([:positive]), n)

  @doc false
  # A move's measurements as the harness reports them.
  def report(m), do: Map.take(m, [:reductions, :bytes, :flat])

  defmodule PickMove do
    @moduledoc false
    @behaviour Macaw.Live.Bench
    alias Macaw.Live.Test.{Moves, Scenarios}

    @impl true
    def name, do: "07 §1 interaction move, 2,500 items"
    @impl true
    def setup, do: Moves.mount(Scenarios.context(), :grid, 2_500)
    @impl true
    def measure(board), do: Scenarios.report(Moves.interaction(board, Scenarios.item(2_500)))
  end

  defmodule DataMove do
    @moduledoc false
    @behaviour Macaw.Live.Bench
    alias Macaw.Live.Test.{Moves, Scenarios}

    @impl true
    def name, do: "07 §1 data move, 3 of 2,500 rows"
    @impl true
    def setup, do: Moves.mount(Scenarios.context(), :grid, 2_500)

    @impl true
    def measure(board) do
      k = Scenarios.item(1_000) + 1
      Scenarios.report(Moves.data(board, %{k => k, (k + 800) => k, (k + 1_600) => k}))
    end
  end

  defmodule Own do
    @moduledoc false
    @behaviour Macaw.Live.Bench
    alias Macaw.Live.Test.{Moves, Scenarios}

    @impl true
    def name, do: "07 §1 the runtime's own, interaction move"
    @impl true
    def setup, do: Moves.mount(Scenarios.context(), :grid_counting, 2_500)
    @impl true
    def measure(board), do: Scenarios.report(Moves.interaction(board, Scenarios.item(2_500)))
  end

  defmodule Expert do
    @moduledoc false
    @behaviour Macaw.Live.Bench
    alias Macaw.Live.Test.{Moves, Scenarios}

    @impl true
    def name, do: "07 §1 interaction move, 480 items"
    @impl true
    def setup, do: Moves.mount(Scenarios.context(), :grid, 480)
    @impl true
    def measure(board), do: Scenarios.report(Moves.interaction(board, Scenarios.item(480)))
  end

  defmodule Keyed do
    @moduledoc false
    @behaviour Macaw.Live.Bench
    alias Macaw.Live.Test.{Moves, Scenarios}

    @impl true
    def name, do: "07 §4 an item inserted before every other"
    @impl true
    def setup, do: Moves.mount(Scenarios.context(), :grid, 2_500)

    @impl true
    def measure(board) do
      first = -Scenarios.item(1_000) - 1
      Scenarios.report(Moves.snapshot(board, %{}, [first | Enum.to_list(0..2_499)]))
    end
  end

  defmodule Affected do
    @moduledoc false
    @behaviour Macaw.Live.Bench
    alias Macaw.Live.Test.{Moves, Scenarios}

    @impl true
    def name, do: "07 §2 an event bound into one of 40 cells"
    @impl true
    def setup, do: Moves.counting(Scenarios.context(), 40)
    @impl true
    def measure(surface),
      do: surface |> Moves.event("l#{Scenarios.item(1_000)}") |> Map.take([:reductions, :bytes])
  end

  defmodule Encode do
    @moduledoc false
    @behaviour Macaw.Live.Bench
    alias Macaw.Live.Test.{Moves, Scenarios}

    @impl true
    def name, do: "07 §10 the wire's encode, a sort of the 1,000-row table"
    # Each move sorts by the column the table's state doesn't, so every move re-renders
    # every row.
    @impl true
    def setup, do: Moves.table(Scenarios.context())
    @impl true
    def measure(table), do: table |> Moves.sort() |> Map.take([:reductions, :bytes])
  end

  defmodule EventCost do
    @moduledoc false
    @behaviour Macaw.Live.Bench
    alias Macaw.Live.Test.{Moves, Scenarios}

    @impl true
    def name, do: "07 §6 an event affecting one of 400 cells"
    @impl true
    def setup, do: Moves.counting(Scenarios.context(), 400)
    @impl true
    def measure(surface),
      do: surface |> Moves.event("l#{Scenarios.item(1_000)}") |> Map.take([:reductions, :bytes])
  end

  defmodule Boundary do
    @moduledoc false
    @behaviour Macaw.Live.Bench
    alias Macaw.Live.Test.{Moves, Scenarios}

    @impl true
    def name, do: "07 §5 the process boundary"

    # The 50,000-item grid is mounted once; each run reads its crossing and a pooled
    # surface's words at eight readers.
    @impl true
    def setup do
      context = Scenarios.context()
      %{context: context, grid: Moves.mount(context, :grid, 50_000, ceiling: 60_000)}
    end

    @impl true
    def measure(%{context: context, grid: grid}) do
      crossing = Moves.crossing(grid)
      pooled = Moves.pooled(context, 8, 50_000)

      %{
        reductions: %{value_50_000_send: crossing.reductions},
        flat: %{
          delivery_500: Moves.batch_words(Moves.table_delivery(500)),
          delivery_50_000: Moves.batch_words(Moves.table_delivery(50_000)),
          turn_500: Moves.turn_words(500),
          turn_50_000: Moves.turn_words(50_000),
          value_50_000: crossing.words,
          pooled_page_8: pooled.page,
          pooled_cell_8: hd(pooled.cells)
        }
      }
    end
  end

  defmodule Idle do
    @moduledoc false
    @behaviour Macaw.Live.Bench
    alias Macaw.Live.Test.{Host, Scenarios}

    @impl true
    def name, do: "07 §7 an idle surface over ten minutes"

    @impl true
    def setup do
      context = Scenarios.context()
      {:ok, view, _html} = Host.visit(context, [{{:status, "idle"}, [debounce: 0]}])
      Host.settle(view)
      %{view: view, clock: context.clock}
    end

    @impl true
    def measure(%{view: view, clock: clock}) do
      {:reductions, before} = Process.info(view.pid, :reductions)
      Macaw.Live.Clock.Manual.advance(clock, 600_000)
      {:reductions, after_idle} = Process.info(view.pid, :reductions)
      %{reductions: %{page: after_idle - before}}
    end
  end
end
