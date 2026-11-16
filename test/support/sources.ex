defmodule Macaw.Live.Test.Rows do
  @moduledoc false
  # A source over fixed rows, copied from macaw's `Macaw.Test.Rows` and cut down: it honors
  # the budget and its params, and reports each fetch to `notify`. With `gate:`, a pid, it
  # tells the gate it is fetching and waits for `:go`, so a test holds a fetch open without
  # a sleep.
  @behaviour Macaw.Data.Source

  alias Macaw.Data.{Delivery, Schema}
  alias Macaw.Data.Source.Description

  defstruct rows: [], params: %{}, notify: nil, gate: nil, name: "rows"

  @schema Schema.new!(%{
            "t" => %{type: :time},
            "v" => %{type: :number},
            "host" => %{type: :category, identity: true}
          })

  @impl true
  def describe(%__MODULE__{} = source, _context),
    do: Description.new(schema: @schema, params: source.params, supports: [:budget])

  @impl true
  def fetch(%__MODULE__{} = source, request) do
    if source.notify,
      do: send(source.notify, {:fetched, source.name, request.params, request.now})

    if source.gate do
      send(source.gate, {:fetching, source.name, self()})
      receive do: (:go -> :ok)
    end

    rows = if request.budget, do: Enum.take(source.rows, request.budget), else: source.rows

    Delivery.new(rows,
      types: %{"t" => :time, "v" => :number, "host" => :category},
      schema: Schema.version(@schema),
      served: [params: request.params]
    )
  end

  @doc false
  def rows(n, at \\ ~U[2026-11-16 12:00:00Z]) do
    for i <- 1..n, do: %{"t" => at, "v" => i * 1.0, "host" => "h#{i}"}
  end
end
