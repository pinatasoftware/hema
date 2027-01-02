defmodule Hema.TrapFreeTest do
  use ExUnit.Case, async: true

  alias Hema.Codegen

  test "trap_free: true generates a single @c_fn without inner trampoline or cdylib_last_trap" do
    source =
      Codegen.generate(
        Hema.FastCalc,
        "fast_calc",
        [
          {:add, 2,
           blood: "fast_calc.ops.add_i64",
           args: [:i64, :i64],
           returns: :i64,
           fails: :overflow,
           trap_free: true}
        ]
      )

    assert source =~ "fast_calc.ops.add_i64(arg_0, arg_1)?"
    refute source =~ "hema_gen_add_2_inner"
    refute source =~ "ErtsCall.run_nif_inner("
    refute source =~ "BloodRtHooks.cdylib_last_trap()"
  end

  test "trap_free: false (default) preserves the nested @c_fn trap firewall" do
    source =
      Codegen.generate(
        Hema.SafeCalc,
        "safe_calc",
        [{:add, 2, blood: "safe_calc.ops.add_i64", args: [:i64, :i64], returns: :i64}]
      )

    assert source =~ "hema_gen_add_2_inner"
    assert source =~ "ErtsCall.run_nif_inner("
    assert source =~ "BloodRtHooks.cdylib_last_trap()"
  end

  test "validates trap_free is a boolean" do
    assert_raise ArgumentError, ~r/:trap_free must be a boolean/, fn ->
      Codegen.normalize_nifs!([
        {:add, 2, blood: "m.add", args: [:i64, :i64], returns: :i64, trap_free: :yes}
      ])
    end
  end

  test "trap_free runtime NIF computes results and handles overflow and badarg cleanly" do
    assert Hema.TypesFixture.fast_add(20, 22) == 42
    assert Hema.TypesFixture.fast_add(-100, 37) == -63
    assert_raise ArgumentError, fn -> Hema.TypesFixture.fast_add(9_223_372_036_854_775_807, 1) end
    assert_raise ArgumentError, fn -> Hema.TypesFixture.fast_add(:nope, 1) end
  end
end
