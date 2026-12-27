defmodule Mix.Tasks.Compile.HemaBlood do
  @moduledoc """
  Mix compiler task that builds Hema's pure-Blood NIF shared libraries (`--emit cdylib`)
  directly into `priv/native/`.

  - Always builds `native/hema_native` -> `priv/native/libhema_native.so`.
  - In `:test` environment, also builds `native/hema_safety_probe` with
    `--rt-prefix hema_probe` -> `priv/native/libhema_safety_probe.so`.

  Any missing toolchain or Blood compilation error fails the Mix build immediately.
  """

  use Mix.Task.Compiler

  @priv_native_dir "priv/native"

  @impl true
  def run(_args) do
    blood_bin =
      System.find_executable("blood") ||
        Mix.raise("Blood compiler (`blood`) not found in PATH")

    root = File.cwd!()
    priv_dir = Path.join(root, @priv_native_dir)
    File.mkdir_p!(priv_dir)

    targets = build_targets()

    Enum.each(targets, fn %{dir: dir, package: pkg, artifact: artifact, rt_prefix: rt_prefix} ->
      compile_package(blood_bin, Path.join(root, dir), pkg, Path.join(priv_dir, artifact), rt_prefix)
    end)

    Mix.Project.build_structure()
    {:ok, []}
  end

  @impl true
  def clean do
    root = File.cwd!()
    priv_dir = Path.join(root, @priv_native_dir)

    for artifact <- ["libhema_native.so", "libhema_safety_probe.so"] do
      File.rm(Path.join(priv_dir, artifact))
    end

    :ok
  end

  defp build_targets do
    base = [
      %{
        dir: "native/hema_native",
        package: "hema_native",
        artifact: "libhema_native.so",
        rt_prefix: nil
      }
    ]

    if Mix.env() == :test do
      base ++
        [
          %{
            dir: "native/hema_safety_probe",
            package: "hema_safety_probe",
            artifact: "libhema_safety_probe.so",
            rt_prefix: "hema_probe"
          }
        ]
    else
      base
    end
  end

  defp compile_package(blood_bin, native_path, package_name, target_path, rt_prefix) do
    tmp_path = target_path <> ".tmp"
    File.rm(tmp_path)

    args = ["build", package_name, "--emit", "cdylib", "--release"]
    args = if rt_prefix, do: args ++ ["--rt-prefix", rt_prefix], else: args
    args = args ++ ["-o", tmp_path]

    Mix.shell().info("Compiling Blood NIF #{package_name} (#{Enum.join(args, " ")})...")

    {output, status} =
      System.cmd(blood_bin, args, cd: native_path, stderr_to_stdout: true)

    if status != 0 do
      File.rm(tmp_path)

      Mix.raise("""
      Blood NIF compilation failed for #{package_name} (exit status #{status}):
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
  end
end
