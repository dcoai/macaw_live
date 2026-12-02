# macaw_live

> **This software is a very early release, and not ready for general use.**

Public home: [github.com/dcoai/macaw_live](https://github.com/dcoai/macaw_live) · Docs: [hexdocs.pm](https://hexdocs.pm/macaw_live)

Macaw's LiveView runtime ([spec/00](https://github.com/dcoai/macaw_live/blob/main/spec/00-overview.md)). Macaw's core, `macaw`, holds every value a live page needs, and every one is pure; macaw_live runs them. It mounts a surface or a page in a LiveView, proves each cell's render in a process of its own, holds contained values in cells, carries events to the cells they change, reads live data through the page's graph, and serves the page's assets from its own origin. A page renders complete without a socket.

| Module | What it is |
|---|---|
| `Macaw.Live`, `Macaw.Live.Supervisor` | the host's entry: mounting a surface or a page in a LiveView, and the supervisor a host adds to its tree ([spec/01](https://github.com/dcoai/macaw_live/blob/main/spec/01-processes.md)) |
| `Macaw.Live.Page`, `Surface`, `CellComponent`, `Proof` | the page process, the surface's components, and each cell's render proven in a process of its own ([spec/01](https://github.com/dcoai/macaw_live/blob/main/spec/01-processes.md)) |
| `Macaw.Live.Cell` | the contained cell: a process holding one contained value ([spec/02](https://github.com/dcoai/macaw_live/blob/main/spec/02-contained-cells.md)) |
| `Macaw.Live.Data`, `Pulse`, `Derived`, `Reader`, `Notify` | the page's readers, their subscriptions, its ranked pulses and its derived sources ([spec/03](https://github.com/dcoai/macaw_live/blob/main/spec/03-live-data.md)) |
| `Macaw.Live.Edge`, `Shared`, `Region`, `Visit` | changes carried between processes, the `:shared` owner, persistent regions and the visit ([spec/04](https://github.com/dcoai/macaw_live/blob/main/spec/04-cross-process.md)) |
| `Macaw.Live.Client`, `Shortcuts`, `Hooks` | announcements, focus, the page-shortcut registry and the generated hooks module ([spec/05](https://github.com/dcoai/macaw_live/blob/main/spec/05-client.md)) |
| `Macaw.Live.Proxy`, `Assets` | the same-origin asset proxy, and generated stylesheets and static files ([spec/06](https://github.com/dcoai/macaw_live/blob/main/spec/06-assets.md)) |

## Installation

On `macaw`, `macaw_component`, `macaw_data`, `macaw_layers` and `macaw_base`, Phoenix LiveView and Plug. From Hex:

```elixir
{:macaw_live, "~> 0.1.0"}
```

Part of [Macaw](https://github.com/dcoai/macaw).

## License

MIT; see the LICENSE file.
