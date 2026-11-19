defmodule Macaw.Live.Test.Series do
  @moduledoc false
  # A polled time series (spec/03 §2, spec/07 §11): `n` rows, one a second, ending at the
  # fixtures' instant and growing a row a second as the request's now moves, generated
  # for the window a read asks, so the source holds no rows of its own. It honors windows,
  # declares ten-minute chunks and is viewer-independent; it never pushes, so a reader of
  # it is polled. Each read is reported to `notify` as `{:series, rows, window}`.
  @behaviour Macaw.Data.Source

  alias Macaw.Data.{Delivery, Schema}
  alias Macaw.Data.Source.Description

  defstruct n: 1_000_000, notify: nil

  @schema Schema.new!(%{
            "t" => %{type: :time, window: true},
            "v" => %{type: :number},
            "id" => %{type: :number, identity: true}
          })

  @impl true
  def describe(%__MODULE__{}, _context),
    do:
      Description.new(
        schema: @schema,
        supports: [:window],
        viewer_independent: true,
        chunk_span: Duration.new!(minute: 10)
      )

  @impl true
  def fetch(%__MODULE__{} = source, request) do
    start = DateTime.to_unix(Macaw.Live.Test.Fixtures.now()) - source.n
    last = DateTime.to_unix(request.now)

    {from, to} =
      case request.window do
        nil ->
          {start, last}

        [a, b] ->
          {max(start, (a && unix_up(a)) || start), min(last, (b && DateTime.to_unix(b)) || last)}
      end

    rows =
      if from > to,
        do: [],
        else:
          for(
            s <- from..to//1,
            do: %{"t" => DateTime.from_unix!(s), "v" => rem(s, 97) * 1.0, "id" => s}
          )

    if source.notify, do: send(source.notify, {:series, length(rows), request.window})

    Delivery.new(rows,
      types: %{"t" => :time, "v" => :number, "id" => :number},
      schema: Schema.version(@schema),
      served: [window: request.window]
    )
  end

  # The first whole second at or after an instant.
  defp unix_up(%DateTime{} = t) do
    s = DateTime.to_unix(t)
    if DateTime.compare(DateTime.from_unix!(s), t) == :lt, do: s + 1, else: s
  end
end
