defmodule Macaw.Live.Clock.System do
  @moduledoc """
  The system's clock (spec/01 §7): `DateTime.utc_now/0`, `System.monotonic_time/1` in
  milliseconds and `Process.send_after/3`. Its argument is unused; give it as
  `{Macaw.Live.Clock.System, nil}`, the runtime's default.
  """

  @behaviour Macaw.Live.Clock

  @impl true
  def now(_arg), do: DateTime.utc_now()

  @impl true
  def monotonic_ms(_arg), do: System.monotonic_time(:millisecond)

  @impl true
  def send_after(_arg, pid, message, ms), do: Process.send_after(pid, message, ms)

  @impl true
  def cancel(_arg, ref) do
    Process.cancel_timer(ref)
    :ok
  end
end
