defmodule Macaw.Live.PoolTest do
  # Cross-page pools (spec/03 §6), on the manual clock: a pool's linger is a timer a test
  # fires by advancing it, and every wait is a round trip, never a sleep.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Data.{Delivery, Event}
  alias Macaw.Live.Clock.Manual
  alias Macaw.Live.{Page, Pool}

  setup :start_live

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  defp flush(tag) do
    receive do
      message when elem(message, 0) == tag -> [message | flush(tag)]
    after
      0 -> []
    end
  end

  defp apply_event(view, surface, value) do
    {:ok, event} =
      Event.new(
        name: "pick",
        instance: "#{surface}-picker",
        value: value,
        initiator: :system,
        time: Macaw.Live.Test.Fixtures.now()
      )

    :ok =
      run(view, fn socket ->
        {:ok, socket} = Macaw.Live.apply(socket, surface, event)
        {:ok, socket}
      end)
  end

  defp unmount(view, surface) do
    :ok =
      run(view, fn socket ->
        {:ok, socket} = Macaw.Live.unmount(socket, surface)
        {:ok, socket}
      end)
  end

  # The rows a cell's slot is handed, as the page holds them.
  defp rows(view, surface, cell) do
    ask(view, fn socket ->
      page = Page.get(socket)
      entry = Macaw.Live.Data.entry(page, page.surfaces[surface], cell)

      case entry.deliveries["rows"] do
        nil -> nil
        delivery -> length(Delivery.rows!(delivery))
      end
    end)
  end

  # The page's one pool and its entry.
  defp pool(view) do
    [{key, entry}] = Map.to_list(page(view).pools)
    {key, entry}
  end

  # Round trips to the view until `ok?` holds, never a sleep.
  defp until(fun, n \\ 100_000) do
    cond do
      fun.() -> :ok
      n == 0 -> flunk("never held")
      true -> until(fun, n - 1)
    end
  end

  defp fetched(name) do
    for {:requested, ^name, request} <- flush(:requested), do: request
  end

  # test: live-data-pool-pages-rule
  @tag verifies: ["spec/03-live-data.md#live-data-pool-pages-rule"]
  test "two pages making one viewer-independent request cost one fetch, with the anonymous viewer, at the larger of their budgets, each page receiving its own reduction; a viewer-dependent source is fetched per page; a sliding window shares one pool across pages at different nows; a missed broadcast is caught up from current/1; the pool lingers after the last page leaves and then unsubscribes; a crashed pool is rejoined",
       context do
    # Its body is a function of its own: a fun in a test this long names an atom too long.
    pool_pages(context)
  end

  defp pool_pages(context) do
    s = unique("p")
    {:ok, a, _html} = visit(context, [{{:independent, s}, [notify: self(), viewer: "alice"]}])
    {:ok, b, _html} = visit(context, [{{:independent, s}, [notify: self(), viewer: "bob"]}])
    settle(a)
    settle(b)

    # Page b reads at a larger budget: the pool fetches at it.
    apply_event(b, s, %{"budget" => 3})
    until(fn -> rows(a, s, "tally") == 2 and rows(b, s, "tally") == 3 end)
    {key, entry_a} = pool(a)
    {^key, entry_b} = pool(b)
    assert entry_a.pid == entry_b.pid
    {:ok, info} = Pool.info(entry_a.pid)
    assert info.budget == 3 and map_size(info.readers) == 2
    flush(:requested)
    flush(:fetched)

    # A change of the pooled source costs one fetch for both pages, at the larger budget
    # and with the anonymous viewer; each page reduces it to its own budget.
    # Its answer is the rows it held, so nothing is broadcast: propagation stops at the pool.
    :ok = Macaw.Live.notify(context.live, "shared")
    assert_receive {:requested, "shared", %{viewer: nil, budget: 3}}
    settle(a)
    settle(b)
    {:ok, after_notify} = Pool.info(entry_a.pid)
    assert after_notify.seq == info.seq
    assert fetched("shared") == []
    assert rows(a, s, "tally") == 2 and rows(b, s, "tally") == 3

    # A viewer-dependent source is fetched by each page, with its own viewer.
    :ok = Macaw.Live.notify(context.live, "services")
    clock = context.clock
    Manual.advance(clock, 250)
    settle(a)
    settle(b)
    viewers = "services" |> fetched() |> Enum.map(& &1.viewer) |> Enum.sort()
    assert viewers == ["alice", "bob"]

    # A missed broadcast: one past the next is a gap, caught up from current/1.
    {:ok, %{seq: now_seq}} = Pool.info(entry_a.pid)
    send(a.pid, {:macaw_live, :pool, key, now_seq + 5, :not_a_delivery})
    {^key, caught} = pool(a)
    assert caught.mirror.seq == now_seq
    assert %Delivery{} = caught.mirror.values["delivery"]
    assert rows(a, s, "tally") == 2

    # A sliding window shares one pool across pages at different nows.
    apply_event(a, s, %{"window" => %{last: 60}, "budget" => 2})
    Manual.advance(clock, 400)
    apply_event(b, s, %{"window" => %{last: 60}, "budget" => 3})
    {slid, slid_a} = pool(a)
    {^slid, slid_b} = pool(b)
    assert slid != key and slid_a.pid == slid_b.pid
    until(fn -> rows(a, s, "tally") == 2 and rows(b, s, "tally") == 3 end)

    # A crashed pool is restarted by Owners and rejoined; its readers' deliveries come back.
    ref = Process.monitor(slid_a.pid)
    Process.exit(slid_a.pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _pid, :killed}
    until(fn -> elem(pool(a), 1).pid not in [nil, slid_a.pid] end)
    {^slid, rejoined} = pool(a)
    assert Process.alive?(rejoined.pid)
    until(fn -> not elem(pool(a), 1).loading end)
    assert rows(a, s, "tally") == 2

    # The pool lingers 5,000 ms after its last page leaves, then stops and unsubscribes.
    flush(:unsubscribed)
    pid = elem(pool(b), 1).pid
    until(fn -> elem(pool(b), 1).pid == pid and match?({:ok, _}, Pool.info(pid)) end)
    watch = Process.monitor(pid)
    for view <- [a, b], do: unmount(view, s)
    until(fn -> match?({:ok, %{readers: r}} when r == %{}, Pool.info(pid)) end)
    Manual.advance(clock, 4_999)
    assert {:ok, _info} = Pool.info(pid)
    Manual.advance(clock, 1)
    assert_receive {:DOWN, ^watch, :process, ^pid, :normal}
    assert_receive {:unsubscribed, "shared"}
  end

  test "a reader of a pool its page leaves at unmount leaves the pool, the page unsubscribed",
       context do
    s = unique("u")
    {:ok, view, _html} = visit(context, [{{:independent, s}, [notify: self()]}])
    settle(view)
    {_key, entry} = pool(view)

    unmount(view, s)
    assert page(view).pools == %{}
    until(fn -> match?({:ok, %{readers: r}} when r == %{}, Pool.info(entry.pid)) end)
    assert render(view) =~ "<main>"
  end
end
