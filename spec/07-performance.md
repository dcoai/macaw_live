# 07 — Performance {#live-performance}

**Each requirement is a pinned acceptance bound in reductions, with milliseconds beside it** (macaw#335, carried from visualize spec/12 §6 and D-202). A test asserts the reductions and the bytes; milliseconds are reported by the benchmark harness (§8) and never asserted ([macaw 00 §4.4](https://github.com/dcoai/macaw/blob/main/spec/00-overview.md#core-tests-state) rule 1).

| Module | What it is | From visualize |
|---|---|---|
| `Macaw.Live.Bench` | the benchmark harness and `mix macaw_live.bench` (§8) | `Visualize.Benchmark` |
| `Macaw.Live.Test.Grid` (`test/support`) | the reference contained component: 2,500 keyed items on a 50 × 50 grid, drawn as keyed segments (§1) | new (the Minesweeper board of visualize#808, D-202) |
| `Macaw.Live.Test.Canvas` (`test/support`) | the reference streaming component: the grid's 2,500 items as 24-byte binary records in ten segments of 250, handed over through `segments/1` (§9) | new (macaw_live#20) |
| `Macaw.Live.Test.Counting` (`test/support`) | a pure and a contained test component that count their renders and transitions (§2) | new |

## 0. How cost is counted {#live-perf-counting}

- **Server work** is the reductions every process the change touches spends on it, summed: the page, the contained cell, any proof process, any turn and any source manager, each read with `Process.info(pid, :reductions)` before and after (a spawned process from its start). Reductions see neither native code nor time waiting, so a bound is a bound on work, set from measured counts with headroom and asserted as a bound, never an exact count.
- **The milliseconds beside each bound** are what the reductions took when measured: visualize measured a 2,500-cell move at 3.6 to 4.2 M reductions for 70 to 90 ms of work (D-206), so 100 ms is taken as 5 M reductions, 25 ms as 1.25 M.
- **Wire bytes** are the LiveView diff of the change, JSON-encoded as the socket carries it, and the binary stream's frames of the change, each as the socket's serializer writes it ([05 §9.2](05-client.md#live-client-stream-frame)), counted together, **uncompressed**: socket compression is a host's option and counts for nothing here (D-202).
- **Flat size** (`:erts_debug.flat_size/1`) counts the words a send copies; a binary of more than 64 bytes counts its reference, not its bytes.
- **A count is of the events the test drives, never of scheduling** (#93). Where one move sends several processes messages at once (one tick of the clock firing a manager's poll and every page's sliding window), the order they are taken in is the scheduler's, and work that depends on that order varies with load. The measurement holds the order still (the processes that must wait suspended until the others have answered), so a bound states the work of that order, and an operation count is asserted exactly. A bound that only holds by its headroom over the order is a bound over scheduling.

## 1. An interactive move {#live-perf-move}

**A 2,500-item interactive component redraws one move in at most 100 ms on the server and at most 200 KB of changed dynamics on the wire** (visualize D-202). The reference is `Macaw.Live.Test.Grid`, a contained component of 2,500 keyed items over a 2,500-row source, on a surface with nine other cells, connected, its value settled. Two moves are measured:
- **a data move:** a push increment changing 3 of the 2,500 rows, from its arrival at the page to the component's diff;
- **an interaction move:** a visitor's `"mw-event"` writing `selection`, which the grid reads through a bound parameter and redraws 2 items, from the event's arrival to the diff.

| Bound | Each move |
|---|---|
| server work, every process summed | **≤ 5,000,000 reductions (≈ 100 ms)** |
| of which the runtime's own (all but the component's transitions and render) | **≤ 250,000 reductions (≈ 5 ms)** |
| changed dynamics on the wire | **≤ 200 KB**, and **≤ 8 KB** for the reference grid's 2–3 items |
| a 480-item grid (visualize's Expert board), server work | **≤ 1,250,000 reductions (≈ 25 ms)** |

```test:live-perf-move-rule
on the reference grid, a data move and an interaction move each cost at most 5,000,000 reductions across the page, the cell and any proof or turn, at most 250,000 of them the runtime's own, and send at most 8 KB of diff; the 480-item grid costs at most 1,250,000; a regression that resends the drawing or walks every item fails by name
```

## 2. Only affected cells re-render {#live-perf-affected}

**An event re-renders exactly the cells it affects** ([01 §5](01-processes.md#live-proc-events)). On a surface of 40 counting cells, an event changing a state bound into one cell's settings renders that cell once, in its proof, whose markup its component places ([01 §3.3](01-processes.md#live-proc-proof)), transitions no contained cell it doesn't bind, and the diff holds one component.

```test:live-perf-affected-rule
on a 40-cell surface an event bound into one cell renders it once, in its proof, and no other, and the diff holds one component; an event bound into a fetched slot renders that cell once, after its fetch answers
```

## 3. An unchanged component sends nothing {#live-perf-unchanged}

**A pulse that leaves a cell's inputs equal sends nothing for it, and costs it nothing:** a re-delivered equal table applies no transition ([02 §2](02-contained-cells.md#live-cells-transitions)); a contained value that comes back equal crosses no value (`:unchanged`, [02 §3](02-contained-cells.md#live-cells-batches)); proved assigns equal to the component's update nothing, so its component is absent from the diff ([01 §3.2](01-processes.md#live-proc-cells)).

```test:live-perf-unchanged-rule
a pulse re-delivering equal tables to every cell of a surface produces an empty diff, no batch to a contained cell and no proof; a contained value answering unchanged copies no value; a tick with nothing due ticks no monitor
```

## 4. Keyed segments are honored {#live-perf-keyed}

**An unchanged part is neither rewritten nor resent** (visualize D-203–D-205). A component that renders its drawing as a keyed comprehension, each item under a key from what it draws, gets from the runtime: its render called with change tracking ([01 §3.2](01-processes.md#live-proc-cells)), so a part it keeps as its own key of its value is evaluated only when that part changed; and LiveView's keyed diff, so a move sends only the entries that changed.

```test:live-perf-keyed-rule
on the reference grid a move changing 3 items sends exactly 3 comprehension entries; an item inserted before others leaves every later key unsent; a part of the value the move did not change is not evaluated in the render
```

## 5. The process boundary {#live-perf-boundary}

**A delivery crosses into a cell by reference, not by its rows.** A delivery's table is packed columns, binaries shared by reference, so sending it to a cell copies its structure and its chunks' references, never its bytes:

| Crossing | Bound |
|---|---|
| a 50,000-row, two-column table delivery, page to cell | **≤ 4,000 words** of flat size, and within 10% of a 500-row one's plus its extra chunks' references |
| a read turn's answer, its readers' reads, into the page | independent of the rows beyond each read's chunk signature, never a chunk binary ([03 §2.2](03-live-data.md#live-data-hold)) |
| the reference grid's value, cell to page, per change | **≤ 100,000 words** of flat size, independent of the bytes its segments hold |
| one source's window read by N readers of a page ([03 §5](03-live-data.md#live-data-pool-page)) | **no chunk binary** referenced by the page or any cell once its turn is done, the manager's table holding them alone ([03 §2.2](03-live-data.md#live-data-hold)); each cell's words independent of N and growing with the rows by its read's chunk signature alone; the page's growth with the rows at most the host's own source table's chunk references and two read signatures a reader (its last read and its cell's entry), never the bytes |
| a 50,000-item value of the reference grid, cell to page, per change | **≤ 1,350,000 words** and **≤ 6,000 reductions** of the cell's send (measured 1,221,322 and 3,993, about 9.5 ms): over the 2,500-item bound's share, a measurement reported, with no projection added |

A component's value crosses once per change ([02 §4](02-contained-cells.md#live-cells-proof)); one whose crossing passes its share of §1's budget keeps its drawing as binaries, as the reference grid does. `macaw_frame`'s Frame is held to §1 through this runtime by its own gates ([macaw_frame 12](https://github.com/dcoai/macaw_frame/blob/main/spec/12-performance.md)), which is where a projection of the value for render would be proposed if the crossing broke it.

```test:live-perf-boundary-rule
a 50,000-row delivery sent to a cell copies at most 4,000 words and within 10% of a 500-row one's plus chunk references; a turn's copies are independent of the rows; the reference grid's value crosses at most 100,000 words whatever its segments' bytes
```

```test:live-perf-boundary-pool
one source's window read by one and by eight readers of a page leaves no chunk binary referenced by the page or any cell after their turns, the manager's table holding them alone; a cell's words are the same for every reader count and grow with the rows by at most its read's chunk signature; the page grows with the rows by at most the host's own source table's chunk references and two read signatures a reader; a 50,000-item grid value crosses at most 1,350,000 words and 6,000 reductions
```

## 6. Per-event work independent of the cell count {#live-perf-event-cost}

**What the runtime spends on an event, beyond the affected cells' own transitions and renders, does not grow with the cells it doesn't affect.** On surfaces of 10 and of 400 cells, an event affecting one cell costs the runtime (routing, reading, applying, `affected/2`, the pulse, the proof's setup, the update) **at most 60,000 reductions (≈ 1.2 ms)**, and the 400-cell surface at most 1.1 times the 10-cell one. This holds because the template's assigns are stable ([01 §3](01-processes.md#live-proc-render)), cells are updated one by one, and `Macaw.State.affected/2` costs the readers of the changed names (an amendment, [00 §5](00-overview.md#live-overview-amendments)).

```test:live-perf-event-cost-rule
an event affecting one cell costs the runtime at most 60,000 reductions on a 10-cell and a 400-cell surface, the larger at most 1.1 times the smaller; the template's assigns are untouched
```

## 7. The client and the idle page {#live-perf-client}

- **Hover stays on the client:** a session of pointer motion over a page of components sharing a `local` key sends the server nothing ([05 §8](05-client.md#live-client-never)).
- **An idle page costs nothing:** a mounted surface whose sources neither poll, slide nor push, and whose values declare no tick, arms no timer and spends no reductions over ten minutes of the manual clock.
- **A page answers while its data moves:** an event on a page whose 50,000-row source's manager is mid-read is answered without waiting for the read ([03 §2.1](03-live-data.md#live-data-turns)).

```test:live-perf-client-rule
pointer motion sends nothing to the server; an idle surface arms no timer and spends no reductions over ten minutes of the manual clock; an event mid-turn is answered before the turn ends
```

## 8. The harness {#live-perf-harness}

`mix macaw_live.bench` runs `Macaw.Live.Bench` over §1–§7's, §10's, §11's and §12's scenarios: each scenario five times after a settling run, reporting per move the median and range of reductions per process, milliseconds of work, the diff's bytes and the crossings' flat sizes, as visualize's harness reports (spec/12 §6). The pinned bounds live in the tests, each beside the measurement it was set from; a bound changes only with this file.

```test:live-perf-harness-rule
the bench task runs every scenario of this file and reports reductions, milliseconds, bytes and flat sizes for each; every bound of this file is asserted by a test in reductions, bytes or words and none in milliseconds
```

## 9. The binary stream {#live-perf-stream}

**A live update carries a contained value's drawing segments raw** ([05 §9](05-client.md#live-client-stream)): with the page's channel joined, a changed segment's bytes are a binary frame and its markup entry only its key and token. The reference is `Macaw.Live.Test.Canvas`, the reference grid's 2,500 items as 24-byte records in ten segments of 250, on the grid's surface; the move is a data move changing three rows in three segments (18,000 bytes of records), measured as in §1 once in base64 (no channel joined) and once on the stream.

| Bound | The move |
|---|---|
| wire bytes, the diff and the frames together (§0) | **between 70% and 80% of the same move in base64**: about a quarter less, base64's third more removed (measured 18,336 against 24,207, 76%) |
| the base64 encode | **none** on the stream: the page calls no `Base.encode64` on the move, and its carry of the move costs under a tenth of the reductions of the encode the same carry in base64 runs (measured 135 against 3,082 for the move's three segments, the base64 carry 3,122) |
| a dropped frame | **one request recovers it**, re-sending its key alone, as a frame with the channel and as base64 without |
| the first render | **unchanged**: every segment base64 in markup, before the socket connects and in the first drawing after it |

This holds with §1: the move's server work stays within 5,000,000 reductions and its wire bytes within 200 KB, now the diff and the frames together.

```test:live-perf-stream-rule
on the reference canvas a 2,500-item move's diff and frames together are between 70% and 80% of the same move's base64 diff; on the stream the page runs no base64 encode, its carry of the move costing under a tenth of the reductions of the encode the base64 carry runs; a dropped frame is recovered by one request re-sending its key alone; the first render carries every segment as base64
```

## 10. The wire's encoding {#live-perf-wire}

**A host encodes the wire with OTP's `:json`.** LiveView's serializer writes every diff with Phoenix's JSON library, a host setting (`config :phoenix, :json_library, ...`), Jason unless the host names another. Elixir's `JSON`, over OTP's `:json`, has the three functions Phoenix asks of it (`decode!/1`, `encode!/1`, `encode_to_iodata!/1`), so it needs no adapter, and it encodes the same diff, to the same bytes, in well under half of Jason's reductions: a change of every row of the 1,000-row table (the `big_table` fixture over a snapshot of 1,000 rows, every row drawn and sent again) measured 177,838 reductions against Jason's 442,174 for its 382,076 bytes in the harness (§8), once per viewer per diff. Placed whole, as one string, the same table encoded in about a quarter of Jason's reductions (98,183 against 378,438 for a sort's 368,307 bytes); placed keyed (§13) the diff is a string a row, and `:json`'s saving per string is smaller.
- **Recommended to every host:** `config :phoenix, :json_library, JSON`, documented in `Macaw.Live`. macaw_live's test host and its harness run on it.
- **Reported:** `Macaw.Live.info/1`'s `json_library` is the module in use ([01 §6](01-processes.md#live-proc-api)), so a host on Jason sees it.
- **Measured:** the harness's encode scenario reports, for the change of every row, the page's reductions, the diff's bytes and its encode under the configured library and under Jason.

| Bound | The diff of a change of every row |
|---|---|
| its encode under the test host's library | **at most 50% of Jason's reductions** (measured 40%), the decoded diff equal under both |

```test:live-perf-wire-rule
the test host encodes with Elixir's JSON, which info/1 reports; a change of every row of the 1,000-row table sends diffs that decode equal under JSON and Jason, JSON's encode costing at most 50% of Jason's reductions
```

## 11. A source read by many pages {#live-perf-managed}

**A source is read once a change for every page that reads it** (dco-tek/macaw/macaw#108, [03 §2](03-live-data.md#live-data-monitor)). The reference is `Macaw.Live.Test.Series`: a polled time series of 1,000,000 rows, one a second, in ten-minute chunks, viewer-independent; ten pages each mount it in three overlapping sliding windows (the last hour, an hour and a half and two hours), each a surface of its own. One poll is measured: the clock's `tick:`, the poll's answer published before any page moves its sliding windows (the pages suspended meanwhile, §0), every page settled.

| Bound | One poll |
|---|---|
| the source's reads | **at most 2**, its one manager's: the open chunk and later |
| the rows they answer | **at most two chunks' rows** (1,204) |
| managers | **one**, for every page and window |
| windows finished | **one a window a publication** (03 §2.3): exactly 3, against thirty readers' and thirty proofs' sixty; left to the scheduler, a page moving its windows before the poll's answer finishes them at the publication before too, 3 to 12 by load (#93) |

Measured 2026-11-19, against the cross-page pools before it (one pool per request, three requests): reads **3 → 1** a poll, rows read **16,203 → 2 to 4**, the managers' (the pools') reductions **91,447–123,678 → 37,063–41,664**, the pages' **113,488–119,715 → 196,224–210,719**, and the node's whole **6.3–6.6 M → 19.7–30.4 M**. The node's grew: every reader whose window covers the changed open chunk reads its window again in its page's read turn and finishes it to its budget, thirty finishes of up to two hours of rows where the three pools finished once each. Finishing an ask once for every reader asking it is #76's. A page's process memory is unchanged at it (231,192 → 230,856 bytes, 53,192 → 52,705 binary bytes referenced).

With pages holding reads, not deliveries (macaw_live#75, [03 §2.2](03-live-data.md#live-data-hold)), measured 2026-11-19 against the managers before it: the binary bytes a page references **52,726–52,747 → 4,739–4,762**, none of them its managers' chunks (what remains is the host's own sources and the page's markup); a page's process memory **230,856–230,968 → 143,184–230,968 bytes**, its heap otherwise its state, readers and proved markup. The work moves: each proof (and contained cell) reads its window again from the table, so the node's reductions a poll **16.8–29.1 M → 34.6–46.2 M**, the pages' **190,172–198,992 → 172,130–185,095** and the managers' unchanged; a read finished once for every reader asking it (#76) takes that second read away.

With identical asks finished once (macaw_live#76, [03 §2.3](03-live-data.md#live-data-finished)), measured 2026-11-23 against the managers before it: the windows finished a poll **thirty in the read turns and thirty again in the proofs → 3 to 4**, one per window and publication (a fourth when a page moves its sliding windows before the poll's answer is published), costing 1.56–2.05 M reductions; the node's reductions a poll **33.5–48.4 M → 1.87–2.38 M**, under the cross-page pools' 6.3–6.6 M; the pages' 171,203–189,775 and the managers' 35,779–39,295, both as before. The reads (one a poll, 2 to 6 rows) and a page's referenced binaries (4,710–4,769 bytes) are unchanged. What remains of the pages' reductions over the pools' (113,488–119,715) is their thirty reads' messages and proofs, not finishing.

With notices routed by what they name and detectors beside managers (macaw_live#77, [03 §7](03-live-data.md#live-data-notify)), measured 2026-11-23: unchanged, since the scenario is polled and names no detector (node reductions a poll 1.86–2.35 M, the pages' 176,725–186,545, finishes 3–4). A detector would replace the poll: a settled series reads nothing until its detector sees a change.

With the host's memory budget (macaw_live#79, [03 §2.4](03-live-data.md#live-data-budget)), measured 2026-11-23: unchanged, since the scenario sets no budget (node reductions a poll 1.92–2.38 M, the pages' 179,375–188,272, the managers' 36,323–41,215; a page's referenced binaries 4,706–4,727 bytes).

```test:live-perf-managed-rule
a polled 1,000,000-row time series read by 10 pages in 3 overlapping sliding windows costs one manager's reads a poll, its open chunk and later, not a read a window a page
```

With derived sources run once per host (macaw_live#78, [03 §3.1](03-live-data.md#live-data-derived)), measured 2026-11-23: unchanged, since the scenario has no derived source (node reductions a poll 1.87–2.39 M, the pages' 176,529–192,658, the managers' 36,842–41,369, finishes 3–4; a page's referenced binaries 4,731–4,816 bytes).

## 12. A derived source read by many pages {#live-perf-derived}

**A derived source is computed once a change for every page that reads it** (dco-tek/macaw/macaw#108, [03 §3.1](03-live-data.md#live-data-derived)). The reference is the `:derived` fixture with metrics of 500 rows: two derived sources, `both` (a row per services and metrics row) and `total` (a row per `both` row); ten pages each mount it. One change is measured: a row pushed to metrics, every page settled, the derived pulse run.

| Bound | One change |
|---|---|
| derived processes | **one**, for every page |
| the derived sources' runs | **two**, `both` and `total` once each, not once a page |
| the pages' reductions | **at most 150,000** together |

Measured 2026-11-23, against each page running its own engine before it (macaw_live#78): the derived sources' runs a change **20 → 2**; the node's reductions **3.39–3.50 M → 0.99–1.06 M**; the pages' **291,232–319,478 → 96,722–99,254**, the derived process's 3,249–4,535; a page's referenced binary bytes **40,062–40,076 → 3,053–3,067** (it held the engine's inputs and outputs), its process memory 602,512 → 602,800 bytes.

```test:live-perf-derived-rule
a derived source over a 500-row input read by 10 pages runs once a change in one process, its two derived sources once each, the pages' reductions at most 150,000
```

## 13. A keyed table {#live-perf-keyed-table}

**A change sends the rows it changed, never the table** ([01 §3.2](01-processes.md#live-proc-cells)). The built-in table answers a keyed render, placed by key: one changed row of the 1,000-row table (the `big_table` fixture, its rows set to 1,000, one row's time moved) is measured placed keyed and placed whole (the same render flattened to one binary, as a safe value is placed), each from its render (the proof's work) to the page's diff of the component's update and the diff's encode.

| Bound | One changed row of 1,000 |
|---|---|
| bytes sent, keyed | **at most 1 KB**, one row (measured 418), against over 300 KB placed whole (measured 362,298) |
| the page's diff and its encode, keyed | **at most 75% of the whole placement's** (measured 50,857–56,536 and 316, against 4,246 and 92,246) |
| the move, keyed | **no more than the whole placement's** (measured 441,887–447,566 against 490,836): the table's render, about 391,000, is most of either |
| a sort | **no row's markup, at most 16 KB** (measured 10,831): the rows move |

**A row held is not drawn again** ([01 §3.4](01-processes.md#live-proc-memo), macaw#465): the table's proof, handed what the page hands it, against the same proof drawing every row, on the 1,000-row table (`big_table` over 1,000 rows, packed as the managers read them). Rows are versioned by their chunk, and a source manager lays a snapshot, a sorted read among them, in a chunk of its own, so a sort to an order no page drew is a miss as a one-row change is.

| Move (measured 2026-11-23) | Bound |
|---|---|
| a sort back to an order the page drew | **under a quarter** of drawing every row (measured 56,857 with the memo's rows read, against 288,525) |
| a 20-row scroll of a 500-row live range | **under half** (measured 62,562 against 164,101: the 20 rows entering, and every row's key, version and column read) |
| one row changed, every row's version moved | **within a tenth over** drawing every row, with the page's kept rows (measured 299,534 against 288,527); another page of another size proving the change after it takes the first's rows from the memo (measured 62,827) |

Keeping the map costs the page 3,700 to 13,800 reductions a proof (7,000 built from nothing for 1,000 rows), and reading the memo's rows the proof about 7 a row the memo holds under the scope (20,594 for 3,000).

```test:live-perf-held-rows-rule
the 1,000-row table sorted back to an order the page drew is proved for under a quarter of drawing it, and a 20-row scroll of its 500-row live range for under half; a one-row change draws every row, within a tenth over drawing it; another page's proof of a change takes the rows the first drew from the memo; every placement the same bytes
```

```test:live-perf-keyed-table-rule
one changed row of the 1,000-row table placed keyed sends at most 1 KB against over 300 KB placed whole, the page's diff and its encode at most 75% of the whole's, the move no more than the whole's; a sort sends no row and at most 16 KB
```

## Decisions made in this file {#live-perf-decisions}

- **100 ms is taken as 5,000,000 reductions, 25 ms as 1,250,000,** from visualize's measurement (3.6–4.2 M reductions for 70–90 ms, D-206); the runtime's own share of a move is bounded separately at 250,000, so a regression in the runtime can't hide inside a component's budget.
- **Server work is summed over every process a change touches,** since moving work into a cell, a proof or a turn moves its cost, never removes it.
- **The reference grid is the runtime's own test component,** not the Frame: the runtime's requirements are proved without `macaw_frame`, which holds itself to the same budget through this runtime.
- **Crossing costs are bounded in flat words,** a deterministic count, rather than in time.
- **Per-event work is bounded at 60,000 reductions and a 1.1 ratio between 10 and 400 cells,** which needs the core's `affected/2` indexed by state name.
- **The wire's encode is bounded as a ratio to Jason's,** on the same diff, since its size is the component's and the saving is the library's. Its move is a change of every row, since a keyed table's sort sends no row (§13).
- **A keyed table is bounded against its own render placed whole,** on the same move and the same harness, so the bound is the placement's saving, not the table's size.
- **The stream's saving is bounded as a ratio to the same move in base64,** not as bytes, since a segment's size is the component's; the encode it saves is bounded against the encode's own reductions, measured beside the move, since the page's whole work on a move is the component's and the diff's as much as the carry's.
