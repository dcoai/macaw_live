defmodule Macaw.Live.Test.Rows do
  @moduledoc false
  # A source over fixed rows, copied from macaw's `Macaw.Test.Rows` and cut down: it honors
  # the budget and its params, and reports each fetch to `notify`. With `gate:`, a pid, it
  # tells the gate it is fetching and waits for `:go`, so a test holds a fetch open without
  # a sleep. It pushes unless `push: false`: a subscription answers a reference and the
  # source never sends of its own, so a live page fetches it once and polls nothing, and a
  # test pushes to the page itself (spec/03 §2, §4). With `push: false` it is pulled; with
  # `budget: false` it honors no budget, so the runtime reduces it; with `switch:`, an Agent
  # holding `nil`, `:error` or `:raise`, a test makes it fail and recover; with
  # `independent: true` it declares itself viewer-independent, pooled across pages
  # (spec/03 §6); with `held:`, an Agent holding its rows, a test changes what it holds;
  # with `stream:`, an Agent holding a position, a test that pushes to the page itself says
  # where its stream is, which a snapshot under the subscription states (macaw_data spec/01
  # §4.1), so one fetched after a gap closes it.
  @behaviour Macaw.Data.Source

  alias Macaw.Data.{Delivery, Schema}
  alias Macaw.Data.Source.Description

  defstruct rows: [],
            params: %{},
            notify: nil,
            gate: nil,
            name: "rows",
            push: true,
            fail: nil,
            budget: true,
            switch: nil,
            held: nil,
            stream: nil,
            independent: false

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
        viewer_independent: source.independent,
        supports:
          if(source.budget, do: [:budget], else: []) ++ if(source.push, do: [:push], else: [])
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

    # A switch (an Agent) a test flips makes the source fail and recover.
    fail = if source.switch, do: Agent.get(source.switch, & &1, :infinity), else: source.fail

    case fail do
      :raise -> raise ArgumentError, "a fetch that crashes"
      :error -> {:error, :failing}
      nil -> delivered(source, request)
    end
  end

  defp delivered(source, request) do
    held = if source.held, do: Agent.get(source.held, & &1, :infinity), else: source.rows

    rows =
      if request.budget && source.budget,
        do: Enum.take(held, request.budget),
        else: held

    delivery(rows,
      params: request.params,
      window: request.window,
      position: position(source, request)
    )
  end

  defp position(%{stream: stream}, %{subscription: ref})
       when is_pid(stream) and is_reference(ref),
       do: Agent.get(stream, & &1, :infinity)

  defp position(_source, request), do: position(request)

  @doc false
  # `rows` delivered as this source delivers them, `served` its served fields.
  def delivery(rows, served) do
    Delivery.new(rows,
      types: %{"t" => :time, "v" => :number, "host" => :category},
      schema: Schema.version(@schema),
      served: served
    )
  end

  # A pushing source's snapshot states its position under the subscription it was asked
  # for (macaw_data spec/01 §4.1): this one never pushes of its own, so it is at 0, and
  # the increments a test pushes after it are numbered from 1.
  @doc false
  def position(%{subscription: ref}) when is_reference(ref), do: 0
  def position(_request), do: nil

  @doc false
  def rows(n, at \\ ~U[2026-11-16 12:00:00Z]) do
    for i <- 1..n, do: %{"t" => at, "v" => i * 1.0, "host" => "h#{i}"}
  end
end

defmodule Macaw.Live.Test.Answer do
  @moduledoc false
  # A source answering as it is told, for drawn states (spec/03 §8): `{:rows, n}`, `{:capped,
  # n}`, `{:stale, n}` (served so), `{:reduced, n}` (`reduced_by: :source`) or `:error`. It
  # pushes, so a live page fetches it once, unless `push: false`: its manager then holds
  # each answer as a range replacement, never a snapshot (macaw_data spec/01 §6.4.4).
  @behaviour Macaw.Data.Source

  alias Macaw.Data.{Delivery, Schema}
  alias Macaw.Data.Source.Description

  defstruct answer: {:rows, 1}, name: "answer", push: true

  @schema Schema.new!(%{
            "t" => %{type: :time},
            "v" => %{type: :number},
            "host" => %{type: :category, identity: true}
          })

  @impl true
  def describe(%__MODULE__{push: push}, _context),
    do:
      Description.new(
        schema: @schema,
        supports: if(push, do: [:push], else: []),
        params: %{"agg" => %{type: :category, values: ["max", "mean"], default: "mean"}}
      )

  @impl true
  def fetch(%__MODULE__{answer: :error}, _request), do: {:error, :failing}

  def fetch(%__MODULE__{answer: {kind, n}}, request) do
    rows = if n == 0, do: [], else: Macaw.Live.Test.Rows.rows(n)

    served =
      [params: request.params, position: Macaw.Live.Test.Rows.position(request)] ++
        case kind do
          :rows -> []
          :capped -> [capped: true]
          :stale -> [stale: true]
          :reduced -> [reduced_by: :source]
        end

    Delivery.new(rows,
      types: %{"t" => :time, "v" => :number, "host" => :category},
      schema: Schema.version(@schema),
      served: served
    )
  end

  @impl true
  def subscribe(%__MODULE__{}, _owner), do: {:ok, make_ref()}

  @impl true
  def unsubscribe(%__MODULE__{}, _ref), do: :ok
end

defmodule Macaw.Live.Test.Hosts do
  @moduledoc false
  # A source whose `host` field declares the values it takes, so the current legal values
  # of a state reading it (`values_from`, macaw spec/07 §2.2) are its description's,
  # read with no fetch: a lookup that does its work in the caller's process, which a
  # counted run can count (`Macaw.Live.Test.Work`).
  @behaviour Macaw.Data.Source

  alias Macaw.Data.{Delivery, Schema}
  alias Macaw.Data.Source.Description

  defstruct []

  @schema Schema.new!(%{
            "t" => %{type: :time},
            "host" => %{type: :category, identity: true, values: ["a", "b", "c"]}
          })

  @impl true
  def describe(%__MODULE__{}, _context), do: Description.new(schema: @schema)

  @impl true
  def fetch(%__MODULE__{}, _request) do
    Delivery.new([],
      types: %{"t" => :time, "host" => :category},
      schema: Schema.version(@schema)
    )
  end
end
