defmodule Hema.TestSupport do
  @moduledoc false

  @doc """
  Runs `elixir` in a disposable OS subprocess with a hard timeout in milliseconds.
  Cross-platform across Linux and macOS without depending on GNU `timeout`.
  Returns `{combined_output, exit_status}` (`124` on timeout).
  """
  @spec run_elixir([String.t()], pos_integer()) :: {String.t(), integer()}
  def run_elixir(args, timeout_ms \\ 15_000) do
    elixir_bin = System.find_executable("elixir") || raise "elixir executable not found in PATH"

    port =
      Port.open(
        {:spawn_executable, elixir_bin},
        [:binary, :exit_status, :stderr_to_stdout, args: args]
      )

    timer = Process.send_after(self(), {:hema_port_timeout, port}, timeout_ms)
    collect(port, timer, [])
  end

  @doc """
  Returns the Blood/LLVM target triple for the active host OS & architecture.
  """
  @spec host_target_triple() :: String.t()
  def host_target_triple do
    arch = to_string(:erlang.system_info(:system_architecture))

    case :os.type() do
      {:unix, :darwin} ->
        if String.contains?(arch, "aarch64") or String.contains?(arch, "arm64") do
          "aarch64-apple-darwin"
        else
          "x86_64-apple-darwin"
        end

      {:unix, :linux} ->
        if String.contains?(arch, "aarch64") or String.contains?(arch, "arm64") do
          "aarch64-unknown-linux-gnu"
        else
          "x86_64-unknown-linux-gnu"
        end

      {:win32, _} ->
        "x86_64-pc-windows-msvc"
    end
  end

  defp collect(port, timer, acc) do
    receive do
      {^port, {:data, chunk}} ->
        collect(port, timer, [chunk | acc])

      {^port, {:exit_status, status}} ->
        Process.cancel_timer(timer)
        flush_timeout(port)
        {acc |> Enum.reverse() |> IO.iodata_to_binary(), status}

      {:hema_port_timeout, ^port} ->
        kill_port_process(port)
        {acc |> Enum.reverse() |> IO.iodata_to_binary(), 124}
    end
  end

  defp flush_timeout(port) do
    receive do
      {:hema_port_timeout, ^port} -> :ok
    after
      0 -> :ok
    end
  end

  defp kill_port_process(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} ->
        System.cmd("kill", ["-9", Integer.to_string(os_pid)], stderr_to_stdout: true)

      nil ->
        :ok
    end

    if Port.info(port) != nil do
      Port.close(port)
    end
  rescue
    _ -> :ok
  end
end
