defmodule Hema.Stream do
  @moduledoc """
  Turns a synchronous Blood NIF with a typed `send:` declaration into a lazy stream.

  Each enumeration starts from the original state. When more events are needed,
  a fresh monitored process calls `step.(target_pid, state, credit)`. The target
  is that process itself. Send all events to it before returning `{:cont, next_state}`
  or `:done`. Both results deliver the events in send order. Only `:done` may
  deliver zero events. Excess sends, empty continuations and invalid returns raise
  `ArgumentError`. Step exceptions, throws and exits propagate to the consumer.

  The worker exits before any events reach the consumer. There is no worker
  between batches and no read ahead into the next batch. Halting with `Enum.take/2`
  can discard the unused part of one batch. Only the worker's monitor signal is
  received by the stream in the consumer process.

  ## Example

  The M5 fixture in `test/fixtures/hema_m5/ops.blood` counts down, sending
  `Event.Score(next)` at most `credit` times and returning the remaining count
  (or -1 on send failure). Its declaration in `test/support/m5_fixture.ex` uses
  the fixture's registered `:event` enum:

      {:score_step, 3,
       blood: "hema_m5.ops.score_step",
       args: [:pid, :i64, :i64],
       send: {:enum, :event},
       returns: :i64}

  With that fixture loaded, adapt its integer result to the step protocol:

      step = fn target, remaining, credit ->
        case Hema.M5Fixture.score_step(target, remaining, credit) do
          -1 -> raise "send failed"
          0 -> :done
          next -> {:cont, next}
        end
      end

      Hema.Stream.new(5, step, chunk_size: 2)
      |> Stream.map(fn {:score, n} -> n end)
      |> Enum.to_list()
      #=> [5, 4, 3, 2, 1]

  ## Limits

  Use a trusted, bounded producer. Every message in the worker mailbox counts
  as an event. The NIF defines the payload type. Asynchronous sends can race
  collection or be lost when the worker exits. Credit limits event count, not
  bytes, runtime or state size. Overflow is detected only after the step returns,
  so it cannot prevent a misbehaving producer from filling its own mailbox.
  There is no timeout or interruption of an in-flight call.
  """

  @doc """
  Builds a reusable stream without calling the step.

    * `:chunk_size` — positive integer credit per call, default 64.
    * `:on_progress` — unary callback receiving the cumulative event count after
      each nonempty batch, before delivery. This can exceed the number consumed.
      Its return value is ignored.
    * `:cancelled?` — zero-argument predicate checked before each call, including
      the first. Returning `true` ends enumeration normally. Returning `false`
      requests the batch. For example, use `fn -> Agent.get(flag, & &1) end`
      with a boolean flag shared with another process.

  Both callbacks run in the enumerating process. By default progress is ignored
  and enumeration continues until the producer finishes or the consumer halts.
  """
  @spec new(term(), (pid(), term(), pos_integer() -> :done | {:cont, term()}), keyword()) ::
          Enumerable.t()
  def new(initial, step, opts \\ []) do
    opts =
      Keyword.validate!(opts,
        chunk_size: 64,
        on_progress: fn _ -> :ok end,
        cancelled?: fn -> false end
      )

    credit = opts[:chunk_size]

    unless is_integer(credit) and credit > 0,
      do: raise(ArgumentError, "chunk_size must be a positive integer")

    unless is_function(step, 3), do: raise(ArgumentError, "step must have arity 3")

    progress = opts[:on_progress]
    cancelled? = opts[:cancelled?]
    unless is_function(progress, 1), do: raise(ArgumentError, "on_progress must have arity 1")
    unless is_function(cancelled?, 0), do: raise(ArgumentError, "cancelled? must have arity 0")

    Stream.resource(
      fn -> {{:cont, initial}, 0} end,
      fn
        {:done, _} ->
          {:halt, :done}

        {{:cont, state}, count} ->
          case cancelled?.() do
            true ->
              {:halt, :done}

            false ->
              {events, next} = batch(step, state, credit)
              total = count + length(events)
              if events != [], do: progress.(total)
              {events, {next, total}}

            _ ->
              raise ArgumentError, "cancelled? must return a boolean"
          end
      end,
      fn _ -> :ok end
    )
  end

  defp batch(step, state, credit) do
    # Carry the result in the monitor signal so the mailbox is gone before delivery.
    tag = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        exit({tag, run_step(step, state, credit)})
      end)

    receive do
      {:DOWN, ^monitor, :process, ^pid, {^tag, {:ok, events, next}}} ->
        {events, next}

      {:DOWN, ^monitor, :process, ^pid, {^tag, {:failed, kind, reason, stack}}} ->
        :erlang.raise(kind, reason, stack)

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        exit(reason)
    end
  end

  defp run_step(step, state, credit) do
    next = step.(self(), state, credit)
    events = collect(credit, [])

    case next do
      :done -> {:ok, events, next}
      {:cont, _} when events != [] -> {:ok, events, next}
      {:cont, _} -> raise ArgumentError, "step stalled without sending any events"
      _ -> raise ArgumentError, "step must return :done or {:cont, state}"
    end
  catch
    kind, reason -> {:failed, kind, reason, __STACKTRACE__}
  end

  defp collect(remaining, acc) do
    receive do
      _ when remaining == 0 -> raise ArgumentError, "step exceeded its event credit"
      event -> collect(remaining - 1, [event | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
