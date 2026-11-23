defmodule Macaw.Live.EdgeTest do
  # The edge protocol (spec/04 §1): an owner's sequence and a mirror's rules, over
  # generated interleavings of publications, losses, repeats, joins and owner restarts, and
  # the extla model of the protocol over every ordering.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Macaw.Live.Test.Host, only: [await: 1]

  alias Macaw.Live.Edge
  alias Macaw.Live.Edge.Mirror
  alias Macaw.Live.Test.Fixtures

  doctest Macaw.Live.Edge
  doctest Macaw.Live.Edge.Mirror

  # A run of the protocol: the owner, its restarts' channels and the mirror. `channels` is
  # each owner's messages to the mirror in order, the oldest owner's first, a restarted
  # owner's predecessor's ending in its `:down`; `history` the owner's values at each
  # sequence it published or joined at.
  defp start do
    owner = Edge.new("wall", %{"n" => 0}, seq: 0)

    %{
      owner: owner,
      mirror: Mirror.new("wall", Edge.current(owner)),
      channels: [[]],
      history: %{0 => %{"n" => 0}},
      published: 0,
      applied: []
    }
  end

  defp step(run, {:change, n}) do
    case Edge.publish(run.owner, %{"n" => n}) do
      {owner, nil} ->
        # An unchanged owner publishes nothing.
        assert owner == run.owner
        assert run.owner.values["n"] == n
        run

      {owner, {:macaw_live, :edge, "wall", seq, changed}} ->
        assert seq == run.owner.seq + 1 and changed == %{"n" => n}
        channels = List.update_at(run.channels, -1, &(&1 ++ [{:pub, seq, changed}]))

        %{
          run
          | owner: owner,
            channels: channels,
            history: Map.put(run.history, seq, owner.values),
            published: run.published + 1
        }
    end
  end

  # The owner ends and is restarted at its initial values, its sequence past every one its
  # predecessor published; the predecessor's `:DOWN` follows what it sent.
  defp step(run, :restart) do
    owner = Edge.new("wall", %{"n" => 0}, seq: run.owner.seq + 1_000)
    channels = List.update_at(run.channels, -1, &(&1 ++ [:down])) ++ [[]]

    %{
      run
      | owner: owner,
        channels: channels,
        history: Map.put(run.history, owner.seq, owner.values)
    }
  end

  # A publication lost; a monitor's `:DOWN` never is.
  defp step(run, {:lose, i}),
    do:
      on_channel(run, i, fn
        [{:pub, _s, _v} | rest] -> {nil, rest}
        c -> {nil, c}
      end)

  defp step(run, {:repeat, i}),
    do:
      on_channel(run, i, fn
        [{:pub, _s, _v} = m | rest] -> {nil, [m, m | rest]}
        c -> {nil, c}
      end)

  defp step(run, {:take, i}) do
    case pick(run, i) do
      nil ->
        run

      {index, [message | rest]} ->
        run = %{run | channels: List.replace_at(run.channels, index, rest)}
        taken(run, message)
    end
  end

  defp on_channel(run, i, fun) do
    case pick(run, i) do
      nil ->
        run

      {index, channel} ->
        {nil, channel} = fun.(channel)
        %{run | channels: List.replace_at(run.channels, index, channel)}
    end
  end

  # A channel that holds a message, chosen by `i`.
  defp pick(run, i) do
    held = for {c, index} <- Enum.with_index(run.channels), c != [], do: {index, c}
    if held == [], do: nil, else: Enum.at(held, rem(i, length(held)))
  end

  defp taken(run, :down), do: rejoined(run)

  defp taken(run, {:pub, seq, values}) do
    case Mirror.take(run.mirror, seq, values) do
      {:applied, mirror, changed} ->
        # The next sequence: nothing applied twice or skipped, and the mirror equals the
        # owner's values at it.
        assert seq == run.mirror.seq + 1 and changed == values
        assert mirror.values == Map.fetch!(run.history, seq)
        %{run | mirror: mirror, applied: [seq | run.applied]}

      :repeat ->
        assert seq <= run.mirror.seq
        run

      :gap ->
        assert seq > run.mirror.seq + 1
        rejoined(run)
    end
  end

  # A gap or the owner's `:DOWN`: the mirror joins the current owner and takes it whole.
  defp rejoined(run) do
    {mirror, _changed} = Mirror.whole(run.mirror, Edge.current(run.owner))
    assert mirror.values == run.owner.values and mirror.seq == run.owner.seq
    %{run | mirror: mirror}
  end

  defp ops do
    one_of([
      tuple({constant(:change), integer(0..3)}),
      constant(:restart),
      tuple({constant(:lose), integer(0..3)}),
      tuple({constant(:repeat), integer(0..3)}),
      tuple({constant(:take), integer(0..3)}),
      tuple({constant(:take), integer(0..3)})
    ])
  end

  # Every message still in flight delivered, and the owner's next change published: the
  # mirror then holds the owner's values, whatever was lost.
  defp drained(run) do
    run = Enum.reduce(1..20, run, fn _i, run -> step(run, {:take, 0}) end)
    step(run, {:change, run.owner.values["n"] + 10})
  end

  # test: live-edges-protocol-rule
  @tag verifies: ["spec/04-cross-process.md#live-edges-protocol-rule"]
  test "over generated interleavings of publications, losses, repeats, joins and owner restarts, a mirror's values equal the owner's after each publication it applies, no change is applied twice or lost, a gap rejoins, and an unchanged owner publishes nothing; a value the reader's declaration refuses is dropped and reported; the protocol is checked against its extla model" do
    # Its body is functions of its own: a fun in a test this long names an atom too long.
    protocol()
    joined()
    landed()
    modeled()
  end

  defp protocol do
    check all(steps <- list_of(ops(), max_length: 60), max_runs: 300) do
      run = Enum.reduce(steps, start(), &step(&2, &1))
      run = drained(run)
      run = Enum.reduce(1..20, run, fn _i, run -> step(run, {:take, 0}) end)
      assert run.mirror.values == run.owner.values
      assert run.applied == Enum.uniq(run.applied)
    end
  end

  # A mirror joins an owner process and holds every current value; a join of a key the
  # owner doesn't hold is its refusal.
  defp joined do
    owner =
      spawn_link(fn ->
        edge = Edge.new("wall", %{"n" => 3}, seq: 41)

        Enum.each(1..2, fn _i ->
          receive do
            {:macaw_live, :call, {:join, "wall", _pid}, from} ->
              Edge.reply(from, Edge.current(edge))

            {:macaw_live, :call, {:join, _key, _pid}, from} ->
              Edge.reply(from, {:error, :unknown})
          end
        end)
      end)

    assert {:ok, 41, %{"n" => 3}} = Edge.join(owner, "wall", self())
    assert Mirror.new("wall", {:ok, 41, %{"n" => 3}}).values == %{"n" => 3}
    assert Edge.join(owner, "door", self()) == {:error, :unknown}
  end

  # A value carried by a mirror is judged by the reader's declaration where it lands: one
  # it refuses is dropped and reported, the reader's value unchanged.
  defp landed do
    {:ok, validated} =
      Macaw.Surface.validate(Fixtures.surface(:status), Fixtures.registry(), Fixtures.sources())

    {:ok, state} = Macaw.State.new(validated)
    mirror = Mirror.new("status", {:ok, 1, %{}})

    {mirror, refused, []} = Mirror.land(mirror, state, %{"agg" => "median"})
    assert refused.values == state.values
    assert [{[:state, "agg"], {:not_allowed, "median"}}] = mirror.dropped

    {mirror, taken, ["agg"]} = Mirror.land(mirror, state, %{"agg" => "max"})
    assert Macaw.State.get(taken, "agg") == {:ok, "max"}
    assert length(mirror.dropped) == 1
  end

  defp modeled do
    assert Macaw.Live.Test.Model.assert_holds(Macaw.Live.Specs.Edge).status == :ok

    renumbered = Macaw.Live.Test.Model.check(Macaw.Live.Specs.Edge, %{constants: %{base: 0}})
    assert renumbered.status == :violation
    assert ExTLA.Trace.format(renumbered.violation) =~ "never_mixed"

    applied = Macaw.Live.Test.Model.check(Macaw.Live.Specs.Edge, %{constants: %{rejoin: false}})
    assert applied.status == :violation
  end

  test "a call to an owner that ended answers its end, and one that never answers a timeout, never an exit" do
    {pid, ref} = spawn_monitor(fn -> :ok end)
    await({:DOWN, ^ref, :process, ^pid, :normal})
    assert {:error, {:down, :noproc}} = Edge.join(pid, "wall", self())

    silent = spawn(fn -> receive do: (:never -> :ok) end)
    assert Edge.call(silent, :ping, 0) == {:error, :timeout}
    Process.exit(silent, :kill)
  end
end
