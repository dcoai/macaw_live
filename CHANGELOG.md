# Changelog

## Unreleased

- The package skeleton: the Mix project depending on macaw (by git until it releases `readers/2` and `cells/3`) and Phoenix LiveView, the family's CI gates vendored with their manifest, `ci/json_edge.exs` with an empty allowlist, the dependency, generic-runtime, not-carried-over and pure-Elixir guards, surfex, and the extla model harness (macaw_live#7).
- The supervisor, the clock, the page and mounting: `Macaw.Live.Supervisor` with its children under the host's name and its options as faults, `Macaw.Live.Clock` with `.System` and `.Manual`, `%Macaw.Live.Page{}` in the socket's private data and `%Macaw.Live.Mounted{}` in its assigns, and `Macaw.Live.mount/3` and `mount!/3` answering every fault at once in the stated order (macaw_live#8).
- Rendering and proof: `Macaw.Live.surface/1` with its `mw-live-<surface>` wrapper, one `Macaw.Live.CellComponent` per cell taking sequence-numbered updates with change tracking passed through, and `Macaw.Live.Proof.pure/4` proving each cell's render in a bounded process before the page renders it; the first render equals `Macaw.Surface.render/3` byte for byte, less the listed additions (macaw_live#9).
