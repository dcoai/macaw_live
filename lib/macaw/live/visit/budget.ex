defmodule Macaw.Live.Visit.Budget do
  @moduledoc """
  A visit's event budget (spec/01 §5.1): a token bucket that bounds how fast one visitor's
  events are acted on, so a host taking events from anonymous visitors needs no wrapper
  around any of them.

    * **Set by the host,** as `mount/3`'s and `mount_page/3`'s `event_budget:`:
      `[per_second: n, burst: n]`, each a positive integer and each defaulting (`20` and
      `40`), or `:unlimited`. The page takes it from its first mount, as it takes its
      clock.
    * **Spent once per event the runtime acts on:** each of the page's client events,
      `"mw-event"`, `"mw-request"`, `"mw-size"` and `"mw-shortcut"`, before it is read. The
      bucket holds `burst` events and refills at `per_second`, read on the page's clock
      (`Macaw.Data.Clock.monotonic_ms/1`), so a test steps it with the manual clock.
    * **Past the budget** the event is dropped, never acted on and never a crash: the page
      counts it and keeps its fault, `{[:event], {:over_budget, %{per_second: n, burst:
      n}}}`, for `Macaw.Live.info/1`, and sets `@macaw.limited` so its template can say so.
      The next event the budget admits sets it back.

  The bucket is a pure value in integer milli-events: `spend/2` refills it by the
  milliseconds since the last spend and takes one event from it, in constant work.
  """

  alias Macaw.Data.Clock
  alias Macaw.Live.{Mounted, Page}

  @per_second 20
  @burst 40

  # One event, in the bucket's unit.
  @event 1_000

  defstruct per_second: @per_second,
            burst: @burst,
            tokens: @burst * @event,
            at: nil,
            dropped: 0,
            limited: false,
            fault: nil

  @typedoc """
  A bucket: its rate and burst, the milli-events it holds, the clock's ms at its last
  spend (`nil` before its first), the events it refused, whether its last spend was
  refused, and the fault of the last one it refused.
  """
  @type t :: %__MODULE__{
          per_second: pos_integer(),
          burst: pos_integer(),
          tokens: non_neg_integer(),
          at: integer() | nil,
          dropped: non_neg_integer(),
          limited: boolean(),
          fault: Macaw.Layers.Fault.t() | nil
        }

  @typedoc "The host's option: the rate and burst, either defaulting, or `:unlimited`."
  @type option :: [per_second: pos_integer(), burst: pos_integer()] | :unlimited

  @doc "The default option: 20 events a second, a burst of 40."
  @spec default() :: option()
  def default, do: [per_second: @per_second, burst: @burst]

  @doc """
  The faults of an `event_budget:` option, `[]` for a good one (spec/01 §2):
  `{[:event_budget], {:type, :event_budget}}` for what is neither a keyword list nor
  `:unlimited`, `{[:event_budget, key], :unknown_key}`, and `{[:event_budget, key], {:type,
  :pos_integer}}` for a rate or burst that isn't a positive integer.

      iex> Macaw.Live.Visit.Budget.faults(per_second: 5)
      []
      iex> Macaw.Live.Visit.Budget.faults(per_second: 0, every: 1)
      [{[:event_budget, :every], :unknown_key}, {[:event_budget, :per_second], {:type, :pos_integer}}]
  """
  @spec faults(term()) :: [Macaw.Layers.Fault.t()]
  def faults(:unlimited), do: []

  def faults(option) when is_list(option) do
    if Keyword.keyword?(option) do
      unknown =
        for {key, _value} <- option,
            key not in [:per_second, :burst],
            do: {[:event_budget, key], :unknown_key}

      numbers =
        for key <- [:per_second, :burst],
            {:ok, value} <- [Keyword.fetch(option, key)],
            not (is_integer(value) and value > 0),
            do: {[:event_budget, key], {:type, :pos_integer}}

      unknown ++ numbers
    else
      [{[:event_budget], {:type, :event_budget}}]
    end
  end

  def faults(_other), do: [{[:event_budget], {:type, :event_budget}}]

  @doc """
  A full bucket for a judged option: `nil` for `:unlimited`, which spends nothing.

      iex> Macaw.Live.Visit.Budget.new(burst: 2).tokens
      2000
      iex> Macaw.Live.Visit.Budget.new(:unlimited)
      nil
  """
  @spec new(option()) :: t() | nil
  def new(:unlimited), do: nil

  def new(option) when is_list(option) do
    per_second = Keyword.get(option, :per_second, @per_second)
    burst = Keyword.get(option, :burst, @burst)
    %__MODULE__{per_second: per_second, burst: burst, tokens: burst * @event}
  end

  @doc """
  One event spent at the clock's `ms`: `{:ok, bucket}`, refilled by the milliseconds since
  the last spend at `per_second` and one event taken, or `{:error, fault, bucket}` with the
  event refused, counted and its fault kept. A clock read earlier than the last spend
  refills nothing.

      iex> bucket = Macaw.Live.Visit.Budget.new(per_second: 1, burst: 1)
      iex> {:ok, bucket} = Macaw.Live.Visit.Budget.spend(bucket, 0)
      iex> {:error, fault, bucket} = Macaw.Live.Visit.Budget.spend(bucket, 500)
      iex> fault
      {[:event], {:over_budget, %{per_second: 1, burst: 1}}}
      iex> {:ok, bucket} = Macaw.Live.Visit.Budget.spend(bucket, 1_000)
      iex> {bucket.dropped, bucket.limited}
      {1, false}
  """
  @spec spend(t(), integer()) :: {:ok, t()} | {:error, Macaw.Layers.Fault.t(), t()}
  def spend(%__MODULE__{} = bucket, ms) when is_integer(ms) do
    elapsed = if bucket.at, do: max(ms - bucket.at, 0), else: 0
    tokens = min(bucket.tokens + elapsed * bucket.per_second, bucket.burst * @event)
    at = if bucket.at, do: max(ms, bucket.at), else: ms

    if tokens >= @event do
      {:ok, %{bucket | tokens: tokens - @event, at: at, limited: false}}
    else
      fault = {[:event], {:over_budget, %{per_second: bucket.per_second, burst: bucket.burst}}}

      {:error, fault,
       %{
         bucket
         | tokens: tokens,
           at: at,
           dropped: bucket.dropped + 1,
           limited: true,
           fault: fault
       }}
    end
  end

  @doc false
  # The page's client event spent from its budget (the page's own field, built from its
  # `event_budget:` at the first event): `act` run on the socket when the budget admits
  # it, the socket as it was otherwise. `@macaw.limited` follows the bucket, assigned
  # only when it turns.
  @spec admit(Phoenix.LiveView.Socket.t(), (Phoenix.LiveView.Socket.t() ->
                                              Phoenix.LiveView.Socket.t())) ::
          Phoenix.LiveView.Socket.t()
  def admit(socket, act) do
    page = Page.get(socket)

    case page.budget || new(Keyword.get(page.config, :event_budget, default())) do
      nil ->
        act.(socket)

      bucket ->
        ms = Clock.monotonic_ms(Keyword.get(page.config, :clock, {Clock.System, nil}))

        case spend(bucket, ms) do
          {:ok, spent} -> socket |> kept(page, bucket, spent) |> act.()
          {:error, _fault, spent} -> kept(socket, page, bucket, spent)
        end
    end
  end

  defp kept(socket, page, bucket, spent) do
    socket = Page.put(socket, %{page | budget: spent})

    if spent.limited == bucket.limited do
      socket
    else
      mounted = socket.assigns[:macaw] || %Mounted{}
      Phoenix.Component.assign(socket, :macaw, %{mounted | limited: spent.limited})
    end
  end

  @doc false
  # The budget as `Macaw.Live.info/1` reports it: `:unlimited`, or its rate and burst, the
  # events it refused, whether the last was refused and the last one's fault.
  @spec info(Page.t()) :: :unlimited | map()
  def info(%Page{} = page) do
    case page.budget || new(Keyword.get(page.config, :event_budget, default())) do
      nil ->
        :unlimited

      bucket ->
        Map.take(bucket, [:per_second, :burst, :dropped, :limited, :fault])
    end
  end
end
