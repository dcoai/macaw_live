# 08 — Not carried over from visualize {#live-not-carried}

**visualize's board runtime is source material for what a chart needs, not the design** (macaw#335): delivery to a cell's process, warm layouts, coalescing, a heap limit and a restart that is the parent's, a turn off the main process, sync, keyed segments, generated sheets and a tile proxy. Each need is met here, generically. What visualize built around its board, a second state model and a chart-specific runtime, is replaced, never ported. This file names each mechanism and what replaces it, so no implementation copies it by mistake.

| Module | What it is | From visualize |
|---|---|---|
| none | this file specifies no module; it maps visualize's to their replacements | `Visualize.Board.Server`, `Visualize.Board.Cell`, `Visualize.Board.View`, `Visualize.Board.Snapshot`, `Visualize.Components.Board`, `Visualize.Interaction`, `Visualize.Visual`, `Visualize.Feed.Monitor`, `Visualize.Hooks.Sync`, `Visualize.Hooks.Board`, `Visualize.TileProxy`, `Visualize.Sheets` (each replaced, below) |

## 1. Replaced mechanisms {#live-not-carried-table}

| visualize | What it did | Replaced by |
|---|---|---|
| `Visualize.Board.Server` owning feeds and state (D-146) | one process per board held the window, zone, variables, sync group, selection, now and the feed monitor | **the page's runtime** holds `Macaw.State` per surface and a `Macaw.Data.Monitor` per source, generically ([01 §4](01-processes.md#live-proc-tree), [03 §2](03-live-data.md#live-data-monitor)); there is no per-board process type: **surfaces and regions are the units** |
| board and cell variables, `vars/2`, `vars/3` (D-229) | an ambient cascade the board pushed into cells and virtual sources | **explicit bindings** to parameters and state sources ([macaw 03 §1.4](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-bindings)), each an edge of the page DAG, carried by pulses ([03 §3](03-live-data.md#live-data-pulses)) |
| `Visualize.Interaction` (D-299) | the interaction holder: selection, window, variables, links | **`Macaw.State`**, held by the runtime; the surface's `links` are the core's ([macaw 03 §7](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-links)) |
| `Visualize.Board.Cell` as a chart's process | applied, compiled and drew one chart design | **the contained cell** ([02](02-contained-cells.md)), which holds any contained value and knows no chart; its heap limit, backoff and coalescing are kept, generically |
| `Visualize.Visual`'s `state/4` (`:now`, `:selection`, `:armed`, `:viewers`, `:unfocus`) | moved the visual by runtime state | `now` and the theme reach the render in its context ([02 §2](02-contained-cells.md#live-cells-transitions)); a selection is a bound parameter through `bound/3`; armed hooks and focus are the client's ([05](05-client.md)); following other viewers' points is `:shared` or `:local` state |
| `Visualize.Visual`'s `resolve/2` and drawing tokens (D-170) | resolved a click's ordinal against the drawing held | **the event wire** carries the item's identity and value as rendered (`Client.event/3`) or as a hook works them out (`emit`), so no server resolution and no token are needed ([macaw_component 02 §8.3](https://github.com/dcoai/macaw_component/blob/main/spec/02-rendering.md#components-client-events)) |
| `Visualize.Board.View` and subscribers | a cell sent views to every subscriber | **the cell answers its page**, which updates one LiveComponent ([01 §3.2](01-processes.md#live-proc-cells)) |
| the `:over_budget` state (D-227) | a slot over the board's ceiling was handed no rows | **the ceiling clamps every budget** and finishing reduces to it, `reduced_by: :runtime` ([03 §10](03-live-data.md#live-data-budgets)); a cell's drawn states are macaw_component's eight |
| feeds and `Visualize.Feed.Monitor` | the source contract and its loop | **Macaw sources** and `macaw_data`'s `Macaw.Data.Monitor`, placed by the runtime ([03](03-live-data.md)) |
| virtual sources and `Visualize.VirtualSource.Engine` | derived data per board | **derived sources** and `Macaw.Data.Derived.Engine`, its pulse run in a turn ([03 §2.1](03-live-data.md#live-data-turns)) |
| sync groups and `VisualizeSync` (D-116, D-117) | shared hover and brush between charts of one group | **`:local` client-bus keys** ([05 §3](05-client.md#live-client-bus)) |
| drill and the `:drill` event | a pick opened another board or set variables | **cell actions**: `set` and `navigate` ([01 §9](01-processes.md#live-proc-navigation)) |
| `brush: :host` and the board's window functions (D-161) | who owned the window a brush chose | the component writes `window` by an event; persistence in the URL is the host's choice of `Macaw.State.Persistence.Url` ([01 §5](01-processes.md#live-proc-events)) |
| `Visualize.Hooks.Board` cell focus order | arrows moved focus between a board's cells, each one tab stop | **tab order is DOM order**; a composite widget is one tab stop with arrows inside, a surface is not one ([macaw 10 §4](https://github.com/dcoai/macaw/blob/main/spec/10-web.md#web-a11y)); its resize push is the `MacawSurface` hook's ([05 §7](05-client.md#live-client-wire)) |
| `Visualize.TileProxy` (D-298) | a tile route, its allowlist in application config | **the asset proxy**, one for every component's `proxy_routes`, its origins in the host's configuration value ([06 §1](06-assets.md#live-assets-proxy)) |
| `Visualize.Sheets` and its own process (D-297) | motion sheets in an ETS table visualize's application owned | **generated stylesheets** registered in the supervisor's asset store and served by the assets plug ([06 §2](06-assets.md#live-assets-stylesheets)); `macaw_live` starts no application process |
| `Visualize.Board.Snapshot` | a board frozen with its data embedded | **printouts as a composition**: a surface, its state snapshot, a captured static source (macaw_data#308) and a `:socketless` render with the print layer; the core's, not the runtime's |
| presets as LiveView function components, atom names, the chart schema's codec | how visualize's components were written | **registered fragments**, names as strings, the frame document type (`macaw_frame`); nothing in the runtime |
| one board per unit system or per viewer (`system:`, `assigns:`) | a board rendered for one viewer's preferences | **per-viewer pages**: a page is one viewer's, and preferences reach components in their context |

```test:live-carried-none
no module of macaw_live is named after or calls a visualize board, feed, sync, interaction, sheets or tile proxy module; the runtime's suite runs with no visualize dependency
```

## 2. Kept, generically {#live-not-carried-kept}

What a chart needed, and where it lives now:

| Need (visualize) | Here |
|---|---|
| a heap limit per cell, `kill: true` (D-146) | [02 §6](02-contained-cells.md#live-cells-heap), derived from budgets |
| a restart that is the parent's, with a backoff, drawn `crashed` (D-146) | [02 §5](02-contained-cells.md#live-cells-restart) |
| coalescing, so a slow cell skips to the present (D-146) | [02 §3](02-contained-cells.md#live-cells-batches), at the sender |
| a warm layout carried across changes (`carry/2`) | [02 §8](02-contained-cells.md#live-cells-work), in the value |
| a turn off the main process (D-283) | [03 §2.1](03-live-data.md#live-data-turns) |
| a budget per slot at the cell's size, one fetch at the largest (D-226) | [03 §5, §10](03-live-data.md#live-data-budgets), with the core's readers |
| the drawing made out of the LiveView's process (D-206) | [01 §3.3](01-processes.md#live-proc-proof), the proof |
| keyed segments and parts as their own assigns (D-203–D-205) | [01 §3.2](01-processes.md#live-proc-cells), [07 §4](07-performance.md#live-perf-keyed) |
| one announcer per page (D-295) | [05 §4](05-client.md#live-client-announcer) |
| the interactive-grid budget (D-202) | [07 §1](07-performance.md#live-perf-move) |

## Decisions made in this file {#live-not-carried-decisions}

- **Click resolution and drawing tokens are not carried over.** The event wire carries what was drawn (identity, value), so an event can't name a row a newer drawing moved; a hook drawing on a canvas emits the identity its hit index holds. The runtime holds no drawing token; a component may write its own (the Frame's content-addressed `data-mw-token`, macaw_frame 01 §4.4) to mark which drawing its hooks stand on, never to resolve an event.
- **The `:over_budget` state is not carried over.** Macaw's ceiling clamps and reduces, so a cell is never handed more rows than the ceiling and never needs a state for it.
- **Board focus order is not carried over.** Macaw's keyboard rule is DOM order with composite widgets as single stops; a surface is not a widget.
