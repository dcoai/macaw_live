defmodule Macaw.Live.Test.Model.Probe do
  @moduledoc """
  The harness's own model (spec/00 §3): two updates sent to one process, each numbered by
  its sender, delivered in any order, and a receiver that holds the newest number it has
  taken, the sequence rule a cell's component keeps (spec/01 §3.2). `regressed` records a
  receiver that ever went back to an older update. The invariant holds for the receiver
  that ignores an older number, and breaks for one that takes any (`keep_newest: false`),
  so the harness is shown to find a broken ordering, not only to pass.
  """

  use ExTLA.Spec

  constant(:keep_newest, default: true)
  constant(:updates, default: set([1, 2]))

  variable(:pending, type: [^updates ~> [:unsent, :in_flight, :taken]])
  variable(:held, type: 0..2)
  variable(:regressed, type: [true, false])

  init do
    pending = for_each(^updates, fn _ -> :unsent end)
    held = 0
    regressed = false
  end

  # The sender numbers its updates in order: the second is sent after the first.
  action :send, params: [n: ^updates] do
    require pending[n] == :unsent
    require n == 1 or pending[n - 1] != :unsent
    pending = update(pending, n, fn _ -> :in_flight end)
  end

  # Delivery in any order.
  action :deliver, params: [n: ^updates] do
    require pending[n] == :in_flight
    pending = update(pending, n, fn _ -> :taken end)
    held = if not (^keep_newest) or n > held, do: n, else: held
    regressed = regressed or (not (^keep_newest) and n < held)
  end

  # Every update taken is where a run ends.
  terminal :all_taken do
    Enum.all?(^updates, fn n -> pending[n] == :taken end)
  end

  invariant :never_older do
    not regressed
  end
end
