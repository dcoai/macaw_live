defmodule Macaw.Live.Test.Scenarios do
  @moduledoc false
  # The bench scenarios of spec/07 §1, §4 and §5 (`Macaw.Live.Bench`, §8), over the moves the
  # tests pin their bounds on (`Macaw.Live.Test.Moves`). Each scenario's setup mounts what
  # it measures under a supervisor and a manual clock of its own, starting the test
  # endpoint and the reports registry when no suite has, so `mix macaw_live.bench` runs
  # them outside ExUnit's run.

  alias Macaw.Data.Clock.Manual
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
    def name, do: "07 §10 the wire's encode, every row of the 1,000-row table changed"
    # Each move sets every row's time to one no move before it set, so every move draws
    # and sends every row again.
    @impl true
    def setup, do: Moves.table(Scenarios.context())
    @impl true
    def measure(table) do
      at = DateTime.add(~U[2020-01-01 00:00:00Z], Scenarios.item(1_000_000) + 1)
      table |> Moves.rewrite(at) |> Map.take([:reductions, :bytes])
    end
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

  @doc false
  # spec/07 §11: a `rows:`-row polled time series (`Macaw.Live.Test.Series`, 1,000,000 by
  # default) read by `pages:` pages in three overlapping sliding windows (the last hour,
  # two hours and an hour and a half), each its own surface, connected and settled; then
  # `polls:` polls of the clock's `tick:`, each measured: the source's reads (`calls`) and
  # the rows they answered, the reductions of the pages, the managers and the whole node,
  # and after the last each page's process memory and the binary bytes it references.
  # `answer_first: true` holds each poll's order still (`poll/4`).
  def managed_series(context, opts \\ []) do
    pages = Keyword.get(opts, :pages, 10)
    polls = Keyword.get(opts, :polls, 3)
    rows = Keyword.get(opts, :rows, 1_000_000)
    windows = [%{last: 3_600}, %{last: 7_200}, %{last: 5_400}]
    me = self()
    run = System.unique_integer([:positive])

    views =
      for p <- 1..pages do
        surfaces = for i <- 1..length(windows), do: "ms#{run}p#{p}w#{i}"

        mounts =
          for {s, w} <- Enum.zip(surfaces, windows),
              do: {{:series, s}, [notify: me, rows: rows, debounce: 0, window: w]}

        {:ok, view, _html} = Macaw.Live.Test.Host.visit(context, mounts)
        Macaw.Live.Test.Host.settle(view)
        view
      end

    Enum.each(views, &Macaw.Live.Test.Host.settle/1)
    _ = series_reads()

    measured =
      for _poll <- 1..polls do
        managers = managers(views)
        pids = Enum.map(views, & &1.pid) ++ managers
        before = Map.new(pids, &{&1, reductions(&1)})
        finished0 = finished(managers)
        {node0, _} = :erlang.statistics(:reductions)
        poll(context.clock, views, managers, opts[:answer_first] == true)
        Enum.each(views, &Macaw.Live.Test.Host.settle/1)
        {node1, _} = :erlang.statistics(:reductions)
        reads = series_reads()
        spent = fn group -> group |> Enum.map(&(reductions(&1) - before[&1])) |> Enum.sum() end
        finished1 = finished(managers)

        %{
          calls: length(reads),
          rows: Enum.sum(reads),
          finishes: finished1.count - finished0.count,
          finishing: finished1.reductions - finished0.reductions,
          reductions: %{
            pages: spent.(Enum.map(views, & &1.pid)),
            managers: spent.(managers),
            node: node1 - node0
          }
        }
      end

    memory =
      for view <- views do
        :erlang.garbage_collect(view.pid)
        {:memory, bytes} = Process.info(view.pid, :memory)
        {:binary, binaries} = Process.info(view.pid, :binary)
        %{memory: bytes, binary: binaries |> Enum.map(&elem(&1, 1)) |> Enum.sum()}
      end

    %{polls: measured, memory: memory, managers: length(managers(views))}
  end

  # One poll: the clock moved a tick, which fires the manager's poll and every page's
  # sliding-window tick at one instant. In which order each page takes its tick and the
  # poll's publication is the scheduler's: a page moving its windows first finishes them
  # at the publication before and again at the poll's, one taking the publication first
  # finishes them once, so the windows finished a poll ran 3 to 12 (#93). With
  # `answer_first`, the order is held still: the pages suspended while the manager reads
  # and publishes the poll's answer, so each page then moves its windows over it and each
  # window is finished once. Without it, the order is left to the scheduler, as a host's
  # is (the bench).
  defp poll(clock, _views, _managers, false), do: Manual.advance(clock, 1_000)

  defp poll(clock, views, managers, true) do
    Enum.each(views, &:sys.suspend(&1.pid, :infinity))
    calls = calls(managers)
    Manual.advance(clock, 1_000)

    # The poll's read made, its turn answered and its work published: a message to the
    # manager each, no clock.
    Macaw.Live.Test.Host.until(fn ->
      calls(managers) > calls and
        Enum.all?(managers, fn pid ->
          match?(
            {:ok, %{turns: [], work: false}},
            Macaw.Data.Manager.info(pid, :infinity)
          )
        end)
    end)

    Enum.each(views, &:sys.resume(&1.pid, :infinity))
  end

  defp calls(managers) do
    Enum.sum(
      for pid <- managers do
        {:ok, %{calls: calls}} = Macaw.Data.Manager.info(pid, :infinity)
        calls
      end
    )
  end

  # The source managers the pages read, each once; none before managers ran pages' reads.
  defp managers(views) do
    views
    |> Enum.flat_map(fn view ->
      case Macaw.Live.Test.Host.page(view) do
        %{sources: sources} -> Enum.map(sources, fn {_key, %{pid: pid}} -> pid end)
        _monitors -> []
      end
    end)
    |> Enum.uniq()
  end

  # The asks the managers' readers finished, and what finishing them cost, summed.
  defp finished(managers) do
    Enum.reduce(managers, %{count: 0, reductions: 0}, fn pid, acc ->
      {:ok, %{finished: f}} = Macaw.Data.Manager.info(pid, :infinity)
      %{count: acc.count + f.count, reductions: acc.reductions + f.reductions}
    end)
  end

  defp reductions(pid) do
    case Process.info(pid, :reductions) do
      {:reductions, n} -> n
      nil -> 0
    end
  end

  # The time series' reads since the last call, the rows each answered.
  defp series_reads do
    receive do
      {:series, rows, _window} -> [rows | series_reads()]
    after
      0 -> []
    end
  end

  @doc false
  # spec/07 §12: `pages` pages each mounting the `:derived` fixture (two derived sources
  # over services and metrics, metrics of `metrics:` rows), one change a step pushed to
  # metrics: per step the node's, the pages' and the derived process's reductions, the
  # derived sources' runs, and the pages' memory after.
  def managed_derived(context, opts \\ []) do
    pages = Keyword.get(opts, :pages, 10)
    steps = Keyword.get(opts, :steps, 3)
    rows = Keyword.get(opts, :metrics, 500)
    run = System.unique_integer([:positive])
    mount = [derived: :engine, debounce: 0, metrics: rows]

    views =
      for p <- 1..pages do
        {:ok, view, _html} =
          Macaw.Live.Test.Host.visit(context, [{{:derived, "md#{run}p#{p}"}, mount}])

        Macaw.Live.Test.Host.settle(view)
        view
      end

    Manual.advance(context.clock, 0)
    Enum.each(views, &Macaw.Live.Test.Host.settle/1)
    derived = derived(views)

    measured =
      for step <- 1..steps do
        pids = Enum.map(views, & &1.pid)
        before = Map.new(pids ++ derived, &{&1, reductions(&1)})
        runs = runs(derived)
        {node0, _} = :erlang.statistics(:reductions)

        {:ok, change} =
          Macaw.Data.Delivery.new(
            [%{"t" => Fixtures.now(), "v" => 1.0, "host" => "m#{run}s#{step}"}],
            types: %{"t" => :time, "v" => :number, "host" => :category}
          )

        Macaw.Live.Test.Host.push(hd(views), "metrics", change)
        Enum.each(views, &Macaw.Live.Test.Host.settle/1)
        Manual.advance(context.clock, 0)
        Enum.each(views, &Macaw.Live.Test.Host.settle/1)
        {node1, _} = :erlang.statistics(:reductions)
        spent = fn group -> group |> Enum.map(&(reductions(&1) - before[&1])) |> Enum.sum() end

        %{
          runs: runs(derived) - runs,
          reductions: %{node: node1 - node0, pages: spent.(pids), derived: spent.(derived)}
        }
      end

    memory =
      for view <- views do
        :erlang.garbage_collect(view.pid)
        {:memory, bytes} = Process.info(view.pid, :memory)
        {:binary, binaries} = Process.info(view.pid, :binary)
        %{memory: bytes, binary: binaries |> Enum.map(&elem(&1, 1)) |> Enum.sum()}
      end

    %{steps: measured, memory: memory, derived: length(derived), views: views}
  end

  # The derived processes the pages joined, each once.
  defp derived(views) do
    views
    |> Enum.flat_map(fn view ->
      for {_surface, %{pid: pid}} <- Macaw.Live.Test.Host.page(view).derived, do: pid
    end)
    |> Enum.uniq()
  end

  # The derived sources' runs, summed over the processes.
  defp runs(derived) do
    for pid <- derived,
        {:ok, info} <- [Macaw.Live.Derived.info(pid, :infinity)],
        {_path, n} <- Macaw.Data.Derived.Engine.runs(info.engine),
        reduce: 0,
        do: (sum -> sum + n)
  end

  defmodule ManagedDerived do
    @moduledoc false
    @behaviour Macaw.Live.Bench
    alias Macaw.Live.Test.Scenarios

    @impl true
    def name, do: "07 §12 a derived source over a 500-row input, 10 pages, a change"
    @impl true
    def setup, do: Scenarios.context()

    @impl true
    def measure(context) do
      m = Scenarios.managed_derived(context, pages: 10, steps: 1)
      [step] = m.steps
      page = Enum.max_by(m.memory, & &1.memory)

      %{
        reductions: Map.put(step.reductions, :runs, step.runs),
        flat: %{page_memory_bytes: page.memory, page_binary_bytes: page.binary}
      }
    end
  end

  defmodule ManagedSeries do
    @moduledoc false
    @behaviour Macaw.Live.Bench
    alias Macaw.Live.Test.Scenarios

    @impl true
    def name, do: "07 §11 a 1,000,000-row polled series, 10 pages, 3 windows, a poll"
    @impl true
    def setup, do: Scenarios.context()

    @impl true
    def measure(context) do
      m = Scenarios.managed_series(context, pages: 10, polls: 1)
      [poll] = m.polls
      page = Enum.max_by(m.memory, & &1.memory)

      %{
        reductions:
          Map.merge(poll.reductions, %{
            calls: poll.calls,
            rows: poll.rows,
            finishes: poll.finishes,
            finishing: poll.finishing
          }),
        flat: %{page_memory_bytes: page.memory, page_binary_bytes: page.binary}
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
      Macaw.Data.Clock.Manual.advance(clock, 600_000)
      {:reductions, after_idle} = Process.info(view.pid, :reductions)
      %{reductions: %{page: after_idle - before}}
    end
  end
end
