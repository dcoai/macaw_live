# 05 — The client {#live-client}

What `macaw_live` runs in the browser and what it serves for it: its live module (§1), the generated hooks module that mounts every component's static hooks (§2), the client bus (§3), the announcer (§4), focus (§5), the page-shortcut registry (§6), the runtime's events on the wire (§7), what the client never does (§8), and the binary stream that carries a contained value's drawing segments (§9). The protocols themselves (the announcer's and bus's names and rules, the event wire) are `macaw_component`'s ([02 §8](https://github.com/dcoai/macaw_component/blob/main/spec/02-rendering.md#components-client)); `macaw_live` is the host that provides them.

| Module | What it is | From visualize |
|---|---|---|
| `priv/static/macaw_live/live.js` | the live module: the `MacawSurface` hook, the DOM callbacks, and the bus and announcer provided at load (§1) | `Visualize.Hooks.Board` (its resize push), `Visualize.Hooks.Resize`, `Visualize.Hooks.Sync` (subsumed, §3), `Visualize.Hooks.Announcer` (its JS) |
| `Macaw.Live.Hooks` | the generated hooks module (§2) | `Visualize.Hooks` (`js_code/0`, `install!/0`) |
| `Macaw.Live.Client` | the server's side: announcements, focus, and reading the runtime's client events (§4, §5, §7) | `Visualize.Hooks.Announcer` (`attrs/1`) |
| `Macaw.Live.Shortcuts` | the page-shortcut registry and its dialog (§6) | new |
| `Macaw.Live.Stream` | the page's binary stream: its channel, joining it, and the seam a value hands its segments through (§9) | new (macaw_live#20) |
| `Macaw.Live.Stream.Frame` | one binary frame: its header and its raw bytes (§9.2) | new |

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

- **No hover, pointer motion or bus value reaches the server.** Only intent that changes what is asked does: an event, a size, a shortcut preference, a hook's request, a live table's range moving (§10).
- **No script evaluation:** nothing is evaluated from markup or data, ever ([macaw 10 §1](https://github.com/dcoai/macaw/blob/main/spec/10-web.md#web-csp)).
- **No inline style:** values set after the first paint are set through the CSSOM by trusted code (the announcer's hidden regions, a hook's live resize, a live table's gaps), never as a `style` attribute.
- **Nothing from another origin:** the live module, the hooks module and every hook are served from `'self'` ([06](06-assets.md)).

```test:live-client-never-rule
over a session of hovering, brushing and resizing, the only messages to the server are mw-event, mw-size, mw-shortcut and mw-request; no file the runtime serves contains eval, new Function or a style attribute in markup; every script and import url is same-origin
```

## 9. The binary stream {#live-client-stream}

**A contained value's drawing travels as raw bytes on a live update** (macaw_live#20). A canvas drawing is binary records, and markup carries text: as base64 a live update pays a third more bytes on the wire ([07 §9](07-performance.md#live-perf-stream)), an encode on the server and a decode on the client. So a connected page runs one Phoenix channel beside its LiveView, `Macaw.Live.Stream`, on which a changed segment's bytes travel as a binary frame, while the markup keeps each segment's key and token, never its bytes. The first render is unchanged: base64 in markup, complete without a socket ([00 §2](00-overview.md#live-overview-socketless)).

### 9.1 The seam: a value hands over segments {#live-client-stream-seam}

**A contained component that draws binary segments exports `segments/1`**, an optional callback beside the contract's transitions (an amendment to macaw_component, [00 §5](00-overview.md#live-overview-amendments)):

```elixir
@callback segments(value) :: {token, [{key, token, iodata}]}
```

- **The drawing:** its token (the drawing token of macaw_data 01 §8.1, a string) and its segments in drawing order, each `{key, token, iodata}`: the segment's key, the token of the drawing it last changed in, and its bytes, raw.
- **An unchanged segment keeps its token,** so a key and token the page already carries are the same bytes, and nothing of it is sent again. A component never reuses a token for other bytes of one key.
- **The cell reads it** after every batch that moved the value, in its own process, and hands it to the page beside the seven assigns ([02 §3](02-contained-cells.md#live-cells-batches)); its binaries cross by reference ([07 §5](07-performance.md#live-perf-boundary)). `Macaw.Live.Stream.segments(module, value)` reads it: `{:ok, drawing}`, `:none` for a component without it, or `{:error, {:segments, faults}}` for a token or key that is no string of 1 to 255 bytes, a key twice, bytes that are no iodata or an answer of another shape, which stops the cell with that reason, as a request answered in no allowed shape does ([02 §5](02-contained-cells.md#live-cells-restart)).
- **The runtime decides each segment's carrier** (§9.3), markup base64 or a frame. In `:live` mode the component's render holds no segment: the runtime renders the cell's stream element after it, inside the cell's root. In `:socketless`, the first render, the component renders the same element itself, every segment base64, since the runtime may not be there.
- **Neutral and print renders carry neither the stream element nor a drawing token:** they are static and carry no runtime state (macaw_component [02 §3](https://github.com/dcoai/macaw_component/blob/main/spec/02-rendering.md#web-modes), §7.6), so only the socketless and live renders carry a drawing in markup.
- **The stream element:** `<div data-mw-stream="<instance>" data-mw-token="<token>" hidden>`, holding one `<i data-k="<key>" data-t="<token>">` per segment, in drawing order, as a keyed comprehension under the key, with `data-c="<base64>"` (padded standard base64) only where markup carries the segment's bytes.
- **A component's hook draws what the runtime hands it:** `macaw:stream`, `{instance, token, segments: [{key, bytes}], bytes}`, each `bytes` a `Uint8Array`, the last the segments concatenated, dispatched on the instance's element (the nearest `data-mw-instance`) once a drawing is complete (§9.4). It decodes nothing.

```test:live-client-stream-seam-rule
a contained value's segments/1 reaches the page as {key, token, iodata}; the first drawing after a mount carries every segment as base64 and a later one with the channel joined carries each changed segment as a frame, its entry only its key and token; an unchanged segment sends nothing; a malformed answer stops the cell naming its faults; a value without segments/1 renders no stream
```

```test:live-client-stream-seam-modes
a socketless render and a live render of a contained cell with segments/1 carry its stream element and drawing tokens; a neutral render and a print render carry neither
```

### 9.2 The frame {#live-client-stream-frame}

**One frame per changed segment,** pushed as Phoenix's binary push, event `"s"`, its payload `Macaw.Live.Stream.Frame`'s:

```
<<ilen::8, instance::binary-size(ilen),
  tlen::8, token::binary-size(tlen),
  klen::8, key::binary-size(klen),
  seq::32, length::32,
  bytes::binary-size(length)>>
```

- **The header** names the cell instance, the drawing token the segment changed in, the segment key, the frame's sequence and the length of its bytes; every integer unsigned and big-endian, each name UTF-8 of 1 to 255 bytes.
- **`seq` counts the instance's frames on its page from 1,** across its value's restarts, so of two frames of one key the later has the greater sequence.
- **The bytes follow unchanged:** the segment's iodata as the value handed it, never base64.
- `Frame.encode(instance, token, key, seq, bytes)` answers `{:ok, iodata}` or the faults of a name out of range, a sequence that is no 32-bit unsigned integer and bytes that are no iodata; `Frame.decode(binary)` reads a frame back, `{:error, [{[], :truncated}]}` for one shorter than its header says and `:trailing` for bytes past its length. Neither raises.

```test:live-client-stream-frame-rule
encode/5 writes the header and the bytes unchanged and decode/1 reads them back over generated instances, tokens, keys, sequences and bytes; a name out of range, a sequence out of range and bytes that are no iodata are faults; a truncated or trailing frame is a fault; neither raises
```

### 9.3 Joining and carrying {#live-client-stream-carry}

**One channel per page, joined by its hook.** A host declares it in the socket its `LiveSocket` connects to, `channel "mw:*", Macaw.Live.Stream` beside `use Phoenix.LiveView.Socket`; the hooks module and the live module need nothing more.

- **A connected page renders its stream** on each surface's wrapper ([01 §3.1](01-processes.md#live-proc-first-render)): `data-mw-channel`, its topic `"mw:<id>"` (`Macaw.Live.Stream.topic/1`, the LiveView's id), and `data-mw-channel-token`, a token the endpoint signs naming the topic's id and the page's process (`token/3`, as LiveView signs its session, valid for a day). The socketless render has neither.
- **The first `MacawSurface` of a page joins** the topic on the `LiveSocket`'s own socket with `{"token": token}`, once however many surfaces name it, and leaves when the last of them is destroyed.
- **The channel verifies the token,** monitors the page and sends it its pid; a token that doesn't verify, names another topic or a page that has ended is refused, `{:error, %{reason: "refused"}}`. A later join replaces an earlier one. The channel ends with its page; the page that sees its channel end carries base64 from then on.
- **Which carrier:** a segment whose key and token the cell's last drawing on this page already has is unchanged, and its entry is kept as it was, so the keyed diff sends nothing for it. A changed segment is carried by a frame, its entry only its key and token, **when the page's channel is joined and the cell has drawn before on this page**; otherwise as base64 in its entry. So the first drawing after a mount (and after a reconnect, which mounts again) is in markup whole, a drawing while no channel is joined is in markup, and a value restarted after a crash draws its first drawing in markup ([02 §5](02-contained-cells.md#live-cells-restart)).
- **The frames are sent before the diff,** by the page to its channel, which pushes them in order; the two travel apart, so the client orders them (§9.4).
- **It degrades, never fails:** no socket, a host without the channel, a refused join and a lost channel each leave the page in base64.

```test:live-client-stream-carry-rule
a connected page renders its topic and token on each wrapper and its socketless render neither; its token joins the page's topic and the page takes the channel; a forged token, another topic and an ended page are refused and the page stays base64; with no channel every render carries base64 throughout; the next render after a reconnect carries the drawn state as base64; the channel ends with its page and a page whose channel ended carries base64
```

### 9.4 The receive path {#live-client-stream-receive}

**The live module receives the stream** in `MacawSurface`, from an `ArrayBuffer` per frame, and hands each complete drawing to its component's hook:

- **A frame** is read from its `ArrayBuffer` (§9.2) with no decode of its bytes, and kept by instance, key and token, unless a frame of that key with a later sequence is already held; one of any other shape is dropped.
- **The markup** is read after each patch of a stream element (a `MutationObserver` on the wrapper) and when the hook mounts, after that patch's other hooks have mounted.
- **A drawing token is drawn only when both have arrived:** its markup, and for every entry the bytes of its key and token, from its `data-c` or from a frame. The drawing is then handed over as `macaw:stream` (§9.1), once per token.
- **A superseded token is dropped:** a drawing whose markup is replaced before its bytes all arrive is never handed over, and the bytes of a key under a token its entry no longer names, and no newer, are dropped.
- **A lost or late frame is asked for again by key,** through the request path ([§7](#live-client-wire)): a token still missing bytes 250 ms after its markup arrived sends `"mw-request"`, `{"instance": id, "name": "mw:segments", "payload": {"token": token, "keys": [key, …]}}`, once per token. `"mw:segments"` is the runtime's own name, never a component's: `Client.request/2` reads it for an instance whose cell draws segments, a token and a list of string keys within the payload bound, and the page answers it itself, never the cell. For the cell's current token each key it holds is re-sent as a new frame when the channel is joined, or its entry rendered with its base64 in place when it isn't; for any other token nothing is re-sent, since a newer drawing is on its way.

**Gap:** this path is read as text until the example app's browser CI runs it (macaw#355); until then the tests drive a model of it step for step (`Macaw.Live.Test.Streams`) with the frames and markup the server sends, and read the live module for the same steps.

```test:live-client-stream-receive-rule
a move's frames and its markup delivered in either order draw the same bytes, equal to the value's segments and to a page with no channel; a drawing superseded before its bytes arrive is never drawn; a dropped frame is asked for by key and recovered, by a frame with the channel and by base64 without it; mw:segments for a token not current re-sends nothing and malformed asks are dropped; the live module reads frames from an ArrayBuffer, draws only complete tokens and asks through mw-request
```

## 10. A live table's range {#live-client-range}

**In `:live`, macaw's table draws a range of its rows** ([macaw 05 §6.1](https://github.com/dcoai/macaw/blob/main/spec/05-components.md#components-table)): the rows its height shows and an overscan each side, from its `first` setting. The rows not drawn are counted by two empty `<tbody class="mw-gap" data-mw-gap="N" aria-hidden="true">`, before and after the rows' `<tbody>`, with no inline style, which a strict policy would refuse ([06 §4](06-assets.md#live-assets-csp)). `MacawSurface` moves the range; the server needs nothing of its own, since the range is the table's declared state, moved by its declared `range` event as its sort is.
- **The gaps are sized through the CSSOM**, on mount and in every patch's own frame: each to `N` times the row height (the first drawn row's `offsetHeight`, else 2rem), as a block, since a row group with no rows has no height of its own. So the scrollbar spans every row, and a moved range keeps the rows on screen where they were: the gap above grows by the rows that left.
- **A scroll is read once a frame and once more when it settles**, 100 ms after the last: every scroll on the page, captured and passive, for the tables of the surface. The first visible row is the rows above the viewport (the table's nearest scrolling ancestor, else the page's) over the row height.
- **The range moves when the visible rows leave the inner half of the rows drawn** toward rows not drawn: the hook pushes the table's event on the event wire, `"mw-event"` with `{"instance": <cell>, "name": "range", "value": {"first": n}}`, once for each first it asks. macaw clamps the first and keeps the window whole at the end. With keyed placement ([01 §3.2](01-processes.md#live-proc-cells)) the move sends the gaps and the rows entering, never the head.
- **The scroll position is the table's state:** a host persisting the table's state persists it, so a host persisting in the URL carries the first row shown in the address (documented in `Macaw.Live`). Print, neutral and socketless draw every row, so the hook acts only in `:live`.
- **Gap:** the browser is untested until the example app's browser CI (§1); the tests read the live module as text and drive the range event the hook pushes.

```test:live-client-range-rule
a live table's gaps count the rows not drawn with no inline style, and the hook's range event moves the range; the surface hook sizes the gaps through the CSSOM, reads a scroll once a frame and once settled, and pushes range once a first when the rows leave the inner half
```

## Decisions made in this file {#live-client-decisions}

- **The bus and the announcer are provided by calling the client module at load,** not by a second implementation: the live module is the first caller, so it creates them and owns the one queue, and the client module's rules are the only rules.
- **The runtime's own announcements are dispatched on its own element,** declaring `page` and `error`, so they pass the same declared-name check as any component's.
- **A component's hook may report its instance's size** with a `macaw:size` DOM event; the report replaces the runtime's measurement of that cell, so a component measuring an inner element (a plot) gets that size through `size/2` with no protocol of its own (settled with macaw_frame's `FrameResize`).
- **Focus across patches is kept by the `dom` callbacks a host passes to its `LiveSocket`,** restoring by id only when focus fell to the body, so a deliberate move is never undone.
- **The shortcuts registry renders as its own dialog with data attributes,** not as JSON, so the runtime writes no JSON and the dialog is the list assistive technology reads.
- **The help dialog's `?` is itself a registry entry,** so the viewer can turn it off as WCAG 2.1.4 requires.
- **Until the core adds a placement's acceptance list, every declared shortcut is accepted** and a clash refuses the mount.
- **Live drawing segments travel as binary frames on a channel of the runtime's own, base64 only in markup** (macaw_live#20): LiveView diffs only text, and a third more bytes, an encode and a decode on every live update are waste once a socket is there. Markup keeps each segment's key and token, so the drawing's order and completeness stay LiveView's, and the frames carry only bytes.
- **The client orders frames against diffs by the drawing token, never the server:** the two travel apart, so the hook draws a token only when its markup and every segment's bytes have arrived, drops a superseded one, and asks for a lost frame by key. The server keeps no state about the client beyond the drawing it last carried.
- **The runtime, not the component, decides a segment's carrier:** a value hands raw segments (`segments/1`), so the component neither knows whether a socket is there nor encodes anything a frame would carry; the first drawing after a mount is always base64, so a reconnect needs no acknowledgement.
- **A live table's range is moved by the surface's hook, not a hook of the table's own:** the table is a pure built-in with no hook of its own, its range is its declared state, and the surface's hook already sees every cell's size; a scroll reaches the server only as the range it changes, once for each first.
- **A frame's sequence is per instance and survives a restart,** so the later of two frames of one key is known without comparing tokens, which are opaque.
