defmodule Hema.Config do
  @moduledoc """
  Compile-time configuration for a Blood NIF library managed by `use Hema`.
  """

  @default_load_data 0
  @priv_native_dir "priv/native"

  defstruct [
    :otp_app,
    :module,
    :package,
    :path,
    :rt_prefix,
    :target,
    :load_from,
    :nifs,
    :nif_analyses,
    resources: [],
    structs: [],
    enums: [],
    mode: :release,
    blood: :system,
    env: [],
    load_data: @default_load_data,
    load_data_fun: nil,
    skip_compilation?: false,
    force_rebuild?: false,
    external_resources: []
  ]

  @type mode :: :release | :dev
  @type blood_spec :: :system | {:bin, String.t()}

  @type t :: %__MODULE__{
          otp_app: atom(),
          module: module(),
          package: String.t(),
          path: String.t(),
          rt_prefix: String.t() | nil,
          target: String.t() | nil,
          load_from: {atom(), String.t()},
          nifs: list() | nil,
          nif_analyses: map() | nil,
          resources: list(),
          structs: list(),
          enums: list(),
          mode: mode(),
          blood: blood_spec(),
          env: [{String.t(), String.t()}],
          load_data: term(),
          load_data_fun: {module(), atom()} | nil,
          skip_compilation?: boolean(),
          force_rebuild?: boolean(),
          external_resources: [String.t()]
        }

  @doc false
  def default_load_data, do: @default_load_data

  @doc """
  Builds and validates a `Hema.Config` from application compile env and `use Hema` options.
  """
  @spec from(module(), atom(), keyword(), keyword()) :: t()
  def from(module, otp_app, app_env, opts) when is_atom(module) and is_atom(otp_app) do
    merged = Keyword.merge(app_env, opts)

    package =
      case Keyword.get(merged, :package, otp_app) do
        pkg when is_atom(pkg) -> Atom.to_string(pkg)
        pkg when is_binary(pkg) and pkg != "" -> pkg
        other -> raise ArgumentError, "Hema :package must be an atom or non-empty string, got: #{inspect(other)}"
      end

    path = Keyword.get(merged, :path, Path.join("native", package))

    mode =
      case Keyword.get(merged, :mode, :release) do
        m when m in [:release, :dev] -> m
        other -> raise ArgumentError, "Hema :mode must be :release or :dev, got: #{inspect(other)}"
      end

    blood =
      case Keyword.get(merged, :blood, :system) do
        :system -> :system
        {:bin, bin_path} when is_binary(bin_path) and bin_path != "" -> {:bin, bin_path}
        other -> raise ArgumentError, "Hema :blood must be :system or {:bin, path}, got: #{inspect(other)}"
      end

    rt_prefix =
      case Keyword.get(merged, :rt_prefix, :auto) do
        :auto -> derive_rt_prefix(package)
        nil -> nil
        prefix when is_binary(prefix) -> validate_rt_prefix!(prefix)
        other -> raise ArgumentError, "Hema :rt_prefix must be :auto, nil, or a valid string, got: #{inspect(other)}"
      end

    target =
      case Keyword.get(merged, :target) do
        nil -> nil
        t when is_binary(t) and t != "" -> t
        other -> raise ArgumentError, "Hema :target must be nil or a non-empty target triple string, got: #{inspect(other)}"
      end

    load_from =
      case Keyword.get(merged, :load_from) do
        nil -> {otp_app, Path.join(@priv_native_dir, "lib#{package}")}
        {app, rel} when is_atom(app) and is_binary(rel) -> {app, rel}
        other -> raise ArgumentError, "Hema :load_from must be {otp_app, path}, got: #{inspect(other)}"
      end

    load_data = Keyword.get(merged, :load_data, @default_load_data)
    load_data_fun = Keyword.get(merged, :load_data_fun)
    validate_load_data!(load_data, load_data_fun)

    nifs = Keyword.get(merged, :nifs)
    resources = Keyword.get(merged, :resources, [])
    structs = Keyword.get(merged, :structs, [])
    enums = Keyword.get(merged, :enums, [])

    unless is_list(resources) do
      raise ArgumentError, "Hema :resources must be a list, got: #{inspect(resources)}"
    end

    unless is_list(structs) do
      raise ArgumentError, "Hema :structs must be a list, got: #{inspect(structs)}"
    end

    unless is_list(enums) do
      raise ArgumentError, "Hema :enums must be a list, got: #{inspect(enums)}"
    end

    %__MODULE__{
      otp_app: otp_app,
      module: module,
      package: package,
      path: path,
      rt_prefix: rt_prefix,
      target: target,
      load_from: load_from,
      nifs: nifs,
      resources: resources,
      structs: structs,
      enums: enums,
      mode: mode,
      blood: blood,
      env: Keyword.get(merged, :env, []),
      load_data: load_data,
      load_data_fun: load_data_fun,
      skip_compilation?: Keyword.get(merged, :skip_compilation?, false),
      force_rebuild?: Keyword.get(merged, :force_rebuild?, false)
    }
  end

  @doc """
  Returns the host shared-library file path under `priv/native` (with `.so` suffix on Linux).
  """
  @spec artifact_path(t(), String.t()) :: String.t()
  def artifact_path(%__MODULE__{package: package, target: target}, root \\ File.cwd!()) do
    Path.join([root, @priv_native_dir, "lib#{package}#{shared_lib_ext(target)}"])
  end

  @doc """
  Returns the BEAM NIF shared-library extension for `target` (`.dll` on Windows,
  `.so` on Linux, macOS, and other Unix targets—matching `:erlang.load_nif/2`).
  """
  @spec shared_lib_ext(String.t() | nil) :: String.t()
  def shared_lib_ext(nil) do
    case :os.type() do
      {:win32, _} -> ".dll"
      {:unix, _} -> ".so"
    end
  end

  def shared_lib_ext(target) when is_binary(target) do
    if String.contains?(String.downcase(target), "windows"), do: ".dll", else: ".so"
  end

  @doc """
  Derives a valid Blood `--rt-prefix` from a package name.

  Blood's `rt_prefix_ok` (`compiler/drive_core/link_policy.blood`) requires:
  - starts with an ASCII letter
  - length 1..32 containing only `[A-Za-z0-9_]`
  - does not end with `_`
  - distinct from `"blood"` so two Blood NIF libraries never collide
  """
  @spec derive_rt_prefix(String.t()) :: String.t()
  def derive_rt_prefix(package) when is_binary(package) do
    sanitized =
      package
      |> String.replace(~r/[^A-Za-z0-9_]/, "_")
      |> String.replace(~r/_+/, "_")
      |> String.trim("_")

    base =
      case sanitized do
        "" -> "hema_nif"
        "blood" -> "hema_blood"
        "hema_" <> _ -> sanitized
        <<c, _::binary>> when c in ?A..?Z or c in ?a..?z -> "hema_#{sanitized}"
        _ -> "hema_p_#{sanitized}"
      end

    prefix =
      if byte_size(base) <= 32 do
        String.trim_trailing(base, "_")
      else
        hash =
          :crypto.hash(:sha256, package)
          |> Base.encode16(case: :lower)
          |> binary_part(0, 6)

        head = base |> binary_part(0, 25) |> String.trim_trailing("_")
        "#{head}_#{hash}"
      end

    validate_rt_prefix!(prefix)
  end

  @doc """
  Validates a `--rt-prefix` string against Blood 0.0.24's exact `rt_prefix_ok` rules.
  """
  @spec validate_rt_prefix!(String.t()) :: String.t()
  def validate_rt_prefix!(prefix) when is_binary(prefix) do
    len = byte_size(prefix)

    cond do
      len == 0 or len > 32 ->
        raise ArgumentError, "Hema :rt_prefix must be 1..32 bytes, got: #{inspect(prefix)}"

      not Regex.match?(~r/^[A-Za-z][A-Za-z0-9_]*$/, prefix) ->
        raise ArgumentError,
              "Hema :rt_prefix must start with an ASCII letter and contain only [A-Za-z0-9_], got: #{inspect(prefix)}"

      String.ends_with?(prefix, "_") ->
        raise ArgumentError, "Hema :rt_prefix must not end with `_`, got: #{inspect(prefix)}"

      true ->
        prefix
    end
  end

  defp validate_load_data!(_load_data, nil), do: :ok

  defp validate_load_data!(@default_load_data, {mod, fun})
       when is_atom(mod) and is_atom(fun),
       do: :ok

  defp validate_load_data!(@default_load_data, other) do
    raise ArgumentError,
          "Hema :load_data_fun must be {Module, :function}, got: #{inspect(other)}"
  end

  defp validate_load_data!(load_data, load_data_fun) do
    raise ArgumentError,
          "Only :load_data or :load_data_fun may be set, not both (got load_data: #{inspect(load_data)}, load_data_fun: #{inspect(load_data_fun)})"
  end
end
