defmodule Macaw.Live.Page.Reads do
  @moduledoc false
  # The page's reads of its readers' windows (spec/03 §2.1): each reader's window read from
  # what its manager published and finished for its request, in a turn of its own under
  # `<live>.Tasks`, never in the page's process, which goes on answering events meanwhile.
  # Finishing grows with the rows (a 50,000-row window reduced to a budget is seconds of
  # work), so it is the turn's.
  #
  # - **One read turn per manager at a time,** of every reader of it the page named; a
  #   reader named while one runs is read once after it, with every other named meanwhile.
  # - **The liveness bound:** a turn that hasn't answered within `timeout:` is killed; its
  #   readers keep what they held, and are no longer read.
  # - **A turn that crashes** leaves the page as it was: a fault is a value in a reader's
  #   status (`{:down, {:finish, faults}}`), so a crash is a bug.
  # - **The page holds no rows** (macaw#108 "Readers hold no chunks"): a turn answers each
  #   reader's read (`Macaw.Live.Manager.Read`: its status, drawn state and chunk signature),
  #   the delivery dropped with the turn; what draws the cell reads it again. A derived
  #   source's output is read so too: its engine runs in the host's process for it, never
  #   the page (`Macaw.Live.Derived`).
  # - **Through the visitor's overlay** (macaw spec/13 §3.4, #94): a reader of a source its
  #   surface's state holds a non-empty overlay of reads its window through it
  #   (`Macaw.Live.Manager.Reader.read/4`), the overlay packed, in the turn's process; its
  #   read carries the overlay, so what draws its cell reads the same, and a moved overlay
  #   is a moved read.
  #
  # The page's `reads` holds each reader's last `{status, read}`, `reading` the turns
  # running by manager key. Every function takes and answers the page.

  alias Macaw.Data.{Delivery, Table}
  alias Macaw.Data.Clock
  alias Macaw.Live.Page
  alias Macaw.Live.Manager.Reader, as: Read

  @doc false
  # The named readers read, each by its manager's turn: started at once for a manager whose
  # turn isn't running, else once after it.
  @spec read(Page.t(), [String.t()]) :: Page.t()
  def read(page, names) do
    names
    |> Enum.flat_map(fn name ->
      case Map.fetch(page.readers, name) do
        {:ok, %{key: key}} -> [{key, name}]
        :error -> []
      end
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.reduce(page, fn {key, names}, page ->
      case Map.fetch(page.reading, key) do
        {:ok, turn} ->
          again = Enum.reduce(names, turn.again, &MapSet.put(&2, &1))
          put_in(page.reading[key], %{turn | again: again})

        :error ->
          start(page, key, names)
      end
    end)
  end

  @doc false
  # Whether a reader's read is running or waits for one.
  @spec reading?(Page.t(), String.t()) :: boolean()
  def reading?(page, name) do
    case Map.fetch(page.readers, name) do
      {:ok, %{key: key}} ->
        case Map.fetch(page.reading, key) do
          {:ok, turn} -> name in turn.names or MapSet.member?(turn.again, name)
          :error -> false
        end

      :error ->
        false
    end
  end

  # A turn reading the named readers' windows from their manager's table: each its request
  # and whether the ceiling clamped it, read with the page's live supervisor, bounded on the
  # page's clock from before the work begins (macaw_live#37).
  defp start(page, key, names) do
    live = Keyword.fetch!(page.config, :live)
    clock = Keyword.fetch!(page.config, :clock)
    asks = for name <- names, ask = ask(page, name), ask != nil, do: {name, ask}
    token = make_ref()
    message = {:macaw_live, :read_timeout, key, token}
    timer = Clock.send_after(clock, self(), message, Keyword.fetch!(page.config, :timeout))
    tasks = Macaw.Live.Supervisor.child(live, :tasks)
    owner = self()
    task = Task.Supervisor.async_nolink(tasks, fn -> run(owner, live, key, asks) end)

    turn = %{
      ref: task.ref,
      pid: task.pid,
      token: token,
      timer: timer,
      names: Enum.map(asks, &elem(&1, 0)),
      again: MapSet.new()
    }

    put_in(page.reading[key], turn)
  end

  # A reader's request and clamp, from its surface's readers.
  defp ask(page, name) do
    %{at: {surface, cell, slot}} = Map.fetch!(page.readers, name)

    with {:ok, held} <- Map.fetch(page.surfaces, surface),
         %{reader: {_kind, source, request}} = reader <-
           held.readers |> Map.get(cell, []) |> Enum.find(&(&1.slot == slot)) do
      {request, Map.get(reader, :clamped, false), overlay(held, cell, slot, source)}
    else
      _gone -> nil
    end
  end

  # The turn's process: the reads in a process of its own, so the page's `:DOWN` stops it
  # within one message. `{:ok, reads, reductions}`, or `{:down, reason}`.
  defp run(owner, live, key, asks) do
    watch = Process.monitor(owner)
    parent = self()
    tag = make_ref()

    {pid, ref} =
      spawn_monitor(fn ->
        reads =
          Map.new(asks, fn {name, {request, clamped, overlay}} ->
            {status, delivery} = Read.read(live, key, request, overlay)
            {name, {status, answer({live, key, request, clamped, overlay}, status, delivery)}}
          end)

        {:reductions, spent} = Process.info(self(), :reductions)
        send(parent, {tag, reads, spent})
      end)

    receive do
      {^tag, reads, spent} ->
        Process.demonitor(ref, [:flush])
        {:ok, reads, spent}

      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:down, reason}

      {:DOWN, ^watch, :process, ^owner, _reason} ->
        Process.exit(pid, :kill)
        {:down, :shutdown}
    end
  end

  # What a turn answers of a reader's read: a table, as a manager's read answers, held as
  # its read; anything else (a delivery no chunks name) as itself; nothing for a window not
  # held.
  defp answer(_ask, _status, nil), do: nil

  defp answer({live, key, request, clamped, o}, status, %Delivery{rows: %Table{}} = d),
    do: Macaw.Live.Manager.Read.of(live, key, request, clamped, status, clamp(d, clamped), o)

  defp answer({_live, _key, _request, clamped, _o}, _status, d), do: clamp(d, clamped)

  # The visitor's overlay of the source a reader reads (macaw spec/13 §3.4): the overlay
  # its surface's state holds of it, with the policy's filters and the slot's description,
  # or `nil` for a source the visitor hasn't changed, read as it always is.
  defp overlay(held, cell, slot, source) do
    with {:ok, overlay} <- Map.fetch(held.state.overlays, source),
         false <- Macaw.Overlay.empty?(overlay),
         %{description: description} <- held.validated.cells[cell].slots[slot] do
      %{
        overlay: overlay,
        filters: Map.fetch!(held.state.policies, source).filters,
        description: description
      }
    else
      _unchanged -> nil
    end
  end

  # A slot the ceiling cut says the runtime brought it within budget (spec/03 §10).
  defp clamp(%Delivery{served: served} = delivery, true),
    do: %{delivery | served: %{served | reduced_by: :runtime}}

  defp clamp(delivery, _clamped), do: delivery

  @doc false
  # A read turn's answer: its reads taken, a read asked meanwhile started. `{:ok, page,
  # names}`, the readers it read, or `:error` for a reference no read turn holds.
  @spec answered(Page.t(), reference(), term()) :: {:ok, Page.t(), [String.t()]} | :error
  def answered(page, ref, answer) do
    case Enum.find(page.reading, fn {_key, turn} -> turn.ref == ref end) do
      {key, turn} ->
        Process.demonitor(ref, [:flush])
        page = ended(page, key, turn)

        reads =
          case answer do
            {:ok, reads, spent} ->
              {Map.merge(page.reads, Map.take(reads, Map.keys(page.readers))), spent}

            {:down, _reason} ->
              {page.reads, 0}
          end

        {reads, spent} = reads
        page = %{page | reads: reads, turned: page.turned + spent}
        {:ok, again(page, turn), turn.names}

      nil ->
        :error
    end
  end

  @doc false
  # A read turn's process ended without an answer: `{:ok, page, names}` with what its
  # readers held kept, or `:error`.
  @spec down(Page.t(), reference()) :: {:ok, Page.t(), [String.t()]} | :error
  def down(page, ref) do
    case Enum.find(page.reading, fn {_key, turn} -> turn.ref == ref end) do
      {key, turn} -> {:ok, page |> ended(key, turn) |> again(turn), turn.names}
      nil -> :error
    end
  end

  @doc false
  # A read turn's liveness bound passed: killed, what its readers held kept. `{:ok, page,
  # names}`, or `:error` for a timer no running turn armed.
  @spec timeout(Page.t(), term(), reference()) :: {:ok, Page.t(), [String.t()]} | :error
  def timeout(page, key, token) do
    case Map.fetch(page.reading, key) do
      {:ok, %{token: ^token} = turn} ->
        Process.demonitor(turn.ref, [:flush])
        Process.exit(turn.pid, :kill)
        {:ok, page |> ended(key, %{turn | timer: nil}) |> again(turn), turn.names}

      _other ->
        :error
    end
  end

  defp ended(page, key, turn) do
    if turn.timer, do: Clock.cancel(Keyword.fetch!(page.config, :clock), turn.timer)
    %{page | reading: Map.delete(page.reading, key)}
  end

  defp again(page, %{again: again}) do
    case MapSet.to_list(again) do
      [] -> page
      names -> read(page, names)
    end
  end

  @doc false
  # A reader's last read, or `nil` for none.
  @spec last(Page.t(), String.t()) :: {term(), term()} | nil
  def last(page, name), do: Map.get(page.reads, name)
end
