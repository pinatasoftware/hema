defmodule Hema.Effects do
  @moduledoc """
  Compile-time Blood effect-row inspection for effect-aware BEAM NIF scheduling.

  Invokes `blood --json show --sig <fn_path>` to inspect the compiler-verified
  `needs { ... }` effect row of a Blood NIF target.

  ## Design Reality Check

  Blood's typed effects can statically detect **I/O capabilities** (filesystem,
  network, subprocess, stdio, database, raw libc syscalls), enabling:

    * `schedule: :auto` to automatically schedule I/O-bearing NIFs on BEAM's
      dirty I/O schedulers (`ERL_NIF_DIRTY_JOB_IO_BOUND`), and
    * compile-time warnings when an I/O-bearing NIF is explicitly scheduled on
      `:normal`.

  However, **effect-free pure functions (`needs {}`) can still consume unbounded
  CPU time**. Static effect inspection cannot prove bounded execution time;
  CPU-heavy pure NIFs must still opt into `schedule: :dirty_cpu` or cooperate
  with BEAM via `enif_consume_timeslice`.
  """

  @io_effect_prefixes [
    "std.sys.Fs",
    "std.sys.Net",
    "std.sys.Process",
    "std.sys.Stdio",
    "std.sys.Tty",
    "std.sys.Db",
    "std.os.Libc",
    "std.os."
  ]

  @host_service_prefixes [
    "std.sys.Fs",
    "std.sys.Net",
    "std.sys.Process",
    "std.sys.Stdio",
    "std.sys.Tty",
    "std.sys.Env",
    "std.sys.Clock",
    "std.sys.Random",
    "std.sys.Db"
  ]

  @host_service_layers %{
    "std.sys.Fs" => "std.sys.SystemFs",
    "std.sys.Stdio" => "std.sys.SystemStdio",
    "std.sys.Env" => "std.sys.SystemEnv",
    "std.sys.Process" => "std.sys.SystemProcess",
    "std.sys.Net" => "std.sys.Net.Live",
    "std.sys.Clock" => "std.sys.Clock.Live",
    "std.sys.Random" => "std.sys.Random.Live",
    "std.sys.Dns" => "std.sys.Dns.Live",
    "std.sys.Tty" => "std.sys.Tty.Live",
    "std.sys.Unix" => "std.sys.Unix.Live",
    "std.sys.Poll" => "std.sys.Poll.Live",
    "std.sys.TlsRoots" => "std.sys.TlsRoots.Live"
  }

  @type analysis :: %{
          signature: String.t(),
          needs: [String.t()],
          fails: [String.t()],
          io_effects: [String.t()],
          host_effects: [String.t()],
          host_layers: [String.t()],
          has_io?: boolean(),
          needs_host?: boolean()
        }

  @doc """
  Parses a Blood function signature string (as returned by `blood show --sig`) into
  its `needs { ... }` and `fails { ... }` effect rows and I/O classification.
  """
  @spec parse_signature(String.t()) :: analysis()
  def parse_signature(sig) when is_binary(sig) do
    needs = extract_braced_row(sig, "needs")
    fails = extract_braced_row(sig, "fails")
    io_effects = Enum.filter(needs, &io_effect?/1)
    host_effects = Enum.filter(needs, &host_effect?/1)
    host_layers = layers_for_needs(needs)

    %{
      signature: sig,
      needs: needs,
      fails: fails,
      io_effects: io_effects,
      host_effects: host_effects,
      host_layers: host_layers,
      has_io?: io_effects != [],
      needs_host?: host_layers != []
    }
  end

  @doc """
  Maps Blood `needs { ... }` service names to their exact least-privilege Blood 0.0.24
  system layers (e.g. `std.sys.Fs` -> `std.sys.SystemFs`).
  """
  @spec layers_for_needs([String.t()]) :: [String.t()]
  def layers_for_needs(needs) when is_list(needs) do
    needs
    |> Enum.map(&Map.get(@host_service_layers, &1))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @doc """
  Queries the installed `blood` compiler for the verified signature of `blood_fn`
  inside `package_dir`.
  """
  @spec inspect_function(String.t(), String.t(), String.t()) ::
          {:ok, analysis()} | {:error, String.t()}
  def inspect_function(blood_bin, package_dir, blood_fn)
      when is_binary(blood_bin) and is_binary(package_dir) and is_binary(blood_fn) do
    case System.cmd(blood_bin, ["--json", "show", "--sig", blood_fn],
           cd: package_dir,
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        case JSON.decode(String.trim(output)) do
          {:ok, %{"ok" => true, "text" => text}} when is_binary(text) ->
            {:ok, parse_signature(text)}

          {:ok, other} ->
            {:error, "Unexpected `blood --json show --sig` payload for #{blood_fn}: #{inspect(other)}"}

          {:error, reason} ->
            {:error, "Failed to parse JSON from `blood --json show --sig #{blood_fn}`: #{inspect(reason)}"}
        end

      {output, status} ->
        {:error, "`blood --json show --sig #{blood_fn}` exited #{status}: #{String.trim(output)}"}
    end
  end

  @doc """
  Resolves the effective scheduler (`:normal`, `:dirty_cpu`, or `:dirty_io`) for a NIF spec
  given its Blood effect analysis. Emits a warning if an I/O-bearing function is pinned to `:normal`.
  """
  @spec resolve_schedule(atom(), String.t(), atom(), analysis() | nil) ::
          {:normal | :dirty_cpu | :dirty_io, [String.t()]}
  def resolve_schedule(:auto, _blood_fn, _nif_name, %{has_io?: true}) do
    {:dirty_io, []}
  end

  def resolve_schedule(:auto, _blood_fn, _nif_name, _analysis) do
    {:normal, []}
  end

  def resolve_schedule(:normal, blood_fn, nif_name, %{has_io?: true, io_effects: io_effects}) do
    warning =
      "Hema NIF `#{nif_name}` calls `#{blood_fn}` which declares I/O effects " <>
        "#{inspect(io_effects)} while scheduled on :normal; consider `schedule: :dirty_io` or `schedule: :auto`."

    {:normal, [warning]}
  end

  def resolve_schedule(explicit, _blood_fn, _nif_name, _analysis)
      when explicit in [:normal, :dirty_cpu, :dirty_io] do
    {explicit, []}
  end

  @doc """
  Returns true if `effect_name` represents a known blocking/host I/O capability in Blood.
  """
  @spec io_effect?(String.t()) :: boolean()
  def io_effect?(effect_name) when is_binary(effect_name) do
    Enum.any?(@io_effect_prefixes, fn prefix ->
      effect_name == prefix or String.starts_with?(effect_name, prefix)
    end)
  end

  @doc """
  Returns true if `effect_name` is provided by `std.sys.Host`.
  """
  @spec host_effect?(String.t()) :: boolean()
  def host_effect?(effect_name) when is_binary(effect_name) do
    Enum.any?(@host_service_prefixes, fn prefix ->
      effect_name == prefix or String.starts_with?(effect_name, prefix)
    end)
  end

  defp extract_braced_row(sig, keyword) do
    case Regex.run(~r/\b#{keyword}\s*\{([^}]*)\}/, sig) do
      [_, inner] ->
        inner
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))

      nil ->
        []
    end
  end
end
