defmodule Hema.Compiler do
  @moduledoc """
  Incremental Blood `cdylib` builder for `use Hema`.

  Computes a SHA-256 fingerprint over Blood sources, manifests, build mode, `--rt-prefix`,
  and active Blood toolchain version. When `nifs:` is configured, also runs effect-aware
  signature introspection (`Hema.Effects`) and pure-Blood registration code generation
  (`Hema.Codegen`).
  """

  alias Hema.{Codegen, Config, Effects, Signature}

  @type compile_status :: :compiled | :cached | :skipped

  @doc """
  Compiles (or reuses cached artifact for) a Blood NIF package configured via `use Hema`.
  Returns `{status, updated_config}` with `external_resources` populated.
  """
  @spec compile_package(module(), atom(), keyword(), keyword()) :: {compile_status(), Config.t()}
  def compile_package(module, otp_app, app_env, opts) do
    config = Config.from(module, otp_app, app_env, opts)
    root = File.cwd!()
    package_dir = Path.expand(config.path, root)

    if config.skip_compilation? do
      {:skipped, config}
    else
      ensure_package_dir!(package_dir, config.package)
      blood_bin = resolve_blood_binary!(config.blood)
      blood_version = query_blood_version!(blood_bin)

      config =
        if config.nifs != nil do
          {analyses, errors} =
            introspect_effects(
              blood_bin,
              package_dir,
              config.nifs,
              config.resources
            )

          resolved_nifs =
            resolve_inferred_nifs!(
              config.nifs,
              config.resources,
              config.structs,
              config.enums,
              analyses,
              errors
            )

          resolved_cfg = %{config | nifs: resolved_nifs, nif_analyses: analyses}
          Codegen.write_if_changed!(resolved_cfg, package_dir, analyses)
          resolved_cfg
        else
          config
        end

      source_files = collect_source_files(package_dir)
      target_path = Config.artifact_path(config, root)
      fp_path = fingerprint_path(config.package)
      config = %{config | external_resources: source_files ++ [target_path, fp_path]}
      current_fp = compute_fingerprint(package_dir, source_files, config, blood_version, target_path)

      if not config.force_rebuild? and up_to_date?(target_path, fp_path, current_fp) do
        sync_build_structure()
        {:cached, config}
      else
        run_blood_build!(blood_bin, package_dir, config, target_path)
        write_fingerprint!(fp_path, current_fp)
        sync_build_structure()
        {:compiled, config}
      end
    end
  end

  @doc """
  Computes a deterministic hex SHA-256 fingerprint over all tracked Blood sources,
  build flags, and Blood compiler version.
  """
  @spec compute_fingerprint(String.t(), [String.t()], Config.t(), String.t(), String.t()) ::
          String.t()
  def compute_fingerprint(package_dir, source_files, %Config{} = config, blood_version, target_path) do
    hasher = :crypto.hash_init(:sha256)

    hasher =
      hasher
      |> :crypto.hash_update("hema-fp-v3\0")
      |> :crypto.hash_update("#{config.package}\0")
      |> :crypto.hash_update("#{config.mode}\0")
      |> :crypto.hash_update("#{config.rt_prefix || ""}\0")
      |> :crypto.hash_update("#{config.target || ""}\0")
      |> :crypto.hash_update("#{blood_version}\0")
      |> :crypto.hash_update("#{target_path}\0")

    hasher =
      source_files
      |> Enum.sort()
      |> Enum.reduce(hasher, fn abs_path, acc ->
        rel = Path.relative_to(abs_path, package_dir)
        bytes = File.read!(abs_path)

        acc
        |> :crypto.hash_update(rel)
        |> :crypto.hash_update("\0")
        |> :crypto.hash_update(<<byte_size(bytes)::64>>)
        |> :crypto.hash_update(bytes)
      end)

    hasher
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  @doc """
  Lists all Blood source files and manifests in `package_dir`, excluding `.blood*` caches.
  """
  @spec collect_source_files(String.t()) :: [String.t()]
  def collect_source_files(package_dir) do
    package_dir
    |> walk_blood_files()
    |> Enum.sort()
  end

  defp introspect_effects(blood_bin, package_dir, nifs, resources) do
    res_specs = Codegen.normalize_resources!(resources)

    nif_fns =
      nifs
      |> Enum.map(&extract_blood_fn_from_nif/1)
      |> Enum.reject(&is_nil/1)

    dtor_fns = res_specs |> Enum.map(& &1.dtor) |> Enum.reject(&is_nil/1)

    (nif_fns ++ dtor_fns)
    |> Enum.uniq()
    |> Enum.reduce({%{}, %{}}, fn blood_fn, {ok_acc, err_acc} ->
      case Effects.inspect_function(blood_bin, package_dir, blood_fn) do
        {:ok, analysis} -> {Map.put(ok_acc, blood_fn, analysis), err_acc}
        {:error, reason} -> {ok_acc, Map.put(err_acc, blood_fn, reason)}
      end
    end)
  end

  defp extract_blood_fn_from_nif({_name, opts}) when is_list(opts), do: Keyword.get(opts, :blood)
  defp extract_blood_fn_from_nif({_name, _arity, opts}) when is_list(opts), do: Keyword.get(opts, :blood)
  defp extract_blood_fn_from_nif(_), do: nil

  defp resolve_inferred_nifs!(nifs, resources, structs, enums, analyses, errors)
       when is_list(nifs) do
    type_ctx = %{
      resources: Codegen.normalize_resources!(resources),
      structs: Codegen.normalize_structs!(structs),
      enums: Codegen.normalize_enums!(enums)
    }

    Enum.map(nifs, fn
      {name, opts} when is_atom(name) and is_list(opts) ->
        case Keyword.get(opts, :kind, :typed) do
          :identity ->
            {name, 1, opts}

          :thread_type ->
            {name, 0, opts}

          :typed ->
            infer_entry!(name, nil, opts, type_ctx, analyses, errors)

          _ ->
            {name, 0, opts}
        end

      {name, arity, opts} when is_atom(name) and is_integer(arity) and is_list(opts) ->
        kind = Keyword.get(opts, :kind, :typed)

        if kind == :typed and (not Keyword.has_key?(opts, :args) or not Keyword.has_key?(opts, :returns)) do
          infer_entry!(name, arity, opts, type_ctx, analyses, errors)
        else
          {name, arity, opts}
        end

      other ->
        other
    end)
  end

  defp infer_entry!(name, explicit_arity, opts, type_ctx, analyses, errors) do
    blood_fn = Keyword.fetch!(opts, :blood)

    case Map.get(analyses, blood_fn) do
      %{signature: sig_text} ->
        Signature.infer_nif_opts(name, explicit_arity, opts, sig_text, type_ctx)

      nil ->
        reason = Map.get(errors, blood_fn, "unknown error")

        raise ArgumentError,
              "Hema could not introspect Blood signature for `#{blood_fn}` (NIF `#{name}`): #{reason}"
    end
  end

  defp walk_blood_files(dir) do
    dir
    |> File.ls!()
    |> Enum.flat_map(fn entry ->
      if String.starts_with?(entry, ".blood") or entry == ".git" do
        []
      else
        full = Path.join(dir, entry)

        cond do
          File.dir?(full) -> walk_blood_files(full)
          String.ends_with?(entry, ".blood") or entry == "package.lock" -> [full]
          true -> []
        end
      end
    end)
  end

  defp ensure_package_dir!(package_dir, package) do
    manifest = Path.join(package_dir, "package.blood")

    unless File.dir?(package_dir) and File.regular?(manifest) do
      raise """
      Hema could not find Blood package `#{package}` at #{package_dir}.
      Expected manifest file: #{manifest}
      """
    end
  end

  defp resolve_blood_binary!(:system) do
    System.find_executable("blood") ||
      raise """
      Blood compiler (`blood`) not found in PATH.
      Install Blood 0.0.24+ or configure `blood: {:bin, "/path/to/blood"}` in `use Hema`.
      """
  end

  defp resolve_blood_binary!({:bin, path}) do
    if File.regular?(path) do
      path
    else
      raise "Configured Blood compiler binary does not exist: #{path}"
    end
  end

  defp query_blood_version!(blood_bin) do
    case System.cmd(blood_bin, ["--version"], stderr_to_stdout: true) do
      {out, 0} ->
        String.trim(out)

      {out, status} ->
        raise "Failed to query Blood compiler version (`#{blood_bin} --version`, exit #{status}):\n#{out}"
    end
  end

  defp run_blood_build!(blood_bin, package_dir, %Config{} = config, target_path) do
    priv_dir = Path.dirname(target_path)
    File.mkdir_p!(priv_dir)

    tmp_path = "#{target_path}.tmp.#{System.unique_integer([:positive])}"
    File.rm(tmp_path)

    mode_flag = if config.mode == :release, do: "--release", else: "--dev"
    args = ["build", config.package, "--emit", "cdylib", mode_flag]

    args =
      if is_binary(config.rt_prefix) and config.rt_prefix != "" do
        args ++ ["--rt-prefix", config.rt_prefix]
      else
        args
      end

    args =
      if is_binary(config.target) and config.target != "" do
        args ++ ["--target", config.target]
      else
        args
      end

    args = args ++ ["-o", tmp_path]

    info("Compiling Blood NIF #{config.package} (#{config.mode}#{rt_suffix(config.rt_prefix)}#{target_suffix(config.target)})...")

    {output, status} =
      System.cmd(blood_bin, args, cd: package_dir, env: config.env, stderr_to_stdout: true)

    if status != 0 do
      File.rm(tmp_path)

      raise """
      Blood NIF compilation failed for `#{config.package}` (exit status #{status}):
      Command: #{blood_bin} #{Enum.join(args, " ")}
      Directory: #{package_dir}

      #{output}
      """
    end

    unless File.regular?(tmp_path) do
      raise "Blood build exited 0 for `#{config.package}` but did not produce #{tmp_path}"
    end

    # Unlink existing shared library before renaming so mapped pages in running
    # processes are never overwritten in place.
    File.rm(target_path)
    File.rename!(tmp_path, target_path)
  end

  defp rt_suffix(nil), do: ""
  defp rt_suffix(prefix), do: ", rt-prefix=#{prefix}"

  defp target_suffix(nil), do: ""
  defp target_suffix(target), do: ", target=#{target}"

  @doc """
  Removes compiled native artifacts under `priv/native` and incremental fingerprints
  under `_build/<env>/hema`.
  """
  @spec clean_all(String.t()) :: :ok
  def clean_all(root \\ File.cwd!()) do
    priv_native = Path.join(root, "priv/native")

    if File.dir?(priv_native) do
      priv_native
      |> File.ls!()
      |> Enum.filter(&Regex.match?(~r/\.(so|dll|dylib)(\.tmp\.\d+)?$/, &1))
      |> Enum.each(&File.rm(Path.join(priv_native, &1)))
    end

    if Code.ensure_loaded?(Mix.Project) and Mix.Project.get() != nil do
      File.rm_rf(Path.join(Mix.Project.build_path(), "hema"))
    end

    :ok
  end

  defp fingerprint_path(package) do
    base =
      if Code.ensure_loaded?(Mix.Project) and Mix.Project.get() != nil do
        Mix.Project.build_path()
      else
        Path.join(System.tmp_dir!(), "hema_build")
      end

    Path.join([base, "hema", "#{package}.fingerprint"])
  end

  defp up_to_date?(target_path, fp_path, expected_fp) do
    File.regular?(target_path) and File.read(fp_path) == {:ok, expected_fp}
  end

  defp write_fingerprint!(fp_path, fp) do
    fp_path |> Path.dirname() |> File.mkdir_p!()
    File.write!(fp_path, fp)
  end

  defp sync_build_structure do
    if Code.ensure_loaded?(Mix.Project) and Mix.Project.get() != nil do
      Mix.Project.build_structure()
    end
  end

  defp info(msg) do
    if Code.ensure_loaded?(Mix) and function_exported?(Mix, :shell, 0) do
      Mix.shell().info(msg)
    end
  end
end
