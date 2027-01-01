defmodule Hema.Scheduler do
  @moduledoc """
  Opt-in CPU scheduling for paired Hema bindings.

  Bind the same Blood operation twice with identical codecs and arguments,
  once with `schedule: :normal` and once with `schedule: :dirty_cpu`.
  Pass delayed calls so that only the selected NIF runs. For example, given
  two bindings of a checksum operation and a threshold in bytes:

      Hema.Scheduler.dispatch(byte_size(data), 4096,
        fn -> Native.checksum(data) end,
        fn -> Native.dirty_checksum(data) end)

  The bindings determine the actual scheduler. Keep I/O operations on their
  existing scheduling path, including `schedule: :auto`.
  """

  @doc """
  Calls `normal` below the threshold and `dirty_cpu` at or above it.
  Size and threshold are nonnegative integers. Zero as a threshold always
  selects dirty CPU. The chosen call's result or exception passes through.
  """
  @spec dispatch(non_neg_integer(), non_neg_integer(), (-> result), (-> result)) :: result
        when result: term()
  def dispatch(size, threshold, normal, dirty_cpu) do
    unless is_integer(size) and size >= 0 and is_integer(threshold) and threshold >= 0 do
      raise ArgumentError, "size and threshold must be nonnegative integers"
    end

    unless is_function(normal, 0) and is_function(dirty_cpu, 0) do
      raise ArgumentError, "expected two zero-arity bindings"
    end

    if size < threshold, do: normal.(), else: dirty_cpu.()
  end

  @doc """
  Measures a caller-supplied pure probe and returns a threshold for `dispatch/4`.

  Supply strictly increasing nonnegative sizes and a probe safe to run
  repeatedly on a normal scheduler at **every** supplied size. Nothing runs
  automatically. The budget cannot interrupt an expensive probe. For example,
  prepare representative inputs outside the timed calls:

      sizes = [64, 256, 1024]
      inputs = Map.new(sizes, fn n -> {n, :binary.copy("a", n)} end)
      threshold = Hema.Scheduler.calibrate(sizes, fn n ->
        Native.checksum(Map.fetch!(inputs, n))
      end, budget_us: 500, samples: 5)

  At each size one warm-up is discarded, then the median elapsed time of
  `:samples` calls (default 5) is compared with `:budget_us` (default 500
  microseconds). Both options must be positive integers. Probe results are
  ignored and exceptions propagate. Stop at the first median over budget.

  Assuming cost grows with size, allow normal calls through the last passing
  size and return that size plus one, or zero if none passed. Larger untested
  inputs always go dirty. Measurements depend on load and hardware. Keep the
  returned integer yourself and recalibrate as needed. There is no cache.
  """
  @spec calibrate([non_neg_integer()], (non_neg_integer() -> term()), keyword()) ::
          non_neg_integer()
  def calibrate(sizes, probe, options \\ []) do
    options = Keyword.validate!(options, samples: 5, budget_us: 500)
    samples = options[:samples]
    budget = options[:budget_us]

    unless is_integer(samples) and samples > 0 and is_integer(budget) and budget > 0 do
      raise ArgumentError, "samples and budget_us must be positive integers"
    end

    unless is_function(probe, 1), do: raise(ArgumentError, "expected a unary probe")

    unless is_list(sizes) and sizes != [] and Enum.all?(sizes, &(is_integer(&1) and &1 >= 0)) and
             sizes == Enum.uniq(Enum.sort(sizes)) do
      raise ArgumentError, "expected a nonempty, strictly increasing list of nonnegative sizes"
    end

    Enum.reduce_while(sizes, 0, fn size, threshold ->
      probe.(size)

      timings =
        for _ <- 1..samples do
          start = System.monotonic_time(:nanosecond)
          probe.(size)
          System.monotonic_time(:nanosecond) - start
        end

      if median(timings) <= budget * 1000, do: {:cont, size + 1}, else: {:halt, threshold}
    end)
  end

  defp median(timings) do
    sorted = Enum.sort(timings)
    count = length(sorted)
    (Enum.at(sorted, div(count - 1, 2)) + Enum.at(sorted, div(count, 2))) / 2
  end

  @doc """
  Runs a bounded step synchronously in the caller until done or cancelled.

      Hema.Scheduler.run({[10, 20, 12], 0}, fn
        {[], total} -> {:done, total}
        {[x | rest], total} -> {:cont, {rest, Native.add(total, x)}}
      end)
      # => {:done, 42}

  Each `{:cont, next_state}` yields the BEAM scheduler with `:erlang.yield/0`
  before resuming. Carry only BEAM terms across steps. Each NIF invocation
  must finish and release its call environment before the next one starts.
  A timeslice signal cannot preempt native code or create a continuation.

  The optional zero-arity `:cancelled?` callback runs before each step,
  including the first. Return true to stop with `:cancelled`, false to proceed.
  No worker is spawned. Steps must make progress or provide for cancellation.
  Invalid callback returns raise `ArgumentError`. Exceptions propagate.
  """
  @spec run(state, (state -> {:cont, state} | {:done, result}), keyword()) ::
          {:done, result} | :cancelled
        when state: term(), result: term()
  def run(initial, step, options \\ []) do
    cancelled? = Keyword.validate!(options, cancelled?: fn -> false end)[:cancelled?]

    unless is_function(step, 1) and is_function(cancelled?, 0) do
      raise ArgumentError, "expected a unary step and a zero-arity cancellation check"
    end

    resume(initial, step, cancelled?)
  end

  defp resume(state, step, cancelled?) do
    case cancelled?.() do
      true ->
        :cancelled

      false ->
        case step.(state) do
          {:done, _} = done ->
            done

          {:cont, next_state} ->
            :erlang.yield()
            resume(next_state, step, cancelled?)

          _ ->
            raise ArgumentError, "step must return {:cont, state} or {:done, result}"
        end

      _ ->
        raise ArgumentError, "cancelled? must return a boolean"
    end
  end
end
