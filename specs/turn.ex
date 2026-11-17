defmodule Macaw.Live.Specs.Turn do
  @moduledoc """
  The turn's replay (spec/03 §2.1), modeled so every ordering it reaches is checked
  (spec/00 §3). The page holds a monitor and changes it with edits (a push, an ask, a
  budget); a tick runs in a turn on a copy of the monitor. While the turn runs, each edit
  is made in the page's copy and kept, and when the turn answers, the kept edits are
  replayed onto the monitor it answers. A tick asked while a turn runs runs once after it.
  A turn past its liveness bound is killed: the page keeps its own copy, edits included,
  and takes the killed turn's answer from its mailbox if it came before the `:DOWN`.

  The monitor is modeled by the edits it reflects (`has`), the number the page made
  (`made`), and the turn by the edits its copy reflects (`base`) and the edits kept since
  it started (`kept`). The invariants: the monitor the page holds once no turn runs
  reflects every edit made, in order (`has == made`); at most one turn runs; and an answer
  of a killed turn is never applied. With `replay: false` the kept edits are dropped, and
  with `flush: false` a killed turn's answer stays in the mailbox and is applied, and the
  model is shown to find each broken protocol.
  """

  use ExTLA.Spec

  constant(:edits, default: 3)
  constant(:replay, default: true)
  constant(:flush, default: true)

  # The page: the edits it made, the edits the monitor it holds reflects, whether a turn
  # runs, the turn's generation, its copy's edits, the edits kept since, and whether a tick
  # was asked meanwhile.
  variable(:made, type: 0..3)
  variable(:has, type: 0..3)
  variable(:running, type: [true, false])
  variable(:gen, type: 0..3)
  variable(:base, type: 0..3)
  variable(:kept, type: 0..3)
  variable(:again, type: [true, false])
  variable(:ticks, type: 0..3)
  # The turn's answers on their way to the page: its generation and the edits it reflects.
  variable(:to_page, type: seq({0..3, 0..3}))
  variable(:stale, type: [true, false])

  init do
    made = 0
    has = 0
    running = false
    gen = 0
    base = 0
    kept = 0
    again = false
    ticks = 0
    to_page = []
    stale = false
  end

  # An edit: made in the page's copy at once, and kept while a turn runs.
  action :edit do
    require made < ^edits
    made = made + 1
    has = made + 1
    kept = if running, do: kept + 1, else: kept
  end

  # A tick asked: a turn started on a copy when none runs, else once after it.
  action :tick do
    require ticks < 3 and gen < 3
    ticks = ticks + 1
    again = if running, do: true, else: again
    gen = if running, do: gen, else: gen + 1
    base = if running, do: base, else: has
    kept = if running, do: kept, else: 0
    running = true
  end

  # The turn's work ends: its answer, the ticked copy, sent to the page.
  action :answer do
    require running and len(to_page) == 0
    to_page = append(to_page, {gen, base})
  end

  # The page takes an answer: of the running turn, the copy with the kept edits replayed;
  # a tick asked meanwhile starts at once on the monitor it now holds.
  action :read do
    require len(to_page) > 0
    let {g, b} = head(to_page)
    to_page = tail(to_page)
    let current = running and g == gen
    let answered = if ^replay, do: b + kept, else: b
    stale = stale or not current
    has = if current, do: answered, else: has
    running = if current, do: again, else: running
    gen = if current and again, do: gen + 1, else: gen
    base = if current and again, do: answered, else: base
    kept = if current, do: 0, else: kept
    again = if current, do: false, else: again
  end

  # The liveness bound: the turn killed, the page keeping its own copy, the answer it sent
  # before its `:DOWN` taken from the mailbox; a tick asked meanwhile starts on it.
  action :kill do
    require running and gen < 3
    running = again
    gen = if again, do: gen + 1, else: gen
    base = has
    again = false
    kept = 0
    to_page = if ^flush, do: [], else: to_page
  end

  terminal :quiet do
    made == ^edits and not running and len(to_page) == 0
  end

  invariant :every_edit_held do
    running or len(to_page) > 0 or has == made
  end

  invariant :never_stale do
    not stale
  end
end
