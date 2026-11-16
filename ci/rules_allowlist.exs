# The uses of a call spec/00 §4.4 bans that macaw_live keeps, read by ci/rules.exs
# (dco-tek/macaw/macaw#280). Each use names the file, the call, how many sites it allows,
# and why; a test_code entry names a file under lib/ that is test code that ships:
#
#   %{file: "test/x_test.exs", call: "Process.sleep", count: 1, reason: "..."}
#   %{test_code: "lib/x/conformance.ex", reason: "..."}
#
# More or fewer sites than `count` fail the check, so the list shrinks as uses go.
[
  %{
    test_code: "lib/macaw/live/clock/manual.ex",
    reason:
      "the manual clock (spec/01 §7) ships in lib/ so a host's tests drive every debounce, tick, backoff and timeout without sleeping"
  }
]
