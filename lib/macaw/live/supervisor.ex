defmodule Macaw.Live.Supervisor do
  @moduledoc """
  The supervisor a host adds to its tree; everything the runtime starts lives under it
  (spec/01 §1). Copied from visualize's `Visualize.Board.Supervisor` and adapted: host-named,
  its children fixed, and no application process.

  **The library starts no process of its own** (visualize spec/15 §8.1, D-146). It has no
  application callback that starts anything; a host adds one supervisor, names it, and
  passes the name wherever the runtime is used:

      children = [
        {Macaw.Live.Supervisor, name: MyApp.Macaw},
        MyAppWeb.Endpoint
      ]

  Its children, `:one_for_one`, each named from the host's name:

    * `<name>.Registry`, a `Registry` of unique keys: pages and regions by transport, and
      the default owners (spec/04);
    * `<name>.Topics`, a `Registry` of duplicate keys: the default notification
      behavior's subscribers (spec/03 §7);
    * `<name>.Cells`, a `DynamicSupervisor` of every contained cell, `:temporary`
      (spec/02);
    * `<name>.Owners`, a `DynamicSupervisor` of every `:shared` owner and source manager,
      `:transient` (spec/04, spec/03 §2);
    * `<name>.Tasks`, a `Task.Supervisor` of turns and proofs (spec/03 §2.1, spec/01 §3.3);
    * `<name>.Tables`, the heir of every source manager's table, which keeps it a grace
      past the manager's end (spec/03 §2);
    * the asset store's process, when the store needs one: a store module exporting
      `child_spec/1` is started with its argument and `name: <name>.Assets` (spec/06 §2);
    * the proxy cache's process, when the cache needs one, the same way, as
      `<name>.ProxyCache` (spec/06 §1.5);
    * the render memo's process, when the memo needs one, the same way, as
      `<name>.Renders` (spec/01 §3.4).

  **It loads the node's application code before it starts them** (spec/01 §3.3), as a
  release in embedded mode has it loaded: a proof's liveness bound times a render blocked,
  and a render's first call of a module not yet loaded waits on the node's one code server,
  which a loaded host can keep past `render_timeout:`, the cell then drawn crashed `:hung`
  (macaw_live#116). For a release this checks each module and loads none.
  """

  use Supervisor

  @behaviors %{
    notify: {Macaw.Live.Notify, [subscribe: 2, unsubscribe: 2, broadcast: 3]},
    owners: {:via, [register_name: 2, whereis_name: 1, unregister_name: 1, send: 2]},
    assets: {Macaw.Live.Assets.Store, [put: 3, fetch: 2]},
    proxy_cache: {Macaw.Live.Proxy.Cache, [get: 3, put: 4]},
    renders: {Macaw.Live.Renders, [get: 2, put: 3]}
  }

  @defaults [
    notify: {Macaw.Live.Notify.Local, nil},
    owners: nil,
    assets: {Macaw.Live.Assets.Store.Memory, limit: 4_096},
    proxy_cache: {Macaw.Live.Proxy.Cache.Memory, entries: 10_000, bytes: 268_435_456},
    renders: {Macaw.Live.Renders.Memory, entries: 10_000, bytes: 268_435_456},
    detectors: %{},
    memory: nil
  ]

  @doc """
  Starts the supervisor (spec/01 §1): `{:ok, pid}`, or `{:error, faults}` with every fault
  of its options at once, by key. `name:` is required, an atom: the supervisor's registered
  name, every child's derived from it. `notify:`, `owners:`, `assets:`, `proxy_cache:` and
  `renders:` are each `{module, arg}` of a loaded module implementing its behavior (`owners:` the
  `:via` protocol's four functions, its default the supervisor's own `Registry`).
  `detectors:` maps a source's name to its change detector (spec/03 §7.1): `{module, opts}`
  or `{module, opts, every: ms}` of a module implementing macaw_data's
  `Macaw.Data.Source.Detector`, `%{}` by default. `memory:` is the bytes the host's source
  managers may hold together (spec/03 §2.4), a positive integer, `nil` (no budget) by
  default.

  Faults: `{[:name], :required}`, `{[:name], {:type, :atom}}`, `{[key], :unknown_key}`, and
  `{[key], {:type, behavior}}` for a `notify:`, `owners:`, `assets:`, `proxy_cache:` or `renders:` it
  can't use, `{[:detectors], {:type, :map}}`, and `{[:detectors, name], {:type,
  Macaw.Data.Source.Detector}}` for a detector it can't use, and `{[:memory], {:type,
  :pos_integer}}`. Options that aren't a keyword list are `{[], {:type, :keyword}}`.
  """
  @spec start_link(term()) :: {:ok, pid()} | {:error, [Macaw.Base.Fault.t(), ...] | term()}
  def start_link(opts) do
    with {:ok, opts} <- options(opts) do
      Supervisor.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
    end
  end

  @doc """
  `start_link/1`, raising its faults as an `ArgumentError` for a host at boot: the pid, or
  the raise.
  """
  @spec start_link!(keyword()) :: pid()
  def start_link!(opts) do
    case start_link(opts) do
      {:ok, pid} -> pid
      {:error, reason} -> raise ArgumentError, message(reason)
    end
  end

  @doc "Its child spec, for a host's tree: a supervisor, its id the name given."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  @doc """
  The name of one of the supervisor's children, derived from the host's name:
  `:registry`, `:topics`, `:cells`, `:owners`, `:tasks`, `:managers` (macaw_data's
  `Macaw.Data.Manager.Supervisor`), `:tables` (its tables' heir, which a derived output's
  table is handed to as well), `:assets`, `:proxy_cache` or `:renders`.

      iex> Macaw.Live.Supervisor.child(MyApp.Macaw, :tasks)
      MyApp.Macaw.Tasks
      iex> Macaw.Live.Supervisor.child(MyApp.Macaw, :managers)
      MyApp.Macaw.Managers
  """
  @spec child(
          atom(),
          :registry
          | :topics
          | :cells
          | :owners
          | :tasks
          | :managers
          | :tables
          | :assets
          | :proxy_cache
          | :renders
        ) :: atom()
  def child(name, :registry), do: Module.concat(name, Registry)
  def child(name, :topics), do: Module.concat(name, Topics)
  def child(name, :cells), do: Module.concat(name, Cells)
  def child(name, :owners), do: Module.concat(name, Owners)
  def child(name, :tasks), do: Module.concat(name, Tasks)
  def child(name, :managers), do: Module.concat(name, Managers)

  def child(name, :tables),
    do: Macaw.Data.Manager.Supervisor.child(child(name, :managers), :tables)

  def child(name, :assets), do: Module.concat(name, Assets)
  def child(name, :proxy_cache), do: Module.concat(name, ProxyCache)
  def child(name, :renders), do: Module.concat(name, Renders)

  @doc """
  Whether a supervisor of this name is running: a host passes the name as `live:`, and a
  name not started is `{:not_running, name}` there (spec/01 §2).
  """
  @spec running?(term()) :: boolean()
  def running?(name) when is_atom(name) and name != nil,
    do: is_pid(Process.whereis(child(name, :tasks)))

  def running?(_name), do: false

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    :ok = loaded()

    children =
      [
        # Its meta holds the notification transport (spec/03 §7) and where owners register
        # (spec/04 §1), read by name.
        {Registry,
         keys: :unique,
         name: child(name, :registry),
         meta: [
           notify: Keyword.fetch!(opts, :notify),
           owners: Keyword.fetch!(opts, :owners),
           assets: store_arg(name, :assets, opts[:assets]),
           proxy_cache: store_arg(name, :proxy_cache, opts[:proxy_cache]),
           renders: store_arg(name, :renders, opts[:renders]),
           detectors: Keyword.fetch!(opts, :detectors),
           memory: Keyword.fetch!(opts, :memory)
         ]},
        {Registry, keys: :duplicate, name: child(name, :topics)},
        {DynamicSupervisor, name: child(name, :cells), strategy: :one_for_one},
        {DynamicSupervisor, name: child(name, :owners), strategy: :one_for_one},
        {Task.Supervisor, name: child(name, :tasks)},
        # The source managers, macaw_data's (spec/03 §2, macaw_data#461, #137): their
        # registry, the managers, their turns' tasks and their tables' heir. What they took
        # from this supervisor is passed in: the change transport and each source's topic
        # on it (spec/03 §7), whether a source's owner tells its manager when it has an
        # answer (a derived output's), the change detectors and the memory budget.
        {Macaw.Data.Manager.Supervisor,
         name: child(name, :managers),
         memory: Keyword.fetch!(opts, :memory),
         detectors: Keyword.fetch!(opts, :detectors),
         notify: transport(name, Keyword.fetch!(opts, :notify)),
         topic: &Macaw.Live.Notify.topic(name, :source, &1),
         told?: &Macaw.Live.Derived.Source.told?/1}
      ] ++
        store(name, :assets, opts[:assets]) ++
        store(name, :proxy_cache, opts[:proxy_cache]) ++ store(name, :renders, opts[:renders])

    Supervisor.init(children, strategy: :one_for_one)
  end

  @doc false
  # Every module of the node's loaded applications loaded, before anything is proved
  # (spec/01 §3.3): those not loaded yet whose object code is in their application's
  # `ebin`. A module without (an archive's, such as hex's under Mix) is left as it is, its
  # first call failing as it would have: handed to the load, it would be searched for on
  # the code path again at every start, 85 ms of the code server's for hex's 123, which
  # every module load of the node queued behind (macaw_live#126). Loaded modules are
  # skipped here, so a start once all is loaded sends the code server no load.
  #
  # Each module is loaded on its own (`:code.ensure_loaded/1`), never as one atomic batch:
  # a batch is loaded whole by every start that finds it unloaded, and fails whole when
  # one module does (left `not_purged` by a load beside it), so the next start pays for
  # all again. Thirty-two supervisors starting cold at once batched 1,834 modules for 79 s
  # (macaw_live#128); one module at a time, the code server loads each once and answers
  # the others it already holds. A host starts one supervisor, and the test host loads
  # once before its suite (test/test_helper.exs).
  @spec loaded() :: :ok
  def loaded do
    for {app, _description, _version} <- Application.loaded_applications(),
        unloaded <- [
          Enum.reject(Application.spec(app, :modules) || [], &:erlang.module_loaded/1)
        ],
        unloaded != [],
        {:ok, ebin} <- [ebin(app)],
        module <- unloaded,
        not :erlang.module_loaded(module),
        File.regular?(Path.join(ebin, Atom.to_string(module) <> ".beam")),
        do: _loaded = :code.ensure_loaded(module)

    :ok
  end

  # The application's `ebin` directory, `{:ok, dir}`, or `:error` for an application the
  # code path doesn't name.
  defp ebin(app) do
    case :code.lib_dir(app) do
      {:error, :bad_name} -> :error
      dir -> {:ok, Path.join(dir, "ebin")}
    end
  end

  # The asset store's, the proxy cache's or the render memo's process, when its module has one to start,
  # given the argument its callbacks take (its registry meta, read by `Macaw.Live.Assets`
  # and `Macaw.Live.Proxy.Cache`).
  defp store(name, key, {module, _arg} = store) do
    if process?(module),
      do: [Supervisor.child_spec({module, elem(store_arg(name, key, store), 1)}, [])],
      else: []
  end

  # The change transport as the managers subscribe through it (`module.subscribe(arg,
  # topic)`): the default's argument its Topics registry, as `Macaw.Live.Notify` reads it.
  defp transport(name, {Macaw.Live.Notify.Local, nil}),
    do: {Macaw.Live.Notify.Local, child(name, :topics)}

  defp transport(_name, {module, arg}), do: {module, arg}

  # A store's argument as its callbacks take it: a store with a process is given its
  # options with its child's name, a keyword list (`arg: arg` for another term).
  defp store_arg(name, key, {module, arg}) do
    if process?(module) do
      args = if is_list(arg) and Keyword.keyword?(arg), do: arg, else: [arg: arg]
      {module, Keyword.put(args, :name, child(name, key))}
    else
      {module, arg}
    end
  end

  defp process?(module),
    do: Code.ensure_loaded?(module) and Macaw.Base.Callback.exported?(module, :child_spec, 1)

  # The options with their defaults, or every fault at once.
  defp options(opts) do
    if is_list(opts) and Keyword.keyword?(opts) do
      unknown =
        for {key, _value} <- opts,
            key != :name and not Keyword.has_key?(@defaults, key),
            do: {[key], :unknown_key}

      name =
        case Keyword.fetch(opts, :name) do
          {:ok, name} when is_atom(name) and name not in [nil, true, false] -> []
          {:ok, _other} -> [{[:name], {:type, :atom}}]
          :error -> [{[:name], :required}]
        end

      behaviors =
        for {key, value} <- opts,
            Map.has_key?(@behaviors, key),
            not behavior?(key, value),
            do: {[key], {:type, elem(Map.fetch!(@behaviors, key), 0)}}

      detectors =
        case Keyword.fetch(opts, :detectors) do
          {:ok, detectors} -> detectors(detectors)
          :error -> []
        end

      memory =
        case Keyword.get(opts, :memory) do
          nil -> []
          bytes when is_integer(bytes) and bytes > 0 -> []
          _other -> [{[:memory], {:type, :pos_integer}}]
        end

      case Macaw.Base.Fault.sort(name ++ unknown ++ behaviors ++ detectors ++ memory) do
        [] -> {:ok, Keyword.merge(@defaults, opts)}
        faults -> {:error, faults}
      end
    else
      {:error, [{[], {:type, :keyword}}]}
    end
  end

  # The change detectors by source name (spec/03 §7.1): each `{module, opts}` or `{module,
  # opts, [every: ms]}` of a loaded module exporting the detector behavior's callbacks.
  defp detectors(detectors) when is_map(detectors) do
    for {name, given} <- detectors, not detector?(name, given) do
      {[:detectors, name], {:type, Macaw.Data.Source.Detector}}
    end
  end

  defp detectors(_detectors), do: [{[:detectors], {:type, :map}}]

  defp detector?(name, {module, opts}) when is_binary(name),
    do: detector_module?(module) and Keyword.keyword?(opts)

  defp detector?(name, {module, opts, extra}) when is_binary(name) and is_list(extra) do
    detector_module?(module) and Keyword.keyword?(opts) and Keyword.keyword?(extra) and
      Enum.all?(extra, fn
        {:every, ms} -> is_integer(ms) and ms > 0
        _other -> false
      end)
  end

  defp detector?(_name, _given), do: false

  defp detector_module?(module) do
    is_atom(module) and Code.ensure_loaded?(module) and
      Enum.all?([init: 3, detect: 2, sees: 1], fn {fun, arity} ->
        Macaw.Base.Callback.exported?(module, fun, arity)
      end)
  end

  # `{module, arg}` of a loaded module exporting its behavior's callbacks; the owners'
  # default, `nil`, is the supervisor's own registry.
  defp behavior?(:owners, nil), do: true

  defp behavior?(key, {module, _arg}) when is_atom(module) do
    {_behavior, callbacks} = Map.fetch!(@behaviors, key)

    Code.ensure_loaded?(module) and
      Enum.all?(callbacks, fn {fun, arity} ->
        Macaw.Base.Callback.exported?(module, fun, arity)
      end)
  end

  defp behavior?(_key, _value), do: false

  defp message(faults) when is_list(faults) do
    "Macaw.Live.Supervisor: " <>
      Enum.map_join(faults, "; ", fn fault ->
        Macaw.Base.Fault.format(fault, root: "options", words: &Macaw.Layers.Words.words/1)
      end)
  end

  defp message(reason), do: "Macaw.Live.Supervisor: #{inspect(reason)}"
end
