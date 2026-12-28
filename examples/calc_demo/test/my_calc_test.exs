defmodule MyCalcTest do
  use ExUnit.Case, async: true

  test "README Quick Start examples work end-to-end" do
    assert MyCalc.Native.identity({:hello, <<"blood">>}) === {:hello, <<"blood">>}
    assert MyCalc.Native.add(20, 22) === {:ok, 42}
    assert MyCalc.Native.add(9_223_372_036_854_775_807, 1) === {:error, :overflow}

    assert MyCalc.Native.add_bang(20, 22) == 42

    assert_raise ArgumentError, fn ->
      MyCalc.Native.add_bang(9_223_372_036_854_775_807, 1)
    end

    assert_raise ArgumentError, fn ->
      MyCalc.Native.add(:not_an_int, 1)
    end

    assert MyCalc.Native.risky_div(84, 2) == 42

    caught =
      try do
        MyCalc.Native.risky_div(10, 0)
        :unexpected
      catch
        :error, {:blood_trap, code, msg} -> {:caught, code, msg}
      end

    assert {:caught, 2, msg} = caught
    assert msg =~ "division_by_zero"

    # VM remains healthy after trap
    assert MyCalc.Native.add(100, -58) === {:ok, 42}
  end

  test "README BEAM Resource example (MyApp.Store) works and coexists with MyCalc.Native" do
    ref = MyApp.Store.new(10)
    assert is_reference(ref)
    assert MyApp.Store.get(ref) == 10
    assert MyApp.Store.inc(ref, 5) == 15
    assert MyApp.Store.inc(ref, 27) == 42
    assert MyApp.Store.get(ref) == 42

    # Both Blood cdylib libraries coexist in the same BEAM VM
    assert MyCalc.Native.add(20, 22) === {:ok, 42}
  end
end
