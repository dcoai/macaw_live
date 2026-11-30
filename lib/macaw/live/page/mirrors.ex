defmodule Macaw.Live.Page.Mirrors do
  @moduledoc false
  # The page's side of its surfaces' `:shared` owners (spec/04 §4): a connected mount of a
  # surface declaring `:shared` state joins its `Macaw.Live.Shared` and puts the owner's
  # values into its state before its first render; each publication is taken by the
  # mirror and landed in the state by `Macaw.State.put/2`, its changed names marks at rank
  # 0 of a pulse run at once (spec/03 §3); an event the viewer applies to its own scopes is
  # sent to the owner, so no viewer applies a `:shared` write itself.
  #
  # The page's `mirrors` holds, by owner key, the surface mounting it, the owner's process
  # and monitor, its topic, the `Macaw.Live.Edge.Mirror`, its sequence (for `info/1`'s
  # edges) and the options an owner is started with.

  alias Macaw.Data.Clock
  alias Macaw.Live.{Edge, Notify, Page, Pulse, Shared}
  alias Macaw.Live.Edge.Mirror

  @doc false
  # A surface's state with its owner's values put, before its first render: `{state,
  # entry | nil}`, the entry the page keeps for a connected mount of a surface that
  # declares `:shared` state. Before the socket connects, a running owner's values are
  # read and nothing is joined or started, since the HTTP request starts no process that
  # outlives it (spec/01 §2). An owner that can't be reached leaves the state at its own
  # values, the entry waiting for a restarted one.
  @spec joined(Macaw.Surface.Validated.t(), Macaw.State.t(), keyword(), boolean()) ::
          {Macaw.State.t(), map() | nil}
  def joined(validated, state, env, connected?) do
    case Shared.names(state) do
      [] -> {state, nil}
      _names -> joined(validated, state, env, connected?, Shared.key(validated, env[:shared_key]))
    end
  end

  defp joined(_validated, state, env, false, key) do
    with pid when is_pid(pid) <- Shared.whereis(env[:live], key),
         {:ok, _seq, values} <- Edge.call(pid, {:current, key}, 5_000) do
      {:ok, state, _changed, _dropped} = Macaw.State.put(state, values)
      {state, nil}
    else
      _none -> {state, nil}
    end
  end

  defp joined(validated, state, env, true, key) do
    live = env[:live]
    topic = Shared.topic(live, key)
    # Subscribed before joining, so a publication after the join's answer is never missed.
    _ = Notify.subscribe(live, topic)

    entry = %{
      surface: validated.surface.name,
      pid: nil,
      ref: nil,
      topic: topic,
      mirror: Mirror.new(key, {:ok, 0, %{}}),
      seq: 0,
      opts: [validated: validated, host: env[:host], clock: env[:clock]]
    }

    {entry, state, _changed} = connected(live, key, entry, state)
    {state, entry}
  end

  # The owner found or started and joined, its answer taken whole and landed in the state:
  # `{entry, state, changed}`.
  defp connected(live, key, entry, state) do
    with {:ok, pid} <- Shared.ensure(live, key, entry.opts),
         {:ok, seq, values} <- Edge.join(pid, key, self()) do
      {mirror, _moved} = Mirror.whole(entry.mirror, {:ok, seq, values})
      {mirror, state, changed} = Mirror.land(mirror, state, values)
      entry = %{entry | pid: pid, ref: Process.monitor(pid), mirror: mirror, seq: seq}
      {entry, state, changed}
    else
      {:error, _reason} -> {%{entry | pid: nil, ref: nil}, state, []}
    end
  end

  @doc false
  # The page's entry for a mounted surface's owner kept.
  @spec put(Page.t(), map() | nil) :: Page.t()
  def put(page, nil), do: page

  def put(page, entry),
    do: %{page | mirrors: Map.put(page.mirrors, entry.mirror.key, entry)}

  @doc false
  # A viewer's event, applied to its own scopes, sent to its surface's owner with the
  # legal values the page read for it (spec/04 §4).
  @spec forward(Page.t(), String.t(), Macaw.Data.Event.t(), map()) :: :ok
  def forward(page, surface, event, legal) do
    case entry(page, surface) do
      {_key, %{pid: pid}} when is_pid(pid) -> Shared.apply(pid, event, legal)
      _none -> :ok
    end
  end

  @doc false
  # A surface unmounted: its owner left, the page unsubscribed and unwatching.
  @spec leave(Page.t(), String.t()) :: Page.t()
  def leave(page, surface) do
    case entry(page, surface) do
      {key, entry} ->
        if is_pid(entry.pid), do: Shared.leave(entry.pid, self())
        if entry.ref, do: Process.demonitor(entry.ref, [:flush])
        _ = Notify.unsubscribe(Keyword.fetch!(page.config, :live), entry.topic)
        %{page | mirrors: Map.delete(page.mirrors, key)}

      nil ->
        page
    end
  end

  defp entry(page, surface),
    do: Enum.find(page.mirrors, fn {_key, entry} -> entry.surface == surface end)

  @doc false
  # An owner's publication (spec/04 §1): the next sequence landed in its surface's state,
  # its changed names a pulse at once; a repeat ignored; a gap joined again and taken whole.
  @spec received(Phoenix.LiveView.Socket.t(), term(), integer(), map()) ::
          Phoenix.LiveView.Socket.t()
  def received(socket, key, seq, values) do
    page = Page.get(socket)

    case Map.fetch(page.mirrors, key) do
      {:ok, entry} ->
        case Mirror.take(entry.mirror, seq, values) do
          {:applied, mirror, changed} ->
            landed(socket, page, key, %{entry | mirror: mirror, seq: seq}, changed)

          :repeat ->
            socket

          :gap ->
            rejoined(socket, page, key, entry)
        end

      :error ->
        socket
    end
  end

  # The owner's values put into the surface's state, judged by its declaration (a refused
  # value dropped and kept in the mirror), and the changed names a pulse at once.
  defp landed(socket, page, key, entry, values) do
    held = Map.fetch!(page.surfaces, entry.surface)
    {mirror, state, changed} = Mirror.land(entry.mirror, held.state, values)
    page = %{page | mirrors: Map.put(page.mirrors, key, %{entry | mirror: mirror})}
    page = %{page | surfaces: Map.put(page.surfaces, entry.surface, %{held | state: state})}
    socket = Page.put(socket, page)

    case changed do
      [] -> socket
      changed -> Pulse.event(socket, entry.surface, changed, Clock.now(held.env[:clock]))
    end
  end

  # A gap or the owner's end: joined again, the restarted owner found or started, and its
  # answer taken whole.
  defp rejoined(socket, page, key, entry) do
    live = Keyword.fetch!(page.config, :live)
    held = Map.fetch!(page.surfaces, entry.surface)
    if entry.ref, do: Process.demonitor(entry.ref, [:flush])
    {entry, state, changed} = connected(live, key, entry, held.state)
    page = %{page | mirrors: Map.put(page.mirrors, key, entry)}
    page = %{page | surfaces: Map.put(page.surfaces, entry.surface, %{held | state: state})}
    socket = Page.put(socket, page)

    case changed do
      [] -> socket
      changed -> Pulse.event(socket, entry.surface, changed, Clock.now(held.env[:clock]))
    end
  end

  @doc false
  # An owner's `:DOWN`: the page keeps its values and joins the restarted owner, taking
  # its answer whole (spec/04 §4); `:error` for a reference no owner holds.
  @spec down(Phoenix.LiveView.Socket.t(), reference()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | :error
  def down(socket, ref) do
    page = Page.get(socket)

    case page && Enum.find(page.mirrors, fn {_key, entry} -> entry.ref == ref end) do
      {key, entry} -> {:ok, rejoined(socket, page, key, %{entry | ref: nil})}
      _none -> :error
    end
  end

  @doc false
  # Each owner's values the page refused, by owner key, for `info/1`.
  @spec dropped(Page.t()) :: map()
  def dropped(page),
    do: for({key, %{mirror: %{dropped: [_ | _] = d}}} <- page.mirrors, into: %{}, do: {key, d})
end
