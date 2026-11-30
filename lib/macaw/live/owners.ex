defmodule Macaw.Live.Owners do
  @moduledoc false
  # Where the owners shared across viewers live (spec/04 §1, spec/01 §1): each `:shared`
  # owner is registered by its key through the supervisor's `owners:` (a source manager,
  # per node, in macaw_data's `Macaw.Data.Manager.Supervisor` under `<live>.Managers`
  # always), and started under `<live>.Owners`, `:transient`. The default is the supervisor's own
  # `Registry`; `{module, prefix}` is a module of the `:via` protocol, each owner named
  # `{prefix, key}` there, so a host of several nodes names `:global` or its own.
  #
  # An owner registers itself in its `init/1` and answers `:ignore` when its key is taken,
  # so a page starting one and `Owners` restarting a crashed one never race to two: the
  # one started first holds the key, and every caller then finds it.

  alias Macaw.Live.Supervisor, as: Live

  @doc false
  # The `:via` module and the name an owner of `key` registers under.
  @spec via(atom(), term()) :: {module(), term()}
  def via(live, key) do
    registry = Live.child(live, :registry)

    case Registry.meta(registry, :owners) do
      {:ok, {module, prefix}} -> {module, {prefix, key}}
      _default -> {Registry, {registry, key}}
    end
  end

  @doc false
  # The calling process registered as the owner of `key`: `:yes`, or `:no` when another
  # holds it.
  @spec register(atom(), term()) :: :yes | :no
  def register(live, key) do
    {module, name} = via(live, key)
    module.register_name(name, self())
  end

  @doc false
  # The owner of `key`, or `nil` for none registered.
  @spec whereis(atom(), term()) :: pid() | nil
  def whereis(live, key) do
    {module, name} = via(live, key)

    case module.whereis_name(name) do
      pid when is_pid(pid) -> pid
      _undefined -> nil
    end
  end

  @doc false
  # The owner of `key`, started under `<live>.Owners` with `child` when none is
  # registered: `{:ok, pid}`, the one started first when two race, or `{:error, reason}`.
  @spec ensure(atom(), term(), Supervisor.child_spec() | {module(), term()}) ::
          {:ok, pid()} | {:error, term()}
  def ensure(live, key, child) do
    case whereis(live, key) do
      pid when is_pid(pid) ->
        {:ok, pid}

      nil ->
        case DynamicSupervisor.start_child(Live.child(live, :owners), child) do
          {:ok, pid} -> {:ok, pid}
          :ignore -> found(live, key)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp found(live, key) do
    case whereis(live, key) do
      pid when is_pid(pid) -> {:ok, pid}
      nil -> {:error, :unregistered}
    end
  end

  @doc false
  # A digest of a term for a key, as `Macaw.Layers.Document.digest/1` digests data; a term
  # that isn't data (a source holding a process) is digested by its external form, which
  # names it on this node.
  @spec digest(term()) :: String.t()
  def digest(term) do
    case Macaw.Layers.Document.digest(term) do
      {:ok, digest} ->
        digest

      {:error, _faults} ->
        :crypto.hash(:sha256, :erlang.term_to_binary(term)) |> Base.encode16(case: :lower)
    end
  end
end
