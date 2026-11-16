# The raises macaw_live keeps, read by ci/raises.exs (dco-tek/macaw/macaw#243, spec/00
# §3). Each entry names one function that raises, its class and why:
#
#   %{at: {Module, :fun, arity}, class: :bang | :compile | :mix_task | :invariant, reason: "..."}
#
# A raise outside the list fails the check, and so does an entry that matches no raise.
# Only the bang twins a host calls at boot raise (spec/00 §3).
[]
