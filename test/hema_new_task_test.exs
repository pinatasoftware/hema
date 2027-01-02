defmodule Hema.NewTaskTest do
  use ExUnit.Case, async: true

  test "scaffolds a valid pure-Blood package and Elixir binding module that passes blood check" do
    tmp = Path.join(System.tmp_dir!(), "hema_new_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)

    try do
      files =
        Mix.Tasks.Hema.New.scaffold!(
          "demo_nif",
          [otp_app: :demo_app, module: "DemoApp.DemoNif"],
          tmp
        )

      assert files == [
               "native/demo_nif/package.blood",
               "native/demo_nif/ops.blood",
               "lib/demo_app/demo_nif.ex"
             ]

      manifest = File.read!(Path.join(tmp, "native/demo_nif/package.blood"))
      for symbol <- Hema.Codegen.required_ffi_symbols(), do: assert(manifest =~ inspect(symbol))
      assert manifest =~ ~s("memcpy")

      ex_src = File.read!(Path.join(tmp, "lib/demo_app/demo_nif.ex"))
      assert ex_src =~ "defmodule DemoApp.DemoNif do"
      assert ex_src =~ "otp_app: :demo_app"
      assert ex_src =~ "package: :demo_nif"
      assert ex_src =~ ~s|{:add, blood: "demo_nif.ops.add_i64"}|

      # Refuses to overwrite without --force
      assert_raise Mix.Error, ~r/already exists/, fn ->
        Mix.Tasks.Hema.New.scaffold!("demo_nif", [otp_app: :demo_app], tmp)
      end

      # Overwrites cleanly with --force
      assert length(
               Mix.Tasks.Hema.New.scaffold!(
                 "demo_nif",
                 [otp_app: :demo_app, force: true, no_module: true],
                 tmp
               )
             ) == 2

      # Generated Blood package type-checks cleanly with blood CLI
      blood_bin = System.find_executable("blood")
      assert is_binary(blood_bin)

      {out, status} =
        System.cmd(blood_bin, ["check"],
          cd: Path.join(tmp, "native/demo_nif"),
          stderr_to_stdout: true
        )

      assert status == 0, "blood check failed on scaffolded package:\n#{out}"
    after
      File.rm_rf!(tmp)
    end
  end

  test "rejects invalid package or module names" do
    assert_raise Mix.Error, ~r/snake_case/, fn ->
      Mix.Tasks.Hema.New.scaffold!("Bad-Name", [], System.tmp_dir!())
    end

    assert_raise Mix.Error, ~r/Invalid Elixir module name/, fn ->
      Mix.Tasks.Hema.New.scaffold!("good_name", [module: "not_camel"], System.tmp_dir!())
    end
  end
end
