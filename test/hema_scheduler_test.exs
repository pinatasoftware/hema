defmodule Hema.SchedulerTest do
  use ExUnit.Case, async: true

  alias Hema.{CalcFixture, Scheduler, TypesFixture}

  defp thread_type(size, threshold) do
    Scheduler.dispatch(
      size,
      threshold,
      &TypesFixture.thread_type_normal/0,
      &TypesFixture.thread_type_dirty_cpu/0
    )
  end

  test "the threshold is the first dirty size on the actual NIF threads" do
    assert thread_type(0, 1) == 1
    assert thread_type(1, 1) == 2
    assert thread_type(2, 1) == 2
    assert thread_type(0, 0) == 2
  end

  test "dispatch calls exactly one binding of add_i64 and passes through its result" do
    normal = fn ->
      send(self(), :normal)
      CalcFixture.add(20, 22)
    end

    dirty = fn ->
      send(self(), :dirty)
      CalcFixture.dirty_add(20, 22)
    end

    assert Scheduler.dispatch(1, 2, normal, dirty) == 42
    assert_received :normal
    refute_received _
    assert Scheduler.dispatch(2, 2, normal, dirty) == 42
    assert_received :dirty
    refute_received _
  end

  test "rejects invalid sizes and callbacks before dispatch" do
    for invalid <- [-1, 0.5, nil] do
      assert_raise ArgumentError, fn -> thread_type(invalid, 1) end
      assert_raise ArgumentError, fn -> thread_type(1, invalid) end
    end

    assert_raise ArgumentError, fn ->
      Scheduler.dispatch(0, 1, fn -> flunk() end, Function.identity(&abs/1))
    end
  end

  test "calibration warms up and samples the real operation, then caps normal dispatch" do
    probe = fn size ->
      send(self(), {:sample, CalcFixture.add(size, 1)})
    end

    threshold = Scheduler.calibrate([2, 8], probe, samples: 3, budget_us: 1_000_000_000)
    assert threshold == 9

    for expected <- [3, 3, 3, 3, 9, 9, 9, 9] do
      assert_received {:sample, ^expected}
    end

    refute_received _
    assert thread_type(8, threshold) == 1
    assert thread_type(9, threshold) == 2
  end

  test "validates the whole calibration before invoking the probe" do
    probe = fn _ -> flunk("invalid calibration ran") end

    for sizes <- [[], [1, -1], [1, 2.5], [2, 1], [1, 1], nil] do
      assert_raise ArgumentError, fn -> Scheduler.calibrate(sizes, probe) end
    end

    for options <- [
          [samples: 0],
          [samples: -1],
          [samples: 1.5],
          [budget_us: 0],
          [budget_us: nil],
          [budget: 1]
        ] do
      assert_raise ArgumentError, fn -> Scheduler.calibrate([0], probe, options) end
    end

    assert_raise ArgumentError, fn ->
      Scheduler.calibrate([1], Function.identity(fn -> :ok end))
    end
  end

  test "an over-budget first size sends all inputs to dirty CPU and stops probing" do
    # Force a lower bound well above one microsecond without assuming NIF speed.
    probe = fn 0 ->
      Process.sleep(2)
      CalcFixture.add(0, 1)
    end

    threshold = Scheduler.calibrate([0, 1], probe, samples: 2, budget_us: 1)
    assert threshold == 0
    assert thread_type(0, threshold) == 2
  end

  test "probe errors stop calibration immediately" do
    assert_raise ArgumentError, ~r/bad argument|argument error/i, fn ->
      Scheduler.calibrate([0], fn size -> CalcFixture.add(size, :bad) end)
    end
  end

  test "incremental native sum yields and resumes in the caller for every continuation" do
    # Compiled yield instructions report the enclosing function in running traces.
    session = :trace.session_create(:hema_yields, self(), [])

    try do
      task =
        Task.async(fn ->
          :trace.process(session, self(), true, [:running])
          caller = self()

          Scheduler.run({[10, 20, 12], 0}, fn
            {[], total} ->
              {:done, total}

            {[n | rest], total} ->
              assert self() == caller
              {:cont, {rest, CalcFixture.add(total, n)}}
          end)
        end)

      pid = task.pid
      assert Task.await(task) == {:done, 42}

      for _ <- 1..3 do
        assert_receive {:trace, ^pid, :out, {Scheduler, :resume, 3}}, 1000
        assert_receive {:trace, ^pid, :in, {Scheduler, :resume, 3}}, 1000
      end
    after
      :trace.session_destroy(session)
    end
  end

  test "cancellation checks before the first step and before resuming" do
    assert Scheduler.run(0, fn _ -> flunk() end, cancelled?: fn -> true end) == :cancelled

    step = fn 0 ->
      send(self(), :cancel)
      {:cont, 1}
    end

    cancelled? = fn ->
      receive do
        :cancel -> true
      after
        0 -> false
      end
    end

    assert Scheduler.run(0, step, cancelled?: cancelled?) == :cancelled
  end

  test "malformed callbacks and returns fail without continuing" do
    assert_raise ArgumentError, fn -> Scheduler.run(0, fn _ -> :cont end) end

    for bad <- [nil, fn -> :maybe end] do
      assert_raise ArgumentError, fn -> Scheduler.run(0, fn _ -> flunk() end, cancelled?: bad) end
    end

    assert_raise ArgumentError, fn -> Scheduler.run(0, Function.identity(fn -> :done end)) end
  end
end
