defmodule Macaw.Live.Manager.Read do
  @moduledoc """
  A reader's read of its window, as the page holds it (spec/03 §2.2, dco-tek/macaw/macaw#108
  "Readers hold no chunks"): what it read and how it drew, never the rows. A page holds
  this in a cell's entry where it held the delivery; the process that draws the cell (a
  proof, a contained cell) reads the window again from the manager's table with
  `resolve/1`, and drops it when its work is done.

  - `live` and `key`: the supervisor and the manager whose table holds the window;
  - `request`: the reader's request, finished for it alone, and `clamped`, whether the
    ceiling cut its budget (the delivery then says `reduced_by: :runtime`);
  - `overlay`: the visitor's overlay of the source it was read through
    (`Macaw.Live.Manager.Reader.read/4`, macaw spec/13 §3.4), `nil` for none;
  - `status`: the manager's status the read was made at, and `drawn`, the slot's drawn
    state from it and the delivery (`Macaw.Surface.drawn/2`);
  - `signature`: the window's chunks as the delivery held them, each `{id, version, first,
    count}` (a version is its content's digest), with its size, sort and served facts: two
    reads of one signature resolve to the same delivery.

  Equal reads draw alike, so change detection ("an unchanged component sends nothing") and
  the render memo's key compare reads, never data.
  """

  alias Macaw.Data.{Delivery, Table}
  alias Macaw.Data.Table.Chunk
  alias Macaw.Live.Manager.Reader

  defstruct [:live, :key, :request, :status, :drawn, signature: [], clamped: false, overlay: nil]

  @type t :: %__MODULE__{
          live: atom(),
          key: Macaw.Data.Manager.key(),
          request: Macaw.Data.Source.Request.t(),
          status: Macaw.Data.Manager.status(),
          drawn: atom(),
          signature: term(),
          clamped: boolean(),
          overlay: Reader.overlay() | nil
        }

  @doc """
  A read of a table delivery the reader's window answered, through the visitor's
  `overlay` (`nil` for none): its status, drawn state and chunk signature kept, the
  delivery itself not.
  """
  @spec of(
          atom(),
          Macaw.Data.Manager.key(),
          Macaw.Data.Source.Request.t(),
          boolean(),
          term(),
          Delivery.t(),
          Reader.overlay() | nil
        ) :: t()
  def of(live, key, request, clamped, status, %Delivery{} = delivery, overlay \\ nil) do
    {:ok, drawn} = Macaw.Surface.drawn(status, delivery)

    %__MODULE__{
      live: live,
      key: key,
      request: request,
      clamped: clamped,
      overlay: overlay,
      status: status,
      drawn: drawn,
      signature: signature(delivery)
    }
  end

  # The chunks a delivery's table reads, by id, version (its content's digest) and run,
  # with its size, sort and served facts.
  defp signature(%Delivery{rows: %Table{} = table, served: served}) do
    chunks =
      for {chunk, first, count} <- Table.chunks(table),
          do: {Chunk.id(chunk), Chunk.version(chunk), first, count}

    {chunks, Table.size(table), Table.sorted(table), served}
  end

  @doc """
  The read's window read again from its manager's table, finished for its request,
  through its overlay, and clamped as it was: `{:ok, delivery}`, the delivery its signature names; `{:moved,
  delivery}`, the window as its manager publishes it now, when that has moved since the
  read (its page told and reading it again); or `:gone` when the table no longer holds it
  (its manager restarted, its slots evicted). A delivery given is its own.
  """
  @spec resolve(t() | Delivery.t()) :: {:ok | :moved, Delivery.t()} | :gone
  def resolve(%Delivery{} = delivery), do: {:ok, delivery}

  def resolve(%__MODULE__{} = read) do
    case Reader.read(read.live, read.key, read.request, read.overlay) do
      {_status, %Delivery{rows: %Table{}} = delivery} ->
        delivery = clamp(delivery, read.clamped)
        if signature(delivery) == read.signature, do: {:ok, delivery}, else: {:moved, delivery}

      {_status, %Delivery{} = delivery} ->
        {:moved, clamp(delivery, read.clamped)}

      {_status, nil} ->
        :gone
    end
  end

  defp clamp(%Delivery{served: served} = delivery, true),
    do: %{delivery | served: %{served | reduced_by: :runtime}}

  defp clamp(delivery, false), do: delivery

  @doc """
  Each slot's read resolved (`resolve/1`): `{deliveries, exact?}`, the deliveries of the
  slots whose windows were read, and whether every slot resolved to the delivery its read
  names (none moved or gone).
  """
  @spec resolve_all(%{String.t() => t() | Delivery.t()}) :: {map(), boolean()}
  def resolve_all(reads) do
    Enum.reduce(reads, {%{}, true}, fn {slot, read}, {deliveries, exact?} ->
      case resolve(read) do
        {:ok, delivery} -> {Map.put(deliveries, slot, delivery), exact?}
        {:moved, delivery} -> {Map.put(deliveries, slot, delivery), false}
        :gone -> {deliveries, false}
      end
    end)
  end
end
