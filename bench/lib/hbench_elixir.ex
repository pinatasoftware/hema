defmodule HBench.Elixir do
  @moduledoc "Pure Elixir versions of the workloads, for context rather than for a headline."

  import Bitwise

  def add(a, b), do: a + b

  def sum(xs), do: Enum.sum(xs)

  def xor(b), do: for(<<byte <- b>>, reduce: 0, do: (acc -> bxor(acc, byte)))

  def scale(ps, k), do: Enum.map(ps, &%HBench.Point{x: &1.x * k, y: &1.y * k})

  def words(text), do: String.split(text, " ")

  def upcase(text), do: String.upcase(text, :ascii)

  def join(parts), do: Enum.join(parts, ",")

  def frequencies(words), do: Enum.frequencies(words)

  def collatz(limit) do
    Enum.reduce(1..limit, 0, fn n, best -> max(best, steps(n, 0)) end)
  end

  defp steps(1, count), do: count
  defp steps(n, count) when rem(n, 2) == 0, do: steps(div(n, 2), count + 1)
  defp steps(n, count), do: steps(3 * n + 1, count + 1)
end
