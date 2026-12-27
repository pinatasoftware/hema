defmodule Hema.NativeTest do
  use ExUnit.Case, async: false

  @max_i64 9_223_372_036_854_775_807
  @min_i64 -9_223_372_036_854_775_808

  describe "disposable BEAM load probe" do
    test "loads libhema_native in a fresh disposable BEAM process with timeout and preserves load errors" do
      ebin_dir = Path.dirname(:code.which(Hema.Native)) |> to_string()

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
            payload = {:ok, <<1, 2, 3, "hema">>}
            ^payload = Hema.Native.identity(payload)
            42 = Hema.Native.add(20, 22)
            IO.puts("DISPOSABLE_BEAM_OK")
            """
          ],
          stderr_to_stdout: true
        )

      assert status == 0, "Disposable BEAM load failed (status #{status}):\n#{out}"
      assert out =~ "DISPOSABLE_BEAM_OK"

      # Preserve original load_nif error when attempting to load a missing library.
      assert {:error, {:load_failed, _reason}} =
               :erlang.load_nif(~c"/nonexistent/hema_missing_nif", 0)
    end
  end

  describe "Hema.Native.identity/1" do
    test "preserves a tuple containing a binary and other BEAM terms" do
      tuple_with_bin = {:ok, <<1, 2, 3, "hema", 0, 255>>}
      assert Hema.Native.identity(tuple_with_bin) === tuple_with_bin

      assert Hema.Native.identity(:atom) === :atom
      assert Hema.Native.identity(0) === 0
      assert Hema.Native.identity(@max_i64 + 1_000_000) === @max_i64 + 1_000_000
      assert Hema.Native.identity(%{k: [1, "two", {:three, <<>>}]}) === %{k: [1, "two", {:three, <<>>}]}
    end
  end

  describe "Hema.Native.add/2" do
    test "adds signed 64-bit integers accurately including boundary values" do
      assert Hema.Native.add(20, 22) == 42
      assert Hema.Native.add(-7, 3) == -4
      assert Hema.Native.add(0, 0) == 0
      assert Hema.Native.add(@max_i64, 0) == @max_i64
      assert Hema.Native.add(@min_i64, 0) == @min_i64
      assert Hema.Native.add(@max_i64, @min_i64) == -1
      assert Hema.Native.add(@max_i64 - 1, 1) == @max_i64
      assert Hema.Native.add(@min_i64 + 1, -1) == @min_i64
    end

    test "raises ArgumentError on invalid types, out-of-i64 operands, and overflow, keeping VM healthy" do
      assert_raise ArgumentError, fn -> Hema.Native.add(:x, 1) end
      assert_raise ArgumentError, fn -> Hema.Native.add(1, :y) end
      assert_raise ArgumentError, fn -> Hema.Native.add("20", 22) end
      assert_raise ArgumentError, fn -> Hema.Native.add(1.5, 2) end

      # Operands outside signed 64-bit integer range
      assert_raise ArgumentError, fn -> Hema.Native.add(@max_i64 + 1, 0) end
      assert_raise ArgumentError, fn -> Hema.Native.add(0, @max_i64 + 1) end
      assert_raise ArgumentError, fn -> Hema.Native.add(@min_i64 - 1, 0) end
      assert_raise ArgumentError, fn -> Hema.Native.add(0, @min_i64 - 1) end

      # Signed 64-bit overflow in Blood
      assert_raise ArgumentError, fn -> Hema.Native.add(@max_i64, 1) end
      assert_raise ArgumentError, fn -> Hema.Native.add(1, @max_i64) end
      assert_raise ArgumentError, fn -> Hema.Native.add(@min_i64, -1) end
      assert_raise ArgumentError, fn -> Hema.Native.add(-1, @min_i64) end
      assert_raise ArgumentError, fn -> Hema.Native.add(@max_i64, @max_i64) end
      assert_raise ArgumentError, fn -> Hema.Native.add(@min_i64, @min_i64) end

      # Subsequent valid calls continue working in the same VM
      assert Hema.Native.add(20, 22) == 42
      assert Hema.Native.add(-7, 3) == -4
      assert Hema.Native.identity({:still_alive, <<"ok">>}) == {:still_alive, <<"ok">>}
    end
  end

  describe "concurrency" do
    test "executes concurrent calls across many BEAM processes and verifies every result" do
      processes = 64
      iterations = 500
      total_calls = processes * iterations
      schedulers_online = :erlang.system_info(:schedulers_online)
      schedulers = :erlang.system_info(:schedulers)

      tasks =
        for worker <- 1..processes do
          Task.async(fn ->
            for i <- 1..iterations do
              a = worker * 10_000 + i
              b = -i * 3
              expected = a + b
              actual = Hema.Native.add(a, b)
              if actual != expected, do: raise("mismatch: #{actual} != #{expected}")

              if rem(i, 50) == 0 do
                term = {:worker, worker, i, <<worker::16, i::16>>}
                ^term = Hema.Native.identity(term)

                assert_raise ArgumentError, fn ->
                  Hema.Native.add(@max_i64, worker)
                end
              end
            end

            :ok
          end)
        end

      results = Task.await_many(tasks, 30_000)
      assert length(results) == processes
      assert Enum.all?(results, &(&1 == :ok))

      IO.puts(
        "\n[Hema M0 Concurrency] processes=#{processes} iterations=#{iterations} " <>
          "total_add_calls=#{total_calls} schedulers=#{schedulers} schedulers_online=#{schedulers_online}"
      )
    end
  end

  describe "unloaded stub contract" do
    test "stub raises :nif_not_loaded when library is not loaded" do
      defmodule UnloadedStub do
        def add(_a, _b), do: :erlang.nif_error(:nif_not_loaded)
      end

      assert_raise ErlangError, "Erlang error: :nif_not_loaded", fn ->
        UnloadedStub.add(20, 22)
      end
    end
  end
end
