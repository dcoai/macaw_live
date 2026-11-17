defmodule Macaw.Live.Page.Pools do
  @moduledoc false
  # The page's side of its cross-page pools (spec/03 §6): a reader of a source that
  # declares itself `viewer_independent` joins a `Macaw.Live.Pool` instead of the page's
  # monitor, and the page holds the pool's delivery in a mirror of its edge (spec/04 §1),
  # reducing it to each of its readers' own budgets.
  #
  # The page's `pools` holds, by pool key, the pool's process and monitor, its topic, the
  # mirror of its delivery, its readers on this page with their budgets, whether the page
  # waits on a restarted pool's first answer (its readers drawn `loading` with their last
  # delivery), and the options a pool is started with. Each pooled reader is indexed in
  # the page's `readers` under `{:pool, key}`.

  alias Macaw.Live.{Data, Notify, Page, Pool, Pulse}
  alias Macaw.Live.Edge.Mirror

  @doc false
  # Whether a reader reads a pool across pages: on a connected page, a host source's
  # reader whose source declares itself `viewer_independent` (spec/03 §6).
  @spec pooled?(map(), map()) :: boolean()
  def pooled?(held, %{reader: {:source, _name, _request}, cell: cell, slot: slot}) do
    held.env[:mode] == :live and
      match?(
        %{slots: %{^slot => %{description: %{viewer_independent: true}}}},
        Map.get(held.validated.cells, cell)
      )
  end

  def pooled?(_held, _reader), do: false

  @doc false
  # The pool key a pooled reader reads.
  @spec key(map(), map()) :: Pool.key()
  def key(held, %{reader: {:source, name, request}}),
    do: Pool.key(name, Map.get(held.env[:sources], name), request)

  @doc false
  # A pooled reader joined (spec/03 §6): to the pool the page already holds for its key,
  # or to the one found or started, the page subscribed to its topic and monitoring it.
  # A pool that can't be reached leaves the reader drawn `loading`.
  @spec join(Page.t(), map(), map()) :: Page.t()
  def join(page, held, %{reader: {:source, name, request}} = reader) do
    key = key(held, reader)
    rname = Data.reader_name(held, reader)
    at = {held.validated.surface.name, reader.cell, reader.slot, {:pool, key}}
    page = %{page | readers: Map.put(page.readers, rname, at)}
    budget = request.budget

    case Map.fetch(page.pools, key) do
      {:ok, %{pid: pid} = entry} when is_pid(pid) ->
        _ = Pool.join(pid, self(), rname, budget)
        put_entry(page, key, %{entry | readers: Map.put(entry.readers, rname, budget)})

      {:ok, entry} ->
        put_entry(page, key, %{entry | readers: Map.put(entry.readers, rname, budget)})

      :error ->
        live = Keyword.fetch!(page.config, :live)
        topic = Pool.topic(live, key)
        # Subscribed before joining, so a broadcast after the join's answer is never missed.
        _ = Notify.subscribe(live, topic)

        env = held.env

        opts = [
          entry: Map.fetch!(env[:sources], name),
          request: request,
          budget: budget,
          clock: env[:clock],
          tick: env[:tick],
          timeout: env[:timeout],
          stale_after: env[:stale_after]
        ]

        entry = %{
          pid: nil,
          ref: nil,
          topic: topic,
          mirror: Mirror.new(key, {:ok, 0, %{"delivery" => nil}}),
          readers: %{rname => budget},
          loading: true,
          opts: opts
        }

        put_entry(page, key, connected(live, key, entry))
    end
  end

  # The pool found or started and every reader of the entry joined to it, its answer
  # taken whole; a pool answering no delivery yet leaves the last one held, drawn
  # `loading` until it answers.
  defp connected(live, key, entry) do
    with {:ok, pid} <- Pool.ensure(live, key, entry.opts),
         {:ok, seq, delivery} <- joined(pid, entry.readers) do
      held = Map.fetch!(entry.mirror.values, "delivery")
      values = %{"delivery" => delivery || held}
      {mirror, _changed} = Mirror.whole(entry.mirror, {:ok, seq, values})
      %{entry | pid: pid, ref: Process.monitor(pid), mirror: mirror, loading: delivery == nil}
    else
      {:error, _reason} -> %{entry | pid: nil, ref: nil, loading: true}
    end
  end

  defp joined(pid, readers) do
    Enum.reduce_while(readers, {:error, :no_reader}, fn {rname, budget}, _answer ->
      case Pool.join(pid, self(), rname, budget) do
        {:ok, seq, delivery} -> {:cont, {:ok, seq, delivery}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc false
  # A pooled reader left: the pool told, and a pool with no reader of this page left
  # unsubscribed and unwatched.
  @spec leave(Page.t(), map(), map()) :: Page.t()
  def leave(page, held, reader) do
    rname = Data.reader_name(held, reader)

    case Map.fetch(page.readers, rname) do
      {:ok, {_surface, _cell, _slot, {:pool, key}}} ->
        page = %{page | readers: Map.delete(page.readers, rname)}

        case Map.fetch(page.pools, key) do
          {:ok, entry} ->
            if is_pid(entry.pid), do: Pool.leave(entry.pid, self(), rname)
            readers = Map.delete(entry.readers, rname)

            if readers == %{} do
              _ = Notify.unsubscribe(Keyword.fetch!(page.config, :live), entry.topic)
              if entry.ref, do: Process.demonitor(entry.ref, [:flush])
              %{page | pools: Map.delete(page.pools, key)}
            else
              put_entry(page, key, %{entry | readers: readers})
            end

          :error ->
            page
        end

      _other ->
        page
    end
  end

  @doc false
  # A pooled reader's status and the pool's delivery as the page holds it (spec/03 §8):
  # `loading` until the pool answers, and while a restarted pool hasn't.
  @spec outcome(Page.t(), map(), map()) :: {Macaw.Data.Monitor.status(), term()}
  def outcome(page, held, reader) do
    with {:ok, {_s, _c, _slot, {:pool, key}}} <-
           Map.fetch(page.readers, Data.reader_name(held, reader)),
         {:ok, entry} <- Map.fetch(page.pools, key) do
      delivery = Map.fetch!(entry.mirror.values, "delivery")
      {if(delivery == nil or entry.loading, do: :loading, else: :live), delivery}
    else
      _none -> {:loading, nil}
    end
  end

  @doc false
  # A pool's broadcast (spec/03 §6): the next sequence taken and its readers' cells marked
  # in a data pulse; a repeat ignored; a gap caught up from `current/1`, its answer taken
  # whole.
  @spec received(Phoenix.LiveView.Socket.t(), Pool.key(), integer(), term()) ::
          Phoenix.LiveView.Socket.t()
  def received(socket, key, seq, delivery) do
    page = Page.get(socket)

    case Map.fetch(page.pools, key) do
      {:ok, entry} ->
        case Mirror.take(entry.mirror, seq, %{"delivery" => delivery}) do
          {:applied, mirror, _changed} ->
            taken(socket, page, key, %{entry | mirror: mirror, loading: false})

          :repeat ->
            socket

          :gap ->
            caught_up(socket, page, key, entry)
        end

      :error ->
        socket
    end
  end

  defp caught_up(socket, page, key, %{pid: pid} = entry) when is_pid(pid) do
    case Pool.current(pid) do
      {:ok, seq, delivery} ->
        values = %{"delivery" => delivery || Map.fetch!(entry.mirror.values, "delivery")}
        {mirror, _changed} = Mirror.whole(entry.mirror, {:ok, seq, values})
        taken(socket, page, key, %{entry | mirror: mirror, loading: delivery == nil})

      {:error, _reason} ->
        socket
    end
  end

  defp caught_up(socket, _page, _key, _entry), do: socket

  defp taken(socket, page, key, entry) do
    socket
    |> Page.put(put_entry(page, key, entry))
    |> Pulse.mark({:pool, key})
  end

  @doc false
  # A pool's `:DOWN` (spec/03 §6): its readers keep their last delivery, drawn `loading`,
  # and the page joins the restarted pool, or starts one; `:error` for a reference no pool
  # holds.
  @spec down(Phoenix.LiveView.Socket.t(), reference()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | :error
  def down(socket, ref) do
    page = Page.get(socket)

    case page && Enum.find(page.pools, fn {_key, entry} -> entry.ref == ref end) do
      {key, entry} ->
        live = Keyword.fetch!(page.config, :live)
        entry = connected(live, key, %{entry | pid: nil, ref: nil, loading: true})
        {:ok, taken(socket, page, key, entry)}

      _none ->
        :error
    end
  end

  @doc false
  # The cells reading a pool's readers on this page, `[{surface, cell}]`, each once.
  @spec cells(Page.t(), Pool.key()) :: [{String.t(), String.t()}]
  def cells(page, key) do
    for {_name, {surface, cell, _slot, {:pool, ^key}}} <- page.readers,
        uniq: true,
        do: {surface, cell}
  end

  @doc false
  # Each pool's sequence the page holds, for `info/1`'s edges.
  @spec info(Page.t()) :: map()
  def info(page), do: Map.new(page.pools, fn {key, entry} -> {{:pool, key}, entry.mirror.seq} end)

  defp put_entry(page, key, entry), do: %{page | pools: Map.put(page.pools, key, entry)}
end
