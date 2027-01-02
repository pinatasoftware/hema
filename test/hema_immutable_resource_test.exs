defmodule Hema.ImmutableResourceTest do
  use ExUnit.Case, async: true

  alias Hema.Codegen

  test "immutable Copy resource omits mutex from box, alloc, read, and dtor" do
    source =
      Codegen.generate(
        Hema.ImmDemo,
        "imm_demo",
        [
          {:new_cfg, 1, blood: "imm_demo.ops.new_cfg", args: [:i64], returns: {:new_resource, :cfg}},
          {:get_cfg, 1, blood: "imm_demo.ops.get_cfg", args: [{:resource, :cfg}], returns: :i64}
        ],
        [{:cfg, blood_type: "imm_demo.ops.Cfg", immutable: true}]
      )

    assert source =~ ~r/priv struct ResBox_cfg \{\s+data: imm_demo\.ops\.Cfg\s+\}/
    refute source =~ "ErtsCall.mutex_create("
    refute source =~ "ErtsCall.mutex_lock("
    refute source =~ "ErtsCall.mutex_destroy("
  end

  test "immutable owned resource omits mutex and claims via try_box_claim" do
    source =
      Codegen.generate(
        Hema.ImmOwnedDemo,
        "imm_owned",
        [
          {:new_tbl, 0, blood: "imm_owned.ops.new_tbl", args: [], returns: {:new_resource, :tbl}},
          {:get_tbl, 2,
           blood: "imm_owned.ops.get_tbl", args: [{:resource, :tbl}, :binary_slice], returns: :u64}
        ],
        [{:tbl, blood_type: "imm_owned.ops.Tbl", owned: true, immutable: true}]
      )

    assert source =~ ~r/priv struct ResBox_tbl \{\s+handle: u64\s+\}/
    assert source =~ "std.hot.try_box_claim<imm_owned.ops.Tbl>"
    assert source =~ ".Busy => {}"
    assert source =~ ".Invalid => {"
    refute source =~ "ErtsCall.mutex_create("
    refute source =~ "ErtsCall.mutex_lock("
    refute source =~ "ErtsCall.mutex_destroy("
  end

  test "rejects :resource_mut and duplicate owned immutable resource args at compile time" do
    assert_raise ArgumentError, ~r/immutable: true/, fn ->
      Codegen.normalize_nifs!(
        [{:bad, 1, blood: "m.f", args: [{:resource_mut, :cfg}], returns: :i64}],
        [{:cfg, blood_type: "m.Cfg", immutable: true}]
      )
    end

    assert_raise ArgumentError, ~r/cannot appear more than once/, fn ->
      Codegen.normalize_nifs!(
        [{:bad, 2, blood: "m.f", args: [{:resource, :tbl}, {:resource, :tbl}], returns: :i64}],
        [{:tbl, blood_type: "m.Tbl", owned: true, immutable: true}]
      )
    end
  end

  test "immutable Copy resource supports concurrent lock-free reads and rejects wrong refs" do
    ref = Hema.TypesFixture.imm_counter_new(1234, 0)
    assert Hema.TypesFixture.imm_counter_get(ref) == 1234

    tasks =
      for _ <- 1..16 do
        Task.async(fn ->
          for _ <- 1..1_000, do: assert(Hema.TypesFixture.imm_counter_get(ref) == 1234)
        end)
      end

    Enum.each(tasks, &Task.await(&1, 10_000))
    assert_raise ArgumentError, fn -> Hema.TypesFixture.imm_counter_get(:not_a_ref) end
  end
end
