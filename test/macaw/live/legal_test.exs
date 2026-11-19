defmodule Macaw.Live.LegalTest do
  # Legal values from the data (spec/01 §5.2): a write to a `values_from` state is judged
  # against what its source holds now, read for the written states alone. Every wait is on
  # a message or a round trip, never a sleep.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Live.Test.Work
  alias Macaw.State.Persistence.Session

  setup :start_live

  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  defp mw(instance, value),
    do: %{"mw" => JSON.encode!(%{"instance" => instance, "name" => "pick", "value" => value})}

  defp pick(view, s, state, value) do
    render_hook(view, "mw-event", mw("#{s}-picker_#{state}", %{"v" => value}))
    :ok
  end

  defp values(view, s), do: page(view).surfaces[s].state.values

  # The host's call of the event a picker sends, applied by §5's path from step 3.
  defp applied(view, s, state, value) do
    {:ok, event} =
      Macaw.Data.Event.new(
        name: "pick",
        instance: "#{s}-picker_#{state}",
        value: %{"v" => value},
        initiator: :visitor,
        time: Macaw.Live.Test.Fixtures.now()
      )

    run(view, fn socket ->
      case Macaw.Live.apply(socket, s, event) do
        {:ok, socket} -> {:ok, socket}
        {:error, faults} -> {{:error, faults}, socket}
      end
    end)
  end

  # The sources fetched since the last call, in order.
  defp fetched(names) do
    receive do
      {:fetched, name, _params, _now} -> fetched([name | names])
    after
      0 -> Enum.reverse(names)
    end
  end

  # live-proc-event-legal-rule
  @tag verifies: ["spec/01-processes.md#live-proc-event-legal-rule"]
  test "connected, a live write of a value a values_from state's data holds is applied and one it doesn't hold is refused with {:not_allowed, value}, on the page's own state and on a :session state the visit applies; only the written states' sources are read",
       context do
    # Its body is a function of its own: a fun in a test this long names an atom too long.
    legal(context)
  end

  defp legal(context) do
    s = unique("legal")
    env = [notify: self(), session_persistence: [module: Session, carrier: %{}]]
    {:ok, view, _html} = visit(context, [{{:legal, s}, env}])
    settle(view)
    # The surface binds no cell to a source, so nothing was fetched at mount.
    assert fetched([]) == []

    # The page's own state: a host the services hold is applied, through the client's event
    # and the host's call alike, each a lookup of services alone.
    :ok = pick(view, s, "host", "a")
    settle(view)
    assert values(view, s)["host"] == "a"
    assert fetched([]) == ["services"]

    assert applied(view, s, "host", "c") == :ok
    assert values(view, s)["host"] == "c"
    assert fetched([]) == ["services"]

    # One they don't hold is refused, nothing applied.
    assert applied(view, s, "host", "zz") ==
             {:error, [{[:state, "host"], {:not_allowed, "zz"}}]}

    assert values(view, s)["host"] == "c"
    assert fetched([]) == ["services"]

    :ok = pick(view, s, "host", "zz")
    settle(view)
    assert values(view, s)["host"] == "c"

    # A declared value of the hosts source is read from its schema, with no fetch.
    assert applied(view, s, "kind", "b") == :ok
    assert values(view, s)["kind"] == "b"
    assert fetched([]) == ["services"]

    # A :session state, the visit's to apply: its legal values travel with the event.
    %{pid: visit} = page(view).scopes.visit
    :ok = pick(view, s, "menu", "b")
    until(fn -> values(view, s)["menu"] == "b" end)
    {:ok, info} = Macaw.Live.Visit.info(visit)
    assert info.values["menu"] == "b"
    assert info.faults == []

    # A refused one changes nothing there; the next write, sent after it by the same page,
    # lands after it is judged.
    :ok = pick(view, s, "menu", "zz")
    :ok = pick(view, s, "menu", "a")
    until(fn -> values(view, s)["menu"] == "a" end)
    {:ok, info} = Macaw.Live.Visit.info(visit)
    assert info.faults == [[{[:state, "menu"], {:not_allowed, "zz"}}]]

    # Only the written states' sources were read: never the four the pickers don't write.
    rest = fetched([])
    assert rest != [] and Enum.uniq(rest) == ["services"]
  end

  # Measured 2026-11-19 and pinned, counted (`Macaw.Live.Test.Work.gate/1`) in a process of
  # its own: the handler's path over the page's socket for an event writing `kind`, whose
  # legal values are the hosts source's declared ones, read in the handler's process, cost
  # 2,220 reductions on `:legal_alone` and 2,360 on `:legal` (the larger state's apply and
  # pulse, not its read); the read of those values itself (`Macaw.Live.Page.Legal.read/3`),
  # one lookup of the hosts source, 398 on both.
  @legal_event 4_500
  @legal_read 800

  # live-proc-event-legal-cost
  @tag verifies: ["spec/01-processes.md#live-proc-event-legal-cost"]
  test(
    "an event writing one values_from state costs one lookup of its source: the read counts the same within 2 % whether or not the surface declares four more values_from states, over four other sources, that the event doesn't write, and the handler's reductions are pinned",
    context,
    do: cost(context)
  )

  defp cost(context) do
    spent =
      for fixture <- [:legal_alone, :legal], into: %{} do
        s = unique("cost")
        {:ok, view, _html} = visit(context, [{{fixture, s}, [notify: self()]}])
        settle(view)
        socket = ask(view, & &1)
        params = mw("#{s}-picker_kind", %{"v" => "b"})

        {handled, {:halt, after_event}} =
          Work.gate(fn -> Macaw.Live.Page.handle_event("mw-event", params, socket) end)

        # Applied, and nothing fetched: the one lookup is the hosts source's description.
        assert Macaw.Live.Page.get(after_event).surfaces[s].state.values["kind"] == "b"
        assert fetched([]) == []

        held = Macaw.Live.Page.get(socket).surfaces[s]
        {:ok, event} = Macaw.State.event(held.validated, params, Macaw.Live.Test.Fixtures.now())
        writes = Macaw.Live.Page.Legal.writes(held.state, event)

        {read, {:ok, legal, _held}} =
          Work.gate(fn ->
            Macaw.Live.Page.Legal.read(held, writes, Macaw.Live.Test.Fixtures.now())
          end)

        assert legal == %{"kind" => MapSet.new(["a", "b", "c"])}
        {fixture, %{handled: handled, read: read}}
      end

    for {_fixture, %{handled: handled, read: read}} <- spent do
      assert handled <= @legal_event
      assert read <= @legal_read
    end

    assert abs(spent.legal.read - spent.legal_alone.read) <= 0.02 * spent.legal_alone.read
  end
end
