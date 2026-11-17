defmodule Macaw.Live.Specs.Edge do
  @moduledoc """
  The edge protocol (spec/04 §1), modeled so every ordering it reaches is checked (spec/00
  §3). An owner publishes each change under the next sequence; a mirror applies the next
  one it expects, ignores a repeat, and on a gap joins again and takes the owner's answer
  whole. The owner may end and be restarted once: its `:DOWN` follows its publications on
  the one channel to the mirror (the BEAM's order between a pair of processes), and the
  mirror joins the restarted owner at it. The restarted owner's publications travel on a
  channel of their own (`second`), in no order against the first owner's (`first`).

  **A restarted owner's sequence starts past every sequence its predecessor published**
  (`base`), so a late publication of the first owner is a repeat and the restarted owner's
  first is a gap the mirror rejoins at. The owner's values at a sequence are named by the
  sequence and the owner's generation, so a mirror holding generation `held` at `mseq`
  holds exactly the owner's values there.

  The invariants: a mirror never applies a publication of one generation over values of
  another (`never_mixed`); it never skips a change (`never_skipped`); and within one
  generation it is never ahead of the owner (`never_ahead`). With `base: 0` a restarted
  owner numbers from zero again and `never_mixed` breaks; with `rejoin: false` a gap is
  applied as if it were the next and an invariant breaks, so the model is shown to find
  each broken protocol, not only to pass.
  """

  use ExTLA.Spec

  constant(:base, default: 10)
  constant(:rejoin, default: true)

  # The owner: its generation and its sequence.
  variable(:gen, type: 0..1)
  variable(:oseq, type: 0..12)
  # The channels to the mirror: the first owner's publications, then its `:DOWN`; the
  # restarted owner's publications.
  variable(:first, type: seq(0..12))
  variable(:down, type: [true, false])
  variable(:second, type: seq(0..12))
  # The mirror: the sequence it holds and the generation its values are of.
  variable(:mseq, type: 0..12)
  variable(:held, type: 0..1)
  # Faults the network makes, bounded: a publication lost, one delivered twice.
  variable(:lost, type: 0..1)
  variable(:dups, type: 0..1)
  variable(:mixed, type: [true, false])
  variable(:skipped, type: [true, false])

  # The mirror joined at the owner's start and holds its whole value.
  init do
    gen = 0
    oseq = 0
    first = []
    down = false
    second = []
    mseq = 0
    held = 0
    lost = 0
    dups = 0
    mixed = false
    skipped = false
  end

  # A change at the owner: published under the next sequence, on its own channel.
  action :publish do
    require (gen == 0 and oseq < 2) or (gen == 1 and oseq < ^base + 2)
    oseq = oseq + 1
    first = if gen == 0, do: append(first, oseq + 1), else: first
    second = if gen == 1, do: append(second, oseq + 1), else: second
  end

  # The owner ends and is restarted: its `:DOWN` follows what it published, and the second
  # owner starts its sequence past every one the first could have published.
  action :restart do
    require gen == 0
    gen = 1
    oseq = ^base
    down = true
  end

  action :lose_old do
    require lost < 1 and len(first) > 0
    first = tail(first)
    lost = lost + 1
  end

  action :lose_new do
    require lost < 1 and len(second) > 0
    second = tail(second)
    lost = lost + 1
  end

  action :repeat_old do
    require dups < 1 and len(first) > 0
    first = append(first, head(first))
    dups = dups + 1
  end

  action :repeat_new do
    require dups < 1 and len(second) > 0
    second = append(second, head(second))
    dups = dups + 1
  end

  # The mirror takes the first owner's next publication: the next it expects is applied, a
  # repeat ignored, a gap rejoined at the current owner and taken whole.
  action :take_old do
    require len(first) > 0
    let s = head(first)
    first = tail(first)
    let next = s == mseq + 1 or (not ^rejoin and s > mseq + 1)
    let gap = s > mseq + 1 and ^rejoin
    mixed = mixed or (next and held != 0)
    skipped = skipped or (next and s > mseq + 1)
    mseq = if next, do: s, else: if(gap, do: oseq, else: mseq)
    held = if gap, do: gen, else: held
  end

  action :take_new do
    require len(second) > 0
    let s = head(second)
    second = tail(second)
    let next = s == mseq + 1 or (not ^rejoin and s > mseq + 1)
    let gap = s > mseq + 1 and ^rejoin
    mixed = mixed or (next and held != 1)
    skipped = skipped or (next and s > mseq + 1)
    mseq = if next, do: s, else: if(gap, do: oseq, else: mseq)
    held = if gap, do: gen, else: held
  end

  # The first owner's `:DOWN`, after everything it sent: the mirror joins the owner now
  # registered and takes its answer whole.
  action :take_down do
    require down and len(first) == 0
    down = false
    mseq = oseq
    held = gen
  end

  terminal :quiet do
    gen == 1 and oseq == ^base + 2 and len(first) == 0 and len(second) == 0 and not down
  end

  invariant :never_mixed do
    not mixed
  end

  invariant :never_skipped do
    not skipped
  end

  invariant :never_ahead do
    held != gen or mseq <= oseq
  end
end
