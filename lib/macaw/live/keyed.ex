defmodule Macaw.Live.Keyed do
  @moduledoc """
  A keyed render (spec/01 §3.3): a component's render answered as keyed parts, which the
  runtime places by key, so a change sends only the rows whose markup changed. The
  runtime knows it by its shape alone, never by its module (spec/00 §1, it is generic):
  a struct implementing `Phoenix.HTML.Safe` with

    * `head`, `gap_before`, `gap_after` and `tail`, iodata, placed as they are;
    * `rows`, `[{key, version, markup}]` in the order drawn, each key unique within the
      render, `markup` iodata, `version` what the markup reads beyond the render's
      `scope` (`nil` for markup never to be reused);
    * `scope` (optional), what every row's markup reads besides.

  Flattened (`Phoenix.HTML.Safe.to_iodata/1`), it is the head, the gap before, each row's
  markup in order, the gap after and the tail. macaw's built-in table answers one
  (`Rows`, macaw#434).
  """

  @typedoc "A keyed render: a struct of the shape above."
  @type t :: %{
          required(:__struct__) => module(),
          required(:head) => iodata(),
          required(:gap_before) => iodata(),
          required(:rows) => [{term(), term(), iodata()}],
          required(:gap_after) => iodata(),
          required(:tail) => iodata(),
          optional(atom()) => term()
        }

  @doc "Whether `term` is a keyed render, by its shape: usable in a guard."
  defguard keyed?(term)
           when is_struct(term) and is_map_key(term, :head) and is_map_key(term, :gap_before) and
                  is_map_key(term, :rows) and is_map_key(term, :gap_after) and
                  is_map_key(term, :tail) and is_list(:erlang.map_get(:rows, term))

  @doc "The keyed render with each part, and each row's markup, written out to a binary of its own."
  @spec written(t()) :: t()
  def written(keyed) when keyed?(keyed) do
    %{
      keyed
      | head: IO.iodata_to_binary(keyed.head),
        gap_before: IO.iodata_to_binary(keyed.gap_before),
        rows:
          for(
            {key, version, markup} <- keyed.rows,
            do: {key, version, IO.iodata_to_binary(markup)}
          ),
        gap_after: IO.iodata_to_binary(keyed.gap_after),
        tail: IO.iodata_to_binary(keyed.tail)
    }
  end

  @typedoc """
  The rows a runtime holds for a keyed render, as macaw_component's `held` assign takes
  them (its spec/02 §1.2): each row's markup, one binary, by the render's scope and the
  row's version.
  """
  @type held :: %{{term(), term()} => binary()}

  # A kept map starts again from the rows just placed past this many entries, or four
  # times the rows placed, whichever is more.
  @kept_floor 1_000

  @doc """
  The rows a page keeps beside a cell after placing `keyed` (spec/01 §3.4), from those it
  kept before: each row with a version under the render's `scope`, its markup the binary
  written. A row `kept` already holds costs a lookup and changes nothing, so a render
  whose every row was held (a sort, an equal refetch) answers `kept` itself; new rows are
  added; past four times the rows placed (at least 1,000 entries) it starts again from
  the rows just placed. `nil` for a render with no scope, or something not keyed.
  """
  @spec kept(held() | nil, term()) :: held() | nil
  def kept(kept, keyed) when keyed?(keyed) do
    case Map.get(keyed, :scope) do
      nil -> nil
      scope -> keep(kept || %{}, scope, keyed.rows)
    end
  end

  def kept(_kept, _placed), do: nil

  defp keep(kept, scope, rows) do
    grown =
      Enum.reduce(rows, kept, fn
        {_key, nil, _markup}, acc -> acc
        {_key, version, markup}, acc -> add(acc, {scope, version}, markup)
      end)

    if map_size(grown) > max(@kept_floor, 4 * length(rows)),
      do: keep(%{}, scope, rows),
      else: grown
  end

  defp add(kept, key, _markup) when is_map_key(kept, key), do: kept
  defp add(kept, key, markup), do: Map.put(kept, key, IO.iodata_to_binary(markup))

  @doc "The bytes of markup the keyed render flattens to."
  @spec bytes(t()) :: non_neg_integer()
  def bytes(keyed) when keyed?(keyed),
    do: keyed |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_length()
end
