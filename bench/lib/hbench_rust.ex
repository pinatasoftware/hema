defmodule HBenchRust do
  @moduledoc """
  The benchmark workloads bound through Rustler (`native/hbench_rust/src/lib.rs`).
  Same functions, same terms as `HBench`.
  """

  use Rustler, otp_app: :bench, crate: "hbench_rust", mode: :release

  def add(_a, _b), do: :erlang.nif_error(:nif_not_loaded)
  def sum(_xs), do: :erlang.nif_error(:nif_not_loaded)
  def xor(_b), do: :erlang.nif_error(:nif_not_loaded)
  def scale(_ps, _k), do: :erlang.nif_error(:nif_not_loaded)
  def words(_text), do: :erlang.nif_error(:nif_not_loaded)
  def upcase(_text), do: :erlang.nif_error(:nif_not_loaded)
  def join(_parts), do: :erlang.nif_error(:nif_not_loaded)
  def frequencies(_words), do: :erlang.nif_error(:nif_not_loaded)
  def collatz(_limit), do: :erlang.nif_error(:nif_not_loaded)
  def table_new(_words), do: :erlang.nif_error(:nif_not_loaded)
  def table_lookup(_table, _word), do: :erlang.nif_error(:nif_not_loaded)
  def counter_new(_initial), do: :erlang.nif_error(:nif_not_loaded)
  def counter_bump(_counter, _by), do: :erlang.nif_error(:nif_not_loaded)
end
