defmodule Macaw.Live.DerivedTest do
  # Derived sources as managed sources (spec/03 §3.1, dco-tek/macaw/macaw#108): one process
  # runs a surface's derived sources for every page that mounts it, its outputs read
  # through managers of their own, on the manual clock.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Data.Delivery
  alias Macaw.Data.Derived.Engine
  alias Macaw.Data.Manager
  alias Macaw.Live.Derived
  alias Macaw.Data.Clock.Manual
  alias Macaw.Live.Manager.Read
  alias Macaw.Live.Test.{Fixtures, Moves}

  setup :start_live

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  defp holds(pid, chunks) do
    held = Moves.binaries(pid)
    held -- (held -- chunks)
  end

  defp metrics(host) do
    {:ok, delivery} =
      Delivery.new([%{"t" => Fixtures.now(), "v" => 1.0, "host" => host}],
        types: %{"t" => :time, "v" => :number, "host" => :category}
      )

    delivery
  end

  @tag verifies: ["spec/03-live-data.md#live-data-derived-rule"]
  test "a derived source's output is computed once for every page reading it, by one process over its inputs' managers, and read through one manager of its own; no page process holds a chunk of an input's or an output's table",
       context do
    {s, t} = {unique("da"), unique("db")}
    # Metrics of 500 rows, so an output's columns are binaries a process would share.
    opts = [derived: :engine, debounce: 0, metrics: 500]
    mounts = fn surface -> [{{:derived, surface}, opts}] end
    {:ok, one, _html} = visit(context, mounts.(s))
    {:ok, two, _html} = visit(context, mounts.(t))
    settle(one)
    settle(two)
    Manual.advance(context.clock, 0)
    settle(one)
    settle(two)
    assert render(one) =~ "Rows: 503 rows" and render(two) =~ "Rows: 503 rows"

    # One process for both pages, joined by each.
    %{pid: derived} = page(one).derived[s]
    assert %{pid: ^derived} = page(two).derived[t]
    {:ok, info} = Derived.info(derived, :infinity)
    assert Enum.sort(info.pages) == Enum.sort([one.pid, two.pid])
    runs = Engine.runs(info.engine)

    # A change of an input runs it once, and both pages draw its answer.
    push(one, "metrics", metrics("m1"))
    settle(one)
    settle(two)
    Manual.advance(context.clock, 0)
    settle(one)
    settle(two)
    {:ok, info} = Derived.info(derived, :infinity)
    assert Engine.runs(info.engine)[["both"]] == runs[["both"]] + 1
    assert render(one) =~ "Rows: 504 rows" and render(two) =~ "Rows: 504 rows"

    # Each output read through one manager, the same for both pages.
    outputs = fn view ->
      for {{name, _, _, _} = key, _} <- page(view).sources, name in ["both", "total"], do: key
    end

    assert Enum.sort(outputs.(one)) == Enum.sort(outputs.(two))
    assert length(outputs.(one)) == 2

    # The page holds reads of its outputs, never their rows, nor an input's.
    both = cell(one, "#{s}-both")
    assert %Read{drawn: :live} = read = both.assigns.deliveries["rows"]
    chunks = Moves.chunk_binaries(read)
    assert chunks != []
    assert holds(one.pid, chunks) == []

    for {_source, manager} <- info.inputs do
      {:ok, %{key: key}} = Manager.info(manager, :infinity)
      request = Macaw.Data.Source.Request.new!(now: Fixtures.now())

      {status, %Delivery{} = whole} =
        Manager.Reader.read(Macaw.Live.Supervisor.child(context.live, :managers), key, request)

      input = Read.of(context.live, key, request, false, status, whole)
      assert holds(one.pid, Moves.chunk_binaries(input)) == []
    end

    assert Enum.all?(Map.values(page(one).reads), &match?({_status, %Read{}}, &1))
  end

  @tag verifies: ["spec/03-live-data.md#live-data-derived-rule"]
  test "the derived process lingers after its last page leaves, then ends and leaves its inputs; a key names the engine's definitions and its inputs' managers, never what the engine holds",
       context do
    s = unique("dl")
    {:ok, view, _html} = visit(context, [{{:derived, s}, [derived: :engine, debounce: 0]}])
    settle(view)
    %{pid: derived} = page(view).derived[s]
    {:ok, info} = Derived.info(derived, :infinity)
    watch = Process.monitor(derived)

    :ok =
      run(view, fn socket ->
        {:ok, socket} = Macaw.Live.unmount(socket, s)
        {:ok, socket}
      end)

    {:ok, %{pages: []}} = Derived.info(derived, :infinity)
    Manual.advance(context.clock, 5_000)
    await({:DOWN, ^watch, :process, ^derived, :normal})

    for {source, manager} <- info.inputs do
      {:ok, %{readers: readers}} = Manager.info(manager, :infinity)
      refute Enum.any?(Map.values(readers), &({:input, source} in &1))
    end

    # The key is the engine's definition: a fresh engine of the same definitions, and one
    # that has run, share it.
    inputs = [{"services", {"services", "e", "r", nil}}]
    ran = Engine.run(Fixtures.engine(), 0)
    assert Derived.key(Fixtures.engine(), inputs) == Derived.key(ran, inputs)
    refute Derived.key(Fixtures.engine(), inputs) == Derived.key(Fixtures.engine(), [])
  end

  # spec/07 §12: a derived source over a 500-row input read by 10 pages.
  @tag verifies: ["spec/07-performance.md#live-perf-derived-rule"]
  @tag timeout: 300_000
  test "a derived source over a 500-row input read by 10 pages runs once a change in one process, its two derived sources once each, the pages' reductions at most 150,000",
       context do
    m = Macaw.Live.Test.Scenarios.managed_derived(context, pages: 10, steps: 2)
    assert m.derived == 1

    for step <- m.steps do
      assert step.runs == 2, inspect(step)
      assert step.reductions.pages <= 150_000, inspect(step)
    end
  end
end
