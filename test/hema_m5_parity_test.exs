defmodule Hema.M5ParityTest do
  use ExUnit.Case, async: false

  alias Hema.{M5Fixture, M5User}

  @max_u64 18_446_744_073_709_551_615

  describe "full integer widths, Pid, Term, iolist, zero-copy subbinary, and std.Result<T, E>" do
    test "validates exact signed and unsigned integer bounds" do
      assert M5Fixture.sum_signed(-128, 32_767, 1_000_000) == -128 + 32_767 + 1_000_000

      assert M5Fixture.echo_i8(-128) == -128
      assert M5Fixture.echo_i8(127) == 127
      assert_raise ArgumentError, fn -> M5Fixture.echo_i8(-129) end
      assert_raise ArgumentError, fn -> M5Fixture.echo_i8(128) end

      assert M5Fixture.echo_i16(-32_768) == -32_768
      assert M5Fixture.echo_i16(32_767) == 32_767
      assert_raise ArgumentError, fn -> M5Fixture.echo_i16(32_768) end

      assert M5Fixture.echo_i32(-2_147_483_648) == -2_147_483_648
      assert M5Fixture.echo_i32(2_147_483_647) == 2_147_483_647
      assert_raise ArgumentError, fn -> M5Fixture.echo_i32(2_147_483_648) end

      assert M5Fixture.echo_u8(0) == 0
      assert M5Fixture.echo_u8(255) == 255
      assert_raise ArgumentError, fn -> M5Fixture.echo_u8(-1) end
      assert_raise ArgumentError, fn -> M5Fixture.echo_u8(256) end

      assert M5Fixture.echo_u16(65_535) == 65_535
      assert_raise ArgumentError, fn -> M5Fixture.echo_u16(65_536) end

      assert M5Fixture.echo_u32(4_294_967_295) == 4_294_967_295
      assert_raise ArgumentError, fn -> M5Fixture.echo_u32(4_294_967_296) end

      assert M5Fixture.echo_u64(0) == 0
      assert M5Fixture.echo_u64(@max_u64) == @max_u64
      assert_raise ArgumentError, fn -> M5Fixture.echo_u64(-1) end
      assert_raise ArgumentError, fn -> M5Fixture.echo_u64(@max_u64 + 1) end
    end

    test "round-trips local Pid and opaque Term pass-through" do
      me = self()
      assert M5Fixture.echo_pid(me) === me
      assert_raise ArgumentError, fn -> M5Fixture.echo_pid(:not_a_pid) end

      opaque = {:nested, %{ref: make_ref(), fun: fn x -> x end}}
      assert M5Fixture.pair_with_term("keep", opaque) === {"keep", opaque}
    end

    test "decodes arbitrary iolists and returns zero-copy subbinaries" do
      iodata = ["he", ?m, ["a", <<"!">>]]
      assert M5Fixture.iolist_xor(iodata, 0) === "hema!"
      xored = M5Fixture.iolist_xor(iodata, 0x5A)
      assert M5Fixture.iolist_xor(xored, 0x5A) === "hema!"
      assert_raise ArgumentError, fn -> M5Fixture.iolist_xor(:not_iodata, 0) end

      big = :binary.copy(<<"0123456789">>, 100)
      slice = M5Fixture.slice_window(big, 10, 5)
      assert slice === "01234"
      assert M5Fixture.slice_window(big, 0, 0) === ""
      assert_raise ArgumentError, fn -> M5Fixture.slice_window(big, 998, 10) end
    end

    test "encodes Blood std.Result<T, E> with arbitrary error payloads" do
      assert M5Fixture.parse_positive_result(21) === {:ok, 42}
      assert M5Fixture.parse_positive_result(0) === {:error, "value must be strictly positive"}
      assert M5Fixture.parse_positive_result(-5) === {:error, "value must be strictly positive"}
    end
  end

  describe "Elixir structs and Blood enums" do
    test "round-trips Elixir structs (%M5User{}) with nested enum fields and rejects invalid structs" do
      u = %M5User{name: "Ada", age: 36, favorite: :red}
      assert M5Fixture.promote_user(u) === %M5User{name: "Ada (vip)", age: 37, favorite: :green}

      # Rejects plain map missing __struct__ or wrong struct module
      assert_raise ArgumentError, fn ->
        M5Fixture.promote_user(%{name: "Ada", age: 36, favorite: :red})
      end

      assert_raise ArgumentError, fn ->
        M5Fixture.promote_user(%{__struct__: URI, name: "Ada", age: 36, favorite: :red})
      end

      assert_raise ArgumentError, fn ->
        M5Fixture.promote_user(%M5User{name: "Ada", age: 36, favorite: :purple})
      end
    end

    test "round-trips unit, single-payload, and multi-payload Blood enums" do
      assert M5Fixture.handle_event(:ping) === {:score, 1}
      assert M5Fixture.handle_event({:score, 7}) === {:score, 70}
      assert M5Fixture.handle_event({:click, 10, 20}) === {:click, 11, 19}

      assert_raise ArgumentError, fn -> M5Fixture.handle_event(:unknown) end
      assert_raise ArgumentError, fn -> M5Fixture.handle_event({:click, 10}) end
      assert_raise ArgumentError, fn -> M5Fixture.handle_event({:score, "bad"}) end
    end
  end

  describe "arbitrary non-Copy BEAM resources (owned: true via std.hot)" do
    test "stores Map<str, str> and Vec<str> across concurrent mutex-locked calls" do
      store = M5Fixture.kv_new(0)
      assert is_reference(store)
      assert M5Fixture.kv_get(store, "missing") === nil
      assert M5Fixture.kv_put(store, "lang", "blood") == 1
      assert M5Fixture.kv_get(store, "lang") === "blood"

      tasks =
        for worker <- 1..16 do
          Task.async(fn ->
            for i <- 1..25 do
              k = "w#{worker}_#{i}"
              v = "val_#{worker}_#{i}"
              _ = M5Fixture.kv_put(store, k, v)
              ^v = M5Fixture.kv_get(store, k)
            end

            :ok
          end)
        end

      Task.await_many(tasks, 15_000)
      assert M5Fixture.kv_log_len(store) == 1 + 16 * 25
      assert M5Fixture.kv_get(store, "w16_25") === "val_16_25"
    end

    test "BEAM GC invokes dtor and drops owned non-Copy Map/Vec state cleanly" do
      ebin_dir = Path.dirname(:code.which(Hema.M5Fixture)) |> to_string()

      {out, status} =
        Hema.TestSupport.run_elixir(
          [
            "-pa",
            ebin_dir,
            "-e",
            """
            parent = self()
            pid = spawn(fn ->
              s = Hema.M5Fixture.kv_new(999)
              1 = Hema.M5Fixture.kv_put(s, "k1", "v1")
              2 = Hema.M5Fixture.kv_put(s, "k2", "v2")
              send(parent, :created)
            end)
            mref = Process.monitor(pid)
            receive do :created -> :ok end
            receive do {:DOWN, ^mref, :process, ^pid, :normal} -> :ok end
            :erlang.garbage_collect()
            Process.sleep(50)
            IO.puts("KV_GC_DONE")
            """
          ],
          15_000
        )

      assert status == 0, "Owned resource GC probe failed (status #{status}):\n#{out}"
      assert out =~ "HEMA_KV_DTOR:999:2"
      assert out =~ "KV_GC_DONE"
    end
  end

  describe "async BEAM messaging (enif_send + OwnedEnv)" do
    test "streams typed enum messages from a dirty CPU Blood NIF to live BEAM processes and reports false for dead PIDs" do
      parent = self()

      receiver =
        spawn(fn ->
          msgs =
            for _ <- 1..4 do
              receive do
                msg -> msg
              after
                5_000 -> :timeout
              end
            end

          send(parent, {:received, msgs})
        end)

      assert M5Fixture.stream_events(receiver, 3) === true

      assert_receive {:received, [{:score, 1}, {:score, 2}, {:score, 3}, :ping]}, 5_000

      # Dead local PID -> enif_send returns false cleanly
      {dead_pid, mref} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^mref, :process, ^dead_pid, :normal}, 5_000
      assert M5Fixture.stream_events(dead_pid, 1) === false
    end
  end
end
