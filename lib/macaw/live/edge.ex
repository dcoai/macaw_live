defmodule Macaw.Live.Edge do
  @moduledoc """
  The owner–mirror protocol (spec/04 §1): how a node of a page's DAG held in another
  process reaches the processes that read it. One protocol serves every crossing edge: a
  `:shared` owner (spec/04 §4), the visit's and the page's scopes (spec/04 §5), and the page and its
  persistent regions once macaw has them (spec/04 §3). They differ only in where the owner
  lives and how it is found.

  **An owner holds a node; a mirror in each reading process holds its last value.**

    * **The owner's side is this struct:** its key, its current values and a sequence,
      increased by one at each change it publishes. `publish/2` answers the publication,
      `{:macaw_live, :edge, key, seq, values}` with `values` only the names that changed,
      or `nil` when nothing did: an unchanged result is never published, so propagation
      stops at the owner.
    * **A mirror joins** with `join/3`, answered `{:ok, seq, values}`, every current value
      (`current/1`), and holds them in a `Macaw.Live.Edge.Mirror`, which applies the next
      publication it expects, ignores a repeat and finds a gap, which it answers by joining
      again and taking the answer whole.
    * **An owner that ends** is a `:DOWN` the mirror reads: it keeps its values and joins
      the restarted or next owner, taking its answer whole.
    * **Values are judged where they land:** a state value is put into the reader's
      `Macaw.State` with `Macaw.State.put/2` (`Macaw.Live.Edge.Mirror.land/3`), judged by
      the reader's own declaration; a value it refuses is dropped and reported.

  **A restarted owner's sequence starts past every sequence its predecessor published:**
  `new/2` starts it at the system's microseconds. A late publication of the old owner is
  then a repeat, and the new owner's first is a gap the mirror rejoins at, so a mirror
  never applies one owner's change over another's values. The protocol is modeled in
  extla (`Macaw.Live.Specs.Edge`) and checked over every ordering it reaches.

  The protocol's calls (`join/3`, and the owners' own) are messages with a deadline and
  the owner monitored, so a call to an owner that ended or hangs answers an error value,
  never an exit in the caller.
  """

  defstruct [:key, seq: 0, values: %{}]

  @typedoc "An owner's side of an edge: its key, its sequence and its current values."
  @type t :: %__MODULE__{key: term(), seq: integer(), values: %{term() => term()}}

  @typedoc "A publication, as it travels to every mirror."
  @type publication :: {:macaw_live, :edge, term(), integer(), %{term() => term()}}

  @doc """
  An owner's side of an edge under `key`, holding `values`, its sequence started past any
  its predecessor could have published: the system's microseconds, or `seq:` for an owner
  that knows its predecessor's last sequence (a host persisting it, a test).

      iex> edge = Macaw.Live.Edge.new("wall", %{"pick" => nil})
      iex> {:ok, _seq, values} = Macaw.Live.Edge.current(edge)
      iex> values
      %{"pick" => nil}
  """
  @spec new(term(), map(), keyword()) :: t()
  def new(key, values \\ %{}, opts \\ []) when is_map(values) and is_list(opts) do
    seq = Keyword.get_lazy(opts, :seq, fn -> System.system_time(:microsecond) end)
    %__MODULE__{key: key, seq: seq, values: values}
  end

  @doc """
  The owner's values after a change, and its publication: `{edge, publication}` with only
  the names whose values changed, under the next sequence, or `{edge, nil}`, the edge as it
  was, when none did.

      iex> edge = Macaw.Live.Edge.new("wall", %{"pick" => nil, "zoom" => 1})
      iex> {edge, {:macaw_live, :edge, "wall", seq, changed}} = Macaw.Live.Edge.publish(edge, %{"pick" => "a", "zoom" => 1})
      iex> {changed, seq == edge.seq}
      {%{"pick" => "a"}, true}
      iex> Macaw.Live.Edge.publish(edge, %{"pick" => "a"})
      {edge, nil}
  """
  @spec publish(t(), map()) :: {t(), publication() | nil}
  def publish(%__MODULE__{} = edge, values) when is_map(values) do
    changed =
      for {name, value} <- values,
          Map.get(edge.values, name, :none) !== value,
          into: %{},
          do: {name, value}

    if changed == %{} do
      {edge, nil}
    else
      seq = edge.seq + 1
      edge = %{edge | seq: seq, values: Map.merge(edge.values, changed)}
      {edge, {:macaw_live, :edge, edge.key, seq, changed}}
    end
  end

  @doc "A joiner's answer: `{:ok, seq, values}`, every current value."
  @spec current(t()) :: {:ok, integer(), map()}
  def current(%__MODULE__{seq: seq, values: values}), do: {:ok, seq, values}

  @doc """
  Joins the edge `key` of the owner process `owner` for the process `pid`: `{:ok, seq,
  values}`, every current value, or `{:error, reason}`: `{:down, reason}` for an owner that
  ended, `:timeout` for one that didn't answer within 5,000 ms, and the owner's own refusal
  of a key it doesn't hold. The owner monitors the joiner when it sends to it directly.
  """
  @spec join(pid(), term(), pid()) :: {:ok, integer(), map()} | {:error, term()}
  def join(owner, key, pid) when is_pid(owner) and is_pid(pid),
    do: call(owner, {:join, key, pid}, 5_000)

  @doc false
  # A call to an owner process: the request sent with a reply reference, the owner
  # monitored, and its answer, `{:error, {:down, reason}}` for an owner that ended, or
  # `{:error, :timeout}` past `timeout` ms. A reply that comes after the deadline is the
  # runtime's message, which the page's hook halts on.
  @spec call(pid(), term(), non_neg_integer()) :: term()
  def call(owner, request, timeout) when is_pid(owner) do
    ref = Process.monitor(owner)
    send(owner, {:macaw_live, :call, request, {self(), ref}})

    receive do
      {:macaw_live, :reply, ^ref, answer} ->
        Process.demonitor(ref, [:flush])
        answer

      {:DOWN, ^ref, :process, _pid, reason} ->
        {:error, {:down, reason}}
    after
      timeout ->
        Process.demonitor(ref, [:flush])
        {:error, :timeout}
    end
  end

  @doc false
  # An owner's answer to a call.
  @spec reply({pid(), reference()}, term()) :: :ok
  def reply({pid, ref}, answer) do
    send(pid, {:macaw_live, :reply, ref, answer})
    :ok
  end
end

defmodule Macaw.Live.Edge.Mirror do
  @moduledoc """
  A mirror of an edge (spec/04 §1): the last values a reading process holds of a node
  another process owns, and the sequence they are as of. `Macaw.Live.Edge` is the owner's
  side.

    * `new/2` takes a join's answer whole;
    * `take/3` reads a publication: the next sequence is applied, its values merged over
      the held ones; one at or below the held sequence is a repeat and ignored; one past
      the next is a gap, which the reader answers by joining again and taking the answer
      whole with `whole/2`, so no change is applied twice or lost;
    * `land/3` puts state values into the reader's `Macaw.State` with
      `Macaw.State.put/2`, judged by the reader's own declaration: a value it refuses is
      dropped, its faults kept in `dropped` for the reader's `info/1`.
  """

  defstruct [:key, seq: nil, values: %{}, dropped: []]

  @typedoc "A mirror: the edge's key, the sequence held, the values and the faults dropped."
  @type t :: %__MODULE__{
          key: term(),
          seq: integer() | nil,
          values: map(),
          dropped: [Macaw.Layers.Fault.t()]
        }

  @doc """
  A mirror of `key` holding a join's answer.

      iex> mirror = Macaw.Live.Edge.Mirror.new("wall", {:ok, 7, %{"pick" => nil}})
      iex> {mirror.seq, mirror.values}
      {7, %{"pick" => nil}}
  """
  @spec new(term(), {:ok, integer(), map()}) :: t()
  def new(key, {:ok, seq, values}) when is_integer(seq) and is_map(values),
    do: %__MODULE__{key: key, seq: seq, values: values}

  @doc """
  A publication read (spec/04 §1): `{:applied, mirror, changed}` for the next sequence,
  `changed` its values; `:repeat` for one at or below the held sequence; `:gap` for one
  past the next, which the reader answers by joining again (`whole/2`).

      iex> alias Macaw.Live.Edge.Mirror
      iex> mirror = Mirror.new("wall", {:ok, 7, %{"pick" => nil}})
      iex> {:applied, mirror, %{"pick" => "a"}} = Mirror.take(mirror, 8, %{"pick" => "a"})
      iex> {Mirror.take(mirror, 8, %{"pick" => "b"}), Mirror.take(mirror, 10, %{"pick" => "c"})}
      {:repeat, :gap}
  """
  @spec take(t(), integer(), map()) :: {:applied, t(), map()} | :repeat | :gap
  def take(%__MODULE__{seq: held} = mirror, seq, values)
      when is_integer(seq) and is_map(values) do
    cond do
      seq == held + 1 ->
        {:applied, %{mirror | seq: seq, values: Map.merge(mirror.values, values)}, values}

      seq <= held ->
        :repeat

      true ->
        :gap
    end
  end

  @doc """
  A join's answer taken whole, after a gap or the owner's `:DOWN`: `{mirror, changed}`,
  `changed` the values that differ from the ones held.
  """
  @spec whole(t(), {:ok, integer(), map()}) :: {t(), map()}
  def whole(%__MODULE__{} = mirror, {:ok, seq, values}) when is_integer(seq) and is_map(values) do
    changed =
      for {name, value} <- values,
          Map.get(mirror.values, name, :none) !== value,
          into: %{},
          do: {name, value}

    {%{mirror | seq: seq, values: values}, changed}
  end

  @doc """
  State values carried by the mirror put into the reader's state (spec/04 §1): `{mirror,
  state, changed}`, `changed` the names whose values changed in name order. Each is judged
  by the reader's declaration as `Macaw.State.restore/3` judges a stored value
  (`Macaw.State.put/2`); a value it refuses is left out, the state's own value kept, and
  its faults appended to the mirror's `dropped`. A visitor's overlay the visit carries
  is taken as the visit holds it, its name `{:overlay, source}` first among `changed`
  (`Macaw.Live.Scopes.land/2`).
  """
  @spec land(t(), Macaw.State.t(), map()) :: {t(), Macaw.State.t(), list()}
  def land(%__MODULE__{} = mirror, %Macaw.State{} = state, values) when is_map(values) do
    {:ok, state, changed, dropped} = Macaw.Live.Scopes.land(state, values)
    {%{mirror | dropped: mirror.dropped ++ dropped}, state, changed}
  end
end
