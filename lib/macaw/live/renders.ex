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
  (`Macaw.Live.Proof.render/4`), and so is a keyed render (`Macaw.Live.Keyed`), each
  part the binary the proof wrote, so a hit copies references. A HEEx render carries its
  change tracking and is proved each time.

  **A keyed render's rows are held too** (`written/3`), each by its row key (`row_key/4`):
  the row's key, its content version (its chunk's version, its place in the chunk and its
  mark, macaw#439) and the render's scope (what every row reads besides: for macaw's
  table its instance, whether events work, its columns and its identity field), with the
  viewer for a cell reading a source that isn't viewer-independent. Rows of equal scope
  and version have equal markup, so a proof writing a keyed render takes each row the
  memo holds as the binary held, writes only the others and holds them: a row many pages
  draw is written once and its one binary shared. A version is its chunk's, so a changed
  row moves the version of every row its chunk holds. A row with no version, or a render
  with no scope, holds nothing.

  **The rows a memo holds are handed to a render undrawn** (macaw#465): a memo exporting
  `rows/3` answers the rows it holds under a scope and a viewer (`held/3`), which a proof
  merges into the rows its page kept and hands the render as macaw_component's `held`
  assign, so a row any page drew is taken as held, not drawn again.
  """

  import Macaw.Live.Keyed, only: [keyed?: 1]

  alias Macaw.Data.{Delivery, Table}
  alias Macaw.Data.Table.Chunk

  @typedoc "A memo key: a cell's (`key/4`) or a keyed render's row's (`row_key/4`)."
  @type key :: {module(), atom(), term(), map()} | {:row, term(), term(), term(), term()}

  @typedoc "What a memo holds: a safe render's binary, or a keyed render, each part a binary."
  @type held :: {:safe, binary()} | Macaw.Live.Keyed.t()

  @doc "The markup held under `key`: `{:ok, held}`, or `:miss`."
  @callback get(arg :: term(), key()) :: {:ok, held()} | :miss

  @doc "Holds `placed` under `key`: `:ok`."
  @callback put(arg :: term(), key(), placed :: held()) :: :ok

  @doc """
  The rows held by row key (`row_key/4`) under `scope` and `viewer`, whatever their row's
  key: `[{version, binary}]`, in any order. Optional: a memo without it shares no rows
  with a proof before it draws (`held/3`).
  """
  @callback rows(arg :: term(), scope :: term(), viewer :: term()) :: [{term(), binary()}]

  @optional_callbacks rows: 3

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

  @doc """
  A keyed render's row's key from the render's `scope`, the row's `key` and `version`, and
  `viewer` as `key/4` takes it: `{:ok, key}`, or `:none` for a row of no version or a
  render of no scope, whose markup is never held.
  """
  @spec row_key(term(), term(), term(), term()) :: {:ok, key()} | :none
  def row_key(nil, _key, _version, _viewer), do: :none
  def row_key(_scope, _key, nil, _viewer), do: :none
  def row_key(scope, key, version, viewer), do: {:ok, {:row, scope, key, version, viewer}}

  @doc """
  A keyed render written out as `Macaw.Live.Keyed.written/1` writes it, each row the
  supervisor `live`'s memo holds by its row key (`row_key/4`, with `viewer`) taken as the
  binary held, and each other row written and held.
  """
  @spec written(atom(), term(), Macaw.Live.Keyed.t()) :: Macaw.Live.Keyed.t()
  def written(live, viewer, keyed) when keyed?(keyed) do
    {module, arg} = memo(live)
    scope = Map.get(keyed, :scope)

    rows =
      for {key, version, markup} <- keyed.rows do
        case row_key(scope, key, version, viewer) do
          {:ok, row} -> {key, version, row(module, arg, row, markup)}
          :none -> {key, version, IO.iodata_to_binary(markup)}
        end
      end

    %{Macaw.Live.Keyed.written(%{keyed | rows: []}) | rows: rows}
  end

  @doc """
  The rows the supervisor `live`'s memo holds under a keyed render's `scope` and `viewer`,
  as macaw_component's `held` assign takes them (`t:Macaw.Live.Keyed.held/0`): `%{}` for a
  memo without `rows/3`, or a render of no scope.
  """
  @spec held(atom(), term(), term()) :: Macaw.Live.Keyed.held()
  def held(_live, nil, _viewer), do: %{}

  def held(live, scope, viewer) do
    {module, arg} = memo(live)

    if Macaw.Layers.Callback.exported?(module, :rows, 3),
      do:
        Map.new(module.rows(arg, scope, viewer), fn {version, html} ->
          {{scope, version}, html}
        end),
      else: %{}
  end

  # A row's markup: the binary held under its key, or written and held.
  defp row(module, arg, key, markup) do
    case module.get(arg, key) do
      {:ok, {:safe, html}} ->
        html

      :miss ->
        html = IO.iodata_to_binary(markup)
        :ok = module.put(arg, key, {:safe, html})
        html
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
