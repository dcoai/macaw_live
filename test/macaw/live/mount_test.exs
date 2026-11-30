defmodule Macaw.Live.MountTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Live.Test.{Fixtures, Total}
  alias Macaw.Live.{Mounted, Page}

  setup do
    live = :"Elixir.Macaw.Live.MountTest.L#{System.unique_integer([:positive])}"
    start_supervised!({Macaw.Live.Supervisor, name: live})
    %{live: live}
  end

  # A socket as LiveView gives one to mount/3: disconnected, with its lifecycle.
  defp socket, do: %Phoenix.LiveView.Socket{private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}}}

  defp env(live, extra \\ []) do
    {_surface, env} = Fixtures.mount(:status, live, %{}, extra)
    env
  end

  @show_keys [
    :sources,
    :registry,
    :ceiling,
    :width,
    :row_height,
    :timeout,
    :theme,
    :heading_level,
    :links,
    :state
  ]
  @runtime_keys [
    :live,
    :tick,
    :first_wait,
    :max_heap,
    :cell_timeout,
    :render_timeout,
    :render_reductions,
    :stale_after,
    :debounce,
    :clock,
    :navigation,
    :persistence,
    :host
  ]

  # An env value of each key, good or bad.
  defp value(live) do
    one_of([
      tuple({constant(:sources), member_of([%{}, :nope, Fixtures.sources()])}),
      tuple({constant(:registry), member_of([:nope, Fixtures.registry()])}),
      tuple({constant(:ceiling), member_of([0, -1, "x", 1_000])}),
      tuple({constant(:width), member_of([0, "w", 800])}),
      tuple({constant(:row_height), member_of([-3, 64])}),
      tuple({constant(:timeout), member_of([-1, :x, 100])}),
      tuple({constant(:heading_level), member_of([0, 9, 3])}),
      tuple({constant(:links), member_of([:x, [to: 1], [nope: 1, to: &Function.identity/1]])}),
      tuple({constant(:state), member_of([:x, nil])}),
      tuple({constant(:live), member_of([live, Nope.Live, "x"])}),
      tuple(
        {member_of([
           :tick,
           :first_wait,
           :max_heap,
           :cell_timeout,
           :render_timeout,
           :render_reductions
         ]), member_of([0, -2, :x, 10])}
      ),
      tuple({constant(:stale_after), member_of([0, nil, 5])}),
      tuple({constant(:debounce), member_of([-1, 0, :x])}),
      tuple({constant(:clock), member_of([:x, {String, nil}, {Macaw.Data.Clock.System, nil}])}),
      tuple({constant(:navigation), member_of([:x, {String, nil}])}),
      tuple(
        {constant(:persistence),
         member_of([
           nil,
           :x,
           [module: String],
           [module: Macaw.State.Persistence.Url],
           [module: Macaw.State.Persistence.Url, to: 1],
           [module: Macaw.State.Persistence.Session, bad: 1]
         ])}
      ),
      tuple({constant(:host), member_of([%{}, :x])}),
      tuple({constant(:now), constant(~U[2000-01-01 00:00:00Z])})
    ])
  end

  defp surface_arg do
    member_of([
      Fixtures.surface(:status),
      {:ok, Fixtures.surface(:wide)},
      {:error, [{[:name], :required}]},
      %{"name" => 3},
      [name: "attrs", cells: [{"test.label", []}]],
      [name: "bad", cells: [{"no.such", []}]],
      :nope
    ])
  end

  defp head({[key | _], _reason}), do: key
  defp head({[], _reason}), do: nil

  # live-proc-mount-faults
  @tag verifies: ["spec/01-processes.md#live-proc-mount-faults"]
  test "over generated surfaces and envs, mount/3 answers {:ok, socket} or every fault at once in the stated order, show/2's faults as show/2 words them, and starts, attaches and assigns nothing on a fault; mount!/3 raises them; it never raises on a document, a source map or an env value",
       context do
    mount_faults(context.live)
  end

  # The property's body, outside the test so its closures' names stay short.
  defp mount_faults(live) do
    tasks = Macaw.Live.Supervisor.child(live, :tasks)

    check all(
            surface <- surface_arg(),
            overrides <- list_of(value(live), max_length: 5),
            max_runs: 60
          ) do
      env = Keyword.merge(env(live), overrides)
      before = Task.Supervisor.children(tasks)

      case Total.assert_total(&Macaw.Live.mount/3, [socket(), surface, env]) do
        {:ok, socket} ->
          assert %Mounted{} = socket.assigns.macaw
          assert %Page{} = Page.get(socket)

        {:error, faults} ->
          assert faults != []
          assert Task.Supervisor.children(tasks) == before

          # show/2's keys come first, sorted as show/2 sorts them; the runtime's after.
          heads = Enum.map(faults, &head/1)
          shown = Enum.take_while(heads, &(&1 in @show_keys or &1 not in @runtime_keys))
          assert Enum.all?(heads -- shown, &(&1 in @runtime_keys or &1 not in @show_keys))

          error = assert_raise ArgumentError, fn -> Macaw.Live.mount!(socket(), surface, env) end
          assert error.message =~ "Macaw.Live.mount!/3"
      end
    end
  end

  test "mount/3 words show/2's env faults as show/2 does", %{live: live} do
    env =
      Keyword.merge(env(live), ceiling: 0, width: "w", timeout: -1, links: [to: 1], sources: :x)

    {:error, ours} = Macaw.Live.mount(socket(), Fixtures.surface(:status), env)
    {:error, show} = Macaw.Surface.show(Fixtures.surface(:status), Keyword.delete(env, :live))
    assert ours == show

    {:error, faults} =
      Macaw.Live.mount(
        socket(),
        [name: "s", cells: :x],
        Keyword.merge(env(live), live: Nope, debounce: -1, host: :x)
      )

    {:error, show} = Macaw.Surface.show([name: "s", cells: :x], [])
    assert Enum.take(faults, length(show)) == show

    assert Enum.drop(faults, length(show)) == [
             {[:live], {:not_running, Nope}},
             {[:debounce], {:type, :non_neg_integer}},
             {[:host], {:type, :map}}
           ]
  end

  test "a mount holds the page in private data and the render-stable surfaces in assigns, once per name",
       %{live: live} do
    {:ok, socket} = Macaw.Live.mount(socket(), Fixtures.surface(:status), env(live))
    {:ok, socket} = Macaw.Live.mount(socket, Fixtures.surface(:wide), env(live))

    page = Page.get(socket)
    assert Map.keys(page.surfaces) == ["status", "wide"]
    assert page.instances["status-label"] == {"status", "label"}
    refute Map.has_key?(socket.assigns, :page)

    assert Enum.map(socket.assigns.macaw.surfaces["status"].cells, & &1.instance) ==
             ~w(status-table_services status-label status-count_metrics status-count_services)

    assert Enum.sort(page.hooks) == [:handle_event, :handle_info]
    assert length(socket.private.lifecycle.handle_event) == 1

    assert Macaw.Live.mount(socket, Fixtures.surface(:status), env(live)) ==
             {:error, [{[:surface], {:mounted, "status"}}]}

    url = [module: Macaw.State.Persistence.Url, to: &Function.identity/1]

    again = Fixtures.surface({:status, "again"})

    assert Macaw.Live.mount(socket, again, env(live, persistence: url)) ==
             {:error, [{[:persistence, :module], :not_routed}]}

    socket = %{socket | router: Macaw.Live.Test.Router}
    {:ok, socket} = Macaw.Live.mount(socket, again, env(live, persistence: url))

    assert Enum.sort(Page.get(socket).hooks) == [:handle_event, :handle_info, :handle_params]
    assert length(socket.private.lifecycle.handle_params) == 1
  end
end
