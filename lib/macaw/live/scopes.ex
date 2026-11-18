defmodule Macaw.Live.Scopes do
  @moduledoc """
  Where each scope's values live (spec/04 §5), and the owner's side of a scope held for
  several surfaces' states. macaw gives the pure functions (macaw spec/03 §2.1); this
  module decides which process holds what, calling them and never reimplementing them.

  | Scope | Held by | Across processes |
  |---|---|---|
  | `:local` | the browser; never on the server | — |
  | `:surface` | the process that mounts the surface: the page, or a region | — |
  | `:page` | the page | to regions, by edge, keyed `{:page, transport_pid}` |
  | `:region` | the region (`Macaw.Live.Region`), or the page for a region it holds | to the page through the region's exports, by edge |
  | `:session` | the visit's `Macaw.Live.Visit`, one per transport | to the page and regions, by edge |
  | `:viewer` | the page, restored at mount and written after each change through the host's persistence | — |
  | `:shared` | its `Macaw.Live.Shared` | to every viewer, by edge |

  **A process applies an event to the scopes it holds** (`Macaw.State.apply/3` with
  `scopes:`, `held/1`) and forwards a write of another's to its owner: `:shared` to its
  owner, `:session` to the visit, `:page` from a region to the page (`forward/4`). The
  owner's publication returns the change to every reader, the sender among them.

  **An owner of a scope for several surfaces** (the visit's `:session`, the page's `:page`
  for its regions) is this struct: an `Macaw.Live.Edge` of the scope's values by name, and
  each reader surface's `Macaw.State`, registered when it joins (`register/3`). Two
  surfaces declaring one name at one scope in one instance hold one value (macaw spec/03
  §2.1): a write applied on one (`apply/3`, with `scopes: [scope]`) is put into every
  other with `Macaw.State.put/2`, each judging it by its own declaration, and published
  once.
  """

  alias Macaw.Live.Edge

  @enforce_keys [:scope, :edge]
  defstruct [:scope, :edge, states: %{}]

  @typedoc """
  An owner of one scope for several surfaces: the scope, its edge (the values by name and
  the sequence) and each registered surface's state, by surface name.
  """
  @type t :: %__MODULE__{scope: atom(), edge: Edge.t(), states: %{String.t() => Macaw.State.t()}}

  @doc """
  The scopes a process applies an event to itself (spec/04 §5): a page `:surface`,
  `:page`, `:region` (a region in the page's process) and `:viewer`; a persistent region
  `:surface`, `:region` and `:viewer`, its `:page` writes the page's. `:session` is the
  visit's and `:shared` its owner's, so both forward their writes.

      iex> Macaw.Live.Scopes.held(:page)
      [:surface, :page, :region, :viewer]
      iex> Macaw.Live.Scopes.held(:region)
      [:surface, :region, :viewer]
  """
  @spec held(:page | :region) :: [atom(), ...]
  def held(:page), do: [:surface, :page, :region, :viewer]
  def held(:region), do: [:surface, :region, :viewer]

  @doc """
  The values of `values` that `state` declares at `scope`, so a reader puts only its own
  names, never another surface's as unknown.
  """
  @spec scoped(Macaw.State.t(), atom(), map()) :: map()
  def scoped(%Macaw.State{} = state, scope, values) when is_map(values),
    do: Map.take(values, Map.keys(Macaw.State.values(state, scope)))

  @doc """
  An owner of `scope` under the edge `key`, holding no surface yet. `opts` are
  `Macaw.Live.Edge.new/3`'s (`seq:`).
  """
  @spec new(atom(), term(), keyword()) :: t()
  def new(scope, key, opts \\ []) when is_atom(scope),
    do: %__MODULE__{scope: scope, edge: Edge.new(key, %{}, opts)}

  @doc """
  A surface's state registered with the owner (a reader joining): `{owner, state,
  publication}`, the state `adopt/2` answers, kept as the surface's. A surface registered
  again replaces its state.
  """
  @spec register(t(), String.t(), Macaw.State.t()) ::
          {t(), Macaw.State.t(), Edge.publication() | nil}
  def register(%__MODULE__{} = owner, surface, %Macaw.State{} = state) do
    {owner, state, publication} = adopt(owner, state)
    {%{owner | states: Map.put(owner.states, surface, state)}, state, publication}
  end

  @doc """
  A state the owner's process holds itself joining the owner's values, never kept by the
  owner (the page's own surfaces, whose states the page holds): `{owner, state,
  publication}`. The state is put the owner's values of the names it declares at the
  scope; a name it declares that the owner holds no value of yet joins the owner's values
  at the state's own, published to the readers already joined (`nil` when none is new).
  """
  @spec adopt(t(), Macaw.State.t()) :: {t(), Macaw.State.t(), Edge.publication() | nil}
  def adopt(%__MODULE__{} = owner, %Macaw.State{} = state) do
    {:ok, state, _changed, _dropped} =
      Macaw.State.put(state, scoped(state, owner.scope, owner.edge.values))

    fresh = Map.drop(Macaw.State.values(state, owner.scope), Map.keys(owner.edge.values))
    {edge, publication} = Edge.publish(owner.edge, fresh)
    {%{owner | edge: edge}, state, publication}
  end

  @doc "A surface's state no longer held by the owner."
  @spec drop(t(), String.t()) :: t()
  def drop(%__MODULE__{} = owner, surface),
    do: %{owner | states: Map.delete(owner.states, surface)}

  @doc """
  A reader's event, forwarded to the owner, applied to the scope's states of the surface
  it came from (`Macaw.State.apply/3` with `scopes: [scope]`): `{:ok, owner, changed,
  publication}`, `changed` the values that changed by name, put into every other
  registered state and published (`nil` when nothing changed); or `{:error, faults}`, the
  event's faults with nothing changed, `{[:surface], {:not_joined, surface}}` for a
  surface never registered.
  """
  @spec apply(t(), String.t(), Macaw.Data.Event.t()) ::
          {:ok, t(), map(), Edge.publication() | nil} | {:error, [Macaw.Layers.Fault.t(), ...]}
  def apply(%__MODULE__{} = owner, surface, %Macaw.Data.Event{} = event) do
    with {:ok, state} <- registered(owner, surface),
         {:ok, state, changed} <- Macaw.State.apply(state, event, scopes: [owner.scope]) do
      values = Map.take(Macaw.State.values(state), changed)
      owner = %{owner | states: Map.put(owner.states, surface, state)}
      {owner, publication} = put(owner, values, surface)
      {:ok, owner, values, publication}
    end
  end

  defp registered(owner, surface) do
    case Map.fetch(owner.states, surface) do
      {:ok, state} -> {:ok, state}
      :error -> {:error, [{[:surface], {:not_joined, surface}}]}
    end
  end

  @doc """
  Values of the scope changed at the owner (its own write, or one applied on `except`):
  put into every registered state but `except`'s, each judging them by its declaration,
  and published: `{owner, publication}`, `nil` when none changed the owner's values.
  """
  @spec put(t(), map(), String.t() | nil) :: {t(), Edge.publication() | nil}
  def put(%__MODULE__{} = owner, values, except \\ nil) when is_map(values) do
    states =
      Map.new(owner.states, fn
        {^except, state} ->
          {except, state}

        {surface, state} ->
          {:ok, state, _changed, _dropped} =
            Macaw.State.put(state, scoped(state, owner.scope, values))

          {surface, state}
      end)

    {edge, publication} = Edge.publish(owner.edge, values)
    {%{owner | edge: edge, states: states}, publication}
  end

  @doc """
  The given scopes' values of a state restored from a host's persistence (spec/04 §5,
  `Macaw.State.restore/3`): `{state, dropped}`, the state with the values the carrier
  holds for those scopes' names, every other scope's values as they were, and the faults
  of the values the carrier holds that the declaration refuses. A carrier is one scope's
  (the visit's for `:session`, the viewer's for `:viewer`) or the page's, so a scope's
  values are never taken from another's carrier.
  """
  @spec restore(Macaw.State.t(), [atom()], module(), term()) ::
          {Macaw.State.t(), [Macaw.Layers.Fault.t()]}
  def restore(%Macaw.State{} = state, scopes, module, carrier)
      when is_list(scopes) and is_atom(module) do
    {:ok, restored, dropped} = Macaw.State.restore(state, module, carrier)

    values =
      for scope <- scopes,
          reduce: %{},
          do: (acc -> Map.merge(acc, Macaw.State.values(restored, scope)))

    {:ok, state, _changed, _put} = Macaw.State.put(state, values)
    {state, dropped}
  end

  @doc """
  The carrier with the state's values of the given scopes written through a host's
  persistence (`Macaw.State.persist/3`): every other scope's values left out, as
  `Macaw.State.follow/3` returns them to their initial values, which persistence never
  writes.
  """
  @spec persist(Macaw.State.t(), [atom()], module(), term()) :: term()
  def persist(%Macaw.State{} = state, scopes, module, carrier)
      when is_list(scopes) and is_atom(module) do
    {:ok, only, _changed} = Macaw.State.follow(state, scopes)
    Macaw.State.persist(only, module, carrier)
  end

  # -- a region's side of the page's `:page` edge (spec/04 §2, §5) ---------------------------

  @doc """
  The page of a transport under the supervisor `live`: its pid, registered in the
  supervisor's `Registry` as `{:page, transport_pid}`, or `nil`. A persistent region finds
  its page this way and by nothing else (spec/04 §3).
  """
  @spec page(atom(), pid()) :: pid() | nil
  def page(live, transport) when is_atom(live) and is_pid(transport) do
    case Registry.lookup(Macaw.Live.Supervisor.child(live, :registry), {:page, transport}) do
      [{pid, _value}] -> pid
      [] -> nil
    end
  end

  @doc """
  A reader in another process of the page's transport (a persistent region) joins the
  page's `:page` edge for its surface's state: `{:ok, seq, values}`, the page's `:page`
  values by name, or `{:error, reason}` as `Macaw.Live.Edge.join/3` answers. The page
  registers the state, so a `:page` write forwarded from it is judged by its declaration,
  monitors `pid` and sends it each publication directly.
  """
  @spec join(pid(), pid(), String.t(), Macaw.State.t(), pid()) ::
          {:ok, integer(), map()} | {:error, term()}
  def join(page, transport, surface, %Macaw.State{} = state, pid)
      when is_pid(page) and is_pid(transport) and is_pid(pid),
      do: Edge.call(page, {:join, {:page, transport}, pid, surface, state}, 5_000)

  @doc """
  A reader's event sent to the owner of a scope it doesn't hold, which applies it with
  `scopes: [scope]` and publishes what changed: `:ok`, never waiting. A region forwards a
  `:page` write to the page with the key `{:page, transport_pid}`; the page forwards a
  `:session` write to the visit (`Macaw.Live.Visit.apply/3`).
  """
  @spec forward(pid(), term(), String.t(), Macaw.Data.Event.t()) :: :ok
  def forward(owner, key, surface, %Macaw.Data.Event{} = event) when is_pid(owner) do
    send(owner, {:macaw_live, :apply, key, surface, event})
    :ok
  end

  @doc "A reader leaves an owner's edge: `:ok`, never waiting."
  @spec leave(pid(), term(), pid()) :: :ok
  def leave(owner, key, pid) when is_pid(owner) and is_pid(pid) do
    send(owner, {:macaw_live, :leave, key, pid})
    :ok
  end
end
