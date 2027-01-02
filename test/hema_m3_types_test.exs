defmodule Hema.M3TypesTest do
  use ExUnit.Case, async: false

  alias Hema.Effects

  describe "core scalar, atom, binary, and UTF-8 string codecs" do
    test "booleans strictly accept true/false and reject non-booleans" do
      assert Hema.TypesFixture.negate_bool(true) === false
      assert Hema.TypesFixture.negate_bool(false) === true

      assert_raise ArgumentError, fn -> Hema.TypesFixture.negate_bool(:yes) end
      assert_raise ArgumentError, fn -> Hema.TypesFixture.negate_bool(1) end
      assert_raise ArgumentError, fn -> Hema.TypesFixture.negate_bool("true") end
    end

    test "f64 decodes/encodes finite floats and rejects non-floats or non-finite results" do
      assert_in_delta Hema.TypesFixture.scale_f64(3.5, 2.0), 7.0, 1.0e-12
      assert_in_delta Hema.TypesFixture.scale_f64(-1.25, 4.0), -5.0, 1.0e-12

      assert_raise ArgumentError, fn -> Hema.TypesFixture.scale_f64(3, 2.0) end
      assert_raise ArgumentError, fn -> Hema.TypesFixture.scale_f64(:x, 2.0) end
      # Overflow to +Inf -> non-finite float rejected cleanly as badarg
      assert_raise ArgumentError, fn -> Hema.TypesFixture.scale_f64(1.0e308, 10.0) end
    end

    test "atoms and existing_atoms support UTF-8 and guard atom table" do
      assert Hema.TypesFixture.echo_atom(:hema_ok) === :hema_ok
      assert Hema.TypesFixture.echo_atom(:"héma_utf8") === :"héma_utf8"
      assert Hema.TypesFixture.echo_atom(:"") === :""
      assert_raise ArgumentError, fn -> Hema.TypesFixture.echo_atom("not_an_atom") end

      assert Hema.TypesFixture.to_existing_atom("hema_ok") === :hema_ok

      assert_raise ArgumentError, fn ->
        Hema.TypesFixture.to_existing_atom("hema_atom_that_definitely_does_not_exist_999999")
      end
    end

    test "binaries preserve empty, NUL-containing, and large payloads" do
      assert Hema.TypesFixture.xor_binary(<<>>, 0x5A) === <<>>
      assert Hema.TypesFixture.xor_binary(<<0, 1, 255, 0x5A>>, 0x5A) === <<0x5A, 0x5B, 0xA5, 0>>

      large = :binary.copy(<<1, 2, 3, 4, 5, 6, 7, 8>>, 8192)
      xored = Hema.TypesFixture.xor_binary(large, 0xAA)
      assert byte_size(xored) == 65_536
      assert Hema.TypesFixture.xor_binary(xored, 0xAA) === large

      assert_raise ArgumentError, fn -> Hema.TypesFixture.xor_binary(:not_bin, 1) end
    end

    test "binary codecs round-trip sub-binaries across page boundaries" do
      bytes = :binary.copy(<<255, 0, 1, 128>>, 262_145)

      for n <- [0, 1, 31, 32, 33, 4095, 4096, 1_048_576] do
        payload = binary_part(bytes, 1, n)
        assert Hema.TypesFixture.xor_binary(payload, 0) === payload
        assert Hema.M5Fixture.iolist_xor([[], [payload]], 0) === payload
        assert Hema.TypesFixture.xor_slice(payload) === Hema.TypesFixture.iolist_xor_slice([[], [payload]])
      end

      assert Hema.TypesFixture.xor_slice(<<>>) === 0
      assert Hema.TypesFixture.xor_slice(<<1, 2, 4>>) === 7
      assert Hema.TypesFixture.upcase_direct(<<>>) === <<>>
      assert Hema.TypesFixture.upcase_direct("hello, hema 0.4!") === "HELLO, HEMA 0.4!"
      big = String.duplicate("abCD09!", 100_000)
      assert Hema.TypesFixture.upcase_direct(big) === String.upcase(big)
      assert_raise ArgumentError, fn -> Hema.TypesFixture.xor_slice(:not_a_binary) end
      assert_raise ArgumentError, fn -> Hema.TypesFixture.upcase_direct(123) end
    end

    test "UTF-8 strings handle multi-byte text and reject invalid UTF-8" do
      assert Hema.TypesFixture.greet_utf8("Hema") === "Hello, Hema!"
      assert Hema.TypesFixture.greet_utf8("Español 🩸 日本語") === "Hello, Español 🩸 日本語!"
      large = String.duplicate("Español 🩸 日本語 ", 500)
      assert Hema.TypesFixture.greet_utf8(large) === "Hello, " <> large <> "!"
      assert Hema.TypesFixture.greet_utf8("") === "Hello, !"

      assert_raise ArgumentError, fn -> Hema.TypesFixture.greet_utf8(<<0xFF, 0xFE>>) end
      assert_raise ArgumentError, fn -> Hema.TypesFixture.greet_utf8(:atom) end
    end
  end

  describe "compound codecs (tuples, lists, maps)" do
    test "tuples round-trip and reject wrong arity or element types" do
      assert Hema.TypesFixture.transform_tuple({"item", 21, true}) === {"item:ok", 42, false}
      assert_raise ArgumentError, fn -> Hema.TypesFixture.transform_tuple({"item", 21}) end
      assert_raise ArgumentError, fn -> Hema.TypesFixture.transform_tuple({"item", :bad, true}) end
      assert_raise ArgumentError, fn -> Hema.TypesFixture.transform_tuple([1, 2, 3]) end
    end

    test "lists round-trip, handle empty lists, and reject improper lists" do
      assert Hema.TypesFixture.double_list([]) === []
      assert Hema.TypesFixture.double_list([-5, 0, 21, 100]) === [-10, 0, 42, 200]

      assert_raise ArgumentError, fn -> Hema.TypesFixture.double_list([1 | 2]) end
      assert_raise ArgumentError, fn -> Hema.TypesFixture.double_list([1, :bad]) end
      assert_raise ArgumentError, fn -> Hema.TypesFixture.double_list({1, 2}) end
    end

    test "maps round-trip, handle empty maps, and reject invalid key/value types" do
      assert Hema.TypesFixture.map_increment(%{}, 10) === %{}
      assert Hema.TypesFixture.map_increment(%{"a" => 1, "b" => -5, "ñ" => 40}, 2) === %{
               "a" => 3,
               "b" => -3,
               "ñ" => 42
             }

      assert_raise ArgumentError, fn -> Hema.TypesFixture.map_increment(%{atom_key: 1}, 1) end
      assert_raise ArgumentError, fn -> Hema.TypesFixture.map_increment(%{"a" => :bad}, 1) end
      assert_raise ArgumentError, fn -> Hema.TypesFixture.map_increment([{"a", 1}], 1) end
    end
  end

  describe "BEAM resources (mutex safety + GC destructor)" do
    test "counter resource supports concurrent mutex-protected updates and rejects invalid refs" do
      ref = Hema.TypesFixture.counter_new(10, 0)
      assert is_reference(ref)
      assert Hema.TypesFixture.counter_get(ref) == 10
      assert Hema.TypesFixture.counter_add(ref, 5) == 15
      assert Hema.TypesFixture.counter_get(ref) == 15

      tasks =
        for _ <- 1..32 do
          Task.async(fn ->
            for _ <- 1..250 do
              Hema.TypesFixture.counter_add(ref, 1)
            end
          end)
        end

      Task.await_many(tasks, 15_000)
      assert Hema.TypesFixture.counter_get(ref) == 15 + 32 * 250

      assert_raise ArgumentError, fn -> Hema.TypesFixture.counter_get(make_ref()) end
      assert_raise ArgumentError, fn -> Hema.TypesFixture.counter_get(:not_a_ref) end
      assert_raise ArgumentError, fn -> Hema.TypesFixture.counter_add(ref, 9_223_372_036_854_775_807) end
    end

    test "BEAM GC invokes Blood resource destructor (dtor) deterministically" do
      ebin_dir = Path.dirname(:code.which(Hema.TypesFixture)) |> to_string()

      {out, status} =
        Hema.TestSupport.run_elixir(
          [
            "-pa",
            ebin_dir,
            "-e",
            """
            parent = self()
            pid = spawn(fn ->
              ref = Hema.TypesFixture.counter_new(1, 777)
              2 = Hema.TypesFixture.counter_add(ref, 1)
              send(parent, :created)
            end)
            mref = Process.monitor(pid)
            receive do :created -> :ok end
            receive do {:DOWN, ^mref, :process, ^pid, :normal} -> :ok end
            :erlang.garbage_collect()
            Process.sleep(50)
            IO.puts("GC_DONE")
            """
          ],
          15_000
        )

      assert status == 0, "Resource GC probe failed (status #{status}):\n#{out}"
      assert out =~ "HEMA_COUNTER_DTOR:777"
      assert out =~ "GC_DONE"
    end
  end

  describe "dirty schedulers, timeslicing, and effect-aware scheduling" do
    test "verifies scheduler types, dirty CPU, cooperative timeslicing, and auto dirty I/O" do
      assert Hema.TypesFixture.thread_type_normal() == 1
      assert Hema.TypesFixture.thread_type_dirty_cpu() == 2
      assert Hema.TypesFixture.thread_type_dirty_io() == 3

      # Cooperative timeslicing on normal scheduler (25% * 8 chunks = 200% -> yields >= 1)
      yielded = Hema.TypesFixture.cooperative_work(8)
      assert yielded >= 1

      # Pure CPU function explicitly scheduled on dirty CPU
      assert Hema.TypesFixture.pure_cpu_sum(1000) == 500_500

      # Effect-bearing Blood Fs function auto-scheduled on dirty I/O
      tmp = Path.join(System.tmp_dir!(), "hema_m3_io_#{System.unique_integer([:positive])}.txt")
      File.write!(tmp, "hello blood fs io!")

      try do
        assert Hema.TypesFixture.file_byte_count(tmp) == 18
        assert_raise ArgumentError, fn -> Hema.TypesFixture.file_byte_count("/nonexistent/hema_m3_path") end
      after
        File.rm(tmp)
      end

      # Verify generated hema_nif_gen.blood assigned ERL_NIF_DIRTY_JOB_IO_BOUND (flags: 2u32)
      # to file_byte_count via static Blood effect introspection!
      gen_src = File.read!(Path.expand("test/fixtures/hema_types/hema_nif_gen.blood"))
      assert gen_src =~ ~r/name: cstr_ptr\(c"file_byte_count"\),\s*arity: 1u32,\s*fptr: NifSymbols\.nif_file_byte_count_1\(\),\s*flags: 2u32/
    end

    test "Hema.Effects inspects Blood signatures and warns when I/O runs on :normal" do
      blood_bin = System.find_executable("blood")
      pkg_dir = Path.expand("test/fixtures/hema_types")

      assert {:ok, io_analysis} =
               Effects.inspect_function(blood_bin, pkg_dir, "hema_types.ops.file_byte_count")

      assert io_analysis.has_io? == true
      assert "std.sys.Fs" in io_analysis.io_effects
      assert {:dirty_io, []} = Effects.resolve_schedule(:auto, "hema_types.ops.file_byte_count", :file_byte_count, io_analysis)

      assert {:normal, [warning]} =
               Effects.resolve_schedule(:normal, "hema_types.ops.file_byte_count", :file_byte_count, io_analysis)

      assert warning =~ "std.sys.Fs"
      assert warning =~ ":dirty_io"

      # Pure CPU function has empty needs -> :auto picks :normal, proving why pure CPU work
      # STILL requires explicit :dirty_cpu or timeslicing!
      assert {:ok, cpu_analysis} =
               Effects.inspect_function(blood_bin, pkg_dir, "hema_types.ops.pure_cpu_sum")

      assert cpu_analysis.has_io? == false
      assert cpu_analysis.needs == []
      assert {:normal, []} = Effects.resolve_schedule(:auto, "hema_types.ops.pure_cpu_sum", :pure_cpu_sum, cpu_analysis)
    end
  end

  describe "Option<T>, :ok, and {:result, T} codecs" do
    test "options round-trip nil <-> .None and values <-> .Some(v), including nested lists" do
      assert Hema.TypesFixture.opt_inc(nil) === nil
      assert Hema.TypesFixture.opt_inc(41) === 42
      assert_raise ArgumentError, fn -> Hema.TypesFixture.opt_inc("bad") end

      assert Hema.TypesFixture.opt_list(["a", nil, "b"]) === ["a!", nil, "b!"]
      assert Hema.TypesFixture.opt_list([]) === []
      assert_raise ArgumentError, fn -> Hema.TypesFixture.opt_list([nil, 123]) end
    end

    test "returns: :ok and returns: {:result, T} map Blood fails effects to idiomatic Elixir tuples" do
      assert Hema.TypesFixture.noop_ok() === :ok

      assert Hema.TypesFixture.checked_add_result(20, 22) === {:ok, 42}

      assert Hema.TypesFixture.checked_add_result(9_223_372_036_854_775_807, 1) ===
               {:error, :overflow}

      assert Hema.TypesFixture.find_positive([-3, 0, 7, 9]) === {:ok, 7}
      assert Hema.TypesFixture.find_positive([-3, 0, -1]) === {:error, :not_found}

      assert Hema.TypesFixture.validate_non_empty("hema") === :ok
      assert Hema.TypesFixture.validate_non_empty("") === {:error, :malformed}

      tmp = Path.join(System.tmp_dir!(), "hema_res_io_#{System.unique_integer([:positive])}.txt")
      File.write!(tmp, "abc")

      try do
        assert Hema.TypesFixture.file_byte_count_result(tmp) === {:ok, 3}
        assert Hema.TypesFixture.file_byte_count_result("/nonexistent/hema_res_path") === {:error, :io_error}
      after
        File.rm(tmp)
      end
    end
  end
end
