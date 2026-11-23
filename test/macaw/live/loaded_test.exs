defmodule Macaw.Live.LoadedTest do
  # The node's code a supervisor loads before it starts (spec/01 §3.3, macaw_live#116,
  # #126, #128). These cases unload a module of the application and watch the code
  # server, so they run alone, `async: false`, after every async test: beside them, other
  # tests' supervisors load the same module, and a load landing between the case's delete
  # and purge fails `not_purged`, which the code server hands the case's own load too
  # (macaw_live#129).
  use ExUnit.Case, async: false

  import Macaw.Live.Test.Host

  # The proof's liveness bound of spec/01 §3.3: it times a render blocked, never its code
  # loading (the render test's keyed fixture drawn hung, under load, macaw_live#116).
  # live-proc-proof-loaded
  @tag verifies: ["spec/01-processes.md#live-proc-proof-loaded"]
  test "a supervisor loads its node's application code before it starts, so no proof's first call of a module waits on the code server past its liveness bound" do
    module = Macaw.Live.Test.Unloaded
    true = :code.delete(module)
    _purged = :code.purge(module)
    refute :erlang.module_loaded(module)

    start_live_with([])
    assert :erlang.module_loaded(module)
  end

  # The load at a supervisor's start, once the node's loadable code is loaded: it asks the
  # code server for no module. It asked again at every start for each module without
  # object code (hex's 123 under Mix), 85 ms of the code server's that every module load
  # of the node queued behind, and small tests timed out under load (macaw_live#126).
  test "a supervisor's start, once the node's loadable code is loaded, asks the code server to load no module, a module without object code among them" do
    :ok = Macaw.Live.Supervisor.loaded()
    me = self()

    loader =
      spawn(fn ->
        receive do: (:go -> :ok)
        :ok = Macaw.Live.Supervisor.loaded()
        send(me, :loaded)
      end)

    # The load's own processes too: `:code` reads object code in processes it spawns.
    :erlang.trace(loader, true, [:send, :set_on_spawn])
    send(loader, :go)
    await(:loaded)
    delivered = :erlang.trace_delivered(:all)
    await({:trace_delivered, :all, ^delivered})

    # `:code` sends the code server by its registered name.
    asked = for {:code_call, _pid, request} <- sent(:code_server), do: request
    assert Enum.all?(asked, &match?({:dir, {:lib_dir, _app}}, &1)), inspect(asked, limit: 5)
  end

  # Every message a traced process sent `to`, as the mailbox holds them now.
  defp sent(to) do
    receive do
      {:trace, _pid, :send, message, ^to} -> [message | sent(to)]
      {:trace, _pid, :send, _message, _other} -> sent(to)
    after
      0 -> []
    end
  end
end
