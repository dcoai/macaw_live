# 03 — Live data {#live-data}

How a mounted surface's slots get their data while the page runs: the readers it asks (§1), the monitors that ask them (§2) in turns off the page's process (§2.1), the ranked pulses that carry a change through (§3), push sources (§4), pooling within a page (§5) and across pages (§6), change notification (§7), drawn states (§8), the first renders and the liveness bound (§9), and budgets at the measured size (§10).

**What is macaw_data's and the core's stays theirs.** The source contract, push, finishing, the monitor and `Macaw.Data.Derived.Engine` are `macaw_data`'s values; budgets, orders, bound values and pooling by equal requests are the core's pure functions. `macaw_live` places them in processes and carries their changes. This settles macaw#108's first question: the page DAG's values and pooling by name are `macaw`'s; processes, the notification transport and cross-page pools are `macaw_live`'s.

| Module | What it is | From visualize |
|---|---|---|
| `Macaw.Live.Data` | building a surface's readers into the page's monitors, and handing deliveries to cells (§1, §2, §5, §8, §10) | `Visualize.Board.Server.Budgets` |
| `Macaw.Live.Turn` | a monitor's tick or the derived sources' pulse, run beside the page with its edits replayed (§2.1) | `Visualize.Board.Server.Turn` |
| `Macaw.Live.Pulse` | the marks, the debounce and the rank order of one pulse (§3) | `Visualize.Board.Server` (its pulse timer) |
| `Macaw.Live.Pool` | one viewer-independent request, fetched once for every page that makes it (§6) | new |
| `Macaw.Live.Notify`, `.Local`, `.PubSub` | the notification behavior, over the supervisor's registry or the host's PubSub (§7) | new |

## 1. Readers {#live-data-readers}

**A reader is one slot of one cell, with the request `fetch/2` would send for it.** `Macaw.Surface.readers(validated, env)` (an amendment, [00 §5](00-overview.md#live-overview-amendments)) answers them, pure, for the env's state, now, sizes and ceiling:

| Reader | What it reads |
|---|---|
| `{:source, name, ask}` | a host source by name, `ask` its request: params with bound values resolved, window, order resolved through the slot's binding, budget at the cell's size clamped to the ceiling, viewer |
| `{:state, name}` | a declared state source, delivered from the state, never fetched ([macaw 03 §1.4](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-bindings)) |
| `{:derived, path, ask}` | a derived source's output, reduced to the reader's budget ([macaw_data 02 §8.5](https://github.com/dcoai/macaw_data/blob/main/spec/02-derived.md#derived-as-source)) |
| `{:invalid, faults}` | a reader `fetch/2` would draw `invalid` (a bad budget, an order no binding resolves, a bound value the source refuses, a source gone) |

Because `fetch/2` is defined over `readers/2`, **a live page asks exactly what a socketless one fetches**, and pools exactly as it pools. The runtime names each reader `"<instance>/<slot>"` in its monitor.

```test:live-data-readers-rule
for every fixture surface, state and size, the readers' requests equal the requests fetch/2 sends, bound values resolved, orders resolved and budgets clamped; a state-bound slot is never fetched; an invalid reader is drawn invalid and asks nothing
```

## 2. The page's monitors {#live-data-monitor}

**The page holds one `Macaw.Data.Monitor` per source it reads** ([macaw_data 01 §6.3](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-monitor)), over the readers of every surface it has mounted:
- **One monitor per source** lets each source's tick run alone (§2.1): a source that hangs delays its own readers, never another source's.
- **The page made each monitor,** so it is the process subscribed to every pushing source, whichever process ticks ([macaw_data 01 §6.3](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-monitor)).
- **A source's monitor is ticked** when its readers' requests move, when it receives a push, when it is notified (§7), when a refetch is due, and every `tick:` milliseconds while one of its pools polls or reads a sliding window (`last:`). A monitor with nothing due is not ticked at all.
- **`tick(monitor, now: ms, at: instant)`** is given the page's monotonic milliseconds and the pulse's now ([01 §7](01-processes.md#live-proc-time)), so every request's `now` is the surface's.
- **Its options:** `every:` the env's `tick:`, `stale_after:` the env's, `backoff_max:` 30,000 ms.
- **A reader's request that moves** (a bound param, a window, an order, a budget) is `Monitor.ask/2`; a reader added or removed (a surface mounted or unmounted, a pane opening) is `put_reader/3` or `remove_reader/2`; a source replaced is `put_source/3` (`put_sources/3`, [01 §6](01-processes.md#live-proc-api)).

```test:live-data-monitor-rule
a page with two sources holds two monitors, each subscribed by the page; a source that hangs leaves the other source's readers delivered; a monitor with nothing due is not ticked; a polled source is ticked every tick: on the manual clock and a pushing one only on pushes and moves
```

### 2.1 Turns {#live-data-turns}

**A tick never runs in the page's process** (visualize D-283). A monitor's tick (describe, fetch, subscribe, drain, finish for each reader) grows with the rows: visualize measured 0.25 to 2.8 s for 10,000 to 50,000 rows. So it runs in a **turn**, a process of its own under `<live>.Tasks`, monitored by the page, which goes on answering events and messages meanwhile:
- **The turn is given a copy of the monitor and answers the ticked monitor.** A monitor's holdings are packed columns, binaries shared by reference, so the copy in and the copy out cost the monitor's structure, never its rows: under a millisecond (D-283).
- **While a turn runs, what would change its monitor is kept, in order, and replayed** onto the monitor it answers: each push (`handle_message/2`), each `ask/2`, `budget/2`, `put_reader/3`, `remove_reader/2` and `refetch/1`. A tick asked meanwhile runs once after it, for every reason it was asked.
- **The liveness bound:** a turn that hasn't answered within the env's `timeout:` (5,000 ms, the first render's bound, [macaw 06 §3.5](https://github.com/dcoai/macaw/blob/main/spec/06-pages.md#pages-surface-fetch)) is killed. The page keeps the monitor it had with the edits replayed, draws the source's readers that hold no delivery `loading` as `fetch/2` draws a hung fetch, and ticks again at the source's next due time.
- **A turn that crashes** leaves the page and its monitor as they were; the page ticks again at the next due time. A fault in a source is a value in its monitor's status ([macaw_data 01 §6.3](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-monitor)), so a crash here is a bug and never the page's end.
- **The derived sources' pulse is a turn too:** `Engine.run/2` runs beside the page, with `Engine.push/4` replayed the same way, so a slow derived source never holds an event.

```test:live-data-turns-rule
while a turn ticks a 50,000-row source the page answers an event and info/1 at once; pushes, asks and budgets made during the turn are applied in order to the monitor it answers, and a tick asked meanwhile runs once after it; a turn past timeout is killed, its readers without a delivery drawn loading, and the next due tick runs; a crashing turn leaves the page running; the copy in and out is independent of the rows held
```

## 3. Pulses {#live-data-pulses}

**A change reaches the cells in ranked pulses** ([macaw 03 §6](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-dag)): a change marks its readers, a pulse comes after a debounce, each node runs at most once per pulse in rank order, and an unchanged result stops propagating. `Macaw.Live.Pulse` is the page's pulse as a value: the marks waiting, when the pulse is due, and its stages.

**What marks a pulse,** and when it is due:

| Mark | Due |
|---|---|
| a visitor's or the host's event that changed state ([01 §5](01-processes.md#live-proc-events)) | at once |
| a mirror's change from another process ([04 §1](04-cross-process.md#live-edges-protocol)) | at once, as the event it carries |
| a push, a notification, a turn's answer, a pool's delivery, a due derived pulse, a sliding window's tick | `debounce:` milliseconds after the first such mark, `0` at once |

A pulse takes every mark waiting when it runs, whatever made it due, so marks within a debounce, from any number of sources, are one pulse.

**The stages, in rank order,** each node at most once:
1. **State** (rank 0): the changed names of every surface, from events and mirrors. `Macaw.State.affected/2` names the readers to ask and the cells whose bound settings changed.
2. **Requests:** each reader whose request moved is asked of its monitor (`ask/2`), and each source with something due is ticked in a turn (§2.1).
3. **Deliveries:** when a turn or a pool answers, each reader's delivery is compared with the one its cell holds. **A delivery equal to the held one marks nothing** (the table's identity, else `===`, [macaw_data 02 §8.2](https://github.com/dcoai/macaw_data/blob/main/spec/02-derived.md#derived-engine-pulse)).
4. **Derived sources:** `Macaw.Data.Derived.Engine` is shown the changed deliveries (`Engine.push/4`) and its due pulse runs in a turn; **an unchanged answer marks no reader**, and a failing source keeps its last good output ([macaw_data 02 §8.3](https://github.com/dcoai/macaw_data/blob/main/spec/02-derived.md#derived-engine-faults)).
5. **Publish:** each node another process reads, and that changed, is published on its edge ([04](04-cross-process.md)).
6. **Cells** (last): every cell with a changed setting or a changed delivery, **once**, with all of them: a pure cell proved and updated, a contained cell sent one batch ([02 §3](02-contained-cells.md#live-cells-batches)). **A cell whose proved assigns equal its component's sends nothing.**

**A cell whose slots must be fetched renders when they answer,** with its changed settings and its new deliveries together: a table's sort renders with its sorted rows, never once with its old rows under its new header. A cell whose settings changed and whose slots didn't renders in stage 6 at once.

**State changes only at events** ([macaw 03 §6](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-dag)): no stage after the first writes state, so a pulse can never mark a state and no loop is possible.

```test:live-data-pulses-rule
pushes from three sources within the debounce run one pulse; an event runs its pulse at once; each reader is asked and each cell rendered at most once per pulse, a cell with a changed setting and a refetched slot once after the fetch answers; an equal delivery, an unchanged derived answer and equal proved assigns each stop propagation; nothing after the first stage writes state
```

```test:live-data-pulse-ranks
a derived source reading two sources that change in one pulse runs once with both; a cell reading the derived source renders once after it; a failing derived source keeps its last output and marks no reader
```

## 4. Push sources {#live-data-push}

**A pushing source is the source's changelog** ([macaw_data 01 §4](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-push)), and its monitor is the loop that holds it:
- **Subscribing** is the monitor's, at the first tick: the page is the subscriber.
- **A push arrives at the page** as `{:macaw_source, ref, message}`. The runtime's `:handle_info` hook hands it to the source's monitor (`handle_message/2`), or keeps it for replay while a turn runs (§2.1), and marks a data pulse.
- **Draining is coalesced:** the pushes waiting when the pulse ticks the monitor are drained once (`Push.drain/2`), whatever their number, and each reader of the pool is finished from the holding once ([macaw_data 01 §6.3](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-monitor)): a delivery per reader, each reduced to its own budget.
- **A sliding window trims:** each tick drops the chunks wholly before the window (`Push.trim/2`), copying none.
- **A gap or a resolution mismatch** is the monitor's to fetch again; the readers keep their last delivery until it answers.
- **Finishing per reader** means two cells reading one pushing source at two budgets each get their own delivery, from one holding and one subscription.

```test:live-data-push-rule
fifty pushes between two pulses drain once and each reader of the source receives one delivery finished for it; a sliding window trims whole chunks; a gap fetches a snapshot while readers keep their last delivery; a push of an unmounted surface's source is ignored
```

## 5. Pooling within a page {#live-data-pool-page}

**Sources are named and pooled by the page** ([macaw_data 01 §6.2](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-running-pages)). Readers of one source, in any cell of any surface the page has mounted, whose requests are equal but for their budgets and reducers, are **one pool** of the source's monitor: one subscription, one holding, one fetch at the largest budget (`Finish.pooled/1`), and each reader reduced to its own (`Finish.reduce/5`). This is `fetch/2`'s pooling within a surface, extended to the page.

```test:live-data-pool-page-rule
two surfaces' cells reading one source with equal requests and different budgets cost one fetch at the larger budget and each receives its own reduction; a reader whose request moves alone leaves the pool and an emptied pool is unsubscribed
```

## 6. Pooling across pages {#live-data-pool-pages}

**A request to a source that declares itself `viewer_independent` is fetched once, with the anonymous viewer, for every page making it** ([macaw_data 01 §6.2](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-running-pages)), by a `Macaw.Live.Pool`. A source that doesn't declare it is never pooled across viewers.

- **Its key** is the source's name, the digest of its source term and the digest of the request without its viewer, budget and reducer (`Macaw.Layers.Document.digest/1`). A sliding window is keyed by its `last:` seconds, unresolved, so pages at slightly different nows share one pool; the pool resolves it at its own tick's now, which is then the `now` its deliveries are as of. A fixed window is keyed by its range.
- **One pool per key,** registered through the supervisor's `owners:` ([01 §1](01-processes.md#live-proc-supervisor)) and started under `<live>.Owners`, `:transient`. A page that finds none starts it; two pages racing take the one started first (`{:already_started, pid}`).
- **Joining:** `Pool.join(pool, page, reader, budget)` answers `{:ok, seq, delivery | nil}`, the pool's current delivery. The pool monitors each joined page, and fetches at the largest budget among them, its monitor's `budget/2` moving as pages join and leave.
- **Delivering:** each changed delivery is broadcast once, through the notification behavior (§7), on the pool's topic, as `{:macaw_live, :pool, key, seq, delivery}`, the pooled delivery at the largest budget. **Each page reduces it to its own readers** (`Finish.reduce/5`), so a reader's delivery is the answer finished for it alone, and the pool's work doesn't grow with its readers' budgets.
- **Sequence:** `seq` increases by one per broadcast. A page that receives one past the next it expects calls `Pool.current/1` and takes its answer (§4's handoff, one level up); an older one is ignored.
- **Lifetime:** a pool lives while a page is joined and `linger:` (5,000 ms) after the last leaves, then stops and unsubscribes its source, so a navigation from one page to the next keeps its pool warm.
- **A crashed pool** is restarted by `Owners`; its pages see its `:DOWN`, join again, and keep their readers' last deliveries meanwhile, drawn `loading` until the new pool answers.
- **A surface whose state is `:shared`, watched by many viewers,** costs one fetch per pulse for each request its sources serve viewer-independently, as a visualize board did for every viewer.

```test:live-data-pool-pages-rule
two pages making one viewer-independent request cost one fetch, with the anonymous viewer, at the larger of their budgets, each page receiving its own reduction; a viewer-dependent source is fetched per page; a sliding window shares one pool across pages at different nows; a missed broadcast is caught up from current/1; the pool lingers after the last page leaves and then unsubscribes; a crashed pool is rejoined
```

## 7. Change notification {#live-data-notify}

**"This source's data changed; re-read it"** ([macaw_data 01 §5](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-change)). A writer (an editing component after a commit, a host after an import) announces a change to a source **by the name the host maps it under**, and every reader of that name re-fetches:

```elixir
:ok = Macaw.Live.notify(MyApp.Macaw, "services")
```

- **Addressed per host, by source name** (macaw#108's second question): the name in a host's `sources:` map, which is the only name a page and a writer share. A page subscribes, at mount, to the topic of each source name its readers read, and unsubscribes at unmount.
- **What a notification does:** the page marks a data pulse that refetches every pool of that source's monitor (`refetch/1`); a cross-page pool subscribed to the same topic refetches once for all its pages. A pushing source needs no notification, and one is harmless: its monitor refetches a snapshot and the handoff drops what it already holds.
- **Notifications coalesce** under the pulse's debounce, so a burst of writes costs one refetch.

**`Macaw.Live.Notify` is the transport,** a behavior over an argument ([macaw 00 goal 3](https://github.com/dcoai/macaw/blob/main/spec/00-overview.md#overview-goals)):

```elixir
@callback subscribe(arg, topic :: String.t()) :: :ok | {:error, term()}
@callback unsubscribe(arg, topic :: String.t()) :: :ok
@callback broadcast(arg, topic :: String.t(), message :: term()) :: :ok | {:error, term()}
```

- **`Macaw.Live.Notify.Local`**, the default, reaches this node only, through a `Registry` of duplicate keys the supervisor starts (`<live>.Topics`).
- **`Macaw.Live.Notify.PubSub`** takes a `Phoenix.PubSub` name and reaches every node the host's PubSub does.
- **Topics** are prefixed by the supervisor's name, so two hosts sharing a PubSub never hear each other: `"macaw:<live>:source:<name>"`, `"macaw:<live>:pool:<digest>"`, `"macaw:<live>:shared:<digest>"`.
- **A broadcast that answers an error** is reported in `info/1` and changes nothing else; a missed message is caught up by the sequence rules of §6 and [04 §1](04-cross-process.md#live-edges-protocol).

```test:live-data-notify-rule
a notification by source name refetches every pool of that name on every page, once for a burst within the debounce, and a cross-page pool once for all its pages; a page that unmounted hears nothing; Local reaches this node and PubSub a second node; two supervisors sharing a PubSub never hear each other's topics
```

## 8. Drawn states while data moves {#live-data-drawn}

**A cell's drawn state is computed as `fetch/2` computes it,** by one function both use, `Macaw.Surface.drawn/2` (an amendment, [00 §5](00-overview.md#live-overview-amendments)), from each reader's monitor status and delivery, and the highest of its slots' wins (`Macaw.Component.Drawn.pick/1`):

| Reader | Drawn |
|---|---|
| `:loading` (asked, unanswered), or a pool not yet answered | `loading` |
| `{:down, reason}` (describe, subscribe, fetch or finish failed; the last delivery kept) | `down` |
| `:stale` (unanswered past `stale_after:`), or a delivery with `served.stale` | `stale` |
| a derived source down with a last good output | `stale` ([macaw_data 02 §8.3](https://github.com/dcoai/macaw_data/blob/main/spec/02-derived.md#derived-engine-faults)) |
| a delivery with no rows | `no_data` |
| a delivery `capped` or `reduced_by` anything | `capped` |
| `{:invalid, faults}` | `invalid` |
| otherwise | `live` |

- **The last delivery stays** in a pure cell's `deliveries` and a contained cell's value while a reader is `loading`, `down` or `stale`, so a component draws its last data with its notice.
- **A change of drawn state alone is a change** of the cell's render assigns: it is proved and sent, and nothing else is.
- **`crashed`** is the cell's own, from its process or its proof ([01 §3.3](01-processes.md#live-proc-proof), [02 §5](02-contained-cells.md#live-cells-restart)), and outranks every other.

```test:live-data-drawn-rule
for generated statuses and deliveries, a live cell's drawn state equals fetch/2's for the same answers; a source going down keeps the last delivery and draws down, recovering to live; a reader past stale_after draws stale; a down derived source draws its readers stale; a drawn-state change alone sends only that cell
```

## 9. The first renders and the liveness bound {#live-data-first}

macaw#108's third question, settled:
- **Before the socket connects**, the page fetches once with `Macaw.Surface.fetch/2`: each fetch in a bounded process, all concurrently, each bounded by `timeout:` (5,000 ms), a fetch unanswered by then drawn `loading` ([macaw 06 §3.5](https://github.com/dcoai/macaw/blob/main/spec/06-pages.md#pages-surface-fetch)). The HTTP request never waits longer than that for data.
- **Connected**, the page starts its monitors and their first turns and waits up to `first_wait:` (1,000 ms) for them. What answered is rendered; what didn't is drawn `loading` and rendered when it answers. A turn is still bounded by `timeout:` (§2.1).
- **So the loading state appears** after `timeout:` on a page with no socket, and after `first_wait:` on a connected one, and never before.

```test:live-data-first-rule
a source answering after 200 ms is drawn live in both renders; one answering after 3 s is drawn live in the socketless render and loading in the connected one until it answers; one that hangs is drawn loading after timeout socketless and after first_wait connected, all on the manual clock
```

## 10. Budgets at the measured size {#live-data-budgets}

**A slot's budget is evaluated at the cell's size in the mode** ([macaw_component 02 §5](https://github.com/dcoai/macaw_component/blob/main/spec/02-rendering.md#components-rendering)): the declared size until the first measurement, the measured container after it.
- **A measured size arrives** from the client ([05 §7](05-client.md#live-client-wire)). The page recomputes the cell's readers at it (`readers/2` with the cell's size), and each budget that moved is `Monitor.budget/2` or `ask/2`: a source that honors `:budget` fetches again, any other is finished again from its holding ([macaw_data 01 §6.3](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-monitor)).
- **A bound setting a budget reads** moves it the same way: `affected/2` lists the slots of a cell whose settings changed ([macaw 03 §1.5](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-value)).
- **The ceiling clamps every budget,** a clamped one `reduced_by: :runtime`; a component is never handed nothing because it asked for too much.
- **A moved budget recomputes the contained cell's heap limit** ([02 §6](02-contained-cells.md#live-cells-heap)).

```test:live-data-budgets-rule
a cell measured wider asks a larger budget, a budget-honoring source fetching again and another finished from its holding; a narrower one reduces without fetching; every budget stays within the ceiling; a moved budget raises the contained cell's heap limit at once
```

## Decisions made in this file {#live-data-decisions}

- **One monitor per source, each ticked in its own turn.** `macaw_data`'s monitor makes its calls in the caller, so one monitor over every source would let one hung source hold every other's readers; a monitor per source bounds each turn by `timeout:` alone.
- **The derived sources' pulse runs in a turn too.** visualize kept its virtual sources in the board's process (D-283); here a slow derived source must not hold a visitor's event, and `Macaw.Data.Derived.Engine` is a value that crosses as cheaply as a monitor.
- **A cell whose slots refetch renders once, when they answer.** It never shows its new settings over its old rows. A cell whose slots don't move renders at once.
- **Change notification is addressed by the host's source name** (macaw#108): it is the only name a writer and a page share; per-page addressing would make a writer know which pages read it.
- **A cross-page pool broadcasts the pooled delivery, and each page reduces it for its own readers.** The pool's work stays one fetch and one finish whatever its readers ask, and the broadcast is one message per change.
- **A sliding window pools by its `last:` seconds,** resolved at the pool's now; keyed by its resolved range, two pages would never pool.
- **A pool lingers 5,000 ms** after its last page leaves, so live navigation between pages reading it keeps one subscription.
- **The liveness bound and the loading state** (macaw#108): `timeout:` (5,000 ms) bounds every fetch and turn; a socketless render draws `loading` after it, a connected one after `first_wait:` (1,000 ms).
