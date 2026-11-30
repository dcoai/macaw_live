defmodule Macaw.Live.SupervisorTest do
  use ExUnit.Case, async: true

  alias Macaw.Live.Supervisor, as: Live

  doctest Macaw.Live.Supervisor

  defp unique, do: :"Elixir.Macaw.Live.SupervisorTest.L#{System.unique_integer([:positive])}"

  # live-proc-supervisor-rule
  @tag verifies: ["spec/01-processes.md#live-proc-supervisor-rule"]
  test "the supervisor starts its nine children under the host's name, nothing runs before a host starts it, and every bad option is a fault at once by key, start_link!/1 raising them; two supervisors of different names coexist in one test" do
    a = unique()
    b = unique()

    # Nothing runs before a host starts it: the library has no application callback.
    refute Live.running?(a)
    assert Application.spec(:macaw_live, :mod) in [nil, []]

    start_supervised!({Live, name: a, assets: {Macaw.Live.Test.Store, []}}, id: a)

    start_supervised!(
      {Live,
       name: b,
       notify: {Macaw.Live.Test.Notify, nil},
       assets: {Macaw.Live.Test.Unstarted, nil},
       proxy_cache: {Macaw.Live.Test.Unstarted, nil},
       renders: {Macaw.Live.Test.Unstarted, nil}},
      id: b
    )

    children = Supervisor.which_children(a) |> Enum.map(fn {_id, pid, _type, _mods} -> pid end)
    assert length(children) == 9

    for child <- [
          :registry,
          :topics,
          :cells,
          :owners,
          :tasks,
          :managers,
          :assets,
          :proxy_cache,
          :renders
        ] do
      assert is_pid(Process.whereis(Live.child(a, child))), "#{child} runs under #{inspect(a)}"
    end

    # The managers' tables' heir, which a derived output's table is handed to as well,
    # runs under macaw_data's supervisor of the managers.
    assert is_pid(Process.whereis(Live.child(a, :tables)))

    assert Enum.sort(children) ==
             Enum.sort(
               for c <- [
                     :registry,
                     :topics,
                     :cells,
                     :owners,
                     :tasks,
                     :managers,
                     :assets,
                     :proxy_cache,
                     :renders
                   ],
                   do: Process.whereis(Live.child(a, c))
             )

    # Without a store, a cache or a memo that needs a process, five.
    assert length(Supervisor.which_children(b)) == 6
    assert Live.running?(a) and Live.running?(b)

    assert Live.start_link(nope: 1, notify: :bad, owners: {String, nil}, assets: {NoSuch, 1}) ==
             {:error,
              [
                {[:assets], {:type, Macaw.Live.Assets.Store}},
                {[:name], :required},
                {[:nope], :unknown_key},
                {[:notify], {:type, Macaw.Live.Notify}},
                {[:owners], {:type, :via}}
              ]}

    assert Live.start_link(name: "x", proxy_cache: 3, renders: {String, nil}) ==
             {:error,
              [
                {[:name], {:type, :atom}},
                {[:proxy_cache], {:type, Macaw.Live.Proxy.Cache}},
                {[:renders], {:type, Macaw.Live.Renders}}
              ]}

    assert Live.start_link(:nope) == {:error, [{[], {:type, :keyword}}]}

    error = assert_raise ArgumentError, fn -> Live.start_link!(name: "x") end
    assert error.message =~ "name"
  end
end
