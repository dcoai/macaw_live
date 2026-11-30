defmodule Macaw.Live.Shared do
  @moduledoc """
  The owner of one surface instance's `:shared` state (spec/04 §4), across every viewer's
  process: a wall display's selection, set by anyone watching it, seen by everyone. New:
  visualize's shared board state lived in `Visualize.Board.Server`, not carried over.

    * **Its key** (`key/2`) is the surface's name, the env's `shared_key:` (the host's
      instance, such as a tenant, `nil` by default) and the digest of the validated
      surface, so two versions of a surface never share an owner.
    * **It is registered through `owners:`** and started under `<live>.Owners`,
      `:transient`, by the first page that mounts the instance (`ensure/3`); racing pages
      take the one started first. It holds a `Macaw.State` of the validated surface,
      starting at its initial values, and uses only its `:shared` names.
    * **Viewers join its edge** at mount (`Macaw.Live.Edge.join/3`) and put its values into
      their own state before their first render. It publishes through the notification
      behavior on its topic (`topic/2`), `{:macaw_live, :edge, key, seq, values}`, the
      names that changed.
    * **A viewer's event** is applied by the viewer to its other scopes and sent here
      (`apply/2`, a cast). The owner **applies events in arrival order** with `scopes:
      [:shared]` and publishes what changed; every viewer, the sender among them, takes the
      change from its mirror. No viewer applies a `:shared` write itself, so every viewer
      sees the owner's order.
    * **Faults** of an event (a value its declaration refuses) change nothing and are
      reported in `info/1`.
    * **It lives** while a viewer is joined and `linger:` (60,000 ms) after the last
      leaves, so a wall display that reloads finds its state.
    * **A crashed owner** is restarted by `Owners` at its initial values; its viewers'
      mirrors rejoin and take them whole.
  """

  use GenServer, restart: :transient

  alias Macaw.Data.Clock
  alias Macaw.Live.{Edge, Notify, Owners}

  @linger 60_000

  @typedoc "A `:shared` owner's key: the surface's name, the host's `shared_key:` and its digest."
  @type key :: {String.t(), term(), String.t()}

  @doc """
  The key of a surface instance's owner: its name, the host's `shared_key:` and the
  digest of the validated surface.
  """
  @spec key(Macaw.Surface.Validated.t(), term()) :: key()
  def key(%Macaw.Surface.Validated{surface: surface}, shared_key),
    do: {surface.name, shared_key, Owners.digest(surface)}

  @doc """
  The names of a state's `:shared` sources, in name order: `[]` for a surface with none,
  which has no owner.
  """
  @spec names(Macaw.State.t()) :: [String.t()]
  def names(%Macaw.State{declared: declared}),
    do: for({name, %{scope: :shared}} <- Enum.sort(declared), do: name)

  @doc "The topic an owner publishes on, `\"macaw:<live>:shared:<digest>\"` (spec/03 §7)."
  @spec topic(atom(), key()) :: String.t()
  def topic(live, key), do: Notify.topic(live, :shared, Owners.digest(key))

  @doc """
  The owner of `key` under the supervisor `live`, started when none runs: `{:ok, pid}`,
  the one started first when two pages race, or `{:error, reason}`. `opts`: `validated:`
  (the validated surface), `host:` (the host's values for its initials), `clock:`, and
  `linger:` (60,000 ms).
  """
  @spec ensure(atom(), key(), keyword()) :: {:ok, pid()} | {:error, term()}
  def ensure(live, key, opts) when is_list(opts),
    do: Owners.ensure(live, {:shared, key}, {__MODULE__, [live: live, key: key] ++ opts})

  @doc "The owner of `key` under the supervisor `live`, or `nil` when none runs."
  @spec whereis(atom(), key()) :: pid() | nil
  def whereis(live, key), do: Owners.whereis(live, {:shared, key})

  @doc """
  A viewer's event sent to the owner, which applies it with `scopes: [:shared]` in arrival
  order: `:ok`, never waiting. `legal` is the current legal values of the `values_from`
  states it writes, by name, as the viewer read them (`Macaw.Surface.legal/2`), and the
  owner judges those writes against them (`Macaw.State.apply/3`'s `legal:`): `%{}` for an
  event that writes none, and a `values_from` write sent without its values is refused.
  """
  @spec apply(pid(), Macaw.Data.Event.t(), map()) :: :ok
  def apply(owner, %Macaw.Data.Event{} = event, legal)
      when is_pid(owner) and is_map(legal) do
    send(owner, {:macaw_live, :apply, event, legal})
    :ok
  end

  @doc "A viewer leaves the owner: `:ok`, never waiting."
  @spec leave(pid(), pid()) :: :ok
  def leave(owner, viewer) when is_pid(owner) and is_pid(viewer) do
    send(owner, {:macaw_live, :leave, viewer})
    :ok
  end

  @doc """
  The owner's present state: its key, sequence, `:shared` values, the viewers joined and
  the faults of the events it refused, in arrival order. `{:ok, info}`, or `{:error,
  reason}`.
  """
  @spec info(pid()) :: {:ok, map()} | {:error, term()}
  def info(owner) when is_pid(owner), do: Edge.call(owner, :info, 5_000)

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  # -- the process ------------------------------------------------------------------------

  @impl true
  def init(opts) do
    live = Keyword.fetch!(opts, :live)
    key = Keyword.fetch!(opts, :key)

    with :yes <- Owners.register(live, {:shared, key}),
         {:ok, state} <-
           Macaw.State.new(Keyword.fetch!(opts, :validated), host: Keyword.get(opts, :host, %{})) do
      names = names(state)

      {:ok,
       linger(%{
         live: live,
         key: key,
         topic: topic(live, key),
         state: state,
         names: names,
         edge: Edge.new(key, Map.take(Macaw.State.values(state), names)),
         clock: Keyword.get(opts, :clock, {Macaw.Data.Clock.System, nil}),
         linger: Keyword.get(opts, :linger, @linger),
         lingering: nil,
         viewers: %{},
         faults: [],
         refused: []
       })}
    else
      :no -> :ignore
      {:error, faults} -> {:stop, {:state, faults}}
    end
  end

  @impl true
  def handle_info({:macaw_live, :call, request, from}, state) do
    {answer, state} = called(request, state)
    :ok = Edge.reply(from, answer)
    {:noreply, state}
  end

  # An event of a viewer: applied to the `:shared` names in arrival order, and what
  # changed published; its faults change nothing and are kept for `info/1`.
  def handle_info({:macaw_live, :apply, event, legal}, state) do
    case Macaw.State.apply(state.state, event, scopes: [:shared], legal: legal) do
      {:ok, held, []} ->
        {:noreply, %{state | state: held}}

      {:ok, held, changed} ->
        values = Map.take(Macaw.State.values(held), changed)
        {:noreply, published(%{state | state: held}, values)}

      {:error, faults} ->
        {:noreply, %{state | faults: state.faults ++ [faults]}}
    end
  end

  def handle_info({:macaw_live, :leave, viewer}, state), do: {:noreply, left(state, viewer)}

  def handle_info({:DOWN, _ref, :process, viewer, _reason}, state),
    do: {:noreply, left(state, viewer)}

  def handle_info({:macaw_live, :linger, token}, %{lingering: {token, _timer}} = state) do
    if state.viewers == %{},
      do: {:stop, :normal, state},
      else: {:noreply, %{state | lingering: nil}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp called({:join, key, viewer}, %{key: key} = state) do
    viewers =
      if Map.has_key?(state.viewers, viewer),
        do: state.viewers,
        else: Map.put(state.viewers, viewer, Process.monitor(viewer))

    {Edge.current(state.edge), unlinger(%{state | viewers: viewers})}
  end

  defp called({:join, _key, _viewer}, state), do: {{:error, :unknown_key}, state}

  # Its values read without joining, for a render before the socket connects.
  defp called({:current, key}, %{key: key} = state), do: {Edge.current(state.edge), state}
  defp called({:current, _key}, state), do: {{:error, :unknown_key}, state}

  defp called(:info, state) do
    {:ok, seq, values} = Edge.current(state.edge)

    {{:ok,
      %{
        key: state.key,
        seq: seq,
        values: values,
        viewers: map_size(state.viewers),
        faults: state.faults,
        refused: state.refused
      }}, state}
  end

  defp called(_request, state), do: {{:error, :unknown_call}, state}

  # The changed values published once, under the next sequence; a broadcast the transport
  # refuses is kept for `info/1`, a missed message caught up by the sequence (spec/04 §1).
  defp published(state, values) do
    case Edge.publish(state.edge, values) do
      {_edge, nil} ->
        state

      {edge, message} ->
        case Notify.broadcast(state.live, state.topic, message) do
          :ok -> %{state | edge: edge}
          {:error, reason} -> %{state | edge: edge, refused: state.refused ++ [reason]}
        end
    end
  end

  defp left(state, viewer) do
    case Map.pop(state.viewers, viewer) do
      {nil, _viewers} ->
        state

      {ref, viewers} ->
        Process.demonitor(ref, [:flush])
        state = %{state | viewers: viewers}
        if viewers == %{}, do: linger(state), else: state
    end
  end

  defp linger(state) do
    state = unlinger(state)
    token = make_ref()
    timer = Clock.send_after(state.clock, self(), {:macaw_live, :linger, token}, state.linger)
    %{state | lingering: {token, timer}}
  end

  defp unlinger(%{lingering: {_token, timer}} = state) do
    Clock.cancel(state.clock, timer)
    %{state | lingering: nil}
  end

  defp unlinger(state), do: state
end
