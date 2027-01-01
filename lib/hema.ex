defmodule Hema do
  @moduledoc """
  Pure Blood NIF integration for the Erlang/Elixir BEAM.

  ## Usage

      defmodule MyApp.Native do
        use Hema,
          otp_app: :my_app,
          package: :my_native,
          resources: [
            {:counter, blood_type: "my_native.state.Counter", dtor: "my_native.state.counter_dtor"}
          ],
          nifs: [
            {:identity, 1, kind: :identity},
            {:add, 2, blood: "my_native.ops.add_i64", args: [:i64, :i64], returns: :i64, fails: :overflow}
          ]
      end

  When `nifs:` is provided, Hema introspects Blood effect rows (`Hema.Effects`),
  generates a pure-Blood registration and nested-`@c_fn` trap-firewall file
  (`hema_nif_gen.blood`) inside the Blood package, compiles it incrementally via
  `blood build --emit cdylib`, defines Elixir NIF stubs (`:erlang.nif_error(:nif_not_loaded)`),
  and injects `@on_load` to load the `.so`.
  """

  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      otp_app = Keyword.fetch!(opts, :otp_app)
      app_env = Application.compile_env(otp_app, __MODULE__, [])

      {_status, hema_config} = Hema.Compiler.compile_package(__MODULE__, otp_app, app_env, opts)

      for resource <- hema_config.external_resources do
        @external_resource resource
      end

      @hema_load_from hema_config.load_from
      @hema_load_data hema_config.load_data
      @hema_load_data_fun hema_config.load_data_fun
      @hema_nifs hema_config.nifs
      @hema_analyses hema_config.nif_analyses
      @hema_resources hema_config.resources
      @hema_structs hema_config.structs
      @hema_enums hema_config.enums

      @before_compile Hema
    end
  end

  defmacro __before_compile__(env) do
    default_load_data = Hema.Config.default_load_data()
    load_data = Module.get_attribute(env.module, :hema_load_data)
    load_data_fun = Module.get_attribute(env.module, :hema_load_data_fun)
    nifs = Module.get_attribute(env.module, :hema_nifs)
    resources = Module.get_attribute(env.module, :hema_resources) || []
    structs = Module.get_attribute(env.module, :hema_structs) || []
    enums = Module.get_attribute(env.module, :hema_enums) || []

    load_data_ast =
      case {load_data, load_data_fun} do
        {data, nil} ->
          quote do: unquote(Macro.escape(data))

        {^default_load_data, {mod, fun}} ->
          quote do: apply(unquote(mod), unquote(fun), [])
      end

    Module.register_attribute(env.module, :hema_audit, persist: true)

    stub_asts =
      if is_list(nifs) do
        specs = Hema.Codegen.normalize_nifs!(nifs, resources, structs, enums)
        analyses = Module.get_attribute(env.module, :hema_analyses)
        metadata = Hema.Audit.metadata(specs, analyses, structs, enums)
        Module.put_attribute(env.module, :hema_audit, metadata)

        specs
        |> Enum.reject(fn %{name: name, arity: arity} ->
          Module.defines?(env.module, {name, arity})
        end)
        |> Enum.map(fn %{name: name, arity: arity} ->
          args =
            if arity == 0 do
              []
            else
              for i <- 1..arity, do: Macro.var(:"_arg#{i}", __MODULE__)
            end

          quote do
            def unquote(name)(unquote_splicing(args)) do
              :erlang.nif_error(:nif_not_loaded)
            end
          end
        end)
      else
        Module.put_attribute(env.module, :hema_audit, :unavailable)
        []
      end

    quote do
      @on_load :__hema_init__

      @doc false
      def __hema_init__ do
        :code.purge(__MODULE__)

        {otp_app, path} = @hema_load_from

        load_path =
          otp_app
          |> Application.app_dir(path)
          |> String.to_charlist()

        :erlang.load_nif(load_path, unquote(load_data_ast))
      end

      unquote_splicing(stub_asts)
    end
  end
end
