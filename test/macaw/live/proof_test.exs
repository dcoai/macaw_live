defmodule Macaw.Live.ProofTest do
  # The socketless path of a contained cell (spec/01 §3.3): before the socket connects no
  # cell process exists, and Macaw.Live.Proof.contained/4 builds the value and proves its
  # render in one bounded process.
  use ExUnit.Case, async: true

  import Macaw.Live.Test.Host
  import ExUnit.CaptureLog

  alias Macaw.Live.Proof
  alias Macaw.Live.Test.Fixtures

  setup :start_live

  # live-proc-proof-socketless
  @tag verifies: ["spec/01-processes.md#live-proc-proof-socketless"]
  test "before the socket connects, a contained component raising in init, a transition or render is drawn crashed and the HTTP request answers the page; the value a proof answers equals the transitions folded in render/3's order",
       context do
    socketless(context)
  end

  defp socketless(context) do
    capture_log(fn ->
      html = static(context, [{:contained_crash, []}])
      notice = Macaw.Component.Drawn.render(:crashed, nil) |> Phoenix.HTML.safe_to_string()

      for fail <- ~w(init delivery size render),
          do: assert(html =~ ~s(id="contained_crash-#{fail}">#{notice}</div>))

      assert html =~ "<p>Still: 3 rows at "
      refute html =~ "secret"
    end)

    # The value a proof answers is render/3's: init, each delivery in slot order, each
    # bound value in name order, then the size.
    {:ok, validated} =
      Macaw.Surface.validate(
        Fixtures.surface(:contained),
        Fixtures.registry(),
        Fixtures.sources()
      )

    {:ok, state} = Macaw.State.new(validated)
    env = [sources: Fixtures.sources(), ceiling: 1_000, now: Fixtures.now(), state: state]
    fetched = Macaw.Surface.fetch(validated, env)
    renv = [now: Fixtures.now(), state: state]
    {:ok, built} = Macaw.Surface.cell(validated, "tally", fetched, renv)

    {:ok, spec} =
      Macaw.Surface.cell(validated, "tally", fetched, renv ++ [values: %{"tally" => nil}])

    inputs = %{
      settings: validated.cells["tally"].settings,
      context: spec.assigns.context,
      deliveries: fetched["tally"].deliveries,
      bound: %{"label" => "Hello", "mode" => "ok"},
      size: spec.assigns.context.size,
      assigns: Map.take(spec.assigns, [:context, :settings, :declarations, :drawn])
    }

    assert {:ok, value, iodata} = Proof.contained(spec.module, spec.kind, inputs)
    assert value == built.assigns.value

    assert value.log == [
             :init,
             {:delivery, "rows", 3},
             {:bound, "label", "Hello"},
             {:bound, "mode", "ok"},
             {:size, spec.assigns.context.size}
           ]

    assert IO.iodata_to_binary(iodata) =~ "<p>Hello: 3 rows at "

    # A raise in init, a transition or the render is a crash with the exception's module.
    capture_log(fn ->
      for fail <- ~w(init delivery size render) do
        failing = put_in(inputs.settings["fail"], fail)

        assert Proof.contained(spec.module, spec.kind, failing) ==
                 {:crashed, {:raised, ArgumentError}}
      end
    end)
  end
end
