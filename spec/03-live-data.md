# 03 — Live data {#live-data}

How a mounted surface's slots get their data while the page runs: the readers it asks (§1), the source managers that hold their data and the windows the readers subscribe (§2), the turns that keep work off the page's and the manager's processes (§2.1), the ranked pulses that carry a change through (§3), push sources (§4), sharing within a page (§5) and across pages (§6), change notification (§7), drawn states (§8), the first renders and the liveness bound (§9), and budgets at the measured size (§10).

**What is macaw_data's and the core's stays theirs.** The source contract, push, finishing, the source manager (`Macaw.Data.Source.Manager`, [macaw_data 01 §6.4](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-managers)) and `Macaw.Data.Derived.Engine` are `macaw_data`'s values; budgets, orders, bound values and pooling by equal requests are the core's pure functions. `macaw_live` places them in processes and carries their changes. This settles macaw#108's first question: the page DAG's values and pooling by name are `macaw`'s; the page's processes and the notification transport are `macaw_live`'s. **The managers' processes are macaw_data's** (`Macaw.Data.Manager` and its supervisor, [macaw_data 01 §6.4.6](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-managers), macaw#478 decision 6a, macaw_live#137), so a headless pipeline runs a named source's manager with no macaw_live; macaw_live starts their supervisor under its own (§2) and passes it what they take from a host: the notification transport and each source's topic on it (§7), whether a source's owner tells its manager when it has an answer (§3.1), the change detectors (§7.1) and the memory budget (§2.4).

| Module | What it is | From visualize |
|---|---|---|
| `Macaw.Live.Data` | subscribing a surface's readers to their sources' managers, and handing what they read to cells (§1, §2, §5, §8, §10) | `Visualize.Board.Server.Budgets` |
| `Macaw.Live.Manager.Reader` | a reader's window read through a visitor's overlay over macaw_data's table read (§2.5); the managers themselves, their table reads and their tables' heir are macaw_data's `Macaw.Data.Manager`, `.Reader` and `.Supervisor` (§2) | new |
| `Macaw.Live.Manager.Read` | a reader's read as a page holds it, never the rows, resolved again from the manager's table by what draws the cell (§2.2) | new |
| `Macaw.Live.Reader` | macaw's `Macaw.Surface.Reader` over the managers: the socketless render's and the request-time checks' reads (§9) | new |
| `Macaw.Live.Page.Reads` | a page's read turns: its readers' windows read and finished off the page's process (§2.1) | new |
| `Macaw.Live.Derived` | a surface's derived sources run once per host, over its inputs' managers, its pulse in turns (§3.1) | `Visualize.Board.Server.Turn` (its turns) |
| `Macaw.Live.Derived.Source` | a derived source's output as a source, read through a manager of its own (§3.1) | new |
| `Macaw.Live.Pulse` | the marks, the debounce and the rank order of one pulse (§3) | `Visualize.Board.Server` (its pulse timer) |
| `Macaw.Live.Notify`, `.Local`, `.PubSub` | the notification behavior, over the supervisor's registry or the host's PubSub (§7) | new |

## 1. Readers {#live-data-readers}

**A reader is one slot of one cell, with the request `fetch/2` would send for it.** `Macaw.Surface.readers(validated, env)` (an amendment, [00 §5](00-overview.md#live-overview-amendments)) answers them, pure, for the env's state, now, sizes and ceiling:

| Reader | What it reads |
|---|---|
| `{:source, name, ask}` | a host source by name, `ask` its request: params with bound values resolved, window, order resolved through the slot's binding, budget at the cell's size clamped to the ceiling, viewer |
| `{:state, name}` | a declared state source, delivered from the state, never fetched ([macaw 03 §1.4](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-bindings)) |
| `{:derived, path, ask}` | a derived source's output a host mapped itself (`Macaw.Data.Derived.Output`, [macaw_data 02 §8.5](https://github.com/dcoai/macaw_data/blob/main/spec/02-derived.md#derived-as-source)), read through its manager as a source is; an output of a surface's own derived sources is a `{:source, ...}` reader of its `Macaw.Live.Derived.Source` (§3.1) |
| `{:invalid, faults}` | a reader `fetch/2` would draw `invalid` (a bad budget, an order no binding resolves, a bound value the source refuses, a source gone) |

Because `fetch/2` is defined over `readers/2`, **a live page asks exactly what a socketless one fetches**. The runtime names each reader `"<instance>/<slot>"`, and subscribes it by that name to its source's manager (§2).

```test:live-data-readers-rule
for every fixture surface, state and size, the readers' requests equal the requests fetch/2 sends, bound values resolved, orders resolved and budgets clamped, each subscribed to its source's manager, which asks the source each one's params; a state-bound slot is never fetched; an invalid reader is drawn invalid and asks nothing
```

## 2. The source managers {#live-data-monitor}

**A source's data on a host is held by one source manager** (dco-tek/macaw/macaw#108), a `Macaw.Data.Manager` process running macaw_data's `Macaw.Data.Source.Manager` value ([macaw_data 01 §6.4](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-managers)). Readers never cause queries: each **subscribes its window** to its source's manager, and the manager reads what the windows it serves lack.

**The process is macaw_data's; what this section states is what macaw_live relies on and verifies downstream.** The managers run under a `Macaw.Data.Manager.Supervisor` that macaw_live's supervisor starts as its child `<live>.Managers` (`Macaw.Live.Supervisor.child(live, :managers)`, [01 §1](01-processes.md#live-proc-supervisor)), every manager call naming it: `notify:` its transport (§7), `topic:` a source's topic on it (`Macaw.Live.Notify.topic(live, :source, name)`), `told?:` `Macaw.Live.Derived.Source.told?/1` (§3.1), `detectors:` and `memory:` the host's own options. Its managers, their registry, their turns and their tables' heir are its children, never `<live>`'s.

- **One per source per host,** keyed (`Macaw.Data.Manager.key/4`) by the source's name, the digest of its entry in the host's `sources:` (the SHA-256 of its deterministic external form, `Macaw.Data.Manager.entry_digest/1`: managers are per node, so equal entries on one node need one key, and an entry holding its rows is digested at the cost of writing it out once, never of walking each value), the digest of what every read asks (the request's `params` and `as_of`) and the viewer's digest, none for a source that declares itself `viewer_independent` (§6). Everything else a request asks (its window, box, region, latest, order, budget and reducer) the reader finishes itself from what the manager holds, so readers of one source that differ only in those are one manager, one demand and one holding.
- **Started on first subscription** under the managers' supervisor, `:transient`, by the first reader that finds none (`Macaw.Data.Manager.ensure/3`; two racing take the one started first), with that reader's `clock:`, `tick:`, `timeout:` and `stale_after:`. It is registered in the managers' supervisor's `Registry` with its table, never through `owners:`: managers are per node, so a cluster reads per node, and a reader finds a manager and its table without calling it.
- **A writer only.** It describes its source and subscribes to it where it pushes, in a turn (§2.1); plans its reads (`take_reads/1`) and runs each in a turn, its answer taken with what it cost in reductions (`answer/4`, `measured:`), a failed one tried again after `tick:` doubled per failure up to 30,000 ms; buffers its source's pushes and drains them once per burst (§4); polls a source that doesn't push every `tick:` while a reader reads it (`poll/1`: an ordered source's open chunk and later, an unordered one whole); and applies a change notice of its source's name, or its detector's (§7, §7.1), as a read of exactly what it names.
- **It publishes** each change in its table, ETS with `read_concurrency`: the chunks put under `{id, write_seq}`, then one object of the published index, the held slots, the status and the params its reads ask, then the versions superseded deleted. **The served facts are the manager value's** ([macaw_data 01 §6.4.3](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-managers-holding), macaw_data#412): its index keeps a cap and a reduction of the source's own per slot range, and `Macaw.Data.Source.Manager.read/3` states `capped: true` and `reduced_by: :source` for a window reading such a slot, as a direct fetch of the same answer would, so the process captures nothing of an answer. The params are its own: those every read asks (its key's), the description's defaults filled in, which a reader's delivery states as a direct fetch's states those it was answered for. A reader that finds a version its index names already superseded reads again from the index published since.
- **A reader reads alone** (`Macaw.Data.Manager.Reader.read/3`): the manager's table looked up in the `Registry`, its window read with `Macaw.Data.Source.Manager.read/3` over a lookup of the table, finished for its request, once for every reader asking it (§2.3). It never calls the manager, so a manager busy with a write holds no reader. A window not held (the manager not started, nothing read yet, its slots not read) is `loading`, unless the source is down.
- **The table outlives its manager by a grace:** its heir is the managers' supervisor's tables process (`Macaw.Live.Supervisor.child(live, :tables)`, which a derived output's table names as well, §3.1), which deletes it 60 s after the manager ends, so a reader that found it just before reads it whole and never a deleted table.
- **It tells only the readers a change concerns.** After each burst, each page of a reader whose window covers a chunk put or dropped, of a reader whose window has become held (or that its source can't answer: refused, down, or a read failed with nothing held), and of every reader when its status moved, is sent `{:macaw_data, :source, key, %{reader => status}}`, once per page. Its status is a monitor reader's ([macaw_data 01 §6.3](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-monitor)): `:loading` until a read answers, `:live`, `{:down, reason}` (the last data kept), `:stale` once live and unanswered past `stale_after:`; a window the value refuses is that reader's `{:down, {:request, faults}}`.
- **Lifetime:** while a reader is subscribed, and `linger:` (5,000 ms) after the last leaves, then it stops and unsubscribes its source, so a navigation from one page to the next, or a socketless render to its connected mount (§9), finds it warm. It watches each page holding a reader, whose readers leave at its `:DOWN`. A crashed manager is restarted by the managers' supervisor; its pages see its `:DOWN`, subscribe again, and keep what their cells hold meanwhile.
- **The page subscribes** each reader of a source (a derived source's output among them, §3.1) at mount, moves its window when its request's window or reads move, and unsubscribes it at unmount, a manager left with none of its readers unwatched. A reader whose request moves only in what it finishes moves nothing in its manager, and is read again at once.
- **A page with sliding readers** moves their windows every `tick:` to the pulse's now; a page with none arms no timer.

```test:live-data-monitor-data
the managers are macaw_data's: macaw_live defines no manager, budget, finish cache, tables' heir or clock of its own, and its supervisor starts macaw_data's managers' supervisor as its child, with the host's transport, each source's topic on it, told? for a derived output, its detectors and its memory budget
```

```test:live-data-monitor-key
a manager's key names its source's entry by its external form's digest: equal entries one key, entries that differ two, and an entry holding its rows digested at under a fifth of a document walk of them
```

```test:live-data-monitor-rule
a page reading two sources subscribes to two managers, each subscribed to its source; a source that hangs leaves the other source's readers delivered; a manager with nothing due reads nothing; a polled source is read every tick: on the manual clock, once for every reader of it, and a pushing one only on pushes and moves
```

```test:live-data-managers-union
two readers subscribing overlapping windows of one source cause one manager to read their union, each row once, held once, and each reads its own window from it
```

```test:live-data-managers-poll
a polled time series is read every tick: only its open chunk and later, its settled chunks kept as they were published
```

```test:live-data-managers-readers
a reader reads published chunks without calling the manager: a manager suspended mid-write leaves every held window readable, through the page's key and through macaw's reader
```

### 2.1 Turns {#live-data-turns}

**No read, finish or derived pulse runs in the page's process** (visualize D-283), **nor a read in the manager's.** A source's read grows with its rows, and finishing a window (reducing 50,000 rows to a budget) is seconds of work. So each runs in a **turn**, a process of its own under `<live>.Tasks`, monitored by the process that started it, which goes on answering events and messages meanwhile:
- **A manager's reads** (and its describe and subscribe) are its turns: the manager drains, publishes and plans while they run, and takes each answer when it comes, so its readers' moves and its pushes meanwhile are applied when the answer lands, by position (§4). A read asked while one runs for the same slots is planned once.
- **A page's read turns** (`Macaw.Live.Page.Reads`) read its readers' windows from their managers' tables and finish each for its request: one turn per manager at a time, of every reader of it the page named; a reader named while one runs is read once after it.
- **The derived sources' pulse is the derived process's turn** (`Macaw.Live.Derived`, §3.1): its inputs read, `Engine.push/4` and `Engine.run/2` run beside it, given a copy of the engine, the engine answered; a step asked meanwhile runs once after. No page runs a derived pulse.
- **The liveness bound:** a turn that hasn't answered within the env's `timeout:` (5,000 ms, the first render's bound, [macaw 06 §3.5](https://github.com/dcoai/macaw/blob/main/spec/06-pages.md#pages-surface-fetch)) is killed, its bound armed on the clock before its work begins. A killed read leaves its manager's status as it was, so a source that never answered stays `loading`, as `fetch/2` draws a hung fetch, and it is read again after the backoff; a killed read turn of a page leaves its readers what they held.
- **A turn that crashes** is a bug, never a source's answer: a source's fault is a value in its status. A crashed read is taken as a killed one, and the manager and the page run on.
- **The process ending ends its turns:** each turn watches the process that started it and stops at its `:DOWN`, within one message.

```test:live-data-turns-rule
while a manager reads a 50,000-row source in a turn the page answers an event and info/1 at once; a push and the readers moved meanwhile are applied when it answers, and the read is made once; a read past timeout is killed, its readers without a delivery drawn loading, and the read is tried again; a crashing read leaves its manager and the page running; the published index is independent of the rows held
```

### 2.2 Readers hold no chunks {#live-data-hold}

**A source's rows are held once, in its manager's table** (dco-tek/macaw/macaw#108). No page, cell or proof keeps a chunk past the turn that reads it, so a page's memory is its readers' requests and reads, never their rows, and the BEAM's off-heap binaries (a slice of more than 64 bytes keeps its whole parent alive) are referenced by the table alone.

- **A page holds reads, not deliveries.** Its read turn (§2.1) reads each reader's window from its manager's table and answers its **read** (`Macaw.Live.Manager.Read`): the manager and request it was read with, whether the ceiling clamped it (§10), the status it was read at, the slot's drawn state (`Macaw.Surface.drawn/2`, from the status and the delivery, §8), and its **chunk signature**, the chunks' ids, versions and runs with the window's row count and served facts. The delivery ends with the turn. A cell's entry hands each slot its read, so an unchanged window is an equal read, and change detection and the render memo compare reads, never rows.
- **What draws a cell reads its window again,** from the table alone (`Macaw.Live.Manager.Read.resolve/1`), as the finished window its read turn left there (§2.3), never finishing it again: a pure cell's proof resolves its slots' reads in its own process before it renders ([01 §3.3](01-processes.md#live-proc-proof)), and a contained cell's process resolves its batch's before it folds them, then collects its heap, so it keeps only what its component's value keeps ([02 §5](02-contained-cells.md#live-cells-restart)). A window its manager no longer holds (restarted, its slots evicted) is drawn `loading` by a proof, and left for the next batch by a contained cell.
- **Restart from current versions:** a contained cell restarted is handed its slots' reads, so it reads the windows its managers hold now, never a delivery from before its crash.
- **A derived source's output is read as any source's** (§3.1): its readers' turns answer reads of its manager's table, and no page holds an engine, its inputs or its outputs.
- **Idle pages hibernate:** a LiveView's process is hibernated after `hibernate_after` ms without a message, the endpoint's `live_view: [hibernate_after: ms]` (15,000 by default), so an idle page's heap is compacted to what it holds.

```test:live-data-hold-rule
after their turns, no page, pure cell's proof or contained cell process references a chunk binary of its managers' tables, each holding its readers' reads; a cell's read is equal while its window is unchanged; a contained cell restarted reads its managers' current versions
```

### 2.3 Identical asks finished once {#live-data-finished}

**A window is finished once for every reader asking it** (dco-tek/macaw/macaw#108 "Reader workers", macaw_data's `Macaw.Data.Manager.Finished`). Finishing (slicing a window from the chunks, ordering it and reducing it to its budget) is the reader's costliest work, and readers of one source on a host mostly ask alike: ten pages showing the last hour ask one window. So a finished window is kept in the manager's table under its **ask** and its **inputs**:

- **The ask** is the request as finishing reads it: its window, box, region, latest, order, budget and reducer. Its `now`, viewer and subscription are left out, since finishing reads none of them, and its params, as-of and viewer are the manager's key already (§2).
- **The inputs** are the `{id, write_seq}` of every published chunk the window reads, with the source's served facts. A `{id, write_seq}` names one content for the table's life, so an entry is exactly as valid as its inputs are published: there is nothing to invalidate but what a publication supersedes.
- **The first asker finishes it, in its own process.** It claims the ask (`:ets.insert_new/2`), finishes it, puts the result in the entry and answers every process that asked meanwhile. That process is a read turn, a proof or a contained cell, each of them short-lived but the last, so the work and every binary it took end with it; a **one-off ask runs no other process**, at the cost of one insert. Another asker finds the entry finished and reads it, or claimed and waits for the claimer's answer (asked through an alias, so a late answer is dropped, never left in its mailbox), or for the claimer's end, after which it takes the ask over. A finish that found a chunk superseded under it is not kept.
- **The read turn and the proof share it.** A page's read turn finishes (or reads) its readers' windows to compute their reads (§2.2), and each proof or contained cell resolving those reads finds the same entry, so a window drawn by ten pages is finished once a publication, not twenty times.
- **An entry holds nothing past its inputs:** after each publication the manager deletes every entry one of whose inputs it superseded, and a claimer finishing after that deletes its own. The table's rows are then its chunks and the finished windows of what is published now.
- **What finishing cost is counted:** the manager's `info/1` reports `finished`, the asks its readers finished and the reductions they took, which spec/07 §11 measures.

The table is therefore `:public`: readers write only their finished asks, under keys no chunk or index uses, and the manager stays the only writer of chunks and the index.

```test:live-data-finished-rule
readers asking one window at once finish it once, each answered the same delivery, and a one-off ask is finished in its asker's own process; an entry is deleted once its manager supersedes a chunk it read
```

### 2.4 The host's memory budget {#live-data-budget}

**A host bounds what its managers hold together** (dco-tek/macaw/macaw#108 "Memory"), with the supervisor's `memory:` option: the bytes every manager's chunks may hold, a positive integer, none by default. Memory is counted as the BEAM sees it, since a chunk's binaries are freed only once every process referencing them has dropped them and been collected.

- **Each manager puts its chunks' bytes** (macaw_data's `Source.Manager.info/1`) in the managers' supervisor's budget table after each publication (macaw_data's `Macaw.Data.Manager.Budget`). While the host's total fits the budget nothing is evicted.
- **Over the budget, each manager has a share,** the budget in proportion to what it holds, and every manager over its share evicts down to it (`Source.Manager.evict/2`): the chunks no reader covers, the oldest and cheapest to read again first; **the open chunk and every covered chunk never.** The manager that finds the host over tells every other manager, so an idle manager's uncovered chunks go too. An eviction is published as any change: the evicted chunks leave the index and their rows the table, and the finished windows that read them go with them (§2.3). A window evicted and asked again is `loading`, and is read again when a reader subscribes it.
- **A collection after the drop:** the manager collects its own heap once the work that evicted has returned (a message to itself, since that work's frames still reference the value it evicted from), so the dropped binaries are freed now rather than at its next collection. Its heap holds the chunks' structure, never their bytes, so the collection is short.
- **Reported:** a manager's `info/2` gives its budget and share (`memory`), its evictions and its reads of evicted slots again (`manager.evicted`, `manager.reread`). `Macaw.Data.Manager.memory/1` of the managers' supervisor, read in the caller's process, gives the host's budget, each manager's bytes, the BEAM's binary memory, and the ten processes holding the most binary memory (`Budget.holders/1`, as `recon`'s `bin_leak/1` finds them), so a reader that keeps evicted chunks alive is named.
- **A manager that ends leaves the budget:** its row is deleted when it stops, or by its table's heir when it crashes.

```test:live-data-budget-rule
under the host's budget a manager evicts only uncovered chunks, never a covered or open one; a holder of evicted chunks is named, and once it ends none holds them; a manager that ends leaves the budget; a budget that is no positive integer is the supervisor's fault; a manager's share is the whole budget while the host fits it, and in proportion to what it holds once over
```

### 2.5 Reading through a visitor's overlay {#live-data-overlay}

**A reader of a source its visitor has changed reads the source's rows with that visitor's overlay applied** ([macaw 13 §3.4](https://github.com/dcoai/macaw/blob/main/spec/13-writes.md#writes-overlay-read), [01 §5.4](01-processes.md#live-proc-submit), #94), packed and columnar, so a table and a chart of the source see the visitor's rows alike. The manager and its table are every reader's; the overlay is the visitor's alone and never reaches them.

- **The read turn reads it through the overlay** (`Macaw.Live.Manager.Reader.read/4`): the overlay its surface's state holds of the reader's source, with the policy's `filters:` and the slot's description; a source the visitor hasn't changed, or whose overlay is empty, is read by `read/3` as it always is.
- **Asked for as many more rows as the visitor removed,** so a budget the window is cut to still holds as many once they are retracted. That window is finished once for every reader asking it (§2.3); the overlay is applied over it in the reader's own process.
- **Packed, with no term per row:** macaw's `Macaw.Overlay.read/4` retracts each removed row by its identity's bytes in the column's buffers and cuts it out by slices, copying no chunk, and appends each added row the request's params select as a chunk of its own. The overlaid delivery is then finished again for the request by a description honoring nothing but its params, so the window, the order and the budget apply to the visitor's rows and the source's alike, as `fetch/2` finishes it ([macaw 06 §3.5](https://github.com/dcoai/macaw/blob/main/spec/06-pages.md#pages-surface-fetch)). With no socket, `fetch/2` applies the overlay itself.
- **The read carries its overlay** (`Macaw.Live.Manager.Read`'s `overlay`), so what draws the cell resolves the same rows (`resolve/1`, §2.2), and a moved overlay is a moved read: change detection and the render memo compare it as they compare a signature.
- **A moved overlay re-reads its source's readers.** A visitor's change moves no request and no subscription, so the pulse it marks names the source's readers among the cells `affected/2` fetches and reads them again (§3).
- **Its faults draw the reader `invalid`:** a table whose columns aren't the overlay's, a delivery that didn't pack, or a finish that refuses it is the read's `{:invalid, faults}`.

```test:live-data-overlay-rule
a managed reader of a source its visitor changed reads its window through the overlay, the removed rows retracted and the added appended, ordered and cut to the budget with the source's, the window asked as many more rows as were removed; the read carries the overlay, so what draws its cell resolves the same rows; an unchanged source is read as it always is
```

```test:live-data-overlay-cost
reading a 100,000-row managed window through an overlay costs over the plain read under a twentieth of decoding its identity column and under half a reduction a row; every chunk the read holds is the manager's or the overlay's
```

## 3. Pulses {#live-data-pulses}



**A change reaches the cells in ranked pulses** ([macaw 03 §6](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-dag)): a change marks its readers, a pulse comes after a debounce, each node runs at most once per pulse in rank order, and an unchanged result stops propagating. `Macaw.Live.Pulse` is the page's pulse as a value: the marks waiting, when the pulse is due, and its stages.

**What marks a pulse,** and when it is due:

| Mark | Due |
|---|---|
| a visitor's or the host's event that changed state ([01 §5](01-processes.md#live-proc-events)) | at once |
| a mirror's change from another process ([04 §1](04-cross-process.md#live-edges-protocol)) | at once, as the event it carries |
| a push, a notification, a turn's answer, a pool's delivery, a sliding window's tick | `debounce:` milliseconds after the first such mark, `0` at once |
| a derived source's output its manager published (§3.1) | at once: its owner debounced the pulse that made it |

A pulse takes every mark waiting when it runs, whatever made it due, so marks within a debounce, from any number of sources, are one pulse.

**The stages, in rank order,** each node at most once:
1. **State** (rank 0): the changed names of every surface, from events and mirrors. `Macaw.State.affected/2` names the readers to ask and the cells whose bound settings changed.
2. **Requests:** each reader whose request moved is asked of its monitor (`ask/2`), and each source with something due is ticked in a turn (§2.1).
3. **Deliveries:** when a turn or a pool answers, each reader's delivery is compared with the one its cell holds. **A delivery equal to the held one marks nothing** (the table's identity, else `===`, [macaw_data 02 §8.2](https://github.com/dcoai/macaw_data/blob/main/spec/02-derived.md#derived-engine-pulse)).
4. **Derived sources** run once per host in their own process (§3.1), shown each changed input and running their due pulse in its turns; their outputs reach the page as stage 3 delivers any source's. **An unchanged answer marks no reader**, and a failing source keeps its last good output ([macaw_data 02 §8.3](https://github.com/dcoai/macaw_data/blob/main/spec/02-derived.md#derived-engine-faults)).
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

### 3.1 Derived sources are managed sources {#live-data-derived}

**A surface's derived sources run once per host, not once per page** (dco-tek/macaw/macaw#108, macaw_live#78). The engine a mount's `derived:` names (`Macaw.Data.Derived.Engine`) runs in a process of the host's, `Macaw.Live.Derived`, for every page that mounts a surface with the same derived sources over the same inputs, and its outputs are sources with managers of their own:

- **Keyed by what it computes:** the digest of the engine's definitions (its derived sources, the sources they may read, its host functions, debounce and bounds; never what it holds or compiled) and the key of each input's source manager (§2), so a viewer-dependent input makes the engine its viewer's, as that input's manager is. Started under `<live>.Owners` by the first page that finds none, registered in the supervisor's `Registry` with its table, and lingering 5,000 ms after its last page leaves, then unsubscribing its inputs; a page joins it at mount, is watched by it, and joins the one restarted should it end.
- **Its inputs are managed sources:** each source the engine reads is subscribed whole to that source's manager as a reader of the process's, and read from the manager's table (`Manager.Reader.read/3`), so an input read by pages and by the engine is one holding and one finish (§2.3). The process holds the engine, which keeps its inputs' last deliveries as its own state; it is the one long holder of them beside their managers.
- **Its pulse is debounced and run in turns:** a manager's message that an input changed arms a step the engine's `debounce` later, so changes within it are one pulse; the step reads the changed inputs, shows them to the engine (`push/4`) and runs the pulse they made due (`run/2`), once with all of them, in a turn under `<live>.Tasks` bounded by `timeout:` (§2.1). A pulse due later is armed for when it is due.
- **Its outputs are sources:** each output's last good delivery and status is put in the process's table, and each output the surface binds is, in the surface's `sources:`, a `Macaw.Live.Derived.Source` naming the process's key and the output's path, so its entry's digest, and its manager, are the same for every page and every answer. Its manager reads it as any source (`fetch/2` answers the output, the derived source's own fault while it is down, or `loading` before its first), is never polled, and is told on its name's topic (§7) when it moved. **An output whose delivery and status are as they were is announced to no manager**, so it marks no reader.
- **On the page** a derived source's output is a reader of its manager like any other (§2), its read a read of the manager's table (§2.2), drawn `stale` while the derived source is down with a last good output, as `fetch/2` draws it. A manager's message about it is read at once (§3), since the process debounced the pulse that made it. Before the socket connects, no derived process runs: the outputs are the `Macaw.Data.Derived.Output`s the env made, with no output yet, read as before; the connected mount reads them from the process.

```test:live-data-derived-rule
a derived source's output is computed once for every page reading it, by one process over its inputs' managers, and read through one manager of its own; no page process holds a chunk of an input's or an output's table; the derived process lingers after its last page leaves, then ends and leaves its inputs; a key names the engine's definitions and its inputs' managers, never what the engine holds
```

## 4. Push sources {#live-data-push}

**A pushing source is the source's changelog** ([macaw_data 01 §4](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-push)), and its manager is the one holding it:
- **Subscribing** is the manager's, in its describe turn: the manager is the subscriber, so the pushes arrive in its mailbox, never a page's.
- **Draining is coalesced:** the pushes in its mailbox are buffered (`receive/2`) and drained once (`drain/2`) at the end of the burst, whatever their number, and published once; each reader whose window a change concerns is told, its page reading it in its next pulse, so the pushes of three sources within the debounce are one pulse (§3).
- **A read's answer hands off by its position** ([macaw_data 01 §6.4.4](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-managers-reads)): a pushing source given the subscription states its snapshot's position, the increments after it applied after it.
- **A gap or a resolution change** holds the increments behind it until a snapshot is handed in, and **the manager value closes it** ([macaw_data 01 §6.4.4](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-managers-reads), macaw_data#413): while its holding asks one, `take_reads/1` plans one read marked `snapshot: true` and no other, which the process runs as any read, in a turn under the subscription, and `answer/4`'s next drain hands in as the holding's snapshot. So a gap costs one fetch; the readers keep what they hold meanwhile.
- **Finishing per reader** means two cells reading one pushing source at two budgets each get their own delivery, from one holding and one subscription.

```test:live-data-push-rule
fifty pushes between two pulses drain once in their manager and each reader of the source receives one delivery finished for it; a sliding window moves with the page's now; a gap is closed by exactly one snapshot fetch, the pushes after it applied; a push after the last reader leaves changes no page
```

## 5. Sharing within a page {#live-data-pool-page}

**Sources are named and shared by the page** ([macaw_data 01 §6.2](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-running-pages)). Readers of one source, in any cell of any surface the page has mounted, whose requests ask the same params and `as_of` with the same viewer, subscribe to **one manager**: one subscription, one holding, one read of the union of their windows, each reader finishing its own window to its own budget and reducer. A budget or an order that moves reads nothing.

```test:live-data-pool-page-rule
two surfaces' cells reading one source with different budgets subscribe to one manager, which reads it once, each reduced to its own; a reader whose request moves in what it finishes keeps its manager, one whose params move leaves it, and a manager left with no reader is unsubscribed after its linger
```

## 6. Sharing across pages {#live-data-pool-pages}

**A manager is the host's, not a page's:** every page reading a source with the same entry, params, `as_of` and viewer subscribes to the same manager, so overlapping windows are one demand and one read across pages ([macaw_data 01 §6.2](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-running-pages)).

- **A source that declares itself `viewer_independent` has one manager for every viewer,** which reads it with the anonymous viewer (`Manager.new/3` takes none); a source that doesn't is never shared across viewers: each viewer has a manager of its own, keyed by the viewer's digest and reading with that viewer.
- **A sliding window shares its manager across pages at different nows:** a manager's key holds no window, and each page subscribes its window resolved at its own now.
- **A surface whose state is `:shared`, watched by many viewers,** costs one read per change for each source it reads viewer-independently, as a visualize board did for every viewer.

```test:live-data-pool-pages-rule
two pages reading one viewer-independent source subscribe to one manager, which reads it once with the anonymous viewer, each page reducing its own window to its own budget; a viewer-dependent source has a manager per viewer; sliding windows at different nows share one manager; a crashed manager is subscribed again; it lingers after the last reader leaves and then unsubscribes
```

## 7. Change notification {#live-data-notify}

**"This part of this source's data changed; re-read it"** ([macaw_data 01 §5](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-change)). A writer (an editing component after a commit, a host after an import) announces a change to a source **by the name the host maps it under**, saying what changed, and every manager of that name reads again what the notice names:

```elixir
:ok = Macaw.Live.notify(MyApp.Macaw, "services")
:ok = Macaw.Live.notify(MyApp.Macaw, "readings", {:range, from, to})
:ok = Macaw.Live.notify(MyApp.Macaw, "services", {:identities, [42]})
```

This is macaw_data 01 §5.2's delivery, which it leaves to the runtime: a notice reaches every manager of its source's name on the host, and every reader through them.

- **Addressed per host, by source name** (macaw#108's second question): the name in a host's `sources:` map, which is the only name a writer and a page share. Each manager subscribes, when it starts, to the topic of its source's name; pages subscribe to none.
- **What it names** is a change notice's `what` (macaw_data's `Macaw.Data.Source.Change`): `{:range, from, to}`, the window field's values from `from` up to but not including `to`, either `nil` for open; `{:identities, ids}`, the rows of those identities wherever they lie; or `:all`, everything held, the default (`Macaw.Live.notify/2`). A `what` of no notice's shape is `Change.new/2`'s fault, `{[:what], ...}`, and nothing is sent.
- **What a notification does:** each manager applies it as macaw_data's `Source.Manager.notify/2`, exactly the slots it names due a read (a range's slots, the chunks holding an identity, every held slot for `:all`), and reads them once; the readers whose windows the answer changes are told (§2), so a notice of one range re-reads that range, not the source. A pushing source needs no notification, and one is harmless.
- **Notifications coalesce:** a burst in the manager's mailbox is one read of what the burst names, and the readers told are read in their pages' next pulse. A notice that arrives after a read of its slots has begun is read again once that read lands, since the read may predate the write it announces.

**`Macaw.Live.Notify` is the transport,** a behavior over an argument ([macaw 00 goal 3](https://github.com/dcoai/macaw/blob/main/spec/00-overview.md#overview-goals)):

```elixir
@callback subscribe(arg, topic :: String.t()) :: :ok | {:error, term()}
@callback unsubscribe(arg, topic :: String.t()) :: :ok
@callback broadcast(arg, topic :: String.t(), message :: term()) :: :ok | {:error, term()}
```

- **`Macaw.Live.Notify.Local`**, the default, reaches this node only, through a `Registry` of duplicate keys the supervisor starts (`<live>.Topics`).
- **`Macaw.Live.Notify.PubSub`** takes a `Phoenix.PubSub` name and reaches every node the host's PubSub does.
- **Topics** are prefixed by the supervisor's name, so two hosts sharing a PubSub never hear each other: `"macaw:<live>:source:<name>"`, `"macaw:<live>:shared:<digest>"`.
- **A broadcast that answers an error** is `Macaw.Live.notify/3`'s `{[:notify], {:broadcast, reason}}` and changes nothing else.
- **The message** on a source's topic is `{:macaw_data, :changed, name, what}`, the notice macaw_data's managers take (macaw_data 01 §6.4.6).

```test:live-data-notify-rule
a notification by source name reaches every manager of that name, which reads it again once for a burst and tells every page reading it; a manager with no reader left is no reader of it; Local reaches this node and PubSub a second node; two supervisors sharing a PubSub never hear each other's topics
```

```test:live-data-notify-route-rule
a notice naming a range reaches every manager of the source's name and reads that range alone, once for a burst; a notice of no change notice's shape is its fault
```

### 7.1 Change detectors {#live-data-detect}

**A source with no change events of its own is watched by a detector** (dco-tek/macaw/macaw#108, [macaw_data 01 §4.5](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-detectors)): a value of macaw_data's `Macaw.Data.Source.Detector` behavior that polls something cheap (a watermark per slot, a file's mtime and size) and answers change notices for what moved, so its manager reads what changed instead of polling its open chunk every tick.

- **The host names them,** by source name, with the supervisor's `detectors:` option: `%{"readings" => {module, opts}}`, or `{module, opts, every: ms}`. `opts` are the detector's own; the manager adds `name:` (the source's name) when it is absent, and an `axis: :holding` is replaced by the holding's slots, which macaw_data's `Detector.Watermark` needs. A module that doesn't export the behavior's `init/3`, `detect/2` and `sees/1` is the supervisor's fault, `{[:detectors, name], {:type, Macaw.Data.Source.Detector}}`, and a `detectors:` that is no map `{[:detectors], {:type, :map}}`.
- **Made beside the manager** once its source is described: `Detector.new/4` with the source and its context from the host's `sources:`, held in the manager's state. One the behavior refuses is among the manager's errors, and the source is polled as without one.
- **Run in the manager's turns** (§2.1), every `every:` (the manager's `tick:` by default) while a reader reads it: `detect/2` over the manager's held slots, in a process of its own bounded by `timeout:`, so a slow watermark query holds neither the manager nor a reader. Its notices are applied as §7's are, one read of what they name; its state is kept for the next run. A fault (`{:error, reason, state}`) keeps the state it answers and is among the manager's errors as `{:detect, reason}`; a crash or a timeout keeps the state it had. It runs again at the next `every:`.
- **A source a detector watches is never polled:** the detector replaces the poll of its open chunk (§2), so a settled source reads nothing until its detector sees a change. A source's declared `sees` says how far a detector's refresh is trusted (macaw_data 01 §2.1).
- **A watcher where the source or the OS has one** (a database's change capture, inotify) is a push source (§4): it needs no detector.

```test:live-data-detect-rule
a source a detector watches is never polled: the detector runs every every: over the held slots in a turn, and its range notice reads that range alone; its fault is the manager's error and it runs again; a detector the supervisor can't use is refused by name, and the detectors option must be a map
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

- **The last read stays** in a pure cell's `deliveries` and a contained cell's value while a reader is `loading`, `down` or `stale`, so a component draws its last data with its notice; a read kept from before draws as it did while its source is `:live` and its window is not held now (§2.2).
- **A change of drawn state alone is a change** of the cell's render assigns: it is proved and sent, and nothing else is.
- **`crashed`** is the cell's own, from its process or its proof ([01 §3.3](01-processes.md#live-proc-proof), [02 §5](02-contained-cells.md#live-cells-restart)), and outranks every other.

```test:live-data-drawn-rule
for generated statuses and deliveries, a live cell's drawn state equals fetch/2's for the same answers; a source going down keeps the last delivery and draws down, recovering to live; a reader past stale_after draws stale; a down derived source draws its readers stale; a drawn-state change alone sends only that cell
```

## 9. The first renders and the liveness bound {#live-data-first}

macaw#108's third question, settled:
- **Before the socket connects**, the page fetches once with `Macaw.Surface.fetch/2` through the host's source managers: macaw_live passes it `manager: {Macaw.Live.Reader, reader}` ([macaw 06 §3.5](https://github.com/dcoai/macaw/blob/main/spec/06-pages.md#pages-surface-fetch), macaw#443), every reader's manager subscribed first so the reads wait for the slowest, not their sum. Each window held is read at once; one not held waits, in the request, up to `timeout:` (5,000 ms) for its manager to say it is held, and is drawn `loading` after it. The HTTP request never waits longer than that for data.
- **Connected**, the page subscribes its readers, the wait's bound armed first, and waits up to `first_wait:` (1,000 ms) for their managers' answers and the reads they start. What answered is rendered; what didn't is drawn `loading` and rendered when it answers. A read is still bounded by `timeout:` (§2.1).
- **The managers the socketless render read linger** (§2), so the connected mount after it reads them warm: a source the socketless render waited for is drawn live at once, fetched once for both renders.
- **So the loading state appears** after `timeout:` on a page with no socket, and after `first_wait:` on a connected one whose managers aren't warm, and never before.
- **`Macaw.Live.Reader`** is macaw's reader over the managers for a host's own calls too: `manager: Macaw.Live.Reader.new(live, sources, independent: names)` in `Macaw.Page.check/3`'s or `Macaw.Surface.legal/2`'s env reads a field's distinct values (`distinct/4`) from the source's manager, whole, once per `{source, field}`, never calling the manager.

```test:live-data-first-rule
a source answering after 200 ms is drawn live socketless, read through its manager, and the connected mount after it reads that manager warm, fetching nothing; one answering after 3 s is live socketless and, its manager lingered out, loading connected until it answers; one that hangs is loading after timeout socketless and after first_wait connected, its read killed at timeout, on the manual clock
```

## 10. Budgets at the measured size {#live-data-budgets}

**A slot's budget is evaluated at the cell's size in the mode** ([macaw_component 02 §5](https://github.com/dcoai/macaw_component/blob/main/spec/02-rendering.md#components-rendering)): the declared size until the first measurement, the measured container after it.
- **A measured size arrives** from the client ([05 §7](05-client.md#live-client-wire)). The page recomputes the cell's readers at it (`readers/2` with the cell's size), and each reader whose budget moved is read again from what its manager holds: **a budget never reads its source**, whether the source honors `:budget` or not, since a manager holds a reader's window whole.
- **A bound setting a budget reads** moves it the same way: `affected/2` lists the slots of a cell whose settings changed ([macaw 03 §1.5](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-value)).
- **The ceiling clamps every budget,** a clamped one `reduced_by: :runtime`; a component is never handed nothing because it asked for too much. A window larger than its reader's budget is reduced by the runtime, so its delivery says `reduced_by: :runtime` and its cell draws `capped`, as `fetch/2` draws a reduction.
- **A moved budget recomputes the contained cell's heap limit** ([02 §6](02-contained-cells.md#live-cells-heap)).

```test:live-data-budgets-rule
a cell measured wider asks a larger budget, read from the window its manager holds whole whether its source honors budgets or not, fetching nothing; a narrower one reduces without fetching; every budget stays within the ceiling; a moved budget raises the contained cell's heap limit at once
```

## Decisions made in this file {#live-data-decisions}

- **A source's data is its manager's, one per source per host** (macaw#108). Pooling by request (a monitor per source on each page, a cross-page pool per request) held the rows two windows share twice and read a polled source whole each poll; a manager holds each chunk once, for every reader on the host, and reads only what its readers' windows lack.
- **Managers are per node, registered in the supervisor's own `Registry`** with their tables, never through `owners:`: a table is readable on its node only, and a reader finds it without calling the manager.
- **A reader never calls its manager.** A manager is a writer; its readers read its ETS table in their own processes (or turns), so a slow drain holds no reader, and the table's heir keeps it past the manager's end, so no reader ever reads a deleted table.
- **Finishing runs in the page's read turns, not the page.** A reader's window reduced to its budget grows with the rows; a turn keeps it off the page's process as the monitor's tick was (D-283).
- **An identical ask is finished once, by its first asker, not by a pool of workers** (macaw_live#76). Every reader that finishes already runs in a short-lived process of its own (a read turn, a proof, a contained cell), so the first to ask is the worker: no process is started or copied to, a one-off ask costs one `insert_new`, and the result is kept in the manager's table by its inputs' versions, where the proof finds the read turn's window instead of finishing it again. A dedicated pool would add a copy of every result to every asker and a process to every ask.
- **A manager's key holds what every read asks, `params` and `as_of`, and the viewer; never the window, order or budget**, which each reader finishes. A budget therefore never reads its source again, and a budget-honoring source is read whole for its window: the cost of one holding for every reader.
- **A manager reads the clock for its reads' `now`.** It serves every page of the host at once, so no one page's now is its; each page still reads the clock once per pulse for its own requests and contexts ([01 §7](01-processes.md#live-proc-time)).
- **A cell whose slots move renders once, when they answer.** It never shows its new settings over its old rows. A cell whose slots don't move renders at once.
- **Change notification is addressed by the host's source name** (macaw#108): it is the only name a writer and a page share; per-page addressing would make a writer know which pages read it.
- **Derived sources run once per host, their outputs managed sources** (macaw_live#78): a page's own engine computed the same outputs once a page and held the inputs and outputs in the page's process. A derived process per definition and inputs computes them once for every page, and its outputs, read through managers keyed by a stable entry, are held, finished and drawn as any source's. It runs its pulse in its own turns rather than the managers', since its state is the engine, not chunks.
- **A host's memory budget is shared among its managers in proportion to what each holds** (macaw_live#79): no manager is starved for being first, eviction stays each manager's (its value decides what is uncovered and cheap to read again), and no coordinating process is needed; the budget table is a public ETS table the managers write their own rows of.
- **A notice says what changed, and a manager reads only that** (macaw_live#77): a range, identities or everything, as macaw_data's notice carries them, so a write to one hour of a year-long series re-reads that hour.
- **Detectors are named by the host on the supervisor, not by the source** (macaw_live#77): what to watch and how often is the host's knowledge of its backend (a cheap watermark query, a directory), and a detector polls on the host's interval. It runs in the manager's turns rather than a process of its own, since its state is the manager's to keep and a turn already bounds and isolates a poll; a process per detector would add a mailbox and a monitor and buy nothing.
- **A manager lingers 5,000 ms** after its last reader leaves, so live navigation between pages reading it, and a socketless render's connected mount, keep one holding.
- **The liveness bound and the loading state** (macaw#108): `timeout:` (5,000 ms) bounds every read and turn; a socketless render draws `loading` after it, a connected one after `first_wait:` (1,000 ms).
- **The manager process bridges nothing macaw_data's manager owns** (macaw_live#134): a source's cap and its own reduction are its value's index's, per slot range ([macaw_data 01 §6.4.3](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-managers-holding)), and a gap's snapshot is its value's read ([§6.4.4](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-managers-reads)). The process's own copies (a cap per holding, a snapshot fetched beside the value's reads) were coarser than the slots and fetched a gap twice.
