defmodule Macaw.Live.SharedTest do
  # The `:shared` owner (spec/04 §4), on the manual clock: its linger is a timer a test
  # fires by advancing it, and every wait is a round trip, never a sleep.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Live.Clock.Manual
  alias Macaw.Live.{Notify, Shared}

  setup :start_live

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  defp mw(instance, value) do
    %{"mw" => JSON.encode!(%{"instance" => instance, "name" => "pick", "value" => value})}
  end

  defp pick(view, s, pick, note) do
    render_hook(view, "mw-event", mw("#{s}-picker", %{"pick" => pick, "note" => note}))
    :ok
  end

  defp values(view, s), do: Macaw.Live.Test.Host.page(view).surfaces[s].state.values

  defp owner(view) do
    [{_key, entry}] = Map.to_list(page(view).mirrors)
    entry.pid
  end

  defp until(fun, n \\ 100_000) do
    cond do
      fun.() -> :ok
      n == 0 -> flunk("never held")
      true -> until(fun, n - 1)
    end
  end

  defp unmount(view, surface) do
    :ok =
      run(view, fn socket ->
        {:ok, socket} = Macaw.Live.unmount(socket, surface)
        {:ok, socket}
      end)
  end

  # Every publication the owner made, in order, as the test heard them on its topic.
  defp published do
    receive do
      {:macaw_live, :edge, _key, seq, values} -> [{seq, values} | published()]
    after
      0 -> []
    end
  end

  # test: live-edges-shared-rule
  @tag verifies: ["spec/04-cross-process.md#live-edges-shared-rule"]
  test "two viewers of a shared surface see one selection; events from both are applied in the owner's arrival order and every viewer's state equals the owner's after each publication; a viewer's other writes stay its own; a second version of the surface gets its own owner; the owner lingers after the last viewer and a crashed owner is rejoined at its initial values",
       context do
    # Its body is a function of its own: a fun in a test this long names an atom too long.
    shared(context)
  end

  defp shared(context) do
    s = unique("w")
    {:ok, a, _html} = visit(context, [{{:wall, s}, []}])
    {:ok, b, _html} = visit(context, [{{:wall, s}, []}])
    pid = owner(a)
    assert owner(b) == pid
    {:ok, info} = Shared.info(pid)
    assert info.viewers == 2 and info.values == %{"pick" => "none"}
    :ok = Notify.subscribe(context.live, Shared.topic(context.live, info.key))

    # No viewer applies a :shared write itself: with the owner held, the writer's own
    # state is unchanged; its other write is its own at once.
    :sys.suspend(pid)
    pick(a, s, "x", "from a")
    assert values(a, s)["pick"] == "none" and values(a, s)["note"] == "from a"
    :sys.resume(pid)
    until(fn -> values(a, s)["pick"] == "x" and values(b, s)["pick"] == "x" end)

    # Events from both, applied in the owner's arrival order; after each publication every
    # viewer's state equals the owner's.
    for {view, value} <- [{b, "y"}, {a, "z"}, {b, "x"}] do
      pick(view, s, value, if(view == a, do: "from a", else: "from b"))
      until(fn -> values(a, s)["pick"] == value and values(b, s)["pick"] == value end)
      {:ok, now} = Shared.info(pid)
      assert now.values == %{"pick" => value}
    end

    assert [
             {s1, %{"pick" => "x"}},
             {s2, %{"pick" => "y"}},
             {s3, %{"pick" => "z"}},
             {s4, %{"pick" => "x"}}
           ] =
             published()

    assert [s2, s3, s4] == [s1 + 1, s1 + 2, s1 + 3]
    # Each viewer's other writes stay its own; the shared label renders the shared value.
    assert values(a, s)["note"] == "from a" and values(b, s)["note"] == "from b"
    assert render(a) =~ ">x<"

    # A value the declaration refuses changes nothing and is reported by the owner.
    pick(a, s, "nope", "from a")
    until(fn -> match?({:ok, %{faults: [_]}}, Shared.info(pid)) end)
    assert values(b, s)["pick"] == "x"

    # A second version of the surface gets its own owner.
    {:ok, c, _html} = visit(context, [{{:wall2, s}, []}])
    assert owner(c) != pid
    assert values(c, s)["pick"] == "none"

    # A crashed owner is restarted by Owners at its initial values and rejoined.
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    until(fn -> owner(a) not in [nil, pid] and owner(b) == owner(a) end)
    until(fn -> values(a, s)["pick"] == "none" and values(b, s)["pick"] == "none" end)
    restarted = owner(a)

    # The owner lingers 60,000 ms after the last viewer leaves, so a reload finds it.
    for view <- [a, b], do: unmount(view, s)
    until(fn -> match?({:ok, %{viewers: 0}}, Shared.info(restarted)) end)
    watch = Process.monitor(restarted)
    Manual.advance(context.clock, 59_999)
    assert {:ok, _info} = Shared.info(restarted)
    Manual.advance(context.clock, 1)
    assert_receive {:DOWN, ^watch, :process, ^restarted, :normal}
  end

  test "the HTTP request's render reads a running owner's values and starts nothing", context do
    s = unique("h")
    {:ok, a, _html} = visit(context, [{{:wall, s}, []}])
    pick(a, s, "y", "n")
    until(fn -> values(a, s)["pick"] == "y" end)
    owners = DynamicSupervisor.count_children(Macaw.Live.Supervisor.child(context.live, :owners))
    html = static(context, [{{:wall, s}, []}])
    assert html =~ ">y<"

    assert DynamicSupervisor.count_children(Macaw.Live.Supervisor.child(context.live, :owners)) ==
             owners
  end
end
