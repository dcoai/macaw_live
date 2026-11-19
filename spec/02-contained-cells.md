# 02 — Contained cells {#live-cells}

**A `:contained` component is a pure value with transitions** ([macaw_component 02 §7](https://github.com/dcoai/macaw_component/blob/main/spec/02-rendering.md#components-contained)); the process around it is its host's. Under Macaw that process is the **contained cell**: it holds one value, drives its transitions as inputs arrive, proves its render, and hands the page what to draw. It is heap-limited, bounded in time, and restarted alone with a backoff, drawn `crashed` meanwhile ([macaw 05 §4](https://github.com/dcoai/macaw/blob/main/spec/05-components.md#components-states)).

The cell is generic. It knows a component only through `Macaw.Component`'s dispatch functions (`init/3`, `delivery/4`, `size/3`, `bound/4`), the optional tick callbacks `tick_interval/1` and `tick/2` (§2.1), and its `render/2`. visualize's `Board.Cell` is the source material for what a chart needs of it (a heap limit, coalescing, a restart that is the parent's, warm state carried across changes); its board, subscribers, views, tokens and click resolution are not carried over ([08](08-not-carried-over.md)).

| Module | What it is | From visualize |
|---|---|---|
| `Macaw.Live.Cell` | the contained cell process, its batch protocol and its heap limit (§1–§7) | `Visualize.Board.Cell` (the host part of `Visualize.Visual`) |
| `Macaw.Live.Cell.Backoff` | the restart schedule, a pure value (§5) | `Visualize.Board.Server` (its cell restart) |

## 1. The cell process {#live-cells-process}

- **`Macaw.Live.Cell` is a `GenServer`, `restart: :temporary`,** started by the page under `<live>.Cells` with `DynamicSupervisor.start_child/2` when a surface mounts connected, or when a pane holding the cell opens ([01 §8](01-processes.md#live-proc-page)). The supervisor never restarts it; the page does (§5), so no restart intensity can take down a sibling or the supervisor (visualize D-146).
- **Its first act is its heap limit** (§6): `Process.flag(:max_heap_size, …)` before anything else, so its whole life is under it.
- **Its second is to monitor the page.** The page's `:DOWN` stops it with `:normal`. It is not linked to the page, and the page traps no exits ([01 §4](01-processes.md#live-proc-tree)).
- **It does its work after `init/1` returns,** so starting a cell never waits on the component. **Its first batch (§3) is sent by the page like every later one, once the page monitors it,** so a cell that stops on its first batch is seen stopping with its reason; a monitor set after the process ended reads only `:noproc`.
- **Its start arguments** are the page's pid, the instance id, the component's module and kind, the cell's validated settings with each bound parameter at its default, the context and the heap limit. Nothing else reaches it: not the viewer, not the sources, not another cell ([macaw_component 02 §1](https://github.com/dcoai/macaw_component/blob/main/spec/02-rendering.md#components-assigns)).

```test:live-cells-process-rule
a cell is started temporary under the supervisor's Cells, sets its heap limit before anything else, monitors its page and stops normally when the page ends; start_child answers before the component's init runs; the supervisor never restarts it
```

## 2. Driving the value {#live-cells-transitions}

**The value moves through the contract's transitions in one fixed order,** the order `Macaw.Surface.render/3` builds a contained value in, so a cell and a socketless render of the same inputs hold equal values ([macaw 06 §3.6](https://github.com/dcoai/macaw/blob/main/spec/06-pages.md#pages-surface-render)):

| Input | Transition | When |
|---|---|---|
| start | `init(settings, context)`, each bound parameter at its default | once per process |
| a new delivery to a slot | `delivery(value, slot, delivery)` | for each slot whose delivery changed, in slot name order |
| a changed bound parameter or state source | `bound(value, name, new)` | for each that changed, in name order |
| a measured size | `size(value, {w, h})` | when the size changed |
| a due tick | `tick(value, ms)` | when the value declared a tick interval and it has passed (§2.1) |

Within one batch the order is the table's: every delivery, then every bound value, then the size, then a hook's requests (once the contract has the request transition, [05 §7](05-client.md#live-client-wire)), then the tick. The first batch after `init` holds every slot's delivery and every bound value, and the context's size.

**A measured size is generic.** Any contained component gets its measured size through `size/2`, however it was measured: by the runtime's own measurement of every cell's container, or by the component's own hook measuring an element inside it (the Frame's `FrameResize` measures its plot's container) and reporting it on the client ([05 §7](05-client.md#live-client-wire)). A size its hook reports replaces the runtime's measurement for that instance from then on. Either way the page sets the context's `size` and `measured: true`, recomputes the cell's budgets ([03 §10](03-live-data.md#live-data-budgets)), and sends the size as the batch's `size`.

### 2.1 Ticks {#live-cells-ticks}

**A value that changes with time steps itself, on ticks the runtime gives it** (a force simulation settling, a scene's playback). This needs two optional callbacks beside the contract's four transitions, an amendment to macaw_component 01 §1 and 02 §7 ([00 §5](00-overview.md#live-overview-amendments)):

```elixir
@callback tick_interval(value) :: pos_integer() | nil          # optional: milliseconds to the next tick, nil for none
@callback tick(value, ms :: integer()) :: value                # optional, with tick_interval/1: one step at the page's monotonic ms
```

- **The value declares its own pace,** read after every batch: `tick_interval/1` answers the milliseconds until it wants its next step, or `nil` when it wants none (a simulation that has settled). Declaring it on the value, not in the settings, lets a value stop ticking by itself and start again when a delivery unsettles it. A component without the callbacks is never ticked.
- **The cell answers the interval with its result** (`{:value, assigns, interval}`, `{:same, assigns, interval}`, `{:unchanged, interval}`, §3). The page arms a timer on its clock for it, never shorter than 16 ms (sixty a second), and cancels it when the next answer declares another.
- **A due tick is an input like any other:** it rides in the next batch as `tick: ms`, the page's monotonic milliseconds, applied after the batch's other inputs. While a batch is in flight a due tick waits as pending, and two due ticks are one, so a value slower than its own pace steps as fast as it can and never builds a backlog.
- **`ms` is given, never read.** The value reads no clock; equal values ticked at equal `ms` are equal, and a test ticks a value by advancing the manual clock ([01 §7](01-processes.md#live-proc-time)).
- **Ticks run only connected,** in the cell process. A socketless or neutral render never ticks: it draws the value its transitions reached, and a simulation's first render is the state it settled to within its transitions.
- **Each tick is a batch,** proved and answered, so it is bounded by the liveness bound (§7) and the heap limit (§6), and an unchanged step sends nothing.

```test:live-cells-ticks-rule
a test value declaring a 50 ms interval is ticked at 50 ms steps of the manual clock with the page's ms, stops when it answers nil and starts again after a delivery; an interval under 16 ms ticks at 16; a value slower than its interval gets one pending tick, never a queue; a component without the callbacks is never ticked; a socketless render never ticks
```

- **An input equal to the one held is not applied.** A delivery is new when it is not, value for value, the one last applied: by the table's identity for tables (`Macaw.Data.Table.equal?/2`) and exactly (`===`) for everything else, as `Macaw.Data.Derived.Engine` judges a delivery ([macaw_data 02 §8.2](https://github.com/dcoai/macaw_data/blob/main/spec/02-derived.md#derived-engine-pulse)). A bound value or a size equal (`===`) to the held one is not applied either. So a pulse that re-delivers what a cell already holds costs the cell nothing.
- **The rest of the context reaches the value only through its render.** Its `now`, theme, preferences, heading level, root font size and `measured` flag change no transition: the component reads them from `assigns.context` when it renders. Only the size moves the value, because only a layout depends on it.
- **Transitions run one at a time, in this process only.** The runtime never runs a transition in the page's process, never runs two of one cell at once, and never reorders a cell's inputs.

```test:live-cells-order
for generated sequences of deliveries, bound values and sizes, a cell's value equals the component's transitions folded in the stated order, and equals Macaw.Surface.render/3's value for the same inputs; a re-delivered equal table, an equal bound value and an equal size apply no transition; a theme or now change applies none and reaches the render
```

## 3. Batches and backpressure {#live-cells-batches}

**The page sends a cell its inputs as batches, at most one in flight:**

```
page → cell   {:macaw_live, :batch, seq, %{deliveries: %{slot => delivery},
                                           bound: %{name => value},
                                           size: {w, h} | nil,
                                           tick: ms | nil,
                                           request: [{name, payload}],
                                           assigns: %{context, settings, declarations, drawn}}}
cell → page   {:macaw_live, :proved, instance, seq, result}
```

- **One in flight.** After sending batch `seq`, the page sends nothing more to the cell until it answers `seq` (or dies). Inputs that arrive meanwhile wait in the page's `pending` for the cell, **the latest of each kind kept**: the latest delivery per slot, the latest value per bound name, the latest size, the latest render assigns. When the cell answers, the page sends what waits as batch `seq + 1`, or nothing.
- **Keeping the latest loses nothing.** A delivery is the relation as it stands (a snapshot finished for the reader, never an increment), a bound value is a value and a size is a size; each newer one supersedes the older whole.
- **So a slow value skips to the present.** A cell whose transitions take longer than its data's rate draws fewer frames, each of the newest data, and never builds a backlog (visualize D-146's coalescing, moved to the sender). Its mailbox holds one batch and the page's control messages. It never slows the page or another cell: the page's work for a cell that is busy is one map update.
- **Sequence numbers** increase by one per batch for each cell process, from `1` after each start. An answer whose sequence is not the one in flight is ignored.

**What the cell answers,** after applying the batch and proving its render (§4):

| `result` | When | The page |
|---|---|---|
| `{:value, assigns}` | the value changed: `assigns` is the seven assigns proved, the new value among them | updates the cell's component with them |
| `{:same, assigns}` | the value is unchanged (`===`) but the other assigns changed; `assigns` is the five proved, without the value | updates the component with them and the value it holds |
| `:unchanged` | neither changed | updates nothing: the component sends no diff |

A component with `tick_interval/1` answers each result with its interval beside it (§2.1). A transition or render that raises answers nothing: the cell dies, and §5 applies.

```test:live-cells-batches-rule
deliveries arriving ten times faster than a cell transitions reach it as batches holding only the newest delivery per slot, never more than one in flight, and its last value is the transitions over the newest inputs; the page answers other cells and events meanwhile; an answer for another sequence is ignored
```

```test:live-cells-results
a batch that changes the value answers it with the proved assigns; one that changes only the render assigns answers same without the value; one that changes nothing answers unchanged, and the page sends no diff for that cell
```

## 4. The proof and the crossing {#live-cells-proof}

- **The cell proves its render after each batch** that changed anything: it renders `module.render(kind, assigns)` with the full seven assigns (`deliveries` `%{}` for a contained component) and writes it out to iodata. A raise kills the cell, as a raise in a transition does. Only a proved render's assigns are answered, so the page renders only assigns that rendered whole ([01 §3.3](01-processes.md#live-proc-proof)).
- **The value crosses once per change.** `{:value, assigns}` copies the value into the page's process; the component's update is in the same process and copies nothing more. `{:same, …}` and `:unchanged` copy no value. A value's crossing costs its flat size: a binary of more than 64 bytes is shared by reference, never copied, so **a component keeps the parts its render reads as binaries** (a drawing's keyed segments, visualize D-203, D-205) and the crossing costs their references ([07 §5](07-performance.md#live-perf-boundary)).
- **What the value holds for its own use** (a compiled design, a warm layout's positions) crosses with it. A component that holds much of it keeps it compact; the crossing's bound is measured on the reference grid and on `macaw_frame`'s Frame ([07 §5](07-performance.md#live-perf-boundary)).

```test:live-cells-proof-rule
a component raising in render after a transition kills its cell, drawn crashed, and the page never renders the assigns it failed on; a value whose drawing is held as binaries crosses at a flat size independent of how many bytes the binaries hold; same and unchanged copy no value
```

## 5. Crash, show, restart {#live-cells-restart}

**A cell that dies is shown at once and started again alone** (visualize spec/15 §8.3, D-146; [macaw 05 §4](https://github.com/dcoai/macaw/blob/main/spec/05-components.md#components-states)):

- **The page reads the `:DOWN`.** Any reason but `:normal`, `:shutdown` and `{:shutdown, _}` is a crash. Its reason is recorded as `{:raised, module}` for a raise (the exception's module, never its message), `:killed` for the heap limit, `:hung` for the liveness bound (§7, which the page itself enforced), or `{:exit, reason}` otherwise.
- **The cell is drawn `crashed` at once:** the page updates the cell's component with the crashed notice, `Macaw.Component.Drawn.render(:crashed, context)`, since the cell can no longer speak for itself. The page's other cells and its state are unaffected.
- **It is started again after a backoff:** 100 ms, doubled at each restart in a row up to 10 s, back to 100 ms when the cell had run 30 s or more before it died. `Macaw.Live.Cell.Backoff` is the schedule as a value: `new/0`, `crashed(backoff, alive_ms)` answering `{delay_ms, backoff}`. The delay is a timer on the page's clock ([01 §7](01-processes.md#live-proc-time)).
- **The restarted cell starts from `init`** with the page's latest inputs for it as its first batch: every slot's latest read, every bound value, the current size. Its process resolves each read from its manager's table as it folds it, so it starts from the versions its managers hold now ([03 §2.2](03-live-data.md#live-data-hold)). Its warm state (a layout's positions) is gone with the process; it stays drawn `crashed` until its first proved value arrives, then draws that.
- **A cell holds no chunk past its batch:** it keeps each slot's read (to compare the next batch's with) and collects its heap after a batch that resolved any, so the rows it references are those its component's value keeps.
- **There is no cap on restarts.** A component that dies on every input is retried every 10 s forever, drawn `crashed` in its own cell while the page goes on, and its restarts are counted in `info/1`.

```test:live-cells-crash
a component raising in a transition, a render and through its heap limit is drawn crashed at once with its reason, the page and other cells unaffected; it restarts after 100, 200, 400 ms and so on to 10 s, back to 100 ms after 30 s alive, all on the manual clock; the restarted cell starts from init with the latest inputs and replaces the notice with its first proved value
```

```test:live-cells-backoff
Backoff.crashed/2 answers 100 ms doubling to a cap of 10 s, and 100 ms again when the cell had lived 30 s, for generated sequences of lifetimes
```

## 6. The heap limit {#live-cells-heap}

**A value that grows without bound is killed in its own process,** which is the main defense against a runaway component (visualize D-146, D-216). The limit is **derived from what the cell may legitimately hold**, its rows, never set per component:

```
limit(cell) = min(max_heap, floor + per_row × rows)
rows        = Σ over the cell's slots of the slot's budget at the cell's size,
              clamped to the ceiling (a slot answering nil reads at the ceiling)
floor       = 1,000,000 words     per_row = 4,096 words     max_heap = env's max_heap:, 25,000,000 words by default
```

- **Why these numbers.** visualize measured a 2,500-item interactive drawing at about 1,800 words an item (4.4 M words, D-216), and a transition holds the old value and the new one at once, so twice that, rounded up, is 4,096 words a row. The floor holds a value's fixed parts (a compiled design, its scales). The cap is visualize's board default (200 MB on a 64-bit host, D-146). A 2,500-row cell is limited to about 11.2 M words (90 MB); a cell at a 5,000-row ceiling with two slots reaches the cap.
- **Shared binaries are not counted** (`include_shared_binaries: false`): the packed columns of a delivery are its source manager's, referenced by the cell, never its own growth.
- **Set with `kill: true` and `error_logger: true`,** so the VM kills the cell when its heap passes the limit and logs why; the page reads `:killed` (§5).
- **Recomputed when a budget moves** (a measured size, a bound setting a budget reads, [03 §10](03-live-data.md#live-data-budgets)). A raised limit is sent to the cell and set at once (`{:macaw_live, :limit, words}`); **a lowered one takes effect at the cell's next start**, so a cell that shrinks is never killed for what it legitimately held a moment before.
- **A pure cell's proof** is limited by the same derivation over its slots ([01 §3.3](01-processes.md#live-proc-proof)).
- **`Macaw.Live.Cell.limit(budgets, ceiling, max_heap)`** is the derivation as a function, `budgets` the slots' budgets (`nil` for every row): a positive integer of words.

```test:live-cells-heap-rule
limit/3 answers the floor plus 4,096 words a row, a nil budget read at the ceiling, capped by max_heap, for generated budgets and ceilings; a cell holding more than its limit is killed and drawn crashed with :killed while a cell beside it draws on; a raised limit is set at once and a lowered one at the next start; a delivery's packed columns are not counted
```

## 7. The liveness bound {#live-cells-liveness}

**A batch is bounded in time as well as in memory.** When the page sends a batch it arms a timer of `cell_timeout:` (30,000 ms by default) on its clock; the cell's answer cancels it. If it fires, the page kills the cell (`Process.exit(pid, :kill)`), records `:hung`, draws it `crashed` and restarts it with its backoff (§5). A transition does bounded work on its inputs; one that takes 30 seconds is a component's bug, shown where it happens.

```test:live-cells-liveness-rule
a transition that never returns is killed after cell_timeout on the manual clock, drawn crashed with :hung and restarted with its backoff; an answer before the timeout cancels it
```

## 8. Where server work runs {#live-cells-work}

**Server work is what the value computes, and the cell is where it runs** ([macaw_component 02 §7](https://github.com/dcoai/macaw_component/blob/main/spec/02-rendering.md#components-contained)):
- **a layout that takes time, a projection, a pixel binning,** run inside the transition that needs them, bounded by the heap limit (§6) and the liveness bound (§7), off the page's process, so the page answers events while a cell computes;
- **a warm layout** keeps its state in the value across transitions (a force layout's positions carried from one delivery to the next, visualize's `carry/2`), so a new delivery starts from where the last one settled;
- **a simulation steps itself:** on each transition it takes the steps its inputs need, and while it wants to go on it declares a tick interval and is stepped on ticks (§2.1); the cell is where those steps run;
- **a value never starts a process** (the contract), so a transition's work is one process's; the BEAM's scheduler is the fairness between cells, and a heavy cell slows only its own frames (visualize D-146).

```test:live-cells-work-rule
a test component whose transition takes many reductions computes in its cell while the page answers an event on another cell; a warm value carries its state across deliveries; a cell's transitions never run in the page's process
```

## Decisions made in this file {#live-cells-decisions}

- **Backpressure is the sender's: one batch in flight, the latest of each input kept.** visualize's cell scanned its mailbox for newer data; here the page never sends a busy cell a second batch, so a cell's mailbox stays bounded by construction and the page's cost per busy cell is one map update.
- **The value crosses whole, once per change; `same` and `unchanged` cross nothing.** Rendering stays in the page so LiveView's change tracking applies; a component keeps what its render reads as binaries so the crossing costs references. Whether the contract should gain a projection of the value for render is left to measurement on the Frame ([07 §5](07-performance.md#live-perf-boundary)).
- **The heap limit is derived from rows, not measured from the last drawing.** visualize sized its drawing process from its last heap (D-216), which is an economy, not a bound; a limit must follow what the cell may hold, its budgets under the ceiling, at 4,096 words a row with a 1 M-word floor and a 25 M-word cap.
- **A lowered heap limit waits for the next start.** Lowering a live process's limit below what it holds would kill it for a size change; raising is applied at once.
- **Context changes other than size move no transition.** The contract's transitions are inputs to the value's computation; `now`, the theme and preferences are inputs to its render, which receives them in `assigns.context`.
- **Ticks are declared by the value and given by the page** (settled with macaw_frame: a force simulation steps itself on each transition and the runtime ticks it at a declared interval). The interval is the value's (`tick_interval/1`), so a settled simulation stops itself; the time is the page's monotonic ms, passed in, so the value stays pure and replayable; a due tick is a pending input like any other, so a slow value never queues ticks. The floor is 16 ms.
- **A measured size reaches every contained component the same way,** whether the runtime or the component's own hook measured it; a hook's report replaces the runtime's for its instance.
- **A batch has a liveness bound of 30 s** (`cell_timeout:`), the derived-source sandbox's order of magnitude: a cell that never answers is killed and restarted like any crash.
