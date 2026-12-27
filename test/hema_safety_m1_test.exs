defmodule Hema.SafetyM1Test do
  use ExUnit.Case, async: false

  defp probe_lib_path do
    :hema
    |> Application.app_dir("priv/native/libhema_safety_probe")
    |> String.to_charlist()
  end

  describe "M1 trap interception" do
    test "unguarded Blood trap returning 0 (THE_NON_VALUE) wedges disposable BEAM until timeout" do
      lib_path = to_string(probe_lib_path())

      {_out, status} =
        System.cmd(
          "timeout",
          [
            "--foreground",
            "-k",
            "1s",
            "3s",
            "elixir",
            "-e",
            """
            defmodule Hema.SafetyProbe do
              @on_load :load_nif
              def load_nif, do: :erlang.load_nif(#{inspect(String.to_charlist(lib_path))}, 0)
              def unguarded_trap, do: :erlang.nif_error(:nif_not_loaded)
              def guarded_trap(_k), do: :erlang.nif_error(:nif_not_loaded)
              def arena_work(_n), do: :erlang.nif_error(:nif_not_loaded)
              def arena_dirty_cpu(_n), do: :erlang.nif_error(:nif_not_loaded)
              def arena_dirty_io(_n), do: :erlang.nif_error(:nif_not_loaded)
              def scheduler_type_normal, do: :erlang.nif_error(:nif_not_loaded)
              def scheduler_type_dirty_cpu, do: :erlang.nif_error(:nif_not_loaded)
              def scheduler_type_dirty_io, do: :erlang.nif_error(:nif_not_loaded)
              def thread_enter_leave_probe, do: :erlang.nif_error(:nif_not_loaded)
            end
            Hema.SafetyProbe.unguarded_trap()
            """
          ],
          stderr_to_stdout: true
        )

      # Returning 0 (THE_NON_VALUE) without a pending exception never returns normally.
      assert status != 0
    end

    test "nested @c_fn firewall intercepts Blood traps and raises {:blood_trap, code, msg}" do
      assert Hema.SafetyProbe.guarded_trap(0) == 777

      cases = [
        {1, 1, "integer_overflow"},
        {2, 2, "division_by_zero"},
        {3, 4, "bounds_check"},
        {4, 9, "assertion_failed"},
        {5, 1, "integer_overflow"}
      ]

      for {kind, expected_code, expected_substr} <- cases do
        result =
          try do
            {:returned, Hema.SafetyProbe.guarded_trap(kind)}
          catch
            :error, {:blood_trap, code, msg} -> {:caught, code, msg}
          end

        assert {:caught, ^expected_code, msg} = result
        assert is_binary(msg)
        assert msg =~ expected_substr

        # VM and scheduler thread remain completely healthy immediately after trap recovery.
        assert Hema.SafetyProbe.guarded_trap(0) == 777
      end
    end
  end

  describe "M1 foreign threads, arenas, dirty schedulers, and coexistence" do
    test "verifies normal, dirty CPU, and dirty I/O schedulers plus blood_thread_enter/leave" do
      assert Hema.SafetyProbe.scheduler_type_normal() == 1
      assert Hema.SafetyProbe.scheduler_type_dirty_cpu() == 2
      assert Hema.SafetyProbe.scheduler_type_dirty_io() == 3
      assert Hema.SafetyProbe.thread_enter_leave_probe() == 0
    end

    test "coexists with Hema.Native under concurrent arena allocations and caught traps" do
      expected = Hema.SafetyProbe.arena_work(256)
      assert Hema.SafetyProbe.arena_dirty_cpu(256) == expected
      assert Hema.SafetyProbe.arena_dirty_io(256) == expected

      tasks =
        for worker <- 1..32 do
          Task.async(fn ->
            for i <- 1..150 do
              ^expected = Hema.SafetyProbe.arena_work(256)
              ^expected = Hema.SafetyProbe.arena_dirty_cpu(256)
              ^expected = Hema.SafetyProbe.arena_dirty_io(256)
              sum = worker + i
              ^sum = Hema.Native.add(worker, i)

              if rem(i, 5) == 0 do
                {:caught, 1} =
                  try do
                    Hema.SafetyProbe.guarded_trap(5)
                    :unexpected
                  catch
                    :error, {:blood_trap, code, _msg} -> {:caught, code}
                  end
              end
            end

            :ok
          end)
        end

      results = Task.await_many(tasks, 30_000)
      assert Enum.all?(results, &(&1 == :ok))
    end
  end

  describe "M1 reload refusal and unload lifecycle" do
    test "refuses reload, runs unload callback on purge, and unmaps .so in disposable BEAM" do
      lib_path = to_string(probe_lib_path())

      {out, status} =
        System.cmd(
          "timeout",
          [
            "--foreground",
            "-k",
            "2s",
            "15s",
            "elixir",
            "-e",
            """
            lib_path = #{inspect(String.to_charlist(lib_path))}
            [{Hema.SafetyProbe, bin}] =
              Code.compile_quoted(quote do
                defmodule Hema.SafetyProbe do
                  def init_nif(path, info), do: :erlang.load_nif(path, info)
                  def unguarded_trap, do: :erlang.nif_error(:nif_not_loaded)
                  def guarded_trap(_k), do: :erlang.nif_error(:nif_not_loaded)
                  def arena_work(_n), do: :erlang.nif_error(:nif_not_loaded)
                  def arena_dirty_cpu(_n), do: :erlang.nif_error(:nif_not_loaded)
                  def arena_dirty_io(_n), do: :erlang.nif_error(:nif_not_loaded)
                  def scheduler_type_normal, do: :erlang.nif_error(:nif_not_loaded)
                  def scheduler_type_dirty_cpu, do: :erlang.nif_error(:nif_not_loaded)
                  def scheduler_type_dirty_io, do: :erlang.nif_error(:nif_not_loaded)
                  def thread_enter_leave_probe, do: :erlang.nif_error(:nif_not_loaded)
                end
              end)

            mapped? = fn -> File.read!("/proc/self/maps") |> String.contains?("libhema_safety_probe.so") end
            false = mapped?.()
            :ok = Hema.SafetyProbe.init_nif(lib_path, 1)
            {:error, {:reload, _}} = Hema.SafetyProbe.init_nif(lib_path, 1)
            true = mapped?.()
            _ = Hema.SafetyProbe.arena_work(64)

            {:module, Hema.SafetyProbe} = :code.load_binary(Hema.SafetyProbe, ~c"nofile", bin)
            _ = :code.purge(Hema.SafetyProbe)
            _ = :code.delete(Hema.SafetyProbe)
            _ = :code.purge(Hema.SafetyProbe)
            false = mapped?.()
            IO.puts("UNLOAD_LIFECYCLE_OK")
            """
          ],
          stderr_to_stdout: true
        )

      assert status == 0, "Disposable unload lifecycle probe failed (status #{status}):\n#{out}"
      assert out =~ "HEMA_PROBE_UNLOAD_CALLED"
      assert out =~ "UNLOAD_LIFECYCLE_OK"
    end
  end
end
