defmodule Macaw.Live.Derived.Source do
  @moduledoc """
  A derived source's output read as any source (spec/03 §3.1): the entry a page puts in
  its surface's `sources:` for each output its derived process runs, read by that
  output's source manager as any source's.

  It names the process (`Macaw.Live.Derived.key/2`) and the output's path, never the
  output, so its entry's digest, and so its manager, are the same for every page and
  every answer. `describe/2` answers the output's schema, `supports: []`; `fetch/2`
  answers the output the process last published (`Macaw.Live.Derived.output/3`); the
  derived source's own fault while it is down (`{:derived, id, kind}`), so its manager is
  down with the last good output it holds, which its readers draw `stale`; or `{:error,
  :loading}` before its first output. It is never polled: the process announces each
  change of it on its name's topic (spec/03 §7), and its manager reads it then
  (`told?/1`).
  """
  @behaviour Macaw.Data.Source

  alias Macaw.Data.Delivery
  alias Macaw.Data.Source.Description

  @enforce_keys [:live, :key, :path, :schema]
  defstruct [:live, :key, :path, :schema]

  @type t :: %__MODULE__{
          live: atom(),
          key: Macaw.Live.Derived.key(),
          path: [String.t(), ...],
          schema: Macaw.Data.Schema.t()
        }

  @impl true
  def describe(%__MODULE__{schema: schema}, _context),
    do: Description.new(schema: schema, viewer_independent: true)

  @impl true
  def fetch(%__MODULE__{} = source, _request) do
    case Macaw.Live.Derived.output(source.live, source.key, source.path) do
      {:ok, _delivery, {:down, reason}} -> {:error, reason}
      {:ok, %Delivery{} = delivery, _status} -> {:ok, delivery}
      {:ok, nil, _status} -> {:error, :loading}
      :loading -> {:error, :loading}
    end
  end

  @doc """
  Whether a source entry is told of its changes by its owner rather than polled: a
  derived source's output.
  """
  @spec told?(term()) :: boolean()
  def told?({%__MODULE__{}, _context}), do: true
  def told?(%__MODULE__{}), do: true
  def told?(_entry), do: false
end
