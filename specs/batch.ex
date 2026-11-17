defmodule Macaw.Live.Specs.Batch do
  @moduledoc """
  The contained cell's batch protocol (spec/02 §3), modeled so every ordering it reaches is
  checked (spec/00 §3). The page holds the latest input (`arrived`, newer inputs numbered
  in order) and sends it to the cell as a batch only when none is in flight; the cell
  takes its mailbox in order and answers each batch with its sequence; the page takes an
  answer only for the sequence in flight. The cell may crash at any point: its mailbox is
  lost, its `:DOWN` follows its answers on the one channel to the page (the BEAM's order
  between a pair of processes), and the page restarts it with the latest input as its
  first batch, sequence 1 again (spec/02 §5).

  The invariants: the cell's mailbox never holds more than one batch; the value the page
  draws never goes back to an older input; and a page with nothing in flight, nothing
  waiting and nothing in transit draws the newest input. With `one_in_flight: false` the
  page sends whenever it has something newer, and the mailbox invariant breaks, so the
  model is shown to find the broken protocol, not only to pass.
  """

  use ExTLA.Spec

  constant(:inputs, default: 3)
  constant(:restarts, default: 1)
  constant(:one_in_flight, default: true)

  # The page: the newest input it holds, the newest it has sent this process, the last
  # sequence it sent, the one in flight (0 for none), whether it knows the cell runs, the
  # input its drawing shows, and the restarts it has made.
  variable(:arrived, type: 0..3)
  variable(:sent, type: 0..3)
  variable(:seq, type: 0..4)
  variable(:inflight, type: 0..4)
  variable(:running, type: [true, false])
  variable(:drawn, type: 0..3)
  variable(:made, type: 0..1)
  # The cell: alive or not, and the input its value holds.
  variable(:alive, type: [true, false])
  variable(:held, type: 0..3)
  # The channels: batches to the cell, answers and the `:DOWN` to the page.
  variable(:to_cell, type: seq({0..4, 0..3}))
  variable(:to_page, type: seq({[:answer, :down], 0..4, 0..3}))
  variable(:regressed, type: [true, false])

  init do
    arrived = 1
    sent = 1
    seq = 1
    inflight = 1
    running = true
    drawn = 0
    made = 0
    alive = true
    held = 0
    to_cell = [{1, 1}]
    to_page = []
    regressed = false
  end

  # A newer input arrives at the page: it waits there as pending.
  action :arrive do
    require arrived < ^inputs
    arrived = arrived + 1
  end

  # What waits is sent as the next batch: only when nothing is in flight.
  action :send do
    require running and arrived > sent and seq < 4
    require inflight == 0 or not (^one_in_flight)
    seq = seq + 1
    inflight = seq + 1
    sent = arrived
    to_cell = append(to_cell, {seq + 1, arrived})
  end

  # The cell takes its next batch, applies it and answers its sequence.
  action :take do
    require alive and len(to_cell) > 0
    let {s, g} = head(to_cell)
    held = g
    to_cell = tail(to_cell)
    to_page = append(to_page, {:answer, s, g})
  end

  # The cell dies anywhere: its mailbox is lost and its `:DOWN` follows its answers.
  action :crash do
    require alive and made < ^restarts
    alive = false
    held = 0
    to_cell = []
    to_page = append(to_page, {:down, 0, 0})
  end

  # The page reads its next message: an answer for the sequence in flight is drawn, any
  # other ignored; a `:DOWN` stops the cell's running.
  action :read do
    require len(to_page) > 0
    let {kind, s, g} = head(to_page)
    to_page = tail(to_page)
    let taken = kind == :answer and running and s == inflight
    inflight = if kind == :down, do: 0, else: if(taken, do: 0, else: inflight)
    running = if kind == :down, do: false, else: running
    regressed = regressed or (taken and g < drawn)
    drawn = if taken, do: g, else: drawn
  end

  # The backoff's timer: the cell started again from the latest input, sequence 1.
  action :restart do
    require not running and not alive and made < ^restarts
    made = made + 1
    alive = true
    running = true
    held = 0
    seq = 1
    inflight = 1
    sent = arrived
    to_cell = [{1, arrived}]
  end

  # Where a run ends: every input arrived, nothing in transit, and the page waiting on no
  # answer (or its cell down with no restart left, or the model's sequence bound reached).
  terminal :quiet do
    arrived == ^inputs and len(to_cell) == 0 and len(to_page) == 0 and
      (inflight == 0 or not running) and (sent == arrived or not running or seq == 4)
  end

  invariant :one_batch_in_mailbox do
    len(to_cell) <= 1
  end

  invariant :never_older do
    not regressed
  end

  invariant :settles_on_newest do
    not (running and inflight == 0 and sent == arrived and len(to_page) == 0 and
           len(to_cell) == 0) or drawn == arrived
  end
end
