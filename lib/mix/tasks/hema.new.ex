defmodule Mix.Tasks.Hema.New do
  @shortdoc "Scaffolds a new pure-Blood Hema NIF package and Elixir binding module"
  @moduledoc """
  Generates a new pure-Blood NIF package (`package.blood` + `ops.blood`) and a
  matching Elixir `use Hema` binding module.

  ## Usage

      mix hema.new my_calc
      mix hema.new my_calc --module MyApp.Calc --path native/my_calc

  ## Options

    * `--module` - Elixir module name to generate (default: `<App>.<Package>`)
    * `--path` - Directory for the Blood package (default: `native/<package>`)
    * `--otp-app` - OTP application name (default: current Mix project `:app`)
    * `--toolchain` - Blood toolchain version in `package.blood` (default: `"0.0.24"`)
    * `--no-module` - Skip generating the Elixir module file
    * `--force` - Overwrite existing files without raising
  """

  use Mix.Task

  @default_toolchain "0.0.24"

  @impl true
  def run(args) do
    {opts, positional, invalid} =
      OptionParser.parse(args,
        strict: [
          module: :string,
          path: :string,
          otp_app: :string,
          toolchain: :string,
          no_module: :boolean,
          force: :boolean
        ]
      )

    if invalid != [] do
      Mix.raise("Unknown option(s): #{inspect(invalid)}")
    end

    case positional do
      [package_name] ->
        files = scaffold!(package_name, opts, File.cwd!())

        Mix.shell().info("Created Hema Blood NIF scaffold for `#{package_name}`:")

        for rel <- files do
          Mix.shell().info("  * #{rel}")
        end

        Mix.shell().info("""

        Recommended `.gitignore` entries:
          /priv/native/*.so
          /priv/native/*.dylib
          /priv/native/*.dll
          /native/*/.blood/
          /native/*/.blood-store/
          /native/*/hema_nif_gen.blood
        """)

      _ ->
        Mix.raise("Usage: mix hema.new <package_name> [--module ModuleName] [--path native/<pkg>]")
    end
  end

  @doc false
  @spec scaffold!(String.t(), keyword(), String.t()) :: [String.t()]
  def scaffold!(package_name, opts \\ [], root \\ File.cwd!()) do
    unless Regex.match?(~r/^[a-z][a-z0-9_]*$/, package_name) do
      Mix.raise(
        "Package name must be a snake_case Blood identifier (^[a-z][a-z0-9_]*$), got: #{inspect(package_name)}"
      )
    end

    otp_app =
      case Keyword.get(opts, :otp_app) do
        nil ->
          if Code.ensure_loaded?(Mix.Project) and Mix.Project.get() != nil do
            Mix.Project.config()[:app] || :my_app
          else
            :my_app
          end

        app when is_binary(app) ->
          String.to_atom(app)

        app when is_atom(app) ->
          app
      end

    module_name =
      Keyword.get(opts, :module) ||
        "#{Macro.camelize(Atom.to_string(otp_app))}.#{Macro.camelize(package_name)}"

    unless Regex.match?(~r/^[A-Z][A-Za-z0-9_]*(\.[A-Z][A-Za-z0-9_]*)*$/, module_name) do
      Mix.raise("Invalid Elixir module name: #{inspect(module_name)}")
    end

    rel_pkg_dir = Keyword.get(opts, :path, "native/#{package_name}")
    toolchain = Keyword.get(opts, :toolchain, @default_toolchain)
    force? = Keyword.get(opts, :force, false)
    skip_module? = Keyword.get(opts, :no_module, false)

    planned = [
      {Path.join(rel_pkg_dir, "package.blood"), render_package_blood(package_name, toolchain)},
      {Path.join(rel_pkg_dir, "ops.blood"), render_ops_blood(package_name)}
    ]

    planned =
      if skip_module? do
        planned
      else
        rel_ex_path = module_to_lib_path(module_name)
        planned ++ [{rel_ex_path, render_elixir_module(module_name, otp_app, package_name, rel_pkg_dir)}]
      end

    unless force? do
      for {rel, _content} <- planned do
        abs = Path.join(root, rel)

        if File.exists?(abs) do
          Mix.raise("File already exists: #{rel} (pass --force to overwrite)")
        end
      end
    end

    for {rel, content} <- planned do
      abs = Path.join(root, rel)
      abs |> Path.dirname() |> File.mkdir_p!()
      File.write!(abs, content)
    end

    Enum.map(planned, &elem(&1, 0))
  end

  defp module_to_lib_path(module_name) do
    segments =
      module_name
      |> String.split(".")
      |> Enum.map(&Macro.underscore/1)

    Path.join(["lib" | segments]) <> ".ex"
  end

  defp render_package_blood(package_name, toolchain) do
    """
    Package {
        name: "#{package_name}"
        src: "."
        toolchain: "#{toolchain}"
        caps: []
        ffi: Ffi {
            symbols: [
                "@indirect",
                "calloc",
                "free",
                "dlsym",
                "strlen",
                "blood_last_trap_code",
                "blood_last_trap_msg",
                "blood_cdylib_last_trap",
                "nif_init",
                "hema_gen_*",
            ]
        }
    }
    """
  end

  defp render_ops_blood(package_name) do
    """
    namespace #{package_name}.ops

    pub fn add_i64(a: i64, b: i64) -> i64 fails { std.Overflow } {
        std.i64.checked_add(a, b)?
    }

    pub fn greet(name: str) -> str {
        "Hello, ${name}!"
    }
    """
  end

  defp render_elixir_module(module_name, otp_app, package_name, rel_pkg_dir) do
    """
    defmodule #{module_name} do
      use Hema,
        otp_app: :#{otp_app},
        package: :#{package_name},
        path: #{inspect(rel_pkg_dir)},
        nifs: [
          {:identity, 1, kind: :identity},
          {:add, 2,
           blood: "#{package_name}.ops.add_i64",
           args: [:i64, :i64],
           returns: {:result, :i64},
           fails: :overflow},
          {:greet, 1,
           blood: "#{package_name}.ops.greet",
           args: [:string],
           returns: :string}
        ]
    end
    """
  end
end
