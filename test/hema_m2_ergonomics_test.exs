defmodule Hema.M2ErgonomicsTest do
  use ExUnit.Case, async: false

  alias Hema.{Codegen, Compiler, Config}

  @max_i64 9_223_372_036_854_775_807
  @min_i64 -9_223_372_036_854_775_808

  describe "use Hema pure-Blood codegen (Hema.CalcFixture)" do
    test "executes generated 0-arity, identity, checked math, and dirty CPU NIFs" do
      assert Hema.CalcFixture.constant_answer() == 42
      assert Hema.CalcFixture.identity({:calc, <<"pure_blood">>}) === {:calc, <<"pure_blood">>}
      assert Hema.CalcFixture.add(100, -58) == 42
      assert Hema.CalcFixture.sub(10, 52) == -42
      assert Hema.CalcFixture.mul(6, 7) == 42
      assert Hema.CalcFixture.dirty_add(1_000_000, 2_000_000) == 3_000_000

      assert_raise ArgumentError, fn -> Hema.CalcFixture.add(@max_i64, 1) end
      assert_raise ArgumentError, fn -> Hema.CalcFixture.sub(@min_i64, 1) end
      assert_raise ArgumentError, fn -> Hema.CalcFixture.mul(@max_i64, 2) end
      assert_raise ArgumentError, fn -> Hema.CalcFixture.add(:bad, 1) end
    end

    test "generated nested @c_fn firewall intercepts unexpected Blood traps" do
      assert Hema.CalcFixture.risky_div(84, 2) == 42

      caught =
        try do
          Hema.CalcFixture.risky_div(10, 0)
          :unexpected
        catch
          :error, {:blood_trap, code, msg} -> {:caught, code, msg}
        end

      assert {:caught, 2, msg} = caught
      assert msg =~ "division_by_zero"
      assert Hema.CalcFixture.risky_div(84, 2) == 42
    end

    test "coexists with Hema.Native and Hema.SafetyProbe using distinct auto-derived --rt-prefix" do
      # All three Blood cdylib libraries are loaded simultaneously in the same BEAM VM.
      assert Hema.Native.add(20, 22) == 42
      assert Hema.SafetyProbe.guarded_trap(0) == 777
      assert Hema.CalcFixture.mul(6, 7) == 42

      so_path = Path.expand("priv/native/libhema_calc.so")

      case :os.type() do
        {:unix, :darwin} ->
          {syms, 0} = System.cmd("nm", ["-gU", so_path])
          assert syms =~ " T _nif_init"
          assert syms =~ " T _hema_calc_last_trap_code"
          refute syms =~ " T _blood_last_trap_code"

        _ ->
          {syms, 0} = System.cmd("nm", ["-D", so_path])
          assert syms =~ " T nif_init"
          assert syms =~ " T hema_calc_last_trap_code"
          refute syms =~ " T blood_last_trap_code"
      end
    end
  end

  describe "incremental compilation" do
    test "skips rebuilding when sources and config are unchanged, and rebuilds when forced" do
      opts = [
        otp_app: :hema,
        package: :hema_calc,
        path: "test/fixtures/hema_calc",
        mode: :release,
        nifs: [
          {:identity, 1, kind: :identity},
          {:constant_answer, 0, blood: "hema_calc.ops.constant_answer", args: [], returns: :i64},
          {:add, 2, blood: "hema_calc.ops.add_i64", args: [:i64, :i64], returns: :i64, fails: :overflow},
          {:sub, 2, blood: "hema_calc.ops.sub_i64", args: [:i64, :i64], returns: :i64, fails: :overflow},
          {:mul, 2, blood: "hema_calc.ops.mul_i64", args: [:i64, :i64], returns: :i64, fails: :overflow},
          {:dirty_add, 2,
           blood: "hema_calc.ops.add_i64",
           args: [:i64, :i64],
           returns: :i64,
           fails: :overflow,
           schedule: :dirty_cpu},
          {:risky_div, 2, blood: "hema_calc.ops.risky_div", args: [:i64, :i64], returns: :i64}
        ]
      ]

      so_path = Path.expand("priv/native/libhema_calc.so")
      stat_before = File.stat!(so_path, time: :posix)

      assert {:cached, cfg} = Compiler.compile_package(Hema.CalcFixture, :hema, [], opts)
      assert Enum.any?(cfg.external_resources, &String.ends_with?(&1, "ops.blood"))
      assert Enum.any?(cfg.external_resources, &String.ends_with?(&1, "package.blood"))

      stat_after_cached = File.stat!(so_path, time: :posix)
      assert stat_after_cached.inode == stat_before.inode

      assert {:compiled, _cfg2} =
               Compiler.compile_package(
                 Hema.CalcFixture,
                 :hema,
                 [],
                 Keyword.put(opts, :force_rebuild?, true)
               )

      assert {:cached, _cfg3} = Compiler.compile_package(Hema.CalcFixture, :hema, [], opts)
    end
  end

  describe "config and diagnostics validation" do
    test "derives and validates Blood --rt-prefix rules" do
      assert Config.derive_rt_prefix("my-lib.v1") == "hema_my_lib_v1"
      assert Config.derive_rt_prefix("blood") == "hema_blood"

      long_prefix = Config.derive_rt_prefix("very_long_package_name_exceeding_thirty_two_bytes")
      assert byte_size(long_prefix) <= 32
      assert Config.validate_rt_prefix!(long_prefix) == long_prefix

      assert_raise ArgumentError, fn -> Config.validate_rt_prefix!("bad_trailing_") end
      assert_raise ArgumentError, fn -> Config.validate_rt_prefix!("1starts_with_digit") end
      assert_raise ArgumentError, fn -> Config.validate_rt_prefix!(String.duplicate("a", 33)) end
    end

    test "reports clear errors for missing blood binary, missing package, or invalid NIF specs" do
      assert_raise RuntimeError, ~r/Configured Blood compiler binary does not exist/, fn ->
        Compiler.compile_package(Hema.Native, :hema, [],
          otp_app: :hema,
          package: :hema_native,
          path: "native/hema_native",
          blood: {:bin, "/nonexistent/blood"}
        )
      end

      assert_raise RuntimeError, ~r/could not find Blood package/, fn ->
        Compiler.compile_package(Hema.Native, :hema, [],
          otp_app: :hema,
          package: :missing_pkg,
          path: "native/does_not_exist"
        )
      end

      assert_raise ArgumentError, ~r/Duplicate Hema NIF entries/, fn ->
        Codegen.normalize_nifs!([
          {:add, 2, blood: "a.b", args: [:i64, :i64], returns: :i64},
          {:add, 2, blood: "a.b", args: [:i64, :i64], returns: :i64}
        ])
      end

      assert_raise ArgumentError, ~r/length\(args\)/, fn ->
        Codegen.normalize_nifs!([
          {:add, 2, blood: "a.b", args: [:i64], returns: :i64}
        ])
      end
    end
  end
end
