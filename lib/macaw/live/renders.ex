defmodule Macaw.Live.Renders do
  @moduledoc """
  The render memo (spec/01 §3.4): what a pure cell's proof rendered, by a key the runtime
  builds from everything the render reads, shared by every page under one supervisor, so
  a cell many viewers see is proved once per change and placed by each.

  **A behavior over an argument**, so a host of several nodes plugs a shared one. A host
  chooses it with the supervisor's `renders:` option, `{module, arg}`;
  `Macaw.Live.Renders.Memory`, the default, is an ETS table its process owns, bounded by
  entries and bytes, the oldest dropped. A memo module exporting `child_spec/1` is
  started under the supervisor with its argument and `name: <live>.Renders`, and that
  argument is the one its callbacks are given.

  **The key** (`key/4`) is built by the runtime from the cell, never by hand: the
  component's module and kind, the viewer for a cell reading a source that isn't
  viewer-independent, and its assigns, each delivery's table (and each slot's read, by
  the signature it was read with, spec/03 §2.2) replaced by its chunk identity: each
  chunk's `{id, version}` and the run of its rows the table reads, a
  chunk's version being its content's digest (macaw_data spec/01 §1.1.3). A render is a
  pure function of its assigns (macaw_component spec/02 §7), so equal keys render equal
  markup, and any input that moves moves the key. A table with a chunk of no version
  leaves the cell unkeyed: proved each time, never held. The key is a term the memo
  compares exactly, so no two inputs share one.

  **A safe render is held**, as the one binary the proof wrote
  (`Macaw.Live.Proof.render/3`), and so is a keyed render (`Macaw.Live.Keyed`), each
  part the binary the proof wrote, so a hit copies references. A HEEx render carries its
  change tracking and is proved each time.
  """

  import Macaw.Live.Keyed, only: [keyed?: 1]

  alias Macaw.Data.{Delivery, Table}
  alias Macaw.Data.Table.Chunk

  @typedoc "A memo key: `key/4`'s."
  @type key :: {module(), atom(), term(), map()}

  @typedoc "What a memo holds: a safe render's binary, or a keyed render, each part a binary."
  @type held :: {:safe, binary()} | Macaw.Live.Keyed.t()

  @doc "The markup held under `key`: `{:ok, held}`, or `:miss`."
  @callback get(arg :: term(), key()) :: {:ok, held()} | :miss

  @doc "Holds `placed` under `key`: `:ok`."
  @callback put(arg :: term(), key(), placed :: held()) :: :ok

  @doc """
  A cell's key from its module, kind and assigns, and `viewer`, what names the viewer for
  a cell reading a source that isn't viewer-independent (`nil` otherwise): `{:ok, key}`,
  or `:none` for a cell delivered a table with a chunk of no version.
  """
  @spec key(module(), atom(), map(), term()) :: {:ok, key()} | :none
  def key(module, kind, %{deliveries: deliveries} = assigns, viewer)
      when is_atom(module) and is_atom(kind) and is_map(deliveries) do
    Enum.reduce_while(deliveries, {:ok, %{}}, fn {slot, delivery}, {:ok, acc} ->
      case delivered(delivery) do
        {:ok, identity} -> {:cont, {:ok, Map.put(acc, slot, identity)}}
        :none -> {:halt, :none}
      end
    end)
    |> case do
      {:ok, deliveries} -> {:ok, {module, kind, viewer, %{assigns | deliveries: deliveries}}}
      :none -> :none
    end
  end

  # A delivery with its table replaced by the table's identity.
  defp delivered(%Delivery{rows: %Table{} = table} = delivery) do
    case table(table) do
      {:ok, identity} -> {:ok, %{delivery | rows: identity}}
      :none -> :none
    end
  end

  # A read (spec/03 §2.2) by its chunk signature, what the rows it resolves to are: two
  # pages' reads of one window share a key whatever their requests' `now`. A chunk of no
  # version names nothing.
  defp delivered(%Macaw.Live.Manager.Read{signature: {chunks, _size, _sort, _served} = s}) do
    if Enum.any?(chunks, &match?({_id, nil, _first, _count}, &1)),
      do: :none,
      else: {:ok, {:read, s}}
  end

  defp delivered(other), do: {:ok, other}

  # The table's names, sort and each chunk's id, version and run, or `:none` for a chunk
  # of no version.
  defp table(table) do
    Table.chunks(table)
    |> Enum.reduce_while([], fn {chunk, first, count}, acc ->
      case Chunk.version(chunk) do
        nil -> {:halt, :none}
        version -> {:cont, [{Chunk.id(chunk), version, first, count} | acc]}
      end
    end)
    |> case do
      :none -> :none
      chunks -> {:ok, {Table, Table.names(table), Table.sorted(table), chunks}}
    end
  end

  @doc false
  # The supervisor's memo, `{module, arg}`, its argument the one its callbacks take.
  @spec memo(atom()) :: {module(), term()}
  def memo(live) do
    case Registry.meta(Macaw.Live.Supervisor.child(live, :registry), :renders) do
      {:ok, memo} -> memo
      :error -> {__MODULE__.Memory, name: Macaw.Live.Supervisor.child(live, :renders)}
    end
  end

  @doc false
  # The markup held under `key` in the supervisor's memo.
  @spec get(atom(), key()) :: {:ok, held()} | :miss
  def get(live, key) do
    {module, arg} = memo(live)
    module.get(arg, key)
  end

  @doc false
  # A proved render held under `key`: a safe one or a keyed render; anything
  # else is proved each time.
  @spec put(atom(), key(), Macaw.Live.Proof.placed()) :: :ok
  def put(live, key, placed) do
    if held?(placed) do
      {module, arg} = memo(live)
      module.put(arg, key, placed)
    else
      :ok
    end
  end

  defp held?({:safe, html}), do: is_binary(html)
  defp held?(keyed) when keyed?(keyed), do: true
  defp held?(_placed), do: false

  @doc false
  # The bytes of markup a held render is.
  @spec bytes(held()) :: non_neg_integer()
  def bytes({:safe, html}), do: byte_size(html)
  def bytes(keyed) when keyed?(keyed), do: Macaw.Live.Keyed.bytes(keyed)
end
