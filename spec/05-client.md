# 05 — The client {#live-client}

What `macaw_live` runs in the browser and what it serves for it: its live module (§1), the generated hooks module that mounts every component's static hooks (§2), the client bus (§3), the announcer (§4), focus (§5), the page-shortcut registry (§6), and the runtime's events on the wire (§7). The protocols themselves (the announcer's and bus's names and rules, the event wire) are `macaw_component`'s ([02 §8](https://github.com/dcoai/macaw_component/blob/main/spec/02-rendering.md#components-client)); `macaw_live` is the host that provides them.

| Module | What it is | From visualize |
|---|---|---|
| `priv/static/macaw_live/live.js` | the live module: the `MacawSurface` hook, the DOM callbacks, and the bus and announcer provided at load (§1) | `Visualize.Hooks.Board` (its resize push), `Visualize.Hooks.Resize`, `Visualize.Hooks.Sync` (subsumed, §3), `Visualize.Hooks.Announcer` (its JS) |
| `Macaw.Live.Hooks` | the generated hooks module (§2) | `Visualize.Hooks` (`js_code/0`, `install!/0`) |
| `Macaw.Live.Client` | the server's side: announcements, focus, and reading the runtime's client events (§4, §5, §7) | `Visualize.Hooks.Announcer` (`attrs/1`) |
| `Macaw.Live.Shortcuts` | the page-shortcut registry and its dialog (§6) | new |

## 1. The live module {#live-client-module}

**One ES module, `priv/static/macaw_live/live.js`,** served from `'self'` at `/macaw_live/live.js` ([06 §3](06-assets.md#live-assets-static)), with no build step and no third-party code. It imports only `macaw_component`'s client module, `"/macaw_component/client.js"`.

**At load, before any hook mounts,** it provides what is found, not created per component ([macaw 10 §4, §6](https://github.com/dcoai/macaw/blob/main/spec/10-web.md#web-bus)):
- **the client bus:** it calls the client module's `bus()`, so `window.MacawBus` exists before any component's hook asks for it (§3);
- **the announcer:** it calls `findAnnouncer()`, so the two regions exist at the end of the body and their one queue is this module's (§4);
- **its own announcing element:** `<div id="mw-live" hidden data-mw-announces='["page","error"]'>`, appended to the body, on which the runtime's own announcements are dispatched (§4, §5).

**Its exports:**
- **`hooks`**, an object holding `MacawSurface`, the hook on each mounted surface's wrapper ([01 §3.1](01-processes.md#live-proc-first-render)): it measures the surface's cells (§7) and records focus (§5);
- **`dom`**, the callbacks a host passes as its `LiveSocket`'s `dom:` option, which keep focus across patches (§5);
- **`names`**, the runtime's event names, frozen: `"mw-event"`, `"mw-size"`, `"mw-shortcut"`, `"mw-request"`, `"mw:announce"`, `"mw:focus"`, `"mw:answer"`.

A host imports it with the generated hooks module (§2) and changes nothing else:

```javascript
import { hooks as macaw, dom } from "/macaw/hooks.js";
const liveSocket = new LiveSocket("/live", Socket, { hooks: { ...macaw, ...myHooks }, dom, params });
```

```test:live-client-module-rule
the live module is at its path, served at its url, imports only the client module, exports hooks, dom and names, and at load creates the bus, the announcer's regions and its own announcing element before any hook mounts
```

**Gap:** the module's behavior in a browser (the bus, the announcer's queue, focus, measuring and shortcuts) is untested until the example app's keyboard and axe-core CI runs ([macaw 10 §4](https://github.com/dcoai/macaw/blob/main/spec/10-web.md#web-a11y)). Until then the tests read the module as text, as macaw_component's do, and drive `MacawSurface` under a DOM stub as visualize's hook harness does.

## 2. Static hooks: the generated hooks module {#live-client-hooks}

**A LiveView hook runs only once the host's `LiveSocket` registers it,** so the host imports the enabled packages' hooks through one module the runtime generates from its registry ([macaw 12 §1](https://github.com/dcoai/macaw/blob/main/spec/12-registry.md#registry-model), [macaw_component 03](https://github.com/dcoai/macaw_component/blob/main/spec/03-packages.md#components-packages)).

```elixir
@spec module(Macaw.Registry.t()) :: {:ok, String.t()} | {:error, [Macaw.Layers.Fault.t()]}
```

- **`Macaw.Live.Hooks.module(registry)`** answers the module's text: one `import` per hook from its static URL ([06 §3](06-assets.md#live-assets-static)), its default export being the hook object (an amendment to macaw_component 01 §1.8, [00 §5](00-overview.md#live-overview-amendments)), the live module's `hooks` and `dom` imported from `/macaw_live/live.js`, and `export const hooks = {MacawSurface, Cards, …}` and `export { dom }`. Hooks are listed in name order, so the same registry gives the same text, byte for byte.
- **Its faults** are `Macaw.Registry.hooks/1`'s: two hooks of one name across packages are `{:duplicate_hook, name, [component, component]}`; and a hook named `MacawSurface` is `{:reserved_hook, "MacawSurface"}`. A host builds it once at boot; `module!/1` raises.
- **It is served** by the assets plug at `/macaw/hooks.js` ([06 §3](06-assets.md#live-assets-static)), its text built once by the supervisor from the registry the host passes it, or by the host with `module/1` and written where it serves its own JavaScript.
- **Mounting a hook is the component's markup:** a component renders `phx-hook="<Name>"` on its element in `:live` and `:socketless`, never in `:neutral` or `:print` ([macaw_component 02 §3](https://github.com/dcoai/macaw_component/blob/main/spec/02-rendering.md#web-modes)); in a socketless first render it attaches when the socket connects. A hook a mounted cell renders that the module doesn't hold is a registry mismatch the kit's checks and `mount/3`'s validation already refuse: the module and the page are built from one registry.

```test:live-client-hooks-rule
the generated module imports each enabled package's hooks by its static url, in name order, and exports them with MacawSurface and dom; the same registry gives the same text; two hooks of one name and a hook named MacawSurface are faults; a component's hook attaches on connect after a socketless render
```

## 3. The client bus {#live-client-bus}

**The `:local` scope lives in the browser, shared through the client bus** ([macaw 03 §2.1](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-scopes-later), [macaw 10 §6](https://github.com/dcoai/macaw/blob/main/spec/10-web.md#web-bus)). The live module provides it (§1); its protocol is the client module's `publish` and `subscribe` ([macaw_component 02 §8.2](https://github.com/dcoai/macaw_component/blob/main/spec/02-rendering.md#components-client-module)):
- **Declared keys only.** A hook publishes and subscribes only to the `local` keys its component declares, read from the rendered `data-mw-local`; the bus refuses any other by throwing where the hook makes the mistake.
- **Domain values only:** a time, an identity, a window, never pixels, so a map and a chart share a hover. How a value of a local type is spelled is the components' agreed adapter; the bus never inspects it.
- **It never reaches the server.** The runtime has no handler for it, nothing on it is recorded or persisted, and no hover moves the server ([07 §7](07-performance.md#live-perf-client)). A value that must count (a finished brush) is the component's event, on the wire.
- **Its subscriptions follow the hooks:** a hook unsubscribes in its `destroyed()`, so a page's hooks leave the bus with the page on live navigation, and a persistent region's hooks, which are not destroyed, keep theirs.

**visualize's `VisualizeSync` becomes this bus** (visualize#906, [macaw 10 §6](https://github.com/dcoai/macaw/blob/main/spec/10-web.md#web-bus)): a sync group is a `local` key; its hover's `x` (a domain value) is a published value on it; its brush's extent is a window value on another key. Each member maps a value through its own scale, as `VisualizeSync`'s members did through their five numbers; that mapping is the component's.

```test:live-client-bus-rule
two components declaring one local key share a hover through the bus with no server message; a key not declared is refused by the hook that uses it; a page hook's subscription ends with the page on live navigation and a region hook's survives
```

## 4. The announcer {#live-client-announcer}

**One announcer per page** ([macaw 10 §4](https://github.com/dcoai/macaw/blob/main/spec/10-web.md#web-a11y)): exactly one polite and one assertive live region with the fixed ids `mw-announcer-polite` and `mw-announcer-assertive`, however many surfaces and standalone components the page holds. The live module creates them at load through `findAnnouncer()` (§1), so the client module's queue is the page's one queue: it drops undeclared names, queues per politeness, merges a waiting name and writes a region at most once per 500 ms ([macaw_component 02 §8.2](https://github.com/dcoai/macaw_component/blob/main/spec/02-rendering.md#components-client-module)). A standalone visualize chart beside a surface finds them and requests through them (visualize D-295).

**Requests:**
- **From a hook,** as the client module's `announce`, unchanged.
- **From the server,** `Macaw.Live.announce(socket, instance, attrs)`: the request is built by `Macaw.Component.Announcement.new(declarations, attrs)` against the instance's cell, so an undeclared name or empty text is refused on the server, `{:error, faults}`, as on the client; a built one is pushed as `"mw:announce"`, `{instance, name, text, politeness}`, which the live module dispatches as the announce event on the instance's element, so the client checks the declaration again at the nearest `data-mw-announces`. It answers `{:ok, socket}`.
- **The runtime's own:** the page title after navigation (§5) as `page`, polite, and an error summary as `error`, assertive, dispatched on the live module's element (§1).

**Neutral and print have no live regions:** the runtime is not there, and a component's description and data table are its reading.

```test:live-client-announcer-rule
a page with two surfaces and a standalone chart has exactly one region of each politeness; a server announcement of a declared name is queued and written, an undeclared one refused on the server with a fault; requests of one name waiting merge; a region is written at most once per 500 ms
```

## 5. Focus {#live-client-focus}

**Focus after changes is owned by the runtime** ([macaw 10 §4](https://github.com/dcoai/macaw/blob/main/spec/10-web.md#web-a11y)):

| Change | Focus | Announcement |
|---|---|---|
| a re-render (a view change, a data pulse) | stays on the element of the same id | the component's, if it asks |
| live navigation | to the new page's `<h1>`, unless focus was inside a persistent region, where it stays | the page title, `page`, polite |
| a system update | never moves | only a declared request; rate-limited by the queue |
| an error the host reports | to the element the host names | the error, `error`, assertive |
| within a persistent region | kept | — |

- **Across re-renders:** element ids are stable, from `Context.id/2` ([macaw_component 02 §5](https://github.com/dcoai/macaw_component/blob/main/spec/02-rendering.md#components-rendering)), so LiveView patches a focused element in place and it keeps focus. Where a patch replaces it (a keyed entry re-keyed), the `dom` callbacks record the focused element's id before the patch and, when focus has fallen to the body after it, focus the element of that id again. A focus that moved elsewhere on purpose is never taken back.
- **On live navigation** (LiveView's `phx:page-loading-stop` of a navigation), the live module focuses the page's `<h1>`, setting `tabindex="-1"` on it when it has none, unless the focused element is inside a persistent region (`data-mw-persistent`, which `Macaw.Live.Region` renders on its container), and announces `document.title`.
- **`Macaw.Live.focus(socket, id)`** pushes `"mw:focus"` with the id, and the live module focuses that element: a host's error summary or first invalid field. An id with no element focuses nothing.

```test:live-client-focus-rule
a data pulse that re-keys a focused item's entry leaves focus on the element of the same id; a live navigation focuses the new h1 and announces the title, except with focus inside a persistent region, where it stays; focus/2 moves focus to the element named and a missing id moves nothing; a system update never moves focus
```

## 6. The page-shortcut registry {#live-client-shortcuts}

**Page-wide shortcuts go only through the page's registry** ([macaw 10 §4](https://github.com/dcoai/macaw/blob/main/spec/10-web.md#web-a11y)). A component declares the shortcuts it offers, each `%{key, action, description}` ([macaw_component 01 §1.6](https://github.com/dcoai/macaw_component/blob/main/spec/01-contract.md#components-events)); key bindings that aren't page-wide are focus-scoped and the component's own.

- **The registry is built at mount** by `Macaw.Live.Shortcuts.build(entries)` from every mounted cell's declarations, each entry identified as `"<instance>.<action>"`: `{:ok, registry}` or `{:error, faults}`. **Two shortcuts on one key across the page** are `{:duplicate_shortcut, key, [id, id]}` at `[:shortcuts, key]`, and refuse the mount ([01 §2](01-processes.md#live-proc-mount)) until a placement drops one. A placement drops a shortcut with its cell's `shortcuts: [action, …]` acceptance list when the core adds it (macaw#165); until then every declared shortcut is accepted.
- **The runtime's own entry** is the help dialog's, `"mw-live.help"` on `?`, which the viewer can remap or turn off like any.
- **The viewer controls every single-character shortcut** through the `shortcuts` preference state ([macaw 03 §1.7](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-later)): a map from an entry's id to its key, or `nil` for off. The registry renders with it applied, and a remap onto a key already in use is refused, the preference unchanged.
- **The dialog**, `<Macaw.Live.shortcuts macaw={@macaw} />`, which the host places once, renders a `<dialog id="mw-shortcuts" aria-labelledby="mw-shortcuts-title">` listing every active shortcut as `<dt><kbd>` key and `<dd>` description, each entry carrying `data-mw-shortcut`, `data-mw-key`, `data-mw-for` (the instance) and `data-mw-action`; with a control per single-character entry to turn it off, and one to remap it, each sending `"mw-shortcut"`. It lists the shortcuts for assistive technology and for every viewer. It holds no JSON: the live module reads the entries from these attributes.
- **On a key press** the live module looks the key up among the entries, unless the target is an editable field (`input`, `textarea`, `select`, `contenteditable`) or a modifier other than Shift is held; a match is dispatched as `macaw:shortcut`, `{action}`, bubbling, on the instance's element, where the component's hook handles it, and the key's default is prevented. `?` opens the dialog with `showModal()`.

```test:live-client-shortcuts-rule
build/1 lists every mounted cell's shortcuts and refuses two on one key across two surfaces naming both; the dialog lists each active shortcut with its key and description; the viewer's preference turns a single-character shortcut off and remaps another, and a remap onto a used key is refused; a key in an input is not taken; a match dispatches macaw:shortcut on the instance's element
```

## 7. The runtime's events on the wire {#live-client-wire}

**Components' events** travel as `"mw-event"` ([01 §5](01-processes.md#live-proc-events)), the wire macaw_component specifies ([02 §8.3](https://github.com/dcoai/macaw_component/blob/main/spec/02-rendering.md#components-client-events)): written by `Client.event/3` or a hook's `emit`, read by `Macaw.State.event/3`.

**The runtime's own events** are its, never a component's, and never recorded:

| Event | Sent by | Params |
|---|---|---|
| `"mw-size"` | `MacawSurface` | `{"font": px, "sizes": [[instance, width, height], …]}`: the root font size and each changed cell's size in CSS pixels |
| `"mw-shortcut"` | the shortcuts dialog | `{"id": entry, "key": key \| null}`: the viewer's change to the `shortcuts` preference |
| `"mw-request"` | a component's hook | `{"instance": id, "name": name, "payload": value}`: a request to the instance's contained value (below) |

**The bus keys a group of components shares** are named by the cell's `sync` setting, never by the runtime: `"<group>"` (a domain value under the pointer), `"<group>.brush"` (a window being brushed), `"<group>.item"` (an identity under the pointer or the keyboard's point) and `"<group>.view"` (a map's box while it moves), declared by each component in `local` (macaw_frame 01 §5.2). The reserved event names a component's hooks emit for these gestures are `brush`, `zoom`, `reset`, `pick` and `view`, components' events on `"mw-event"` like any other; the runtime gives them no meaning beyond macaw's rule for `selection` and `window`.

**Measured sizes are generic** ([02 §2](02-contained-cells.md#live-cells-transitions)):
- **`MacawSurface` measures every cell** of its surface (each `.mw-cell` child with an id) with one `ResizeObserver`, and pushes the sizes that changed by at least a pixel once they have held for 150 ms (visualize's `BoardHook` debounce), and the root font size when it changes.
- **A component's own hook may measure for its instance** (the Frame's `FrameResize` measures its plot's container) by dispatching `macaw:size`, `{width, height}` (and optionally `ratio`, the display's pixel ratio), bubbling, on its element. `MacawSurface` takes it for the instance named by the nearest `data-mw-instance` (macaw_component's `attributes/2`), sends it in its next `"mw-size"`, and from then on stops measuring that cell's container itself.
- **The page reads them as untrusted input** with `Macaw.Live.Client.sizes/2`: params of another shape, an instance it doesn't hold, and a width or height that isn't a number from 1 to 100,000 are dropped, never a raise. A size taken sets the cell's context `size` and `measured: true`, recomputes its budgets ([03 §10](03-live-data.md#live-data-budgets)) and its heap limit, and is a pure cell's re-render or a contained cell's `size/2` ([02 §2](02-contained-cells.md#live-cells-transitions)). A `ratio` is carried in `"mw-size"` as a fourth element of the instance's entry and dropped by `sizes/2` until the context carries a pixel ratio (a macaw_component addition, macaw_frame 01 §9); a ratio alone never moves a transition until then.

**Requests from a hook to its value** (`"mw-request"`). A hook that asks its contained value something (the Frame's keyboard `key`, `arm` and `disarm`, macaw_frame 11 §5.6) sends `"mw-request"`; the page reads it as untrusted input with `Macaw.Live.Client.request/2` (an instance it holds, a name the component declares, a payload under the event wire's size bound, else dropped), and passes it to the instance's cell in its next batch as `request: [{name, payload}]`, applied after the batch's other inputs and before its tick. The cell calls the contract's request transition, `request(value, request) :: {answer, value}`, and the page pushes the answer to the hook's element as `"mw:answer"`, `{instance, name, answer}`. Requests of one name waiting for a busy cell keep the latest, as every input does (§3 of [02](02-contained-cells.md#live-cells-batches)). **Gap:** the request transition is a proposed addition to macaw_component (macaw_frame 01 §9); until it lands the runtime drops every `"mw-request"`, and a component falls back as its own spec says.

```test:live-client-wire-rule
mw-size from the surface hook sets each cell's measured size, recomputes its budgets and reaches a contained cell as size/2; a ratio in a hook's report is dropped while the context has none; mw-request for a declared name reaches the instance's cell and its answer is pushed as mw:answer once the request transition exists, and is dropped before; a component hook's macaw:size replaces the surface's measurement of its instance; malformed params, unknown instances and sizes out of range are dropped over generated params, never a raise; mw-shortcut changes the preference
```

## 8. What the client never does {#live-client-never}

- **No hover, pointer motion or bus value reaches the server.** Only intent that changes what is asked does: an event, a size, a shortcut preference, a hook's request.
- **No script evaluation:** nothing is evaluated from markup or data, ever ([macaw 10 §1](https://github.com/dcoai/macaw/blob/main/spec/10-web.md#web-csp)).
- **No inline style:** values set after the first paint are set through the CSSOM by trusted code (the announcer's hidden regions, a hook's live resize), never as a `style` attribute.
- **Nothing from another origin:** the live module, the hooks module and every hook are served from `'self'` ([06](06-assets.md)).

```test:live-client-never-rule
over a session of hovering, brushing and resizing, the only messages to the server are mw-event, mw-size, mw-shortcut and mw-request; no file the runtime serves contains eval, new Function or a style attribute in markup; every script and import url is same-origin
```

## Decisions made in this file {#live-client-decisions}

- **The bus and the announcer are provided by calling the client module at load,** not by a second implementation: the live module is the first caller, so it creates them and owns the one queue, and the client module's rules are the only rules.
- **The runtime's own announcements are dispatched on its own element,** declaring `page` and `error`, so they pass the same declared-name check as any component's.
- **A component's hook may report its instance's size** with a `macaw:size` DOM event; the report replaces the runtime's measurement of that cell, so a component measuring an inner element (a plot) gets that size through `size/2` with no protocol of its own (settled with macaw_frame's `FrameResize`).
- **Focus across patches is kept by the `dom` callbacks a host passes to its `LiveSocket`,** restoring by id only when focus fell to the body, so a deliberate move is never undone.
- **The shortcuts registry renders as its own dialog with data attributes,** not as JSON, so the runtime writes no JSON and the dialog is the list assistive technology reads.
- **The help dialog's `?` is itself a registry entry,** so the viewer can turn it off as WCAG 2.1.4 requires.
- **Until the core adds a placement's acceptance list, every declared shortcut is accepted** and a clash refuses the mount.
