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

  **The page's `:page` owner finds those others in the page DAG** (`Macaw.Page.Graph`,
  macaw spec/03 §6.2), whose `sharing/2` indexes each `:page` identity to the surfaces
  declaring it (`sharers/3`): a write reaches its sharers at a cost independent of the
  surfaces registered. A surface the graph doesn't hold (one mounted by
  `Macaw.Live.mount/3` outside a page) is held aside, `unindexed`, and put every write;
  an owner without a graph (a page of `mount/3`'s surfaces, the visit's `:session`) or a
  write from a surface the graph doesn't hold puts it into every registered state.
  """

  alias Macaw.Live.Edge
  alias Macaw.Page.Graph

  @enforce_keys [:scope, :edge]
  defstruct [:scope, :edge, graph: nil, states: %{}, unindexed: MapSet.new()]

  @typedoc """
  An owner of one scope for several surfaces: the scope, its edge (the values by name and
  the sequence), the page DAG its `:page` writes are fanned out by (`nil` without one),
  each registered surface's state, by surface name, and the registered surfaces the graph
  doesn't hold.
  """
  @type t :: %__MODULE__{
          scope: atom(),
          edge: Edge.t(),
          graph: Graph.t() | nil,
          states: %{String.t() => Macaw.State.t()},
          unindexed: MapSet.t(String.t())
        }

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
  names, never another surface's as unknown: at `:session`, its overlays among them
  (`held/2`).
  """
  @spec scoped(Macaw.State.t(), atom(), map()) :: map()
  def scoped(%Macaw.State{} = state, scope, values) when is_map(values),
    do: Map.take(values, Map.keys(held(state, scope)))

  @doc """
  What `state` holds at `scope`, by name: `Macaw.State.values/2`'s, and at `:session` the
  visitor's overlay of each source its actions change too (macaw spec/13 §3.3), under its
  name `{:overlay, source}`, a tuple no state's name can be. The visit holds them as it
  holds the `:session` values (spec/04 §5): its edge carries them, and a page lands them.

      iex> surface =
      ...>   Macaw.Surface.build!("s",
      ...>     state: %{"menu" => %{type: :text, scope: :session}},
      ...>     cells: [{"macaw.reset", name: "again", kind: :control}]
      ...>   )
      iex> registry = Macaw.Registry.new!([Macaw.Builtin])
      iex> {:ok, validated} = Macaw.Surface.validate(surface, registry, %{})
      iex> {:ok, state} = Macaw.State.new(validated)
      iex> held = Macaw.Live.Scopes.held(state, :session)
      iex> {Map.fetch(held, "menu"), Enum.filter(Map.keys(held), &is_tuple/1)}
      {{:ok, nil}, []}
  """
  @spec held(Macaw.State.t(), atom()) :: map()
  def held(%Macaw.State{overlays: overlays} = state, :session) when map_size(overlays) > 0,
    do: Map.merge(Macaw.State.values(state, :session), overlays(state))

  def held(%Macaw.State{} = state, scope), do: Macaw.State.values(state, scope)

  defp overlays(%Macaw.State{overlays: overlays}),
    do: Map.new(overlays, fn {source, overlay} -> {{:overlay, source}, overlay} end)

  @doc """
  `values` put into `state` (`Macaw.State.put/2`), each judged by its declaration, and an
  overlay among them (`{:overlay, source}`, `held/2`) taken as its holder published it,
  for a source the state changes: `{:ok, state, changed, dropped}`, `changed` the moved
  overlays first and then the changed names, as `Macaw.State.apply/2` answers them. An
  overlay of a source the state doesn't change is left out, as an undeclared name is.
  """
  @spec land(Macaw.State.t(), map()) ::
          {:ok, Macaw.State.t(), list(), [Macaw.Layers.Fault.t()]}
  def land(%Macaw.State{overlays: overlays} = state, values)
      when is_map(values) and map_size(overlays) == 0,
      do: Macaw.State.put(state, values)

  def land(%Macaw.State{} = state, values) when is_map(values) do
    {overlays, plain} = Map.split_with(values, fn {name, _value} -> overlay?(name) end)
    {:ok, state, changed, dropped} = Macaw.State.put(state, plain)

    moved =
      for {{:overlay, source} = name, %Macaw.Overlay{} = overlay} <- overlays,
          {:ok, held} <- [Map.fetch(state.overlays, source)],
          held != overlay,
          do: {name, overlay}

    taken =
      for {{:overlay, source}, overlay} <- moved, into: state.overlays, do: {source, overlay}

    names = for {name, _overlay} <- moved, do: name
    {:ok, %{state | overlays: taken}, Enum.sort(names) ++ changed, dropped}
  end

  defp overlay?({:overlay, source}) when is_binary(source), do: true
  defp overlay?(_name), do: false

  @doc """
  An owner of `scope` under the edge `key`, holding no surface yet. `opts` are
  `Macaw.Live.Edge.new/3`'s (`seq:`) and `graph:`, the page DAG a `:page` owner fans its
  writes out by (`nil`, the default, for none).
  """
  @spec new(atom(), term(), keyword()) :: t()
  def new(scope, key, opts \\ []) when is_atom(scope) do
    {graph, opts} = Keyword.pop(opts, :graph)
    %__MODULE__{scope: scope, edge: Edge.new(key, %{}, opts), graph: graph}
  end

  @doc """
  The other surfaces sharing each of `names` with `surface` at `:page`, read from the page
  DAG's index (`Macaw.Page.Graph.sharing/2`, macaw spec/03 §2.1, §6.2): `{:ok, %{other =>
  names}}`, each other surface to the names it shares, at a cost independent of the
  page's surfaces; `:error` when there is no graph or it doesn't hold the surface's state
  of every name (a surface mounted outside the page), so the caller finds them otherwise.

      iex> Macaw.Live.Scopes.sharers(nil, "a", ["zoom"])
      :error
  """
  @spec sharers(Graph.t() | nil, String.t() | nil, [String.t()]) ::
          {:ok, %{String.t() => [String.t(), ...]}} | :error
  def sharers(%Graph{} = graph, surface, names) when is_binary(surface) and is_list(names) do
    if Enum.all?(names, &indexed?(graph, surface, &1)) do
      {:ok,
       for name <- names,
           {:state, other, ^name} <- Graph.sharing(graph, {:state, surface, name}),
           reduce: %{} do
         acc -> Map.update(acc, other, [name], &[name | &1])
       end}
    else
      :error
    end
  end

  def sharers(_graph, _surface, _names), do: :error

  @doc """
  Whether the page DAG `graph` holds `surface`'s state of `name` (`nil` holds none).
  """
  @spec indexed?(Graph.t() | nil, String.t(), String.t()) :: boolean()
  def indexed?(%Graph{ranks: ranks}, surface, name),
    do: Map.has_key?(ranks, {:state, surface, name})

  def indexed?(nil, _surface, _name), do: false

  @doc """
  A surface's state registered with the owner (a reader joining): `{owner, state,
  publication}`, the state `adopt/2` answers, kept as the surface's. A surface registered
  again replaces its state.
  """
  @spec register(t(), String.t(), Macaw.State.t()) ::
          {t(), Macaw.State.t(), Edge.publication() | nil}
  def register(%__MODULE__{} = owner, surface, %Macaw.State{} = state) do
    {owner, state, publication} = adopt(owner, state)
    unindexed = unindexed(owner, surface, state)

    {%{owner | states: Map.put(owner.states, surface, state), unindexed: unindexed}, state,
     publication}
  end

  # The registered surfaces a graph-fanned owner must put every write into: those of its
  # graph's page it doesn't hold. Without a graph every write reaches every state anyway.
  defp unindexed(%__MODULE__{graph: nil} = owner, _surface, _state), do: owner.unindexed

  defp unindexed(owner, surface, state) do
    names = Map.keys(Macaw.State.values(state, owner.scope))

    if Enum.all?(names, &indexed?(owner.graph, surface, &1)),
      do: MapSet.delete(owner.unindexed, surface),
      else: MapSet.put(owner.unindexed, surface)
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
    {:ok, state, _changed, _dropped} = land(state, scoped(state, owner.scope, owner.edge.values))
    fresh = Map.drop(held(state, owner.scope), Map.keys(owner.edge.values))
    {edge, publication} = Edge.publish(owner.edge, fresh)
    {%{owner | edge: edge}, state, publication}
  end

  @doc "A surface's state no longer held by the owner."
  @spec drop(t(), String.t()) :: t()
  def drop(%__MODULE__{} = owner, surface),
    do: %{
      owner
      | states: Map.delete(owner.states, surface),
        unindexed: MapSet.delete(owner.unindexed, surface)
    }

  @doc """
  A reader's event, forwarded to the owner, applied to the scope's states of the surface
  it came from (`Macaw.State.apply/3` with `scopes: [scope]` and `legal:`, the legal values
  of the `values_from` states it writes, `%{}` by default): `{:ok, owner, changed,
  publication}`, `changed` the values that changed by name, put into every other
  registered state and published (`nil` when nothing changed); or `{:error, faults}`, the
  event's faults with nothing changed, `{[:surface], {:not_joined, surface}}` for a
  surface never registered.
  """
  @spec apply(t(), String.t(), Macaw.Data.Event.t(), map()) ::
          {:ok, t(), map(), Edge.publication() | nil} | {:error, [Macaw.Layers.Fault.t(), ...]}
  def apply(%__MODULE__{} = owner, surface, %Macaw.Data.Event{} = event, legal \\ %{}) do
    with {:ok, state} <- registered(owner, surface),
         {:ok, state, changed} <-
           Macaw.State.apply(state, event, scopes: [owner.scope], legal: legal) do
      values = changed_values(state, changed)
      owner = %{owner | states: Map.put(owner.states, surface, state)}
      {owner, publication} = put(owner, values, surface)
      {:ok, owner, values, publication}
    end
  end

  # The changed names' values, a moved overlay's (`{:overlay, source}`) among them.
  defp changed_values(%Macaw.State{overlays: overlays} = state, changed)
       when map_size(overlays) > 0,
       do: Map.take(Map.merge(Macaw.State.values(state), overlays(state)), changed)

  defp changed_values(state, changed), do: Map.take(Macaw.State.values(state), changed)

  defp registered(owner, surface) do
    case Map.fetch(owner.states, surface) do
      {:ok, state} -> {:ok, state}
      :error -> {:error, [{[:surface], {:not_joined, surface}}]}
    end
  end

  @doc """
  Values of the scope changed at the owner, written on the surface `from` (a registered
  reader's, or one the owner's process holds; `nil` for the owner's own): put into the
  other registered states holding them, each judging them by its declaration, and
  published: `{owner, publication}`, `nil` when none changed the owner's values.

  A `:page` owner with a graph finds those states by its index (`sharers/3`), plus the
  registered surfaces it doesn't hold, so the write costs the surfaces sharing it, never
  a walk of every registered state; otherwise every registered state but `from`'s is put
  the values it declares.
  """
  @spec put(t(), map(), String.t() | nil) :: {t(), Edge.publication() | nil}
  def put(%__MODULE__{} = owner, values, from \\ nil) when is_map(values) do
    states =
      case sharers(owner.graph, from, Map.keys(values)) do
        {:ok, sharers} ->
          sharers
          |> Enum.filter(fn {surface, _names} -> Map.has_key?(owner.states, surface) end)
          |> Enum.concat(for s <- owner.unindexed, s != from, do: {s, Map.keys(values)})
          |> Enum.reduce(owner.states, fn {surface, names}, states ->
            Map.update!(states, surface, &put_state(&1, owner.scope, Map.take(values, names)))
          end)

        :error ->
          Map.new(owner.states, fn
            {^from, state} -> {from, state}
            {surface, state} -> {surface, put_state(state, owner.scope, values)}
          end)
      end

    {edge, publication} = Edge.publish(owner.edge, values)
    {%{owner | edge: edge, states: states}, publication}
  end

  defp put_state(state, scope, values) do
    {:ok, state, _changed, _dropped} = land(state, scoped(state, scope, values))
    state
  end

  @doc """
  The given scopes' values of a state restored from a host's persistence (spec/04 §5,
  `Macaw.State.restore/3`): `{state, dropped}`, the state with the values the carrier
  holds for those scopes' names, every other scope's values as they were, and the faults
  of the values the carrier holds that the declaration refuses. A carrier is one scope's
  (the visit's for `:session`, the viewer's for `:viewer`) or the page's, so a scope's
  values are never taken from another's carrier. A `:session` restore takes the
  visitor's overlays the carrier holds too, each row judged again (macaw spec/13 §3.5):
  the changes a host's policy holds `:session`, which a URL never carries.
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
    overlays = if :session in scopes, do: restored.overlays, else: state.overlays
    {%{state | overlays: overlays}, dropped}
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
  `:session` write to the visit (`Macaw.Live.Visit.apply/4`). `legal` is the current legal
  values of the `values_from` states the event writes, by name, as the sender read them
  (`Macaw.Surface.legal/2`), which the owner judges those writes against (`apply/4`);
  `%{}` by default, and a `values_from` write sent without its values is refused.
  """
  @spec forward(pid(), term(), String.t(), Macaw.Data.Event.t(), map()) :: :ok
  def forward(owner, key, surface, %Macaw.Data.Event{} = event, legal \\ %{})
      when is_pid(owner) and is_map(legal) do
    send(owner, {:macaw_live, :apply, key, surface, event, legal})
    :ok
  end

  @doc "A reader leaves an owner's edge: `:ok`, never waiting."
  @spec leave(pid(), term(), pid()) :: :ok
  def leave(owner, key, pid) when is_pid(owner) and is_pid(pid) do
    send(owner, {:macaw_live, :leave, key, pid})
    :ok
  end
end
