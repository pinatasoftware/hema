defmodule Hema.M4PlatformTest do
  use ExUnit.Case, async: false

  alias Hema.{Codegen, Compiler, Config}

  describe "cross-platform target configuration and codegen" do
    test "resolves platform shared library extensions for Linux, macOS, and Windows triples" do
      assert Config.shared_lib_ext("x86_64-unknown-linux-gnu") == ".so"
      assert Config.shared_lib_ext("aarch64-unknown-linux-gnu") == ".so"
      assert Config.shared_lib_ext("aarch64-apple-darwin") == ".so"
      assert Config.shared_lib_ext("x86_64-pc-windows-msvc") == ".dll"
    end

    test "generated Blood code uses target-aware rtld_default() for Linux and macOS" do
      src =
        Codegen.generate(
          Hema.DummyMod,
          "dummy_pkg",
          [{:add, 2, blood: "dummy_pkg.ops.add", args: [:i64, :i64], returns: :i64}]
        )

      assert src =~ "if std.os.target() is .MacOs { 0xFFFF_FFFF_FFFF_FFFEu64 } else { 0u64 }"
      assert src =~ "LibcAlloc.dlsym(rtld_default(),"
    end

    test "explicit host --target triple compiles cleanly and alters fingerprint" do
      base_opts = [
        otp_app: :hema,
        package: :hema_native,
        path: "native/hema_native",
        mode: :release
      ]

      cfg_host = Config.from(Hema.Native, :hema, [], base_opts)
      cfg_explicit = Config.from(Hema.Native, :hema, [], Keyword.put(base_opts, :target, "x86_64-unknown-linux-gnu"))

      pkg_dir = Path.expand("native/hema_native")
      files = Compiler.collect_source_files(pkg_dir)
      fp_host = Compiler.compute_fingerprint(pkg_dir, files, cfg_host, "blood 0.0.24", "/tmp/a.so")
      fp_explicit = Compiler.compute_fingerprint(pkg_dir, files, cfg_explicit, "blood 0.0.24", "/tmp/a.so")
      assert fp_host != fp_explicit

      assert {:compiled, _} =
               Compiler.compile_package(
                 Hema.Native,
                 :hema,
                 [],
                 Keyword.merge(base_opts, target: "x86_64-unknown-linux-gnu", force_rebuild?: true)
               )
    end
  end

  describe "precompiled artifact loading (skip_compilation?: true)" do
    test "loads a precompiled Blood .so without invoking blood compiler" do
      src_so = Path.expand("priv/native/libhema_calc.so")
      assert File.regular?(src_so)

      precompiled_so = Path.expand("priv/native/libhema_precompiled_calc.so")
      File.cp!(src_so, precompiled_so)
      Mix.Project.build_structure()

      ebin_dir = Path.dirname(:code.which(Hema)) |> to_string()

      try do
        {out, status} =
          System.cmd(
            "timeout",
            [
              "--foreground",
              "-k",
              "2s",
              "15s",
              "elixir",
              "-pa",
              ebin_dir,
              "-e",
              """
              defmodule Hema.CalcFixture do
                use Hema,
                  otp_app: :hema,
                  package: :hema_calc,
                  skip_compilation?: true,
                  blood: {:bin, "/nonexistent/blood_must_not_be_called"},
                  load_from: {:hema, "priv/native/libhema_precompiled_calc"}

                def identity(_term), do: :erlang.nif_error(:nif_not_loaded)
                def constant_answer, do: :erlang.nif_error(:nif_not_loaded)
                def add(_a, _b), do: :erlang.nif_error(:nif_not_loaded)
                def sub(_a, _b), do: :erlang.nif_error(:nif_not_loaded)
                def mul(_a, _b), do: :erlang.nif_error(:nif_not_loaded)
                def dirty_add(_a, _b), do: :erlang.nif_error(:nif_not_loaded)
                def risky_div(_a, _b), do: :erlang.nif_error(:nif_not_loaded)
              end

              42 = Hema.CalcFixture.add(20, 22)
              42 = Hema.CalcFixture.constant_answer()
              {:pre, <<"ok">>} = Hema.CalcFixture.identity({:pre, <<"ok">>})
              IO.puts("PRECOMPILED_LOAD_OK")
              """
            ],
            stderr_to_stdout: true
          )

        assert status == 0, "Precompiled NIF load failed (status #{status}):\n#{out}"
        assert out =~ "PRECOMPILED_LOAD_OK"
      after
        File.rm(precompiled_so)
      end
    end
  end
end
