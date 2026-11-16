# macaw_live specification

`macaw_live` is Macaw's LiveView runtime: a runtime around Macaw's pure values, never a second state model. `Macaw.State` stays the state, `Macaw.Surface.fetch/2` and `render/3` stay the fetch and the render, and a contained component stays a pure value with transitions. `macaw_live` decides only where these run and how changes travel (dco-tek/macaw/macaw#335). The family's overview, vocabulary and open questions are in [macaw's spec](https://github.com/dcoai/macaw/blob/main/spec/README.md).

| File | Covers | Status |
|---|---|---|
| [00 — Overview](00-overview.md) | the model, the layering, what the runtime owns and what it never owns | specified |
| [01 — Processes](01-processes.md) | mounting, the page and region processes, supervision, the event path | specified |
| [02 — Contained cells](02-contained-cells.md) | holding a contained value, driving its transitions, server work, backpressure | specified |
| [03 — Live data](03-live-data.md) | refetching through the page DAG, push sources, pooling, drawn states | specified |
| [04 — Cross-process edges](04-cross-process.md) | persistent regions, the `:shared` owner, cross-page pooling | specified |
| [05 — The client side](05-client.md) | static hooks, the client bus, the announcer, focus, shortcuts, the event wire | specified |
| [06 — Assets](06-assets.md) | the asset proxy, generated stylesheets, static assets | specified |
| [07 — Performance](07-performance.md) | the runtime's pinned bounds | specified |
| [08 — Not carried over](08-not-carried-over.md) | what visualize's runtime had that this one replaces | specified |

Every rule carries a `test:` hint.
