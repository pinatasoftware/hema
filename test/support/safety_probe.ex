defmodule Hema.SafetyProbe do
  @moduledoc false

  @on_load :load_nif

  def load_nif do
    :code.purge(__MODULE__)

    load_path =
      :hema
      |> Application.app_dir("priv/native/libhema_safety_probe")
      |> String.to_charlist()

    :erlang.load_nif(load_path, 0)
  end

  def unguarded_trap, do: :erlang.nif_error(:nif_not_loaded)
  def guarded_trap(_kind), do: :erlang.nif_error(:nif_not_loaded)
  def arena_work(_n), do: :erlang.nif_error(:nif_not_loaded)
  def arena_dirty_cpu(_n), do: :erlang.nif_error(:nif_not_loaded)
  def arena_dirty_io(_n), do: :erlang.nif_error(:nif_not_loaded)
  def scheduler_type_normal, do: :erlang.nif_error(:nif_not_loaded)
  def scheduler_type_dirty_cpu, do: :erlang.nif_error(:nif_not_loaded)
  def scheduler_type_dirty_io, do: :erlang.nif_error(:nif_not_loaded)
  def thread_enter_leave_probe, do: :erlang.nif_error(:nif_not_loaded)
end
