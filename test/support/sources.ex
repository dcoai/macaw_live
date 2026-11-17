defmodule Macaw.Live.Test.Rows do
  @moduledoc false
  # A source over fixed rows, copied from macaw's `Macaw.Test.Rows` and cut down: it honors
  # the budget and its params, and reports each fetch to `notify`. With `gate:`, a pid, it
  # tells the gate it is fetching and waits for `:go`, so a test holds a fetch open without
  # a sleep. It pushes unless `push: false`: a subscription answers a reference and the
  # source never sends of its own, so a live page fetches it once and polls nothing, and a
  # test pushes to the page itself (spec/03 §2, §4). With `push: false` it is pulled.
  @behaviour Macaw.Data.Source

  alias Macaw.Data.{Delivery, Schema}
  alias Macaw.Data.Source.Description

  defstruct rows: [], params: %{}, notify: nil, gate: nil, name: "rows", push: true, fail: nil

  @schema Schema.new!(%{
            "t" => %{type: :time},
            "v" => %{type: :number},
            "host" => %{type: :category, identity: true}
          })

  @impl true
  def describe(%__MODULE__{} = source, _context),
    do:
      Description.new(
        schema: @schema,
        params: source.params,
        supports: if(source.push, do: [:budget, :push], else: [:budget])
      )

  @impl true
  def subscribe(%__MODULE__{push: true} = source, owner) do
    ref = make_ref()
    if source.notify, do: send(source.notify, {:subscribed, source.name, owner, ref})
    {:ok, ref}
  end

  def subscribe(%__MODULE__{}, _owner), do: {:error, :pull}

  @impl true
  def unsubscribe(%__MODULE__{} = source, _ref) do
    if source.notify, do: send(source.notify, {:unsubscribed, source.name})
    :ok
  end

  @impl true
  def fetch(%__MODULE__{} = source, request) do
    if source.notify do
      send(source.notify, {:fetched, source.name, request.params, request.now})
      send(source.notify, {:requested, source.name, %{request | subscription: nil}})
    end

    if source.gate do
      send(source.gate, {:fetching, source.name, self()})
      receive do: (:go -> :ok)
    end

    case source.fail do
      :raise -> raise ArgumentError, "a fetch that crashes"
      :error -> {:error, :failing}
      nil -> delivered(source, request)
    end
  end

  defp delivered(source, request) do
    rows = if request.budget, do: Enum.take(source.rows, request.budget), else: source.rows

    Delivery.new(rows,
      types: %{"t" => :time, "v" => :number, "host" => :category},
      schema: Schema.version(@schema),
      served: [params: request.params, window: request.window]
    )
  end

  @doc false
  def rows(n, at \\ ~U[2026-11-16 12:00:00Z]) do
    for i <- 1..n, do: %{"t" => at, "v" => i * 1.0, "host" => "h#{i}"}
  end
end
