defmodule Macaw.Live.Env do
  @moduledoc false
  # A mount's `env` judged (spec/01 §2): `show/2`'s keys as `show/2` words their faults
  # (macaw spec/06 §3.7), then the runtime's own keys, every fault at once, and the env with
  # every default filled in. `now:` and `mode:` are the runtime's to decide, the clock's and
  # the socket's (§7, §3.1), so a value given for either is dropped.

  alias Macaw.Layers.{Callback, Fault}

  @defaults [
    host: %{},
    persistence: nil,
    clock: {Macaw.Live.Clock.System, nil},
    debounce: 250,
    tick: 1_000,
    stale_after: nil,
    first_wait: 1_000,
    max_heap: 25_000_000,
    cell_timeout: 30_000,
    render_timeout: 1_000,
    render_reductions: 50_000_000,
    navigation: {Macaw.Live.Navigation.Message, nil},
    shared_key: nil,
    page: nil,
    viewer_id: nil,
    session_persistence: nil,
    viewer_persistence: nil,
    derived: nil,
    viewer: nil,
    width: 1200,
    row_height: 64,
    timeout: 5_000,
    heading_level: 2,
    links: nil,
    state: nil,
    event_budget: Macaw.Live.Visit.Budget.default()
  ]

  @pos_integers [
    :tick,
    :first_wait,
    :max_heap,
    :cell_timeout,
    :render_timeout,
    :render_reductions
  ]

  @doc false
  # `{:ok, env}` with every default, the registry the built-in one unless given, or
  # `{:error, faults}`: show/2's (sorted by path, as show/2 sorts them), then the runtime's in
  # the order of spec/01 §2.
  @spec judge(term()) :: {:ok, keyword()} | {:error, [Fault.t(), ...]}
  def judge(env) do
    if is_list(env) and Keyword.keyword?(env) do
      env = Keyword.drop(env, [:now, :mode])

      case Fault.sort(shown(env)) ++ runtime(env) do
        [] ->
          {:ok,
           @defaults
           |> Keyword.merge(env)
           |> Keyword.put_new_lazy(:registry, fn -> Macaw.Registry.from_config!([]) end)}

        faults ->
          {:error, faults}
      end
      |> with_derived()
    else
      {:error, [{[], {:type, :keyword}}]}
    end
  end

  # A surface's derived sources (spec/03 §3 stage 4): each of its engine's sources, by the
  # name of its one-element path, is a source the surface binds as any other, the engine's
  # `Macaw.Data.Derived.Output` under that name unless the host mapped the name itself.
  defp with_derived({:ok, env}) do
    case env[:derived] do
      nil ->
        {:ok, env}

      engine ->
        sources =
          for {[name] = path, _schema} <- Macaw.Data.Derived.Engine.schemas(engine),
              {:ok, output} <- [Macaw.Data.Derived.Engine.source(engine, path)],
              reduce: env[:sources] do
            sources -> Map.put_new(sources, name, {output, nil})
          end

        {:ok, Keyword.put(env, :sources, sources)}
    end
  end

  defp with_derived(faults), do: faults

  @doc false
  # The names of the derived sources a surface's engine runs, those it put in its sources.
  @spec derived(keyword()) :: MapSet.t()
  def derived(env) do
    case env[:derived] do
      nil ->
        MapSet.new()

      engine ->
        for {[name], _schema} <- Macaw.Data.Derived.Engine.schemas(engine),
            match?({%Macaw.Data.Derived.Output{}, _}, Map.get(env[:sources], name)),
            into: MapSet.new(),
            do: name
    end
  end

  # The keys mount/3 shares with show/2, worded as show/2 words them.
  defp shown(env) do
    sources =
      case Keyword.fetch(env, :sources) do
        {:ok, %{} = sources} when not is_struct(sources) -> []
        {:ok, _other} -> [{[:sources], {:type, :map}}]
        :error -> [{[:sources], :required}]
      end

    registry =
      case Keyword.fetch(env, :registry) do
        {:ok, %Macaw.Registry{}} -> []
        {:ok, _other} -> [{[:registry], {:type, :registry}}]
        :error -> []
      end

    ceiling =
      case Keyword.fetch(env, :ceiling) do
        {:ok, n} when is_integer(n) and n > 0 -> []
        {:ok, _other} -> [{[:ceiling], {:type, :pos_integer}}]
        :error -> [{[:ceiling], :required}]
      end

    sizes =
      for key <- [:width, :row_height],
          {:ok, value} <- [Keyword.fetch(env, key)],
          not (is_number(value) and value > 0),
          do: {[key], {:type, :pos_number}}

    timeout =
      case Keyword.fetch(env, :timeout) do
        {:ok, n} when is_integer(n) and n >= 0 -> []
        {:ok, _other} -> [{[:timeout], {:type, :non_neg_integer}}]
        :error -> []
      end

    state =
      case Keyword.get(env, :state) do
        nil -> []
        %Macaw.State{} -> []
        _other -> [{[:state], {:type, :state}}]
      end

    sources ++ registry ++ ceiling ++ sizes ++ timeout ++ context(env) ++ links(env) ++ state
  end

  # A theme and a heading level as a cell's context would refuse them.
  defp context(env) do
    given = Keyword.take(env, [:theme, :heading_level])
    filler = [mode: :socketless, instance: "env", size: {1, 1}, now: ~U[2000-01-01 00:00:00Z]]

    case Macaw.Component.Context.new(Keyword.merge(filler, given)) do
      {:ok, _context} -> []
      {:error, faults} -> faults
    end
  end

  # The host's links for a render with no socket (macaw spec/03 §3.3), as show/2 judges them.
  defp links(env) do
    case Keyword.fetch(env, :links) do
      :error ->
        []

      {:ok, nil} ->
        []

      {:ok, links} ->
        if is_list(links) and Keyword.keyword?(links) do
          unknown =
            for {key, _value} <- links,
                key not in [:params, :to],
                do: {[:links, key], :unknown_key}

          params =
            case Keyword.fetch(links, :params) do
              {:ok, %{} = params} when not is_struct(params) -> []
              {:ok, _other} -> [{[:links, :params], {:type, :map}}]
              :error -> []
            end

          to =
            case Keyword.fetch(links, :to) do
              {:ok, to} when is_function(to, 1) -> []
              {:ok, _other} -> [{[:links, :to], :not_a_function}]
              :error -> [{[:links, :to], :required}]
            end

          unknown ++ params ++ to
        else
          [{[:links], {:type, :keyword}}]
        end
    end
  end

  # The runtime's keys, in the order spec/01 §2 states their faults.
  defp runtime(env) do
    live =
      case Keyword.fetch(env, :live) do
        {:ok, name} ->
          if Macaw.Live.Supervisor.running?(name), do: [], else: [{[:live], {:not_running, name}}]

        :error ->
          [{[:live], :required}]
      end

    numbers =
      for key <- @pos_integers,
          {:ok, value} <- [Keyword.fetch(env, key)],
          not (is_integer(value) and value > 0),
          do: {[key], {:type, :pos_integer}}

    stale =
      case Keyword.get(env, :stale_after) do
        nil -> []
        n when is_integer(n) and n > 0 -> []
        _other -> [{[:stale_after], {:type, :pos_integer}}]
      end

    debounce =
      case Keyword.fetch(env, :debounce) do
        {:ok, n} when is_integer(n) and n >= 0 -> []
        {:ok, _other} -> [{[:debounce], {:type, :non_neg_integer}}]
        :error -> []
      end

    clock =
      case Keyword.fetch(env, :clock) do
        {:ok, clock} ->
          if Macaw.Live.Clock.clock?(clock), do: [], else: [{[:clock], {:type, :clock}}]

        :error ->
          []
      end

    navigation =
      case Keyword.fetch(env, :navigation) do
        {:ok, {module, _arg}} when is_atom(module) ->
          if exports?(module, navigate: 4), do: [], else: [{[:navigation], {:type, :navigation}}]

        {:ok, _other} ->
          [{[:navigation], {:type, :navigation}}]

        :error ->
          []
      end

    host =
      case Keyword.get(env, :host, %{}) do
        %{} = host when not is_struct(host) -> []
        _other -> [{[:host], {:type, :map}}]
      end

    derived =
      case Keyword.get(env, :derived) do
        nil -> []
        %Macaw.Data.Derived.Engine{} -> []
        _other -> [{[:derived], {:type, :engine}}]
      end

    live ++
      numbers ++
      stale ++
      debounce ++
      clock ++
      navigation ++
      persistence(env) ++
      host ++
      derived ++
      instances(env) ++ carriers(env) ++ budget(env)
  end

  # The visit's event budget (spec/01 §5.1): `[per_second: n, burst: n]` or `:unlimited`.
  defp budget(env) do
    case Keyword.fetch(env, :event_budget) do
      {:ok, option} -> Macaw.Live.Visit.Budget.faults(option)
      :error -> []
    end
  end

  # The instances of the scopes the page knows (spec/04 §5): `page:`, the page's path, and
  # `viewer_id:`, the host's id for the viewer, each `nil` or a non-empty string.
  defp instances(env) do
    for key <- [:page, :viewer_id],
        value = Keyword.get(env, key),
        value != nil,
        not (is_binary(value) and value != ""),
        do: {[key], {:type, :string}}
  end

  # The host's persistence of `:session` and `:viewer` state (spec/04 §5): each `nil` or
  # `[module: module, carrier: carrier]`, a Macaw.State.Persistence and its carrier.
  defp carriers(env) do
    Enum.flat_map([:session_persistence, :viewer_persistence], fn key ->
      case Keyword.get(env, key) do
        nil ->
          []

        opts when is_list(opts) ->
          if Keyword.keyword?(opts), do: carrier(key, opts), else: [{[key], {:type, :keyword}}]

        _other ->
          [{[key], {:type, :keyword}}]
      end
    end)
  end

  defp carrier(key, opts) do
    unknown =
      for {name, _value} <- opts, name not in [:module, :carrier], do: {[key, name], :unknown_key}

    module =
      case Keyword.fetch(opts, :module) do
        {:ok, module} when is_atom(module) ->
          if exports?(module, load: 2, store: 3),
            do: [],
            else: [{[key, :module], {:type, :persistence}}]

        {:ok, _other} ->
          [{[key, :module], {:type, :persistence}}]

        :error ->
          [{[key, :module], :required}]
      end

    unknown ++ module
  end

  # `nil`, or `[module: module, to: fun]`: a Macaw.State.Persistence and, for Url, the host's
  # function from params to a path.
  defp persistence(env) do
    case Keyword.get(env, :persistence) do
      nil ->
        []

      opts when is_list(opts) ->
        if Keyword.keyword?(opts),
          do: persistence_keys(opts),
          else: [{[:persistence], {:type, :keyword}}]

      _other ->
        [{[:persistence], {:type, :keyword}}]
    end
  end

  defp persistence_keys(opts) do
    unknown =
      for {key, _value} <- opts,
          key not in [:module, :to],
          do: {[:persistence, key], :unknown_key}

    module =
      case Keyword.fetch(opts, :module) do
        {:ok, module} when is_atom(module) ->
          if exports?(module, load: 2, store: 3),
            do: [],
            else: [{[:persistence, :module], {:type, :persistence}}]

        {:ok, _other} ->
          [{[:persistence, :module], {:type, :persistence}}]

        :error ->
          [{[:persistence, :module], :required}]
      end

    to =
      case {Keyword.fetch(opts, :to), Keyword.get(opts, :module)} do
        {{:ok, to}, _module} when is_function(to, 1) -> []
        {{:ok, _other}, _module} -> [{[:persistence, :to], :not_a_function}]
        {:error, Macaw.State.Persistence.Url} -> [{[:persistence, :to], :required}]
        {:error, _module} -> []
      end

    unknown ++ module ++ to
  end

  # A loaded module exporting every named function.
  defp exports?(module, functions) do
    Code.ensure_loaded?(module) and
      Enum.all?(functions, fn {fun, arity} -> Callback.exported?(module, fun, arity) end)
  end
end
