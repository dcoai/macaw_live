defmodule Macaw.Live.TestSupportTest do
  # The test infrastructure holds what the suites rely on (spec/00 §3, spec/07 §0).
  use ExUnit.Case, async: true

  alias Macaw.Live.Test.{Model, Total, Work}

  test "a counted run is stable: two counts of one function agree within 0.5%" do
    fun = fn -> Enum.reduce(1..20_000, 0, &(&1 + &2)) end
    {a, 200_010_000} = Work.reductions(fun)
    {b, 200_010_000} = Work.reductions(fun)
    assert abs(a - b) / max(a, b) < 0.005
  end

  test "totality is observed without a try: a value, or the raise it ended with" do
    assert Total.answer(&Kernel.+/2, [1, 2]) == {:value, 3}

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:raised, %ArithmeticError{}} = Total.answer(&Kernel.+/2, [1, :a])
    end)

    assert Total.assert_error({:error, [:fault]}) == {:error, [:fault]}
  end

  test "the model harness checks every ordering and finds a broken one" do
    assert Model.assert_holds(Model.Probe).status == :ok

    broken = Model.check(Model.Probe, %{constants: %{keep_newest: false}})
    assert broken.status == :violation
    assert ExTLA.Trace.format(broken.violation) =~ "never_older"
  end
end
