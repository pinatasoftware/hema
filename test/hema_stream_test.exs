defmodule Hema.StreamTest do
  use ExUnit.Case, async: true

  alias Hema.M5Fixture

  defp scores(target, remaining, credit) do
    case M5Fixture.score_step(target, remaining, credit) do
      -1 -> raise "send failed"
      0 -> :done
      next -> {:cont, next}
    end
  end

  test "lazy, reusable typed batches stop at demand and include a short final batch" do
    parent = self()

    step = fn target, remaining, credit ->
      send(parent, {:batch, target, remaining, credit})
      scores(target, remaining, credit)
    end

    stream = Hema.Stream.new(7, step, chunk_size: 3)
    assert Enum.take(stream, 0) == []
    refute_received {:batch, _, _, _}
    assert Enum.take(stream, 4) == for(i <- 7..4//-1, do: {:score, i})
    assert_received {:batch, first, 7, 3}
    assert_received {:batch, second, 4, 3}
    assert first != second
    refute Process.alive?(first)
    refute Process.alive?(second)
    refute_received {:batch, _, _, _}

    assert stream |> Stream.map(&elem(&1, 1)) |> Enum.to_list() == Enum.to_list(7..1//-1)

    for remaining <- [7, 4, 1] do
      assert_received {:batch, _, ^remaining, 3}
    end

    refute_received {:batch, _, _, _}
    assert Enum.to_list(Hema.Stream.new(0, &scores/3)) == []
  end

  test "rejects excess typed sends even on the final batch" do
    step = fn pid, _, credit ->
      true = M5Fixture.stream_events(pid, credit)
      :done
    end

    assert_raise ArgumentError, ~r/credit/, fn ->
      Enum.take(Hema.Stream.new(nil, step, chunk_size: 2), 1)
    end
  end

  test "rejects empty continuations and invalid results" do
    for result <- [{:cont, 1}, :ok, {:done, 0}] do
      step = fn _, state, _ -> if state == 0, do: result, else: :done end

      assert_raise ArgumentError, ~r/step/, fn ->
        Enum.to_list(Hema.Stream.new(0, step))
      end
    end
  end

  test "validates credit, step and option names at construction" do
    for opts <- [[chunk_size: 0], [chunk_size: -1], [chunk_size: 1.5], [size: 2]] do
      assert_raise ArgumentError, fn -> Hema.Stream.new(2, &scores/3, opts) end
    end

    for invalid <- [nil, &self/0] do
      assert_raise ArgumentError, fn -> Hema.Stream.new(2, invalid) end
    end
  end

  test "propagates failures and leaves unrelated messages intact" do
    parent = self()
    send(parent, :ping)
    send(parent, {:score, 1})
    marker = {:DOWN, make_ref(), :process, self(), :normal}
    send(parent, marker)

    step = fn pid, _, _ ->
      send(parent, {:worker, pid})
      true = M5Fixture.stream_events(pid, 1)
      M5Fixture.echo_u8(-1)
    end

    assert_raise ArgumentError, fn -> Enum.to_list(Hema.Stream.new(nil, step)) end
    assert_received {:worker, worker}
    refute Process.alive?(worker)
    refute M5Fixture.stream_events(worker, 1)
    assert_received :ping
    assert_received {:score, 1}
    assert_received ^marker
    refute_received _
  end

  test "preserves throws and exits including a killed worker" do
    assert catch_throw(Enum.to_list(Hema.Stream.new(nil, fn _, _, _ -> throw(:oops) end))) ==
             :oops

    assert catch_exit(Enum.to_list(Hema.Stream.new(nil, fn _, _, _ -> exit(:oops) end))) == :oops

    assert catch_exit(
             Enum.to_list(Hema.Stream.new(nil, fn _, _, _ -> Process.exit(self(), :kill) end))
           ) == :killed

    refute_received _
  end

  test "progress counts produced events in the consumer and can trigger cancellation" do
    parent = self()
    progress = fn total -> send(parent, {:progress, self(), total}) end

    cancelled? = fn ->
      receive do
        :cancel_scores -> true
      after
        0 -> false
      end
    end

    stream =
      Hema.Stream.new(5, &scores/3, chunk_size: 2, on_progress: progress, cancelled?: cancelled?)

    send(self(), :cancel_scores)
    assert Enum.to_list(stream) == []
    refute_received _
    assert Enum.to_list(stream) == for(i <- 5..1//-1, do: {:score, i})
    for n <- [2, 4, 5], do: assert_received({:progress, ^parent, ^n})

    assert stream
           |> Stream.each(fn
             {:score, 5} -> send(self(), :cancel_scores)
             _ -> :ok
           end)
           |> Enum.to_list() == [{:score, 5}, {:score, 4}]

    assert_received {:progress, ^parent, 2}
    refute_received _
  end

  test "consumer and progress errors happen after worker cleanup and stop demand" do
    parent = self()

    step = fn pid, remaining, credit ->
      send(parent, {:worker, pid})
      scores(pid, remaining, credit)
    end

    fail = fn _ -> raise "stop" end

    for opts <- [[], [on_progress: fail]] do
      stream = Hema.Stream.new(8, step, [chunk_size: 2] ++ opts)

      assert_raise RuntimeError, "stop", fn ->
        if opts == [], do: Enum.each(stream, fail), else: Enum.to_list(stream)
      end

      assert_received {:worker, worker}
      refute Process.alive?(worker)
      refute_received _
    end
  end

  test "rejects malformed callbacks and non-boolean cancellation" do
    for opts <- [[on_progress: true], [cancelled?: &inspect/1]] do
      assert_raise ArgumentError, fn -> Hema.Stream.new(2, &scores/3, opts) end
    end

    assert_raise ArgumentError, ~r/cancelled/, fn ->
      Hema.Stream.new(2, &scores/3, cancelled?: fn -> :no end) |> Enum.to_list()
    end
  end
end
