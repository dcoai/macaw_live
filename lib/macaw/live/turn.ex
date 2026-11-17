defmodule Macaw.Live.Turn do
  @moduledoc """
  A monitor's tick, or the derived sources' pulse, run beside the page (spec/03 §2.1).
  Copied from visualize's `Visualize.Board.Server.Turn` and adapted: generic over
  `Macaw.Data.Monitor` and `Macaw.Data.Derived.Engine`, one turn per source at a time, and
  bounded by the env's `timeout:`.

  **A tick never runs in the page's process** (visualize D-283): a monitor's tick
  (describe, fetch, subscribe, drain and finish for each reader) grows with the rows. So
  it runs in a process of its own under `<live>.Tasks`, monitored by the page and never
  linked, and the page goes on answering events and messages meanwhile.

  - **The turn is given a copy of the value and answers the ticked value.** A monitor's
    holdings are packed columns, binaries shared by reference, so the copies in and out
    cost its structure, never its rows.
  - **While a turn runs, what would change its value is kept, in order, and replayed**
    onto the value it answers: each push, `ask/2`, `budget/2`, `put_reader/3`,
    `remove_reader/2` and `refetch/1`. The page's own copy takes each change at once, so
    it reads its readers' statuses meanwhile. A tick asked meanwhile runs once after it,
    for every reason it was asked.
  - **The liveness bound:** a turn that hasn't answered within `timeout:` is killed. The
    page keeps the value it had with the edits replayed, and its readers that hold no
    delivery stay `loading`.
  - **A turn that crashes** leaves the page and its value as they were: a fault in a
    source is a value in its monitor's status, so a crash here is a bug and never the
    page's end.
  - **The page ending ends its turns:** each turn watches the page and stops at its
    `:DOWN`, within one message.

  Every function takes and answers the page's value (`Macaw.Live.Page`): its `turn` holds
  the running turns by key, a monitor's key or `{:derived, surface}`.
  """

  alias Macaw.Live.Clock

  defstruct [:key, :ref, :pid, :token, :timer, :started, edits: [], again: false]

  @typedoc """
  A running turn: its key, the task's reference and process, its liveness timer and its
  token, the monotonic ms it started at, the edits kept for its answer (newest first), and
  whether a tick was asked meanwhile.
  """
  @type t :: %__MODULE__{
          key: term(),
          ref: reference(),
          pid: pid(),
          token: reference(),
          timer: reference() | nil,
          started: integer(),
          edits: [function()],
          again: boolean()
        }

  @doc false
  # A tick asked of the value under `key`: started at once when none runs, else run once
  # after the one that does. `work` is the tick, `opts` the page's `live:`, `clock:` and
  # `timeout:`.
  @spec ask(struct(), term(), (term() -> term()), keyword()) :: struct()
  def ask(page, key, work, opts) do
    case Map.fetch(page.turn, key) do
      {:ok, turn} -> %{page | turn: Map.put(page.turn, key, %{turn | again: true})}
      :error -> start(page, key, work, opts)
    end
  end

  @doc false
  # Whether a turn runs under `key`.
  @spec running?(struct(), term()) :: boolean()
  def running?(page, key), do: Map.has_key?(page.turn, key)

  @doc false
  # Whether a tick was asked of `key` while its turn ran.
  @spec again?(struct(), term()) :: boolean()
  def again?(page, key), do: match?({:ok, %{again: true}}, Map.fetch(page.turn, key))

  defp start(page, key, work, opts) do
    case value(page, key) do
      {:ok, value} ->
        tasks = Macaw.Live.Supervisor.child(Keyword.fetch!(opts, :live), :tasks)
        owner = self()
        clock = Keyword.fetch!(opts, :clock)
        token = make_ref()

        # The bound is armed, and the start read, before the work begins, so the clock
        # moving while the work runs can't move the bound with it (macaw_live#37): a
        # bound armed after the task started was `timeout:` from whenever the page got
        # to arming it, later by every ms the clock moved meanwhile.
        started = Clock.monotonic_ms(clock)

        timer =
          Clock.send_after(
            clock,
            self(),
            {:macaw_live, :turn_timeout, key, token},
            Keyword.fetch!(opts, :timeout)
          )

        task = Task.Supervisor.async_nolink(tasks, fn -> run(owner, value, work) end)

        turn = %__MODULE__{
          key: key,
          ref: task.ref,
          pid: task.pid,
          token: token,
          timer: timer,
          started: started
        }

        %{page | turn: Map.put(page.turn, key, turn)}

      :error ->
        page
    end
  end

  # The turn's process: the work in a process of its own, so the page's `:DOWN` stops it
  # within one message. Its answer is `{:ok, ticked, reductions}`, or `{:down, reason}` for
  # work that crashed, a value the page takes as a crash.
  defp run(owner, value, work) do
    watch = Process.monitor(owner)
    parent = self()
    tag = make_ref()

    {pid, ref} =
      spawn_monitor(fn ->
        ticked = work.(value)
        {:reductions, spent} = Process.info(self(), :reductions)
        send(parent, {tag, ticked, spent})
      end)

    receive do
      {^tag, ticked, spent} ->
        Process.demonitor(ref, [:flush])
        {:ok, ticked, spent}

      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:down, reason}

      {:DOWN, ^watch, :process, ^owner, _reason} ->
        Process.exit(pid, :kill)
        {:down, :shutdown}
    end
  end

  @doc false
  # A change to the value under `key` made in the page's copy already: kept, in order,
  # for the value the running turn answers. `edit` answers `{:ok, value}`, or an error,
  # which leaves the value as it was.
  @spec edit(struct(), term(), (term() -> {:ok, term()} | {:error, term()})) :: struct()
  def edit(page, key, edit) do
    case Map.fetch(page.turn, key) do
      {:ok, turn} -> %{page | turn: Map.put(page.turn, key, %{turn | edits: [edit | turn.edits]})}
      :error -> page
    end
  end

  @doc false
  # A task's answer: `{:ok, page, turn}`, the ticked value with the edits kept meanwhile
  # replayed in its place and the turn ended, or `:error` for a reference no turn holds. A
  # value whose key the page no longer holds (its readers all left) is stopped.
  @spec answered(struct(), reference(), {:ok, term(), non_neg_integer()} | {:down, term()}) ::
          {:ok, struct(), t()} | :error
  def answered(page, ref, {:down, _reason}) do
    Process.demonitor(ref, [:flush])
    down(page, ref)
  end

  def answered(page, ref, {:ok, value, spent}) do
    case by_ref(page, ref) do
      {:ok, turn} ->
        Process.demonitor(ref, [:flush])
        page = ended(page, turn)
        value = replay(turn.edits, value)

        page =
          case value(page, turn.key) do
            {:ok, _held} -> put_value(page, turn.key, value)
            :error -> stop(turn.key, value, page)
          end

        {:ok, %{page | turned: page.turned + spent}, turn}

      :error ->
        :error
    end
  end

  @doc false
  # A turn's process ended without an answer (spec/03 §2.1): `{:ok, page, turn}` with the
  # page's value kept as it was, the edits already in it, or `:error`.
  @spec down(struct(), reference()) :: {:ok, struct(), t()} | :error
  def down(page, ref) do
    case by_ref(page, ref) do
      {:ok, turn} -> {:ok, ended(page, turn), turn}
      :error -> :error
    end
  end

  @doc false
  # A turn's liveness bound passed (spec/03 §2.1): `{:ok, page, turn}`, the turn killed and
  # the page's value kept, or `:error` for a timer no running turn armed.
  @spec timeout(struct(), term(), reference()) :: {:ok, struct(), t()} | :error
  def timeout(page, key, token) do
    case Map.fetch(page.turn, key) do
      {:ok, %{token: ^token} = turn} ->
        Process.demonitor(turn.ref, [:flush])
        Process.exit(turn.pid, :kill)
        {:ok, ended(page, %{turn | timer: nil}), turn}

      _other ->
        :error
    end
  end

  @doc false
  # The connected mount's wait for its first data (spec/03 §9): the turns under `keys`
  # awaited in the caller up to `ms` on the page's clock, each answer taken as the page
  # takes one, a tick asked meanwhile started and awaited too. What hasn't answered by
  # then answers later, to the page's `:handle_info` hook. A turn's own `timeout:` still
  # bounds it.
  @spec await(struct(), [term()], {reference(), reference()}) :: struct()
  def await(page, keys, {token, timer}) do
    clock = clock(page)
    page = awaited(page, keys, token)
    Clock.cancel(clock, timer)

    receive do
      {:macaw_live, :first_wait, ^token} -> page
    after
      0 -> page
    end
  end

  @doc false
  # The wait's bound, armed on the page's clock before the turns it waits on start, so a
  # turn can't pass it unseen: `{token, timer}`.
  @spec deadline(struct(), non_neg_integer()) :: {reference(), reference()}
  def deadline(page, ms) do
    token = make_ref()
    {token, Clock.send_after(clock(page), self(), {:macaw_live, :first_wait, token}, ms)}
  end

  defp awaited(page, keys, token) do
    case Enum.find(keys, &running?(page, &1)) do
      nil ->
        page

      key ->
        %{ref: ref, token: bound} = Map.fetch!(page.turn, key)

        receive do
          {^ref, answer} ->
            {:ok, page, turn} = answered(page, ref, answer)
            awaited(again(page, turn), keys, token)

          {:DOWN, ^ref, :process, _pid, _reason} ->
            {:ok, page, turn} = down(page, ref)
            awaited(again(page, turn), keys, token)

          {:macaw_live, :turn_timeout, ^key, ^bound} ->
            {:ok, page, turn} = timeout(page, key, bound)
            awaited(again(page, turn), keys, token)

          {:macaw_live, :first_wait, ^token} ->
            page
        end
    end
  end

  # A tick asked while a turn ran, started once it ended.
  defp again(page, %{again: true, key: key}), do: Macaw.Live.Pulse.tick(page, key)
  defp again(page, _turn), do: page

  @doc false
  # The page no longer holds `key`'s value: a turn still running for it is left to answer,
  # and its answer is stopped then.
  @spec forget(struct(), term()) :: struct()
  def forget(page, _key), do: page

  @doc false
  # A turn's message: `{:ok, turn}` for a task reference a running turn holds.
  @spec by_ref(struct(), reference()) :: {:ok, t()} | :error
  def by_ref(page, ref) do
    case Enum.find(page.turn, fn {_key, turn} -> turn.ref == ref end) do
      {_key, turn} -> {:ok, turn}
      nil -> :error
    end
  end

  # The turn ended: its timer canceled and its entry gone; a tick asked meanwhile is the
  # caller's to start (`again?/2` read before).
  defp ended(page, turn) do
    if turn.timer, do: Clock.cancel(clock(page), turn.timer)
    %{page | turn: Map.delete(page.turn, turn.key)}
  end

  defp replay(edits, value) do
    edits
    |> Enum.reverse()
    |> Enum.reduce(value, fn edit, value ->
      case edit.(value) do
        {:ok, value} -> value
        _refused -> value
      end
    end)
  end

  defp stop({:derived, _surface}, _value, page), do: page

  defp stop(_key, monitor, page) do
    :ok = Macaw.Data.Monitor.stop(monitor)
    page
  end

  defp clock(page), do: Keyword.fetch!(page.config, :clock)

  defp value(page, {:derived, surface}) do
    case Map.fetch(page.derived, surface) do
      {:ok, derived} -> {:ok, derived.engine}
      :error -> :error
    end
  end

  defp value(page, key), do: Map.fetch(page.monitors, key)

  defp put_value(page, {:derived, surface}, engine),
    do: %{page | derived: Map.update!(page.derived, surface, &%{&1 | engine: engine})}

  defp put_value(page, key, monitor), do: %{page | monitors: Map.put(page.monitors, key, monitor)}
end
