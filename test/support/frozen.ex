defmodule Macaw.Live.Test.Frozen do
  @moduledoc false
  # A clock that answers the instant it holds, `{now, ms}`, with no process (spec/01 §7):
  # a counted run reading it spends the same reductions on every run. The manual clock is
  # a process, so a read of it is a call, and whether the reply is already in the reader's
  # mailbox when it reaches the receive, or it waits and runs the receive again on waking,
  # is scheduling: BudgetTest's two counts of one spend read 38 and 42 (macaw_live#127).
  # A frozen clock never moves, so a timer armed on it never fires.
  @behaviour Macaw.Data.Clock

  @impl true
  def now({now, _ms}), do: now

  @impl true
  def monotonic_ms({_now, ms}), do: ms

  @impl true
  def send_after({_now, _ms}, _pid, _message, _ms_after), do: make_ref()

  @impl true
  def cancel({_now, _ms}, _ref), do: :ok

  @doc false
  # `socket`'s page reading a frozen clock at its own clock's current instant.
  def frozen(socket) do
    page = Macaw.Live.Page.get(socket)
    clock = Keyword.fetch!(page.config, :clock)
    at = {Macaw.Data.Clock.now(clock), Macaw.Data.Clock.monotonic_ms(clock)}

    Macaw.Live.Page.put(socket, %{
      page
      | config: Keyword.put(page.config, :clock, {__MODULE__, at})
    })
  end
end
