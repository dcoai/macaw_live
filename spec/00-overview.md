# 00 — Overview {#live-overview}

`macaw_live` is the Macaw family's LiveView runtime (macaw#335). Macaw's spec/00 gives it one row of responsibilities: mounting, page and surface processes, contained cells, persistent regions, static hooks, focus, the announcer, the client bus, the page-shortcut registry and the asset proxy ([macaw 00 §4](https://github.com/dcoai/macaw/blob/main/spec/00-overview.md#overview-packaging)). This spec is those responsibilities, complete.

| Module | What it is | From visualize |
|---|---|---|
| `Macaw.Live` | the host's entry: mounting a surface or a page in a LiveView, the host's calls on a mounted one ([01](01-processes.md#live-proc-mount)) | `Visualize.Components.Board` (its mounting and `forward/2`), otherwise new |
| `Macaw.Live.Supervisor` | the supervisor a host adds to its tree; everything the runtime starts lives under it ([01 §1](01-processes.md#live-proc-supervisor)) | `Visualize.Board.Supervisor` |
| `Macaw.Live.Page` | the runtime's value a page process holds: its surfaces, their states, its readers' subscriptions and last reads, the `Macaw.Data.Derived.Engine` value, mirrors and cells ([01 §4](01-processes.md#live-proc-tree)) | `Visualize.Board.Server` (its loop, not its state) |
| `Macaw.Live.Surface`, `Macaw.Live.CellComponent` | the surface's function component and the per-cell LiveComponent ([01 §3](01-processes.md#live-proc-render)) | `Visualize.Components.Board`, `Visualize.Components.Board.Cell` |
| `Macaw.Live.Proof` | rendering a cell's markup in a process of its own before the page renders it ([01 §3.3](01-processes.md#live-proc-proof)) | `Visualize.Components.Chart` (its drawing process, D-206, D-216) |
| `Macaw.Live.Page.Reads`, `Macaw.Live.Derived` | a page's reads of its readers' windows, run beside the page, and a surface's derived sources run once per host ([03 §2.1](03-live-data.md#live-data-turns), [§3.1](03-live-data.md#live-data-derived)) | `Visualize.Board.Server.Turn` |
| `Macaw.Live.Cell` | the contained cell: a process holding one contained value ([02](02-contained-cells.md)) | `Visualize.Board.Cell` |
| `Macaw.Live.Data`, `Macaw.Live.Pulse` | the page's readers, their subscriptions and its ranked pulses ([03](03-live-data.md)) | `Visualize.Board.Server.Budgets`, `Visualize.Board.Server` |
| `Macaw.Live.Notify` | the notification behavior and its two implementations ([03 §7](03-live-data.md#live-data-notify)) | new |
| `Macaw.Live.Manager.Reader`, `.Read`, `Macaw.Live.Reader` | a reader's window read through a visitor's overlay, a reader's read as a page holds it, and macaw's reader over the managers ([03 §2](03-live-data.md#live-data-monitor), §9); the managers' processes and the runtime's clock are macaw_data's (`Macaw.Data.Manager`, `Macaw.Data.Clock`, [03 §2](03-live-data.md#live-data-monitor), [01 §7](01-processes.md#live-proc-time)) | new |
| `Macaw.Live.Edge`, `Macaw.Live.Shared`, `Macaw.Live.Region`, `Macaw.Live.Visit` | changes carried between processes; the `:shared` owner; persistent regions; the visit's `:session` holder ([04](04-cross-process.md)) | new |
| `Macaw.Live.Client`, `Macaw.Live.Shortcuts`, `Macaw.Live.Hooks` | the server side of the client: announcements, focus, the page-shortcut registry, the generated hooks module ([05](05-client.md)) | `Visualize.Hooks.Announcer`, `Visualize.Hooks` |
| `Macaw.Live.Proxy` and its plug, fetcher and cache | the one same-origin asset proxy ([06 §1](06-assets.md#live-assets-proxy)) | `Visualize.TileProxy`, `Visualize.TileProxy.Plug`, `Visualize.TileProxy.Fetcher`, `Visualize.TileProxy.Fetcher.Httpc` |
| `Macaw.Live.Assets` and its plug and store | generated stylesheets and components' static files, served from `'self'` ([06 §2](06-assets.md#live-assets-stylesheets)) | `Visualize.Sheets`, `Visualize.Sheets.Plug` |
| `Macaw.Live.Bench` | the benchmark harness behind the performance requirements ([07](07-performance.md)) | `Visualize.Benchmark` |

## 1. A runtime around pure values {#live-overview-model}

**Macaw already holds every value a live page needs, and every one is pure:**
- **`Macaw.State`** is a surface's interaction state, changed by `apply/2` ([macaw 03 §1.5](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-value));
- **`Macaw.Surface.fetch/2` and `render/3`** are the fetch and the render ([macaw 06 §3.5–§3.6](https://github.com/dcoai/macaw/blob/main/spec/06-pages.md#pages-surface-fetch));
- **a contained component** is a pure value with four transitions ([macaw_component 02 §7](https://github.com/dcoai/macaw_component/blob/main/spec/02-rendering.md#components-contained));
- **`Macaw.Data.Source.Manager`** is a source's holding, its readers' demand and its reads as a value, and **`Macaw.Data.Derived.Engine`** the derived sources' pulses as a value ([macaw_data 01 §6.4](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-managers), [02 §8](https://github.com/dcoai/macaw_data/blob/main/spec/02-derived.md#derived-engine)).

**`macaw_live` decides only where these run and how changes travel.** It never holds a second copy of what they hold, never decides what an event means, and has no case for any one component. Concretely it owns:
- **placement:** which process holds which value (the page's LiveView, a contained cell, a persistent region, a `:shared` owner, a source manager);
- **transport:** how a change moves between those processes and to the browser (the event wire inbound, LiveView diffs outbound, edges between processes);
- **supervision:** what a crash takes down, and how it is shown and recovered;
- **the client side Macaw specifies but cannot run without a page:** the bus, the announcer, focus, the page-shortcut registry and the hooks module;
- **the routes a page needs from its own origin:** the asset proxy, generated stylesheets and components' static files.

**It is never a second state model.** Every state value lives in a `Macaw.State`, every fetched delivery in a `Macaw.Data.Monitor` or a `Macaw.Data.Source.Push`, every derived output in a `Macaw.Data.Derived.Engine`, every contained value in its cell. A test of `macaw_live` can always compare what a process holds with what the pure functions answer for the same inputs.

```test:live-overview-pure-equivalence
for generated event sequences on a mounted surface, the state the page holds equals Macaw.State.apply/2 folded over the same events, and each contained cell's value equals the component's transitions folded over the same inputs in the same order
```

**It is generic.** No module of `macaw_live` names a component, a component package or a source module. The Frame of `macaw_frame` is one contained component among others; the built-in table is one pure component among others.

```test:live-overview-generic
no module under lib/ names a module of a component or source package; the runtime's suite passes with only the test components of test/support and macaw's built-ins
```

## 2. Complete without a socket {#live-overview-socketless}

**A page is the same server HTML before the socket connects, and `macaw_live` only adds to it** ([macaw 00 goal 4](https://github.com/dcoai/macaw/blob/main/spec/00-overview.md#overview-goals)). The first render of a mounted surface is `Macaw.Surface.render/3`'s `:socketless` markup, byte for byte, with exactly these additions, every one listed:
- LiveView's own bookkeeping: its root container and the `data-phx-*` attributes it writes on it and on each LiveComponent's root;
- one wrapper element around each surface, `<div id="mw-live-<surface>" phx-hook="MacawSurface" data-mw-live>` ([01 §3.1](01-processes.md#live-proc-first-render));
- what the host places itself from this library: the stylesheet links ([06 §2.3](06-assets.md#live-assets-links)) and the shortcuts dialog ([05 §6](05-client.md#live-client-shortcuts)).

A cell whose markup could not be proved (a component that raised) is drawn as its `crashed` notice in both, so the claim holds for it too.

```test:live-overview-same-html
for every fixture surface, the first render of Macaw.Live.mount/3 with the listed additions removed equals Macaw.Surface.render/3 in :socketless at the same now, state and sources, byte for byte; a component that raises draws its crashed notice in both
```

## 3. Layering and dependencies {#live-overview-layering}

```
macaw_base ← macaw_layers                ┐
macaw_base ← macaw_units ← macaw_data    ┼ macaw_component ← macaw ← macaw_live ← macaw_edit
             macaw_units ← macaw_format  ┘
```

- **`macaw_live` depends on `macaw` and Phoenix LiveView**, and through them on `macaw_component`, `macaw_data`, `macaw_layers`, `macaw_units`, `macaw_format` and `macaw_base`. It names directly only what it calls: `macaw_base`, `macaw_layers`, `macaw_data` and `macaw_component` beside `macaw`, never `macaw_units` or `macaw_format`. It uses Plug for its plugs and OTP's `:httpc` for the proxy's default fetcher. It takes no other dependency.
- **What every package shares is macaw_base's** ([macaw 00 §4](https://github.com/dcoai/macaw/blob/main/spec/00-overview.md#overview-packaging), dco-tek/macaw/macaw#478 step 3, #140). A fault is macaw_base's `{path, reason}`, typed, sorted and formatted by `Macaw.Base.Fault`; an optional callback is checked by `Macaw.Base.Callback`; and a digest is `Macaw.Base.Encoding.digest/1`. Base words only the general reasons, so wherever the runtime words a fault that may carry one of macaw_layers' reasons (a `!` twin's message), it passes `Macaw.Layers.Words.words/1` as `words:`; every message reads as it did before the split. None of their old names under macaw_layers (its `Fault`, `Names`, `Vocabulary`, `Version`, `Digest` and `Callback`, and its document's digest and encoding) remains in the runtime.

```test:live-overview-base-names
no file of lib/ or test/ names macaw_layers' Names, Vocabulary, Fault, Version, Digest or Callback, or its document's digest or encode: what every package shares is macaw_base's
```
- **Nothing in the core depends on it.** `macaw` renders, validates, fetches and holds state without a process ([macaw 03 §1](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-sources)). A host that never connects a socket needs only `macaw`.
- **No dependency on an adopter** ([macaw 00 goal 6](https://github.com/dcoai/macaw/blob/main/spec/00-overview.md#overview-goals)): not visualize, metresis, Collpa or `macaw_frame`. The CI dependency check forbids it.
- **It is built as every Macaw library is** ([macaw 00 §4.1](https://github.com/dcoai/macaw/blob/main/spec/00-overview.md#overview-library-rule)): its own spec, surfex as a gate, depdep, and **extla models** for the processes whose correctness depends on message orderings: the contained cell's batch protocol ([02 §3](02-contained-cells.md#live-cells-batches)), the turn's replay ([03 §2.1](03-live-data.md#live-data-turns)) and the edge protocol ([04 §1](04-cross-process.md#live-edges-protocol)). Nothing else is modeled.
- **Errors are values** ([macaw 00 §4.3](https://github.com/dcoai/macaw/blob/main/spec/00-overview.md#core-errors)): every public function that can fail on its input answers `{:ok, _}` or `{:error, faults}`, faults by path; a `!` twin raises for a host at boot. Nothing raises, throws or exits on input a document, a viewer, a source or a request controls. The library uses no `try`, `catch` or `rescue`: a component's or source's raise is isolated by process and read from the process's exit.
- **Tests and state** follow [macaw 00 §4.4](https://github.com/dcoai/macaw/blob/main/spec/00-overview.md#core-tests-state): no global state (every process is started by the host's supervisor and named by it), no sleeps or clocks in tests (the manual clock, [01 §7](01-processes.md#live-proc-time)), costs proved by counting reductions.
- **The JSON edge stays macaw's.** `macaw_live` calls no JSON module: the event wire is read by `Macaw.State`, and every attribute it renders that carries JSON is written by `macaw_component`'s `Client`. `ci/json_edge.exs` runs with an empty allowlist.

```test:live-overview-deps
the dependency check finds no edge from macaw_live to an adopter or to macaw_frame; ci/json_edge.exs passes with an empty allowlist; ci/raises.exs finds no raise outside the bang twins
```

## 4. What this spec settles {#live-overview-settles}

Four Research issues in macaw hold parts of the runtime. This spec settles each part named here, and the decision is recorded in the file that settles it:

| Issue | Settled here | Where |
|---|---|---|
| **#164** (state, scopes) | the `:local` scope's runtime (the bus, provided by the page); the `:shared` owner; where `:page`, `:region` and `:session` values live; cross-process edges of the page DAG | [04](04-cross-process.md), [05 §3](05-client.md#live-client-bus) |
| **#165** (pages, regions, navigation) | the persistent region as a sticky LiveView with its own process; focus across navigation; containers' panes rendered lazily and computed eagerly; how a `navigate` action reaches the host | [01 §8–§9](01-processes.md#live-proc-page), [04 §3](04-cross-process.md#live-edges-regions), [05 §5](05-client.md#live-client-focus) |
| **#167** (the web plans) | the asset proxy; serving generated stylesheets and static assets; providing the client bus and the announcer; the hooks module | [06](06-assets.md), [05](05-client.md) |
| **#108** (running sources on pages) | which library owns each part; how change notification is addressed; the liveness bound and the loading state's timing; fetching off the caller; one `now` per pulse; pooling across pages | [03](03-live-data.md) |

[macaw 14](https://github.com/dcoai/macaw/blob/main/spec/14-open.md#open-deferred)'s deferred row, "edges of the page DAG crossing processes: persistent regions, `:shared` state's owner, cross-page pooling", is settled by [04](04-cross-process.md).

What stays open there: **observation's transport** (the `observes` events a hook would emit and the host's plan, [macaw 10 §5](https://github.com/dcoai/macaw/blob/main/spec/10-web.md#web-observation)), and **recording** (#166). Neither is specified here.

## 5. Amendments this spec needs {#live-overview-amendments}

`macaw_live` calls what exists, and where it needs a function the core does not have yet, the function belongs in the core, so a host without a socket gets the same answers. Each is a proposal in its project; this spec names it and builds on it:

| In | Amendment | Why |
|---|---|---|
| macaw spec/06 §3.5 | **`Macaw.Surface.readers/2`**: each slot's reader as `fetch/2` builds it (its source, request with bound values resolved, order resolved, budget at the cell's size clamped to the ceiling), and `fetch/2` defined over it | the page's monitors ask exactly what `fetch/2` would ([03 §1](03-live-data.md#live-data-readers)) |
| macaw spec/06 §3.5 | **`Macaw.Surface.drawn/2`**: a slot's drawn state from a delivery or a reader's status, the precedence `fetch/2` uses | one rule for drawn states with and without a socket ([03 §8](03-live-data.md#live-data-drawn)) |
| macaw spec/06 §3.6 | **`Macaw.Surface.cells/3`** (each cell's module, kind, classes, instance and assigns, in reading order, a contained cell's value taken from `values:` when given) and **`Macaw.Surface.chrome/2`** (the surface's markup around its cells), and `render/3` defined over them | each cell renders on its own, and the first render equals `render/3` by construction ([01 §3](01-processes.md#live-proc-render)) |
| macaw spec/03 §1.5 | **`Macaw.State.affected/2` indexed by state name**, costing the readers of the changed names, never a walk of every reader | per-event work independent of the cell count ([07 §6](07-performance.md#live-perf-event-cost)) |
| macaw spec/03 §1.5, §2.1 | the scopes past `:surface` (#164), **`Macaw.State.apply/3` with `scopes:`**, and **`Macaw.State.put/2`**, values carried from an owner, judged as `restore/3` judges and answering the changed names | the `:shared` owner and mirrors ([04 §4](04-cross-process.md#live-edges-shared)) |
| macaw spec/03 §1.6 | **`Macaw.State.instance/1`**: the instance a wire payload names, read at the JSON edge | routing an event among several surfaces without a JSON call here ([01 §5](01-processes.md#live-proc-events)) |
| macaw_component 01 §1, 02 §7 | **two optional callbacks of a contained component, `tick_interval/1` and `tick/2`**, with dispatch functions beside `init/3` and the others | a value that changes with time steps itself on ticks the runtime gives it ([02 §2.1](02-contained-cells.md#live-cells-ticks)) |
| macaw_component 01 §1, 02 §7 | **the request transition** `request(value, request) :: {answer, value}` of a contained component, named by macaw_frame 01 §9, and a hook's **`macaw:size`** report with the display's pixel ratio carried in the context | a hook asks its value through `"mw-request"`, and a component measuring an inner element gets that size ([05 §7](05-client.md#live-client-wire)) |
| macaw_component 01 §1, 02 §7 | **an optional callback of a contained component, `segments/1`**, answering its drawing as `{token, [{key, token, iodata}]}`, the raw segments a canvas draws | the runtime carries a value's drawing segments as binary frames on a live update and as base64 only in markup, deciding the carrier itself ([05 §9.1](05-client.md#live-client-stream-seam)) |
| macaw_component 01 §1.8 | **a hook file's default export is the hook object** | the generated hooks module imports each file one way ([05 §2](05-client.md#live-client-hooks)) |
| macaw_component 01 §1.8 | **`Proxy.path/3` writes the route's digest**: `/macaw/proxy/<component>/<route>/<digest>?<values>` | two placements of one component declaring one route name with different templates never collide ([06 §1.2](06-assets.md#live-assets-proxy-routes)) |
| macaw spec/00, /03, /10, /14; macaw_component 02 §7 | each place that says "`macaw_live`'s" links the section here that specifies it; spec/14's deferred row is removed | the deferrals point at the specification |

```test:live-overview-amendments-rule
each amended function is called through its public name, and the runtime's answers agree with the core's: readers/2 with fetch/2's requests, drawn/2 with fetch/2's states, cells/3 and chrome/2 with render/3's markup
```

## 6. Order of work {#live-overview-order}

`macaw_live` is order-of-work step 8.3 ([macaw 00 §5](https://github.com/dcoai/macaw/blob/main/spec/00-overview.md#overview-order)), after the core's surfaces and state. Within it, what adopters need first comes first:

1. **Mounting one surface with pure cells**: the supervisor, `mount/3`, the cell components, proved renders, the event path and the clock ([01](01-processes.md)). The core's amendments of §5 for readers, drawn states, cells and chrome land first.
2. **Contained cells** ([02](02-contained-cells.md)), with the reference grid and the interactive-move requirement ([07 §1](07-performance.md#live-perf-move)). This is the Frame's runtime contract, so it lands before `macaw_frame`'s first contained component is wired end to end.
3. **Live data**: the source managers, turns, pulses, push and change notification ([03](03-live-data.md) §1–§5, §7–§10).
4. **The client**: the live module, the hooks module, the bus, the announcer, focus and the event wire ([05](05-client.md)).
5. **Assets**: generated stylesheets and static files, then the proxy ([06](06-assets.md)). Map tiles are the proxy's first user.
6. **Cross-process edges**: sources shared across pages, then the `:shared` owner, then persistent regions once the core's pages exist (macaw#165) ([04](04-cross-process.md), [03 §6](03-live-data.md#live-data-pool-pages)).

## 7. Out of scope {#live-overview-scope}

- **Routing, sessions and endpoints** are the host's ([macaw 00 §3](https://github.com/dcoai/macaw/blob/main/spec/00-overview.md#overview-non-goals)). `macaw_live` gives a host one call to mount and plugs to mount; it never defines a route by itself.
- **Recording and replay** (#166), **observation's transport** (#167), and **`macaw_edit`'s drafts**.
- **A runtime page builder** ([macaw 06 §6](https://github.com/dcoai/macaw/blob/main/spec/06-pages.md#pages-runtime)).
- **Migrating visualize boards** and **metresis dashboards** onto surfaces: each adopter's own work.

## Decisions made in this file {#live-overview-decisions}

- **The first render's additions are listed, not described.** "Only adds to it" is tested by removing a closed list of additions and comparing bytes, so a new addition is a spec change, never a silent one.
- **`macaw_live` calls no JSON module.** The wire's inbound edge stays `Macaw.State`'s and its outbound edge `macaw_component`'s; routing an event needs the instance, which the core reads for it (`Macaw.State.instance/1`).
- **What the runtime needs of the core is a core function.** Readers, drawn states, per-cell render specs and the indexed `affected/2` are pure and belong where a socketless host can call them, so the runtime and a socketless page cannot disagree.
- **extla models three processes:** the cell's batch protocol, the turn's replay and the edge protocol. They are where correctness depends on message order; everything else is a pure function or a single process's state.
