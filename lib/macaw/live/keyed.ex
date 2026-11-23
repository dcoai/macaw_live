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

  @doc "The bytes of markup the keyed render flattens to."
  @spec bytes(t()) :: non_neg_integer()
  def bytes(keyed) when keyed?(keyed),
    do: keyed |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_length()
end
