defmodule Hema.SafetyProbe do
  @moduledoc false

  use Hema,
    otp_app: :hema,
    package: :hema_safety_probe,
    path: "native/hema_safety_probe",
    mode: :release,
    rt_prefix: "hema_probe"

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
