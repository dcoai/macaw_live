# Changelog

## Unreleased

- The package skeleton: the Mix project depending on macaw (by git until it releases `readers/2` and `cells/3`) and Phoenix LiveView, the family's CI gates vendored with their manifest, `ci/json_edge.exs` with an empty allowlist, the dependency, generic-runtime, not-carried-over and pure-Elixir guards, surfex, and the extla model harness (macaw_live#7).
- The supervisor, the clock, the page and mounting: `Macaw.Live.Supervisor` with its children under the host's name and its options as faults, `Macaw.Live.Clock` with `.System` and `.Manual`, `%Macaw.Live.Page{}` in the socket's private data and `%Macaw.Live.Mounted{}` in its assigns, and `Macaw.Live.mount/3` and `mount!/3` answering every fault at once in the stated order (macaw_live#8).
