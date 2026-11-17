# The raises macaw_live keeps, read by ci/raises.exs (dco-tek/macaw/macaw#243, spec/00
# §3). Each entry names one function that raises, its class and why:
#
#   %{at: {Module, :fun, arity}, class: :bang | :compile | :mix_task | :invariant, reason: "..."}
#
# A raise outside the list fails the check, and so does an entry that matches no raise.
# Only the bang twins a host calls at boot raise (spec/00 §3).
[
  %{
    at: {Macaw.Live, :mount!, 3},
    class: :bang,
    reason: "mount/3's twin: raises the faults mount/3 answers, as an ArgumentError"
  },
  %{
    at: {Macaw.Live.Supervisor, :start_link!, 1},
    class: :bang,
    reason: "start_link/1's twin: raises the faults start_link/1 answers, as an ArgumentError"
  },
  %{
    at: {Macaw.Live.Assets.Plug, :options!, 1},
    class: :bang,
    reason:
      "options/1's twin, which the plug's init/1 calls at a host's boot: raises the faults options/1 answers, as an ArgumentError"
  },
  %{
    at: {Macaw.Live.Proxy, :config!, 1},
    class: :bang,
    reason:
      "config/1's twin, for a host's boot (and the proxy plug's init/1 given options): raises the faults config/1 answers, as an ArgumentError"
  },
  %{
    at: {Macaw.Live.Hooks, :module!, 1},
    class: :bang,
    reason:
      "module/1's twin, for a host's boot: raises the faults module/1 answers, as an ArgumentError"
  }
]
