defmodule Mix.Tasks.Compile.HemaBlood do
  @moduledoc """
  Mix compiler task that builds Hema's pure-Blood NIF shared library (`--emit cdylib`)
  directly into `priv/native/libhema_native.so`.

  Any missing toolchain or Blood compilation error fails the Mix build immediately.
  """

  use Mix.Task.Compiler

  @native_dir "native/hema_native"
  @package_name "hema_native"
  @priv_native_dir "priv/native"
  @artifact_name "libhema_native.so"

  @impl true
  def run(_args) do
    blood_bin =
      System.find_executable("blood") ||
        Mix.raise("Blood compiler (`blood`) not found in PATH")

    root = File.cwd!()
    native_path = Path.join(root, @native_dir)
    priv_dir = Path.join(root, @priv_native_dir)
    target_path = Path.join(priv_dir, @artifact_name)
    tmp_path = target_path <> ".tmp"

    File.mkdir_p!(priv_dir)
    File.rm(tmp_path)

    Mix.shell().info("Compiling Blood NIF #{@package_name} (--emit cdylib --release)...")

    {output, status} =
      System.cmd(
        blood_bin,
        ["build", @package_name, "--emit", "cdylib", "--release", "-o", tmp_path],
        cd: native_path,
        stderr_to_stdout: true
      )

    if status != 0 do
      File.rm(tmp_path)

      Mix.raise("""
      Blood NIF compilation failed (exit status #{status}):
      #{output}
      """)
    end

    if not File.exists?(tmp_path) do
      Mix.raise("Blood build exited 0 but did not produce #{tmp_path}")
    end

    # Unlink any existing shared library before replacing it so mapped pages in
    # running processes are never overwritten in place.
    File.rm(target_path)
    File.rename!(tmp_path, target_path)

    Mix.Project.build_structure()
    {:ok, []}
  end

  @impl true
  def clean do
    target_path = Path.join([File.cwd!(), @priv_native_dir, @artifact_name])
    File.rm(target_path)
    :ok
  end
end
