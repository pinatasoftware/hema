defmodule Hema.Codegen do
  @moduledoc """
  Pure-Blood NIF registration, core-type codec, BEAM resource, and nested-`@c_fn`
  trap-firewall code generator.

  Generates a single Blood source file (`hema_nif_gen.blood`) inside a Blood package
  from declarative `nifs:` and `resources:` specs in `use Hema`. Generates **only Blood**
  (zero C code).
  """

  alias Hema.Effects

  @generated_filename "hema_nif_gen.blood"

  @schedule_flags %{
    normal: "0u32",
    dirty_cpu: "1u32",
    dirty_io: "2u32"
  }

  @doc """
  Filename written inside the Blood package directory when `nifs:` is configured.
  """
  @spec generated_filename() :: String.t()
  def generated_filename, do: @generated_filename

  @doc """
  Returns the exact `ffi.symbols` entries a Blood `package.blood` needs for generated bindings.
  """
  @spec required_ffi_symbols() :: [String.t()]
  def required_ffi_symbols do
    [
      "@indirect",
      "calloc",
      "free",
      "dlsym",
      "strlen",
      "blood_last_trap_code",
      "blood_last_trap_msg",
      "blood_cdylib_last_trap",
      "nif_init",
      "hema_gen_*"
    ]
  end

  @doc """
  Validates normalized NIF/resource specs and writes `hema_nif_gen.blood` only if contents changed.
  Returns `{:ok, generated_path, changed?}`.
  """
  @spec write_if_changed!(Hema.Config.t(), String.t(), map()) :: {:ok, String.t(), boolean()}
  def write_if_changed!(%Hema.Config{} = config, package_dir, effect_analyses \\ %{}) do
    {source, warnings} =
      generate_with_warnings(config.module, config.package, config.nifs, config.resources, effect_analyses)

    Enum.each(warnings, &IO.warn/1)

    target = Path.join(package_dir, @generated_filename)

    case File.read(target) do
      {:ok, ^source} ->
        {:ok, target, false}

      _ ->
        File.write!(target, source)
        {:ok, target, true}
    end
  end

  @doc """
  Normalizes and validates a list of resource specifications.
  """
  @spec normalize_resources!(list()) :: [map()]
  def normalize_resources!(resources) when is_list(resources) do
    normalized = Enum.map(resources, &normalize_resource!/1)

    dups =
      normalized
      |> Enum.frequencies_by(& &1.name)
      |> Enum.filter(fn {_k, c} -> c > 1 end)

    if dups != [] do
      raise ArgumentError, "Duplicate Hema resource names: #{inspect(Enum.map(dups, &elem(&1, 0)))}"
    end

    normalized
  end

  @doc """
  Normalizes and validates a list of NIF specifications.
  """
  @spec normalize_nifs!(list(), list()) :: [map()]
  def normalize_nifs!(nifs, resources \\ [])

  def normalize_nifs!(nifs, resources) when is_list(nifs) and nifs != [] do
    res_names = resources |> normalize_resources!() |> MapSet.new(& &1.name)
    normalized = Enum.map(nifs, &normalize_nif!(&1, res_names))

    dups =
      normalized
      |> Enum.frequencies_by(&{&1.name, &1.arity})
      |> Enum.filter(fn {_k, count} -> count > 1 end)

    if dups != [] do
      raise ArgumentError, "Duplicate Hema NIF entries: #{inspect(Enum.map(dups, &elem(&1, 0)))}"
    end

    normalized
  end

  def normalize_nifs!(other, _resources) do
    raise ArgumentError, "Hema :nifs must be a non-empty list of NIF specs, got: #{inspect(other)}"
  end

  @doc """
  Renders deterministic pure-Blood source code for `hema_nif_gen.blood`.
  """
  @spec generate(module(), String.t(), list(), list(), map()) :: String.t()
  def generate(module, package, nifs, resources \\ [], effect_analyses \\ %{}) do
    {source, _warnings} = generate_with_warnings(module, package, nifs, resources, effect_analyses)
    source
  end

  @doc """
  Renders deterministic pure-Blood source code and returns `{source, warnings}`
  (including effect-aware scheduling warnings when I/O effects run on `:normal`).
  """
  @spec generate_with_warnings(module(), String.t(), list(), list(), map()) ::
          {String.t(), [String.t()]}
  def generate_with_warnings(module, package, nifs, resources \\ [], effect_analyses \\ %{})
      when is_atom(module) and is_binary(package) do
    res_specs =
      resources
      |> normalize_resources!()
      |> Enum.map(fn r ->
        layers =
          case r.dtor && Map.get(effect_analyses, r.dtor) do
            %{host_layers: ls} -> ls
            _ -> []
          end

        Map.put(r, :host_layers, layers)
      end)

    raw_specs = normalize_nifs!(nifs, resources)

    {specs, warnings} =
      Enum.map_reduce(raw_specs, [], fn spec, warn_acc ->
        case spec.kind do
          :typed ->
            analysis = Map.get(effect_analyses, spec.blood)
            {resolved_sched, warns} = Effects.resolve_schedule(spec.schedule, spec.blood, spec.name, analysis)
            layers = if analysis != nil, do: analysis.host_layers, else: []
            {%{spec | schedule: resolved_sched, host_layers: layers}, warn_acc ++ warns}

          _ ->
            sched = if spec.schedule == :auto, do: :normal, else: spec.schedule
            {%{spec | schedule: sched}, warn_acc}
        end
      end)

    erl_mod_name = Atom.to_string(module)

    source = """
    // GENERATED BY HEMA — DO NOT EDIT MANUALLY.
    // Pure-Blood BEAM NIF registration, codecs, resources, and nested `@c_fn` trap firewall
    // for `#{erl_mod_name}`. Zero C code.
    namespace #{package}.hema_gen

    priv const ERL_NIF_MAJOR_VERSION: i32 = 2i32
    priv const ERL_NIF_MINOR_VERSION: i32 = 18i32
    priv const ERL_NIF_DIRTY_NIF_OPTION: u32 = 1u32
    priv const SIZEOF_ERL_NIF_RESOURCE_TYPE_INIT: u64 = 40u64
    priv const ERL_NIF_UTF8: u32 = 2u32
    priv const ERL_NIF_MAP_ITERATOR_FIRST: u32 = 1u32
    priv const ERL_NIF_RT_CREATE_TAKEOVER: u32 = 3u32

    // POSIX RTLD_DEFAULT: ((void *)0) on Linux glibc, ((void *)-2) on macOS/Darwin.
    priv fn rtld_default() -> u64 {
        if std.os.target() is .MacOs { 0xFFFF_FFFF_FFFF_FFFEu64 } else { 0u64 }
    }

    @derive(Copy)
    @repr(C)
    priv struct ErlNifFunc {
        name: std.ffi.Ptr<u8>
        arity: u32
        fptr: std.ffi.CFn<u64>
        flags: u32
    }

    @derive(Copy)
    @repr(C)
    priv struct ErlNifEntry {
        major: i32
        minor: i32
        name: std.ffi.Ptr<u8>
        num_of_funcs: i32
        funcs: std.ffi.Ptr<ErlNifFunc>
        load: std.ffi.CFn<u64>
        reload: std.ffi.CFn<u64>
        upgrade: std.ffi.CFn<u64>
        unload: std.ffi.CFn<u64>
        vm_variant: std.ffi.Ptr<u8>
        options: u32
        sizeof_resource_type_init: std.ffi.CSize
        min_erts: std.ffi.Ptr<u8>
    }

    @derive(Copy)
    @repr(C)
    priv struct ErlNifResourceTypeInit {
        dtor: std.ffi.CFn<u64>
        stop: std.ffi.CFn<u64>
        down: std.ffi.CFn<u64>
        members: i32
        dyncall: std.ffi.CFn<u64>
    }

    @derive(Copy)
    @repr(C)
    priv struct ErlNifBinary {
        size: std.ffi.CSize
        data_raw: u64
        ref_bin: u64
        spare0: u64
        spare1: u64
    }

    @derive(Copy)
    @repr(C)
    priv struct ErlNifMapIterator {
        w0: u64
        w1: u64
        w2: u64
        w3: u64
        w4: u64
        w5: u64
        w6: u64
    }

    @derive(Copy)
    @repr(C)
    priv struct ErtsApi {
        enif_get_long: u64
        enif_make_long: u64
        enif_make_int: u64
        enif_get_double: u64
        enif_make_double: u64
        enif_make_badarg: u64
        enif_raise_exception: u64
        enif_make_atom: u64
        enif_get_atom_length: u64
        enif_get_atom: u64
        enif_make_new_atom_len: u64
        enif_make_existing_atom_len: u64
        enif_inspect_binary: u64
        enif_make_new_binary: u64
        enif_get_tuple: u64
        enif_make_tuple_from_array: u64
        enif_get_list_length: u64
        enif_get_list_cell: u64
        enif_make_list_from_array: u64
        enif_is_map: u64
        enif_get_map_size: u64
        enif_make_new_map: u64
        enif_make_map_from_arrays: u64
        enif_map_iterator_create: u64
        enif_map_iterator_destroy: u64
        enif_map_iterator_get_pair: u64
        enif_map_iterator_next: u64
        enif_init_resource_type: u64
        enif_alloc_resource: u64
        enif_release_resource: u64
        enif_make_resource: u64
        enif_get_resource: u64
        enif_mutex_create: u64
        enif_mutex_destroy: u64
        enif_mutex_lock: u64
        enif_mutex_unlock: u64
        enif_consume_timeslice: u64
        enif_thread_type: u64
    #{render_resource_api_fields(res_specs)}
    }

    #{render_resource_boxes(res_specs)}

    priv shareable extern service LibcAlloc {
        fn calloc(count: std.ffi.CSize, size: std.ffi.CSize) -> u64 = "calloc";
        fn free(ptr: u64) = "free";
        fn dlsym(handle: u64, symbol: std.ffi.CStr) -> u64 = "dlsym";
        fn strlen(s: std.ffi.Ptr<u8>) -> std.ffi.CSize = "strlen";
    }

    priv shareable extern service BloodRtHooks {
        fn last_trap_code() -> i32 = "blood_last_trap_code";
        fn last_trap_msg() -> Option<std.ffi.Ptr<u8>> = "blood_last_trap_msg";
        fn cdylib_last_trap() -> i32 = "blood_cdylib_last_trap";
    }

    priv shareable extern service ErtsCall {
        @indirect fn priv_data(fp: u64, env: u64) -> u64;
        @indirect fn get_long(fp: u64, env: u64, term: u64, mut out: std.ffi.CLong) -> i32;
        @indirect fn make_long(fp: u64, env: u64, value: std.ffi.CLong) -> u64;
        @indirect fn make_int(fp: u64, env: u64, value: i32) -> u64;
        @indirect fn get_double(fp: u64, env: u64, term: u64, mut out: f64) -> i32;
        @indirect fn make_double(fp: u64, env: u64, value: f64) -> u64;
        @indirect fn make_badarg(fp: u64, env: u64) -> u64;
        @indirect fn raise_exception(fp: u64, env: u64, reason: u64) -> u64;
        @indirect fn make_atom(fp: u64, env: u64, name: std.ffi.CStr) -> u64;
        @indirect fn get_atom_length(fp: u64, env: u64, term: u64, mut len: u32, enc: u32) -> i32;
        @indirect fn get_atom(fp: u64, env: u64, term: u64, buf: std.ffi.MutPtr<u8>, len: u32, enc: u32) -> i32;
        @indirect fn make_new_atom_len(fp: u64, env: u64, name: std.ffi.Ptr<u8>, len: std.ffi.CSize, mut out: u64, enc: u32) -> i32;
        @indirect fn make_existing_atom_len(fp: u64, env: u64, name: std.ffi.Ptr<u8>, len: std.ffi.CSize, mut out: u64, enc: u32) -> i32;
        @indirect fn inspect_binary(fp: u64, env: u64, term: u64, mut bin: ErlNifBinary) -> i32;
        @indirect fn make_new_binary(fp: u64, env: u64, size: std.ffi.CSize, mut term_out: u64) -> u64;
        @indirect fn get_tuple(fp: u64, env: u64, term: u64, mut arity: i32, mut arr_out: u64) -> i32;
        @indirect fn make_tuple_from_array(fp: u64, env: u64, arr: std.ffi.Ptr<u64>, cnt: u32) -> u64;
        @indirect fn get_list_length(fp: u64, env: u64, term: u64, mut len: u32) -> i32;
        @indirect fn get_list_cell(fp: u64, env: u64, term: u64, mut head: u64, mut tail: u64) -> i32;
        @indirect fn make_list_from_array(fp: u64, env: u64, arr: Option<std.ffi.Ptr<u64>>, cnt: u32) -> u64;
        @indirect fn is_map(fp: u64, env: u64, term: u64) -> i32;
        @indirect fn get_map_size(fp: u64, env: u64, term: u64, mut sz: std.ffi.CSize) -> i32;
        @indirect fn make_new_map(fp: u64, env: u64) -> u64;
        @indirect fn make_map_from_arrays(fp: u64, env: u64, ks: std.ffi.Ptr<u64>, vs: std.ffi.Ptr<u64>, cnt: std.ffi.CSize, mut out: u64) -> i32;
        @indirect fn map_iter_create(fp: u64, env: u64, map: u64, mut iter: ErlNifMapIterator, entry: u32) -> i32;
        @indirect fn map_iter_destroy(fp: u64, env: u64, mut iter: ErlNifMapIterator);
        @indirect fn map_iter_get_pair(fp: u64, env: u64, mut iter: ErlNifMapIterator, mut k: u64, mut v: u64) -> i32;
        @indirect fn map_iter_next(fp: u64, env: u64, mut iter: ErlNifMapIterator) -> i32;
        @indirect fn init_resource_type(fp: u64, env: u64, name: std.ffi.CStr, init: ErlNifResourceTypeInit, flags: u32, mut tried: u32) -> u64;
        @indirect fn alloc_resource(fp: u64, rt: u64, size: std.ffi.CSize) -> u64;
        @indirect fn release_resource(fp: u64, obj: u64);
        @indirect fn make_resource(fp: u64, env: u64, obj: u64) -> u64;
        @indirect fn get_resource(fp: u64, env: u64, term: u64, rt: u64, mut obj_out: u64) -> i32;
        @indirect fn mutex_create(fp: u64, name: std.ffi.CStr) -> u64;
        @indirect fn mutex_destroy(fp: u64, mtx: u64);
        @indirect fn mutex_lock(fp: u64, mtx: u64);
        @indirect fn mutex_unlock(fp: u64, mtx: u64);
        @indirect fn consume_timeslice(fp: u64, env: u64, percent: i32) -> i32;
        @indirect fn thread_type(fp: u64) -> i32;
        @indirect fn run_nif_inner(fp: u64, env_raw: u64, argc: i32, argv_raw: u64, api_raw: u64) -> u64;
        @indirect fn run_dtor_inner(fp: u64, data_raw: u64);
    }

    priv shareable extern service NifSymbols {
        @c_symbol("hema_gen_load") fn load() -> std.ffi.CFn<u64>;
        @c_symbol("hema_gen_unload") fn unload() -> std.ffi.CFn<u64>;
    #{render_resource_symbol_decls(res_specs)}
    #{render_symbol_decls(specs)}
    }

    priv fn cstr_ptr(s: std.ffi.CStr) -> std.ffi.Ptr<u8> needs { std.Unsafe } {
        std.ffi.Ptr.from_raw<u8>(std.ffi.CStr.as_ptr(s))
    }

    priv fn badarg_dynamic(env_raw: u64) -> u64 needs { LibcAlloc, ErtsCall } {
        let fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_badarg")
        if fp == 0u64 { return 0u64 }
        ErtsCall.make_badarg(fp, env_raw)
    }

    priv fn load_api_raw(env_raw: u64) -> u64 needs { LibcAlloc, ErtsCall } {
        let priv_data_fp = LibcAlloc.dlsym(rtld_default(), c"enif_priv_data")
        if priv_data_fp == 0u64 { return 0u64 }
        ErtsCall.priv_data(priv_data_fp, env_raw)
    }

    priv fn raise_blood_trap(api: ErtsApi, env_raw: u64, code: i32) -> u64
        needs { std.Unsafe, LibcAlloc, BloodRtHooks, ErtsCall }
    {
        let tag_term = ErtsCall.make_atom(api.enif_make_atom, env_raw, c"blood_trap")
        let code_term = ErtsCall.make_int(api.enif_make_int, env_raw, code)
        let msg_term: u64 = match BloodRtHooks.last_trap_msg() {
            .Some(msg_ptr) => {
                let msg_len = LibcAlloc.strlen(msg_ptr).to_u64()
                let bin_term: u64 = 0u64
                let dst_raw = ErtsCall.make_new_binary(
                    api.enif_make_new_binary,
                    env_raw,
                    std.ffi.CSize.from_u64(msg_len),
                    mut bin_term,
                )
                if dst_raw != 0u64 {
                    let dst = std.ffi.MutPtr.from_raw<u8>(dst_raw)
                    let i: u64 = 0u64
                    while i < msg_len {
                        dst.write_at(i, msg_ptr.read_at(i))
                        i = i + 1u64
                    }
                    bin_term
                } else {
                    ErtsCall.make_atom(api.enif_make_atom, env_raw, c"oom")
                }
            }
            .None => ErtsCall.make_atom(api.enif_make_atom, env_raw, c"no_message")
        }

        let arr_raw = LibcAlloc.calloc(std.ffi.CSize.from_u64(3u64), std.ffi.CSize.from_u64(8u64))
        if arr_raw == 0u64 {
            return ErtsCall.raise_exception(api.enif_raise_exception, env_raw, tag_term)
        }
        let arr_mut = std.ffi.MutPtr.from_raw<u64>(arr_raw)
        arr_mut.write_at(0u64, tag_term)
        arr_mut.write_at(1u64, code_term)
        arr_mut.write_at(2u64, msg_term)
        let tuple_term = ErtsCall.make_tuple_from_array(
            api.enif_make_tuple_from_array,
            env_raw,
            std.ffi.Ptr.as_const(arr_mut),
            3u32,
        )
        LibcAlloc.free(arr_raw)
        ErtsCall.raise_exception(api.enif_raise_exception, env_raw, tuple_term)
    }

    // ---- Core ERTS Term Codecs (Pure Blood) ----

    priv fn decode_i64(api: ErtsApi, env_raw: u64, term: u64) -> Option<i64> needs { ErtsCall } {
        let out = std.ffi.CLong.from_i64(0i64)
        if ErtsCall.get_long(api.enif_get_long, env_raw, term, mut out) == 0i32 { return .None }
        .Some(out.to_i64())
    }

    priv fn encode_i64(api: ErtsApi, env_raw: u64, v: i64) -> Option<u64> needs { ErtsCall } {
        .Some(ErtsCall.make_long(api.enif_make_long, env_raw, std.ffi.CLong.from_i64(v)))
    }

    priv fn decode_f64(api: ErtsApi, env_raw: u64, term: u64) -> Option<f64> needs { ErtsCall } {
        let out: f64 = 0.0f64
        if ErtsCall.get_double(api.enif_get_double, env_raw, term, mut out) == 0i32 { return .None }
        .Some(out)
    }

    priv fn encode_f64(api: ErtsApi, env_raw: u64, v: f64) -> Option<u64> needs { ErtsCall } {
        if !std.f64.is_finite(v) { return .None }
        .Some(ErtsCall.make_double(api.enif_make_double, env_raw, v))
    }

    priv fn decode_atom(api: ErtsApi, env_raw: u64, term: u64) -> Option<str>
        needs { std.Unsafe, LibcAlloc, ErtsCall }
    {
        let atom_len: u32 = 0u32
        if ErtsCall.get_atom_length(api.enif_get_atom_length, env_raw, term, mut atom_len, ERL_NIF_UTF8) == 0i32 {
            return .None
        }
        let n = atom_len.to_u64()
        let buf_size = n + 1u64
        let buf_raw = LibcAlloc.calloc(std.ffi.CSize.from_u64(1u64), std.ffi.CSize.from_u64(buf_size))
        if buf_raw == 0u64 { return .None }
        let buf_mut = std.ffi.MutPtr.from_raw<u8>(buf_raw)
        let rc = ErtsCall.get_atom(api.enif_get_atom, env_raw, term, buf_mut, buf_size.to_u32(), ERL_NIF_UTF8)
        if rc == 0i32 {
            LibcAlloc.free(buf_raw)
            return .None
        }
        let bytes: Vec<u8> = Vec.with_capacity(n)
        let buf_ptr = std.ffi.Ptr.as_const(buf_mut)
        let i: u64 = 0u64
        while i < n {
            bytes.push(buf_ptr.read_at(i))
            i = i + 1u64
        }
        LibcAlloc.free(buf_raw)
        try {
            .Some(std.text.from_utf8(bytes)?)
        } catch {
            std.Malformed { .. } => .None
        }
    }

    priv fn encode_atom(api: ErtsApi, env_raw: u64, s: str) -> Option<u64>
        needs { std.Unsafe, LibcAlloc, ErtsCall }
    {
        let n = s.len()
        let out_term: u64 = 0u64
        if n == 0u64 {
            if ErtsCall.make_new_atom_len(
                api.enif_make_new_atom_len,
                env_raw,
                cstr_ptr(c""),
                std.ffi.CSize.from_u64(0u64),
                mut out_term,
                ERL_NIF_UTF8,
            ) == 0i32 {
                return .None
            }
            return .Some(out_term)
        }
        let buf_raw = LibcAlloc.calloc(std.ffi.CSize.from_u64(1u64), std.ffi.CSize.from_u64(n))
        if buf_raw == 0u64 { return .None }
        let buf_mut = std.ffi.MutPtr.from_raw<u8>(buf_raw)
        let i: u64 = 0u64
        while i < n {
            buf_mut.write_at(i, s.byte(i))
            i = i + 1u64
        }
        let ok = ErtsCall.make_new_atom_len(
            api.enif_make_new_atom_len,
            env_raw,
            std.ffi.Ptr.as_const(buf_mut),
            std.ffi.CSize.from_u64(n),
            mut out_term,
            ERL_NIF_UTF8,
        )
        LibcAlloc.free(buf_raw)
        if ok == 0i32 { return .None }
        .Some(out_term)
    }

    priv fn encode_existing_atom(api: ErtsApi, env_raw: u64, s: str) -> Option<u64>
        needs { std.Unsafe, LibcAlloc, ErtsCall }
    {
        let n = s.len()
        let out_term: u64 = 0u64
        if n == 0u64 {
            if ErtsCall.make_existing_atom_len(
                api.enif_make_existing_atom_len,
                env_raw,
                cstr_ptr(c""),
                std.ffi.CSize.from_u64(0u64),
                mut out_term,
                ERL_NIF_UTF8,
            ) == 0i32 {
                return .None
            }
            return .Some(out_term)
        }
        let buf_raw = LibcAlloc.calloc(std.ffi.CSize.from_u64(1u64), std.ffi.CSize.from_u64(n))
        if buf_raw == 0u64 { return .None }
        let buf_mut = std.ffi.MutPtr.from_raw<u8>(buf_raw)
        let i: u64 = 0u64
        while i < n {
            buf_mut.write_at(i, s.byte(i))
            i = i + 1u64
        }
        let ok = ErtsCall.make_existing_atom_len(
            api.enif_make_existing_atom_len,
            env_raw,
            std.ffi.Ptr.as_const(buf_mut),
            std.ffi.CSize.from_u64(n),
            mut out_term,
            ERL_NIF_UTF8,
        )
        LibcAlloc.free(buf_raw)
        if ok == 0i32 { return .None }
        .Some(out_term)
    }

    priv fn decode_bool(api: ErtsApi, env_raw: u64, term: u64) -> Option<bool>
        needs { std.Unsafe, LibcAlloc, ErtsCall }
    {
        let .Some(name) = decode_atom(api, env_raw, term) else { return .None }
        if name == "true" { return .Some(true) }
        if name == "false" { return .Some(false) }
        .None
    }

    priv fn encode_bool(api: ErtsApi, env_raw: u64, v: bool) -> Option<u64> needs { ErtsCall } {
        if v {
            .Some(ErtsCall.make_atom(api.enif_make_atom, env_raw, c"true"))
        } else {
            .Some(ErtsCall.make_atom(api.enif_make_atom, env_raw, c"false"))
        }
    }

    priv fn make_tagged_tuple2(api: ErtsApi, env_raw: u64, tag: std.ffi.CStr, payload: u64) -> u64
        needs { std.Unsafe, LibcAlloc, ErtsCall }
    {
        let arr_raw = LibcAlloc.calloc(std.ffi.CSize.from_u64(2u64), std.ffi.CSize.from_u64(8u64))
        if arr_raw == 0u64 { return ErtsCall.make_badarg(api.enif_make_badarg, env_raw) }
        let arr = std.ffi.MutPtr.from_raw<u64>(arr_raw)
        arr.write_at(0u64, ErtsCall.make_atom(api.enif_make_atom, env_raw, tag))
        arr.write_at(1u64, payload)
        let tup = ErtsCall.make_tuple_from_array(
            api.enif_make_tuple_from_array,
            env_raw,
            std.ffi.Ptr.as_const(arr),
            2u32,
        )
        LibcAlloc.free(arr_raw)
        tup
    }

    priv fn make_ok_tuple(api: ErtsApi, env_raw: u64, val: u64) -> u64
        needs { std.Unsafe, LibcAlloc, ErtsCall }
    {
        make_tagged_tuple2(api, env_raw, c"ok", val)
    }

    priv fn make_error_atom_tuple(api: ErtsApi, env_raw: u64, reason: std.ffi.CStr) -> u64
        needs { std.Unsafe, LibcAlloc, ErtsCall }
    {
        let reason_atom = ErtsCall.make_atom(api.enif_make_atom, env_raw, reason)
        make_tagged_tuple2(api, env_raw, c"error", reason_atom)
    }

    priv fn decode_binary(api: ErtsApi, env_raw: u64, term: u64) -> Option<Vec<u8>>
        needs { std.Unsafe, ErtsCall }
    {
        let bin = ErlNifBinary {
            size: std.ffi.CSize.from_u64(0u64),
            data_raw: 0u64,
            ref_bin: 0u64,
            spare0: 0u64,
            spare1: 0u64,
        }
        if ErtsCall.inspect_binary(api.enif_inspect_binary, env_raw, term, mut bin) == 0i32 {
            return .None
        }
        let n = bin.size.to_u64()
        let out: Vec<u8> = Vec.with_capacity(n)
        if n > 0u64 {
            if bin.data_raw == 0u64 { return .None }
            let data_ptr = std.ffi.Ptr.from_raw<u8>(bin.data_raw)
            let i: u64 = 0u64
            while i < n {
                out.push(data_ptr.read_at(i))
                i = i + 1u64
            }
        }
        .Some(move out)
    }

    priv fn encode_binary(api: ErtsApi, env_raw: u64, data: Vec<u8>) -> Option<u64>
        needs { std.Unsafe, ErtsCall }
    {
        let n = data.len()
        let bin_term: u64 = 0u64
        let dst_raw = ErtsCall.make_new_binary(
            api.enif_make_new_binary,
            env_raw,
            std.ffi.CSize.from_u64(n),
            mut bin_term,
        )
        if n > 0u64 {
            if dst_raw == 0u64 { return .None }
            let dst = std.ffi.MutPtr.from_raw<u8>(dst_raw)
            let i: u64 = 0u64
            while i < n {
                dst.write_at(i, data[i])
                i = i + 1u64
            }
        }
        .Some(bin_term)
    }

    priv fn decode_string(api: ErtsApi, env_raw: u64, term: u64) -> Option<str>
        needs { std.Unsafe, ErtsCall }
    {
        let .Some(bytes) = decode_binary(api, env_raw, term) else { return .None }
        try {
            .Some(std.text.from_utf8(bytes)?)
        } catch {
            std.Malformed { .. } => .None
        }
    }

    priv fn encode_string(api: ErtsApi, env_raw: u64, s: str) -> Option<u64>
        needs { std.Unsafe, ErtsCall }
    {
        let n = s.len()
        let bin_term: u64 = 0u64
        let dst_raw = ErtsCall.make_new_binary(
            api.enif_make_new_binary,
            env_raw,
            std.ffi.CSize.from_u64(n),
            mut bin_term,
        )
        if n > 0u64 {
            if dst_raw == 0u64 { return .None }
            let dst = std.ffi.MutPtr.from_raw<u8>(dst_raw)
            let i: u64 = 0u64
            while i < n {
                dst.write_at(i, s.byte(i))
                i = i + 1u64
            }
        }
        .Some(bin_term)
    }

    #{render_resource_dtors(res_specs)}

    @c_fn("hema_gen_load")
    priv fn hema_gen_load(
        env: Option<std.ffi.Ptr<u8>>,
        priv_data: Option<std.ffi.MutPtr<u64>>,
        _load_info: u64,
    ) -> i32 {
        provide { std.Unsafe } {
            provide { LibcAlloc, ErtsCall, NifSymbols } {
                let .Some(env_ptr) = env else { return 1i32 }
                let env_raw = env_ptr.raw()
                let .Some(priv_slot) = priv_data else { return 1i32 }

                let get_long_fp = LibcAlloc.dlsym(rtld_default(), c"enif_get_long")
                let make_long_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_long")
                let make_int_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_int")
                let get_double_fp = LibcAlloc.dlsym(rtld_default(), c"enif_get_double")
                let make_double_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_double")
                let make_badarg_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_badarg")
                let raise_exception_fp = LibcAlloc.dlsym(rtld_default(), c"enif_raise_exception")
                let make_atom_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_atom")
                let get_atom_len_fp = LibcAlloc.dlsym(rtld_default(), c"enif_get_atom_length")
                let get_atom_fp = LibcAlloc.dlsym(rtld_default(), c"enif_get_atom")
                let make_new_atom_len_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_new_atom_len")
                let make_existing_atom_len_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_existing_atom_len")
                let inspect_binary_fp = LibcAlloc.dlsym(rtld_default(), c"enif_inspect_binary")
                let make_new_binary_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_new_binary")
                let get_tuple_fp = LibcAlloc.dlsym(rtld_default(), c"enif_get_tuple")
                let make_tuple_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_tuple_from_array")
                let get_list_len_fp = LibcAlloc.dlsym(rtld_default(), c"enif_get_list_length")
                let get_list_cell_fp = LibcAlloc.dlsym(rtld_default(), c"enif_get_list_cell")
                let make_list_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_list_from_array")
                let is_map_fp = LibcAlloc.dlsym(rtld_default(), c"enif_is_map")
                let get_map_size_fp = LibcAlloc.dlsym(rtld_default(), c"enif_get_map_size")
                let make_new_map_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_new_map")
                let make_map_arrays_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_map_from_arrays")
                let map_iter_create_fp = LibcAlloc.dlsym(rtld_default(), c"enif_map_iterator_create")
                let map_iter_destroy_fp = LibcAlloc.dlsym(rtld_default(), c"enif_map_iterator_destroy")
                let map_iter_get_pair_fp = LibcAlloc.dlsym(rtld_default(), c"enif_map_iterator_get_pair")
                let map_iter_next_fp = LibcAlloc.dlsym(rtld_default(), c"enif_map_iterator_next")
                let init_rt_fp = LibcAlloc.dlsym(rtld_default(), c"enif_init_resource_type")
                let alloc_res_fp = LibcAlloc.dlsym(rtld_default(), c"enif_alloc_resource")
                let release_res_fp = LibcAlloc.dlsym(rtld_default(), c"enif_release_resource")
                let make_res_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_resource")
                let get_res_fp = LibcAlloc.dlsym(rtld_default(), c"enif_get_resource")
                let mtx_create_fp = LibcAlloc.dlsym(rtld_default(), c"enif_mutex_create")
                let mtx_destroy_fp = LibcAlloc.dlsym(rtld_default(), c"enif_mutex_destroy")
                let mtx_lock_fp = LibcAlloc.dlsym(rtld_default(), c"enif_mutex_lock")
                let mtx_unlock_fp = LibcAlloc.dlsym(rtld_default(), c"enif_mutex_unlock")
                let consume_timeslice_fp = LibcAlloc.dlsym(rtld_default(), c"enif_consume_timeslice")
                let thread_type_fp = LibcAlloc.dlsym(rtld_default(), c"enif_thread_type")

                if get_long_fp == 0u64 || make_long_fp == 0u64 || make_int_fp == 0u64
                    || get_double_fp == 0u64 || make_double_fp == 0u64
                    || make_badarg_fp == 0u64 || raise_exception_fp == 0u64
                    || make_atom_fp == 0u64 || get_atom_len_fp == 0u64 || get_atom_fp == 0u64
                    || make_new_atom_len_fp == 0u64 || make_existing_atom_len_fp == 0u64
                    || inspect_binary_fp == 0u64 || make_new_binary_fp == 0u64
                    || get_tuple_fp == 0u64 || make_tuple_fp == 0u64
                    || get_list_len_fp == 0u64 || get_list_cell_fp == 0u64 || make_list_fp == 0u64
                    || is_map_fp == 0u64 || get_map_size_fp == 0u64 || make_new_map_fp == 0u64
                    || make_map_arrays_fp == 0u64 || map_iter_create_fp == 0u64
                    || map_iter_destroy_fp == 0u64 || map_iter_get_pair_fp == 0u64
                    || map_iter_next_fp == 0u64 || init_rt_fp == 0u64 || alloc_res_fp == 0u64
                    || release_res_fp == 0u64 || make_res_fp == 0u64 || get_res_fp == 0u64
                    || mtx_create_fp == 0u64 || mtx_destroy_fp == 0u64
                    || mtx_lock_fp == 0u64 || mtx_unlock_fp == 0u64
                    || consume_timeslice_fp == 0u64 || thread_type_fp == 0u64
                {
                    return 1i32
                }
    #{render_resource_inits(res_specs)}

                let api_raw = LibcAlloc.calloc(
                    std.ffi.CSize.from_u64(1u64),
                    std.ffi.CSize.from_u64(std.mem.size_of<ErtsApi>()),
                )
                if api_raw == 0u64 { return 1i32 }

                std.ffi.MutPtr.from_raw<ErtsApi>(api_raw).write(
                    ErtsApi {
                        enif_get_long: get_long_fp,
                        enif_make_long: make_long_fp,
                        enif_make_int: make_int_fp,
                        enif_get_double: get_double_fp,
                        enif_make_double: make_double_fp,
                        enif_make_badarg: make_badarg_fp,
                        enif_raise_exception: raise_exception_fp,
                        enif_make_atom: make_atom_fp,
                        enif_get_atom_length: get_atom_len_fp,
                        enif_get_atom: get_atom_fp,
                        enif_make_new_atom_len: make_new_atom_len_fp,
                        enif_make_existing_atom_len: make_existing_atom_len_fp,
                        enif_inspect_binary: inspect_binary_fp,
                        enif_make_new_binary: make_new_binary_fp,
                        enif_get_tuple: get_tuple_fp,
                        enif_make_tuple_from_array: make_tuple_fp,
                        enif_get_list_length: get_list_len_fp,
                        enif_get_list_cell: get_list_cell_fp,
                        enif_make_list_from_array: make_list_fp,
                        enif_is_map: is_map_fp,
                        enif_get_map_size: get_map_size_fp,
                        enif_make_new_map: make_new_map_fp,
                        enif_make_map_from_arrays: make_map_arrays_fp,
                        enif_map_iterator_create: map_iter_create_fp,
                        enif_map_iterator_destroy: map_iter_destroy_fp,
                        enif_map_iterator_get_pair: map_iter_get_pair_fp,
                        enif_map_iterator_next: map_iter_next_fp,
                        enif_init_resource_type: init_rt_fp,
                        enif_alloc_resource: alloc_res_fp,
                        enif_release_resource: release_res_fp,
                        enif_make_resource: make_res_fp,
                        enif_get_resource: get_res_fp,
                        enif_mutex_create: mtx_create_fp,
                        enif_mutex_destroy: mtx_destroy_fp,
                        enif_mutex_lock: mtx_lock_fp,
                        enif_mutex_unlock: mtx_unlock_fp,
                        enif_consume_timeslice: consume_timeslice_fp,
                        enif_thread_type: thread_type_fp,
    #{render_resource_api_assignments(res_specs)}
                    },
                )
                priv_slot.write(api_raw)
                0i32
            }
        }
    }

    @c_fn("hema_gen_unload")
    priv fn hema_gen_unload(
        _env: Option<std.ffi.Ptr<u8>>,
        priv_data: Option<std.ffi.Ptr<u8>>,
    ) {
        provide { LibcAlloc } {
            if priv_data is .Some(p) {
                LibcAlloc.free(p.raw())
            }
        }
    }

    #{render_nif_functions(specs, res_specs)}

    @export("nif_init")
    pub fn nif_init() -> Option<std.ffi.Ptr<u8>> {
        // Keep all generated `@c_fn` callbacks reachable for `@c_symbol(...)`.
        if false {
            let _ = hema_gen_load(.None, .None, 0u64)
            hema_gen_unload(.None, .None)
    #{render_resource_anchors(res_specs)}
    #{render_reachability_anchors(specs)}
        }

        provide { std.Unsafe } {
            provide { LibcAlloc, NifSymbols } {
                let num_funcs: u64 = #{length(specs)}u64
                let funcs_raw = LibcAlloc.calloc(
                    std.ffi.CSize.from_u64(num_funcs),
                    std.ffi.CSize.from_u64(std.mem.size_of<ErlNifFunc>()),
                )
                if funcs_raw == 0u64 { return .None }

                let entry_raw = LibcAlloc.calloc(
                    std.ffi.CSize.from_u64(1u64),
                    std.ffi.CSize.from_u64(std.mem.size_of<ErlNifEntry>()),
                )
                if entry_raw == 0u64 {
                    LibcAlloc.free(funcs_raw)
                    return .None
                }

                let funcs_ptr = std.ffi.MutPtr.from_raw<ErlNifFunc>(funcs_raw)
    #{render_func_table_entries(specs)}

                std.ffi.MutPtr.from_raw<ErlNifEntry>(entry_raw).write(
                    ErlNifEntry {
                        major: ERL_NIF_MAJOR_VERSION,
                        minor: ERL_NIF_MINOR_VERSION,
                        name: cstr_ptr(c"#{erl_mod_name}"),
                        num_of_funcs: #{length(specs)}i32,
                        funcs: std.ffi.Ptr.as_const(funcs_ptr),
                        load: NifSymbols.load(),
                        reload: std.ffi.CFn.null<u64>(),
                        upgrade: std.ffi.CFn.null<u64>(),
                        unload: NifSymbols.unload(),
                        vm_variant: cstr_ptr(c"beam.vanilla"),
                        options: ERL_NIF_DIRTY_NIF_OPTION,
                        sizeof_resource_type_init: std.ffi.CSize.from_u64(SIZEOF_ERL_NIF_RESOURCE_TYPE_INIT),
                        min_erts: cstr_ptr(c"erts-14.0"),
                    },
                )

                .Some(std.ffi.Ptr.from_raw<u8>(entry_raw))
            }
        }
    }
    """

    {source, warnings}
  end

  # ---- Normalization & Validation ----

  defp normalize_resource!({name, opts}) when is_atom(name) and is_list(opts) do
    name_str = Atom.to_string(name)

    unless Regex.match?(~r/^[a-z][a-z0-9_]*$/, name_str) do
      raise ArgumentError, "Hema resource name must be a snake_case atom, got: #{inspect(name)}"
    end

    blood_type = Keyword.fetch!(opts, :blood_type)

    unless is_binary(blood_type) and Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_.]*$/, blood_type) do
      raise ArgumentError, "Hema resource :blood_type is invalid: #{inspect(blood_type)}"
    end

    dtor = Keyword.get(opts, :dtor)

    if dtor != nil and not (is_binary(dtor) and Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_.]*$/, dtor)) do
      raise ArgumentError, "Hema resource :dtor is invalid: #{inspect(dtor)}"
    end

    %{
      name: name,
      name_str: name_str,
      blood_type: blood_type,
      dtor: dtor,
      box_type: "ResBox_#{name_str}",
      api_field: "res_rt_#{name_str}",
      dtor_c_sym: "hema_gen_res_#{name_str}_dtor",
      dtor_inner_c_sym: "hema_gen_res_#{name_str}_dtor_inner",
      dtor_sym_fn: "res_#{name_str}_dtor",
      dtor_inner_sym_fn: "res_#{name_str}_dtor_inner"
    }
  end

  defp normalize_resource!(other) do
    raise ArgumentError,
          "Hema resource entry must be {name_atom, keyword_opts}, got: #{inspect(other)}"
  end

  defp normalize_nif!({name, arity, opts}, res_names)
       when is_atom(name) and is_integer(arity) and arity >= 0 and is_list(opts) do
    name_str = Atom.to_string(name)

    if not Regex.match?(~r/^[a-z][a-z0-9_]*$/, name_str) do
      raise ArgumentError, "Hema NIF name must be a snake_case atom, got: #{inspect(name)}"
    end

    schedule = Keyword.get(opts, :schedule, :normal)

    unless schedule in [:normal, :dirty_cpu, :dirty_io, :auto] do
      raise ArgumentError,
            "Hema NIF :schedule must be :normal, :dirty_cpu, :dirty_io, or :auto, got: #{inspect(schedule)}"
    end

    case Keyword.get(opts, :kind, :typed) do
      :identity ->
        if arity != 1 do
          raise ArgumentError, "Hema :identity NIF must have arity 1, got: #{arity}"
        end

        %{
          name: name,
          name_str: name_str,
          arity: 1,
          kind: :identity,
          schedule: schedule,
          c_sym: "hema_gen_#{name_str}_1",
          sym_fn: "nif_#{name_str}_1"
        }

      :thread_type ->
        if arity != 0 do
          raise ArgumentError, "Hema :thread_type NIF must have arity 0, got: #{arity}"
        end

        %{
          name: name,
          name_str: name_str,
          arity: 0,
          kind: :thread_type,
          schedule: schedule,
          c_sym: "hema_gen_#{name_str}_0",
          sym_fn: "nif_#{name_str}_0"
        }

      :typed ->
        blood_fn = Keyword.fetch!(opts, :blood)

        unless is_binary(blood_fn) and Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_.]*$/, blood_fn) do
          raise ArgumentError, "Hema NIF :blood path is invalid: #{inspect(blood_fn)}"
        end

        args = Keyword.get(opts, :args, [])

        if length(args) != arity do
          raise ArgumentError,
                "Hema NIF #{name}/#{arity}: length(args) (#{length(args)}) must equal arity (#{arity})"
        end

        Enum.each(args, &validate_arg_type!(&1, res_names))

        returns = Keyword.get(opts, :returns, :i64)
        validate_return_type!(returns, res_names)

        fails = normalize_fails!(Keyword.get(opts, :fails))

        timeslice = Keyword.get(opts, :timeslice, false)

        %{
          name: name,
          name_str: name_str,
          arity: arity,
          kind: :typed,
          blood: blood_fn,
          args: args,
          returns: returns,
          fails: fails,
          schedule: schedule,
          timeslice: timeslice,
          host_layers: [],
          c_sym: "hema_gen_#{name_str}_#{arity}",
          inner_c_sym: "hema_gen_#{name_str}_#{arity}_inner",
          sym_fn: "nif_#{name_str}_#{arity}",
          inner_sym_fn: "nif_#{name_str}_#{arity}_inner"
        }

      other ->
        raise ArgumentError, "Unsupported Hema NIF :kind #{inspect(other)}"
    end
  end

  defp normalize_nif!(other, _res_names) do
    raise ArgumentError,
          "Hema NIF entry must be {name_atom, arity, keyword_opts}, got: #{inspect(other)}"
  end

  defp normalize_fails!(nil), do: []
  defp normalize_fails!(f) when is_atom(f), do: normalize_fails!([f])

  defp normalize_fails!(list) when is_list(list) do
    Enum.each(list, fn f ->
      unless f in [:overflow, :not_found, :io, :malformed] do
        raise ArgumentError,
              "Unsupported Hema :fails option #{inspect(f)} (use :overflow, :not_found, :io, or :malformed)"
      end
    end)

    Enum.uniq(list)
  end

  defp normalize_fails!(other) do
    raise ArgumentError,
          "Unsupported Hema :fails option #{inspect(other)} (use nil, an atom, or a list of atoms)"
  end

  defp validate_arg_type!(type, res_names) do
    case type do
      t when t in [:i64, :f64, :bool, :atom, :binary, :string] ->
        :ok

      {:option, inner} ->
        validate_value_type!(inner)

      {:tuple, elems} when is_list(elems) and elems != [] ->
        Enum.each(elems, &validate_value_type!(&1))

      {:list, elem} ->
        validate_value_type!(elem)

      {:map, k, v} ->
        validate_map_key_type!(k)
        validate_value_type!(v)

      {:resource, rname} ->
        unless MapSet.member?(res_names, rname) do
          raise ArgumentError, "Unknown Hema resource #{inspect(rname)} in :args"
        end

      {:resource_mut, rname} ->
        unless MapSet.member?(res_names, rname) do
          raise ArgumentError, "Unknown Hema resource #{inspect(rname)} in :args"
        end

      other ->
        raise ArgumentError, "Unsupported Hema arg type: #{inspect(other)}"
    end
  end

  defp validate_return_type!(type, res_names) do
    case type do
      t when t in [:ok, :i64, :f64, :bool, :atom, :existing_atom, :binary, :string] ->
        :ok

      {:option, inner} ->
        validate_return_elem_type!(inner)

      {:result, {:result, _}} ->
        raise ArgumentError, "Nested {:result, {:result, ...}} is not supported"

      {:result, inner} ->
        validate_return_type!(inner, res_names)

      {:tuple, elems} when is_list(elems) and elems != [] ->
        Enum.each(elems, &validate_return_elem_type!(&1))

      {:list, elem} ->
        validate_return_elem_type!(elem)

      {:map, k, v} ->
        validate_map_key_type!(k)
        validate_return_elem_type!(v)

      {:new_resource, rname} ->
        unless MapSet.member?(res_names, rname) do
          raise ArgumentError, "Unknown Hema resource #{inspect(rname)} in :returns"
        end

      other ->
        raise ArgumentError, "Unsupported Hema return type: #{inspect(other)}"
    end
  end

  defp validate_value_type!(t) when t in [:i64, :f64, :bool, :atom, :binary, :string], do: :ok
  defp validate_value_type!({:option, inner}), do: validate_value_type!(inner)

  defp validate_value_type!({:tuple, elems}) when is_list(elems) and elems != [] do
    Enum.each(elems, &validate_value_type!/1)
  end

  defp validate_value_type!({:list, elem}), do: validate_value_type!(elem)

  defp validate_value_type!({:map, k, v}) do
    validate_map_key_type!(k)
    validate_value_type!(v)
  end

  defp validate_value_type!(other) do
    raise ArgumentError, "Unsupported Hema nested value type: #{inspect(other)}"
  end

  defp validate_return_elem_type!(t)
       when t in [:i64, :f64, :bool, :atom, :existing_atom, :binary, :string],
       do: :ok

  defp validate_return_elem_type!({:option, inner}), do: validate_return_elem_type!(inner)

  defp validate_return_elem_type!({:tuple, elems}) when is_list(elems) and elems != [] do
    Enum.each(elems, &validate_return_elem_type!/1)
  end

  defp validate_return_elem_type!({:list, elem}), do: validate_return_elem_type!(elem)

  defp validate_return_elem_type!({:map, k, v}) do
    validate_map_key_type!(k)
    validate_return_elem_type!(v)
  end

  defp validate_return_elem_type!(other) do
    raise ArgumentError, "Unsupported Hema nested return type: #{inspect(other)}"
  end

  defp validate_map_key_type!(k) when k in [:i64, :bool, :atom, :string], do: :ok

  defp validate_map_key_type!(other) do
    raise ArgumentError,
          "Unsupported Hema map key type #{inspect(other)} (supported: :i64, :bool, :atom, :string)"
  end

  defp blood_type_str(:i64), do: "i64"
  defp blood_type_str(:f64), do: "f64"
  defp blood_type_str(:bool), do: "bool"
  defp blood_type_str(:atom), do: "str"
  defp blood_type_str(:existing_atom), do: "str"
  defp blood_type_str(:binary), do: "Vec<u8>"
  defp blood_type_str(:string), do: "str"
  defp blood_type_str({:option, inner}), do: "Option<#{blood_type_str(inner)}>"

  defp blood_type_str({:tuple, elems}) do
    "(#{Enum.map_join(elems, ", ", &blood_type_str/1)})"
  end

  defp blood_type_str({:list, elem}), do: "Vec<#{blood_type_str(elem)}>"
  defp blood_type_str({:map, k, v}), do: "Map<#{blood_type_str(k)}, #{blood_type_str(v)}>"

  # ---- Resource Codegen ----

  defp render_resource_api_fields([]), do: ""

  defp render_resource_api_fields(res_specs) do
    Enum.map_join(res_specs, "\n", fn r -> "    #{r.api_field}: u64" end)
  end

  defp render_resource_boxes([]), do: ""

  defp render_resource_boxes(res_specs) do
    Enum.map_join(res_specs, "\n\n", fn r ->
      """
      @derive(Copy)
      @repr(C)
      priv struct #{r.box_type} {
          mtx: u64
          data: #{r.blood_type}
      }
      """
      |> String.trim_trailing()
    end)
  end

  defp render_resource_symbol_decls([]), do: ""

  defp render_resource_symbol_decls(res_specs) do
    res_specs
    |> Enum.flat_map(fn r ->
      base = [~s|    @c_symbol("#{r.dtor_c_sym}") fn #{r.dtor_sym_fn}() -> std.ffi.CFn<u64>;|]

      if r.dtor do
        base ++ [~s|    @c_symbol("#{r.dtor_inner_c_sym}") fn #{r.dtor_inner_sym_fn}() -> std.ffi.CFn<u64>;|]
      else
        base
      end
    end)
    |> Enum.join("\n")
  end

  defp render_resource_dtors([]), do: ""

  defp render_resource_dtors(res_specs) do
    Enum.map_join(res_specs, "\n\n", fn r ->
      inner_fn =
        if r.dtor do
          dtor_call =
            case Map.get(r, :host_layers, []) do
              [] ->
                "        #{r.dtor}(bx.data)"

              layers ->
                "        provide { #{Enum.join(layers, ", ")} } { #{r.dtor}(bx.data) }"
            end

          """
          @c_fn("#{r.dtor_inner_c_sym}")
          priv fn #{r.dtor_inner_c_sym}(box_raw: u64) {
              provide { std.Unsafe } {
                  if box_raw == 0u64 { return () }
                  let bx = std.ffi.MutPtr.from_raw<#{r.box_type}>(box_raw).read()
          #{dtor_call}
              }
          }
          """
          |> String.trim_trailing()
        else
          ""
        end

      call_dtor =
        if r.dtor do
          """
                      let dtor_fp = NifSymbols.#{r.dtor_inner_sym_fn}().raw()
                      ErtsCall.run_dtor_inner(dtor_fp, obj_ptr.raw())
          """
          |> String.trim_trailing()
        else
          ""
        end

      """
      #{inner_fn}

      @c_fn("#{r.dtor_c_sym}")
      priv fn #{r.dtor_c_sym}(
          _env: Option<std.ffi.Ptr<u8>>,
          obj: Option<std.ffi.Ptr<u8>>,
      ) {
          provide { std.Unsafe } {
              provide { LibcAlloc, ErtsCall, NifSymbols } {
                  let .Some(obj_ptr) = obj else { return () }
                  let bx = std.ffi.Ptr.from_raw<#{r.box_type}>(obj_ptr.raw()).read()
      #{call_dtor}
                  if bx.mtx != 0u64 {
                      let destroy_fp = LibcAlloc.dlsym(rtld_default(), c"enif_mutex_destroy")
                      if destroy_fp != 0u64 {
                          ErtsCall.mutex_destroy(destroy_fp, bx.mtx)
                      }
                  }
              }
          }
      }
      """
      |> String.trim()
    end)
  end

  defp render_resource_inits([]), do: ""

  defp render_resource_inits(res_specs) do
    "\n" <>
      Enum.map_join(res_specs, "\n", fn r ->
        """
                    let #{r.api_field}_tried: u32 = 0u32
                    let #{r.api_field}_init = ErlNifResourceTypeInit {
                        dtor: NifSymbols.#{r.dtor_sym_fn}(),
                        stop: std.ffi.CFn.null<u64>(),
                        down: std.ffi.CFn.null<u64>(),
                        members: 3i32,
                        dyncall: std.ffi.CFn.null<u64>(),
                    }
                    let #{r.api_field}_rt = ErtsCall.init_resource_type(
                        init_rt_fp,
                        env_raw,
                        c"#{r.name_str}",
                        #{r.api_field}_init,
                        ERL_NIF_RT_CREATE_TAKEOVER,
                        mut #{r.api_field}_tried,
                    )
                    if #{r.api_field}_rt == 0u64 { return 1i32 }
        """
        |> String.trim_trailing()
      end)
  end

  defp render_resource_api_assignments([]), do: ""

  defp render_resource_api_assignments(res_specs) do
    Enum.map_join(res_specs, "\n", fn r ->
      "                    #{r.api_field}: #{r.api_field}_rt,"
    end)
  end

  defp render_resource_anchors([]), do: ""

  defp render_resource_anchors(res_specs) do
    res_specs
    |> Enum.flat_map(fn r ->
      base = ["        #{r.dtor_c_sym}(.None, .None)"]
      if r.dtor, do: base ++ ["        #{r.dtor_inner_c_sym}(0u64)"], else: base
    end)
    |> Enum.join("\n")
  end

  # ---- NIF Symbol & Function Codegen ----

  defp render_symbol_decls(specs) do
    specs
    |> Enum.flat_map(fn
      %{kind: k, c_sym: c_sym, sym_fn: sym_fn} when k in [:identity, :thread_type] ->
        [~s|    @c_symbol("#{c_sym}") fn #{sym_fn}() -> std.ffi.CFn<u64>;|]

      %{kind: :typed, c_sym: c_sym, sym_fn: sym_fn, inner_c_sym: inner_c_sym, inner_sym_fn: inner_sym_fn} ->
        [
          ~s|    @c_symbol("#{c_sym}") fn #{sym_fn}() -> std.ffi.CFn<u64>;|,
          ~s|    @c_symbol("#{inner_c_sym}") fn #{inner_sym_fn}() -> std.ffi.CFn<u64>;|
        ]
    end)
    |> Enum.join("\n")
  end

  defp render_nif_functions(specs, res_specs) do
    res_map = Map.new(res_specs, &{&1.name, &1})
    Enum.map_join(specs, "\n\n", &render_nif_function(&1, res_map))
  end

  defp render_nif_function(%{kind: :identity, c_sym: c_sym}, _res_map) do
    """
    @c_fn("#{c_sym}")
    priv fn #{c_sym}(
        env: Option<std.ffi.Ptr<u8>>,
        argc: i32,
        argv: Option<std.ffi.Ptr<u64>>,
    ) -> u64 {
        provide { std.Unsafe } {
            provide { LibcAlloc, ErtsCall } {
                let .Some(env_ptr) = env else { return 0u64 }
                if argc != 1i32 { return badarg_dynamic(env_ptr.raw()) }
                let .Some(argv_ptr) = argv else { return badarg_dynamic(env_ptr.raw()) }
                argv_ptr.read_at(0u64)
            }
        }
    }
    """
    |> String.trim_trailing()
  end

  defp render_nif_function(%{kind: :thread_type, c_sym: c_sym}, _res_map) do
    """
    @c_fn("#{c_sym}")
    priv fn #{c_sym}(
        env: Option<std.ffi.Ptr<u8>>,
        _argc: i32,
        _argv: Option<std.ffi.Ptr<u64>>,
    ) -> u64 {
        provide { std.Unsafe } {
            provide { LibcAlloc, ErtsCall } {
                let .Some(env_ptr) = env else { return 0u64 }
                let env_raw = env_ptr.raw()
                let api_raw = load_api_raw(env_raw)
                if api_raw == 0u64 { return badarg_dynamic(env_raw) }
                let api = std.ffi.Ptr.from_raw<ErtsApi>(api_raw).read()
                let thr = ErtsCall.thread_type(api.enif_thread_type)
                ErtsCall.make_int(api.enif_make_int, env_raw, thr)
            }
        }
    }
    """
    |> String.trim_trailing()
  end

  defp render_nif_function(
         %{
           kind: :typed,
           arity: arity,
           blood: blood_fn,
           args: arg_types,
           returns: ret_type,
           fails: fails,
           timeslice: timeslice,
           host_layers: host_layers,
           c_sym: c_sym,
           inner_c_sym: inner_c_sym,
           inner_sym_fn: inner_sym_fn
         },
         res_map
       ) do
    argv_bind =
      if arity == 0 do
        ""
      else
        """
                    if argv_raw == 0u64 { return ErtsCall.make_badarg(api.enif_make_badarg, env_raw) }
                    let argv_ptr = std.ffi.Ptr.from_raw<u64>(argv_raw)
        """
      end

    {decode_stmts, call_arg_exprs, post_writebacks, unlock_defers} =
      arg_types
      |> Enum.with_index()
      |> Enum.reduce({[], [], [], []}, fn {arg_type, idx}, {stmts, cargs, writebacks, unlocks} ->
        var = "arg_#{idx}"

        case arg_type do
          {:resource, rname} ->
            r = Map.fetch!(res_map, rname)

            code = """
                        let #{var}_obj: u64 = 0u64
                        if ErtsCall.get_resource(api.enif_get_resource, env_raw, argv_ptr.read_at(#{idx}u64), api.#{r.api_field}, mut #{var}_obj) == 0i32 || #{var}_obj == 0u64 {
                            return ErtsCall.make_badarg(api.enif_make_badarg, env_raw)
                        }
                        let #{var}_box_ptr = std.ffi.MutPtr.from_raw<#{r.box_type}>(#{var}_obj)
                        let #{var}_mtx = #{var}_box_ptr.read().mtx
                        if #{var}_mtx != 0u64 { ErtsCall.mutex_lock(api.enif_mutex_lock, #{var}_mtx) }
                        defer { if #{var}_mtx != 0u64 { ErtsCall.mutex_unlock(api.enif_mutex_unlock, #{var}_mtx) } }
                        let #{var} = #{var}_box_ptr.read().data
            """

            {stmts ++ [String.trim_trailing(code)], cargs ++ [var], writebacks, unlocks}

          {:resource_mut, rname} ->
            r = Map.fetch!(res_map, rname)

            code = """
                        let #{var}_obj: u64 = 0u64
                        if ErtsCall.get_resource(api.enif_get_resource, env_raw, argv_ptr.read_at(#{idx}u64), api.#{r.api_field}, mut #{var}_obj) == 0i32 || #{var}_obj == 0u64 {
                            return ErtsCall.make_badarg(api.enif_make_badarg, env_raw)
                        }
                        let #{var}_box_ptr = std.ffi.MutPtr.from_raw<#{r.box_type}>(#{var}_obj)
                        let #{var}_mtx = #{var}_box_ptr.read().mtx
                        if #{var}_mtx != 0u64 { ErtsCall.mutex_lock(api.enif_mutex_lock, #{var}_mtx) }
                        defer { if #{var}_mtx != 0u64 { ErtsCall.mutex_unlock(api.enif_mutex_unlock, #{var}_mtx) } }
                        let #{var}_box = #{var}_box_ptr.read()
                        let #{var} = #{var}_box.data
            """

            wb =
              "            #{var}_box_ptr.write(#{r.box_type} { mtx: #{var}_mtx, data: #{var} })"

            {stmts ++ [String.trim_trailing(code)], cargs ++ ["mut #{var}"], writebacks ++ [wb], unlocks}

          other ->
            code =
              render_decode_stmt(
                other,
                "argv_ptr.read_at(#{idx}u64)",
                var,
                "            ",
                "return ErtsCall.make_badarg(api.enif_make_badarg, env_raw)"
              )

            {stmts ++ [code], cargs ++ [var], writebacks, unlocks}
        end
      end)

    call_arg_exprs =
      if timeslice do
        call_arg_exprs ++
          ["{ pct: i32 => ErtsCall.consume_timeslice(api.enif_consume_timeslice, env_raw, pct) != 0i32 }"]
      else
        call_arg_exprs
      end

    call_expr = "#{blood_fn}(#{Enum.join(call_arg_exprs, ", ")})"

    result_mode? = match?({:result, _}, ret_type)

    wrapped_call =
      case fails do
        [] ->
          "let hema_ret = #{call_expr}"

        fail_list ->
          arms =
            Enum.map_join(fail_list, "\n", fn fail_kind ->
              {pattern, reason} = fail_pattern_and_reason(fail_kind)

              action =
                if result_mode? do
                  "return make_error_atom_tuple(api, env_raw, c\"#{reason}\")"
                else
                  "return ErtsCall.make_badarg(api.enif_make_badarg, env_raw)"
                end

              "                #{pattern} => #{action}"
            end)

          """
          let hema_ret = try {
                          #{call_expr}?
                      } catch {
          #{arms}
                      }
          """
          |> String.trim_trailing()
      end

    call_block =
      case host_layers do
        [] ->
          "            #{wrapped_call}"

        layers ->
          """
                      let hema_ret = provide { #{Enum.join(layers, ", ")} } {
                          #{String.replace(wrapped_call, "let hema_ret = ", "")}
                      }
          """
          |> String.trim_trailing()
      end

    encode_block = render_return_encode(ret_type, "hema_ret", res_map)
    wb_block = if post_writebacks == [], do: "", else: Enum.join(post_writebacks, "\n") <> "\n"
    _ = unlock_defers

    """
    @c_fn("#{inner_c_sym}")
    priv fn #{inner_c_sym}(env_raw: u64, argc: i32, argv_raw: u64, api_raw: u64) -> u64 {
        provide { std.Unsafe } {
            provide { LibcAlloc, ErtsCall } {
                let api = std.ffi.Ptr.from_raw<ErtsApi>(api_raw).read()
                if argc != #{arity}i32 { return ErtsCall.make_badarg(api.enif_make_badarg, env_raw) }
    #{argv_bind}#{Enum.join(decode_stmts, "\n")}
    #{call_block}
    #{wb_block}#{encode_block}
            }
        }
    }

    @c_fn("#{c_sym}")
    priv fn #{c_sym}(
        env: Option<std.ffi.Ptr<u8>>,
        argc: i32,
        argv: Option<std.ffi.Ptr<u64>>,
    ) -> u64 {
        provide { std.Unsafe } {
            provide { LibcAlloc, BloodRtHooks, ErtsCall, NifSymbols } {
                let .Some(env_ptr) = env else { return 0u64 }
                let env_raw = env_ptr.raw()
                let api_raw = load_api_raw(env_raw)
                if api_raw == 0u64 { return badarg_dynamic(env_raw) }
                let api = std.ffi.Ptr.from_raw<ErtsApi>(api_raw).read()
                let argv_raw: u64 = match argv {
                    .Some(p) => p.raw()
                    .None => 0u64
                }
                let inner_fp = NifSymbols.#{inner_sym_fn}().raw()
                let out_term = ErtsCall.run_nif_inner(inner_fp, env_raw, argc, argv_raw, api_raw)
                if BloodRtHooks.cdylib_last_trap() != 0i32 {
                    return raise_blood_trap(api, env_raw, BloodRtHooks.last_trap_code())
                }
                out_term
            }
        }
    }
    """
    |> String.trim_trailing()
  end

  defp fail_pattern_and_reason(:overflow), do: {"std.Overflow", "overflow"}
  defp fail_pattern_and_reason(:not_found), do: {"std.NotFound", "not_found"}
  defp fail_pattern_and_reason(:io), do: {"std.sys.IoError { .. }", "io_error"}
  defp fail_pattern_and_reason(:malformed), do: {"std.Malformed { .. }", "malformed"}

  # ---- Recursive Decode Codegen ----

  defp render_decode_stmt(:i64, term_expr, var, indent, fail_stmt) do
    "#{indent}let .Some(#{var}) = decode_i64(api, env_raw, #{term_expr}) else { #{fail_stmt} }"
  end

  defp render_decode_stmt({:option, inner}, term_expr, var, indent, fail_stmt) do
    inner_ty = blood_type_str(inner)
    inner_decode = render_decode_stmt(inner, "#{var}_raw", "#{var}_val", indent <> "    ", fail_stmt)

    """
    #{indent}let #{var}_raw: u64 = #{term_expr}
    #{indent}let #{var}: Option<#{inner_ty}> = if #{var}_raw == ErtsCall.make_atom(api.enif_make_atom, env_raw, c"nil") {
    #{indent}    .None
    #{indent}} else {
    #{inner_decode}
    #{indent}    .Some(move #{var}_val)
    #{indent}}
    """
    |> String.trim_trailing()
  end

  defp render_decode_stmt(:f64, term_expr, var, indent, fail_stmt) do
    "#{indent}let .Some(#{var}) = decode_f64(api, env_raw, #{term_expr}) else { #{fail_stmt} }"
  end

  defp render_decode_stmt(:bool, term_expr, var, indent, fail_stmt) do
    "#{indent}let .Some(#{var}) = decode_bool(api, env_raw, #{term_expr}) else { #{fail_stmt} }"
  end

  defp render_decode_stmt(:atom, term_expr, var, indent, fail_stmt) do
    "#{indent}let .Some(#{var}) = decode_atom(api, env_raw, #{term_expr}) else { #{fail_stmt} }"
  end

  defp render_decode_stmt(:binary, term_expr, var, indent, fail_stmt) do
    "#{indent}let .Some(#{var}) = decode_binary(api, env_raw, #{term_expr}) else { #{fail_stmt} }"
  end

  defp render_decode_stmt(:string, term_expr, var, indent, fail_stmt) do
    "#{indent}let .Some(#{var}) = decode_string(api, env_raw, #{term_expr}) else { #{fail_stmt} }"
  end

  defp render_decode_stmt({:tuple, elems}, term_expr, var, indent, fail_stmt) do
    n = length(elems)

    elem_decodes =
      elems
      |> Enum.with_index()
      |> Enum.map_join("\n", fn {et, i} ->
        render_decode_stmt(et, "#{var}_arr.read_at(#{i}u64)", "#{var}_e#{i}", indent, fail_stmt)
      end)

    elem_vars = Enum.map_join(0..(n - 1), ", ", &"move #{var}_e#{&1}")

    """
    #{indent}let #{var}_arity: i32 = 0i32
    #{indent}let #{var}_arr_raw: u64 = 0u64
    #{indent}if ErtsCall.get_tuple(api.enif_get_tuple, env_raw, #{term_expr}, mut #{var}_arity, mut #{var}_arr_raw) == 0i32 || #{var}_arity != #{n}i32 || #{var}_arr_raw == 0u64 {
    #{indent}    #{fail_stmt}
    #{indent}}
    #{indent}let #{var}_arr = std.ffi.Ptr.from_raw<u64>(#{var}_arr_raw)
    #{elem_decodes}
    #{indent}let #{var} = (#{elem_vars})
    """
    |> String.trim_trailing()
  end

  defp render_decode_stmt({:list, elem_type}, term_expr, var, indent, fail_stmt) do
    elem_ty = blood_type_str(elem_type)

    elem_decode =
      render_decode_stmt(elem_type, "#{var}_hd", "#{var}_el", indent <> "    ", fail_stmt)

    """
    #{indent}let #{var}_len: u32 = 0u32
    #{indent}if ErtsCall.get_list_length(api.enif_get_list_length, env_raw, #{term_expr}, mut #{var}_len) == 0i32 {
    #{indent}    #{fail_stmt}
    #{indent}}
    #{indent}let #{var}: Vec<#{elem_ty}> = Vec.with_capacity(#{var}_len.to_u64())
    #{indent}let #{var}_cur: u64 = #{term_expr}
    #{indent}let #{var}_i: u32 = 0u32
    #{indent}while #{var}_i < #{var}_len {
    #{indent}    let #{var}_hd: u64 = 0u64
    #{indent}    let #{var}_tl: u64 = 0u64
    #{indent}    if ErtsCall.get_list_cell(api.enif_get_list_cell, env_raw, #{var}_cur, mut #{var}_hd, mut #{var}_tl) == 0i32 {
    #{indent}        #{fail_stmt}
    #{indent}    }
    #{elem_decode}
    #{indent}    #{var}.push(move #{var}_el)
    #{indent}    #{var}_cur = #{var}_tl
    #{indent}    #{var}_i = #{var}_i + 1u32
    #{indent}}
    """
    |> String.trim_trailing()
  end

  defp render_decode_stmt({:map, k_type, v_type}, term_expr, var, indent, fail_stmt) do
    k_ty = blood_type_str(k_type)
    v_ty = blood_type_str(v_type)
    cleanup_fail = "ErtsCall.map_iter_destroy(api.enif_map_iterator_destroy, env_raw, mut #{var}_iter); #{fail_stmt}"

    k_decode = render_decode_stmt(k_type, "#{var}_kt", "#{var}_k", indent <> "    ", cleanup_fail)
    v_decode = render_decode_stmt(v_type, "#{var}_vt", "#{var}_v", indent <> "    ", cleanup_fail)

    """
    #{indent}if ErtsCall.is_map(api.enif_is_map, env_raw, #{term_expr}) == 0i32 {
    #{indent}    #{fail_stmt}
    #{indent}}
    #{indent}let #{var}_sz = std.ffi.CSize.from_u64(0u64)
    #{indent}if ErtsCall.get_map_size(api.enif_get_map_size, env_raw, #{term_expr}, mut #{var}_sz) == 0i32 {
    #{indent}    #{fail_stmt}
    #{indent}}
    #{indent}let #{var}: Map<#{k_ty}, #{v_ty}> = Map.new()
    #{indent}if #{var}_sz.to_u64() > 0u64 {
    #{indent}    let #{var}_iter = ErlNifMapIterator { w0: 0u64, w1: 0u64, w2: 0u64, w3: 0u64, w4: 0u64, w5: 0u64, w6: 0u64 }
    #{indent}    if ErtsCall.map_iter_create(api.enif_map_iterator_create, env_raw, #{term_expr}, mut #{var}_iter, ERL_NIF_MAP_ITERATOR_FIRST) == 0i32 {
    #{indent}        #{fail_stmt}
    #{indent}    }
    #{indent}    let #{var}_kt: u64 = 0u64
    #{indent}    let #{var}_vt: u64 = 0u64
    #{indent}    while ErtsCall.map_iter_get_pair(api.enif_map_iterator_get_pair, env_raw, mut #{var}_iter, mut #{var}_kt, mut #{var}_vt) != 0i32 {
    #{k_decode}
    #{v_decode}
    #{indent}        #{var}.insert(move #{var}_k, move #{var}_v)
    #{indent}        let _ = ErtsCall.map_iter_next(api.enif_map_iterator_next, env_raw, mut #{var}_iter)
    #{indent}    }
    #{indent}    ErtsCall.map_iter_destroy(api.enif_map_iterator_destroy, env_raw, mut #{var}_iter)
    #{indent}}
    """
    |> String.trim_trailing()
  end

  # ---- Recursive Encode Codegen ----

  defp render_return_encode(:ok, val_expr, _res_map) do
    """
                let _ = #{val_expr}
                ErtsCall.make_atom(api.enif_make_atom, env_raw, c"ok")
    """
    |> String.trim_trailing()
  end

  defp render_return_encode({:result, :ok}, val_expr, _res_map) do
    """
                let _ = #{val_expr}
                ErtsCall.make_atom(api.enif_make_atom, env_raw, c"ok")
    """
    |> String.trim_trailing()
  end

  defp render_return_encode({:result, {:new_resource, rname}}, val_expr, res_map) do
    r = Map.fetch!(res_map, rname)

    """
                let res_obj = ErtsCall.alloc_resource(
                    api.enif_alloc_resource,
                    api.#{r.api_field},
                    std.ffi.CSize.from_u64(std.mem.size_of<#{r.box_type}>()),
                )
                if res_obj == 0u64 { return ErtsCall.make_badarg(api.enif_make_badarg, env_raw) }
                let res_mtx = ErtsCall.mutex_create(api.enif_mutex_create, c"hema_res_#{r.name_str}")
                if res_mtx == 0u64 {
                    ErtsCall.release_resource(api.enif_release_resource, res_obj)
                    return ErtsCall.make_badarg(api.enif_make_badarg, env_raw)
                }
                std.ffi.MutPtr.from_raw<#{r.box_type}>(res_obj).write(
                    #{r.box_type} { mtx: res_mtx, data: #{val_expr} },
                )
                let res_term = ErtsCall.make_resource(api.enif_make_resource, env_raw, res_obj)
                ErtsCall.release_resource(api.enif_release_resource, res_obj)
                make_ok_tuple(api, env_raw, res_term)
    """
    |> String.trim_trailing()
  end

  defp render_return_encode({:result, inner}, val_expr, _res_map) do
    code =
      render_encode_stmt(
        inner,
        val_expr,
        "hema_out_term",
        "            ",
        "return ErtsCall.make_badarg(api.enif_make_badarg, env_raw)"
      )

    "#{code}\n            make_ok_tuple(api, env_raw, hema_out_term)"
  end

  defp render_return_encode({:new_resource, rname}, val_expr, res_map) do
    r = Map.fetch!(res_map, rname)

    """
                let res_obj = ErtsCall.alloc_resource(
                    api.enif_alloc_resource,
                    api.#{r.api_field},
                    std.ffi.CSize.from_u64(std.mem.size_of<#{r.box_type}>()),
                )
                if res_obj == 0u64 { return ErtsCall.make_badarg(api.enif_make_badarg, env_raw) }
                let res_mtx = ErtsCall.mutex_create(api.enif_mutex_create, c"hema_res_#{r.name_str}")
                if res_mtx == 0u64 {
                    ErtsCall.release_resource(api.enif_release_resource, res_obj)
                    return ErtsCall.make_badarg(api.enif_make_badarg, env_raw)
                }
                std.ffi.MutPtr.from_raw<#{r.box_type}>(res_obj).write(
                    #{r.box_type} { mtx: res_mtx, data: #{val_expr} },
                )
                let res_term = ErtsCall.make_resource(api.enif_make_resource, env_raw, res_obj)
                ErtsCall.release_resource(api.enif_release_resource, res_obj)
                res_term
    """
    |> String.trim_trailing()
  end

  defp render_return_encode(type, val_expr, _res_map) do
    code =
      render_encode_stmt(
        type,
        val_expr,
        "hema_out_term",
        "            ",
        "return ErtsCall.make_badarg(api.enif_make_badarg, env_raw)"
      )

    "#{code}\n            hema_out_term"
  end

  defp render_encode_stmt(:i64, val_expr, out_var, indent, fail_stmt) do
    "#{indent}let .Some(#{out_var}) = encode_i64(api, env_raw, #{val_expr}) else { #{fail_stmt} }"
  end

  defp render_encode_stmt({:option, inner}, val_expr, out_var, indent, fail_stmt) do
    inner_enc =
      render_encode_stmt(inner, "#{out_var}_val", "#{out_var}_enc", indent <> "        ", fail_stmt)

    """
    #{indent}let #{out_var}: u64 = match #{val_expr} {
    #{indent}    .None => ErtsCall.make_atom(api.enif_make_atom, env_raw, c"nil")
    #{indent}    .Some(#{out_var}_val) => {
    #{inner_enc}
    #{indent}        #{out_var}_enc
    #{indent}    }
    #{indent}}
    """
    |> String.trim_trailing()
  end

  defp render_encode_stmt(:f64, val_expr, out_var, indent, fail_stmt) do
    "#{indent}let .Some(#{out_var}) = encode_f64(api, env_raw, #{val_expr}) else { #{fail_stmt} }"
  end

  defp render_encode_stmt(:bool, val_expr, out_var, indent, fail_stmt) do
    "#{indent}let .Some(#{out_var}) = encode_bool(api, env_raw, #{val_expr}) else { #{fail_stmt} }"
  end

  defp render_encode_stmt(:atom, val_expr, out_var, indent, fail_stmt) do
    "#{indent}let .Some(#{out_var}) = encode_atom(api, env_raw, #{val_expr}) else { #{fail_stmt} }"
  end

  defp render_encode_stmt(:existing_atom, val_expr, out_var, indent, fail_stmt) do
    "#{indent}let .Some(#{out_var}) = encode_existing_atom(api, env_raw, #{val_expr}) else { #{fail_stmt} }"
  end

  defp render_encode_stmt(:binary, val_expr, out_var, indent, fail_stmt) do
    "#{indent}let .Some(#{out_var}) = encode_binary(api, env_raw, #{val_expr}) else { #{fail_stmt} }"
  end

  defp render_encode_stmt(:string, val_expr, out_var, indent, fail_stmt) do
    "#{indent}let .Some(#{out_var}) = encode_string(api, env_raw, #{val_expr}) else { #{fail_stmt} }"
  end

  defp render_encode_stmt({:tuple, elems}, val_expr, out_var, indent, fail_stmt) do
    n = length(elems)
    cleanup_fail = "LibcAlloc.free(#{out_var}_arr_raw); #{fail_stmt}"

    elem_encodes =
      elems
      |> Enum.with_index()
      |> Enum.map_join("\n", fn {et, i} ->
        enc = render_encode_stmt(et, "#{val_expr}.#{i}", "#{out_var}_e#{i}", indent, cleanup_fail)
        "#{enc}\n#{indent}#{out_var}_arr.write_at(#{i}u64, #{out_var}_e#{i})"
      end)

    """
    #{indent}let #{out_var}_arr_raw = LibcAlloc.calloc(std.ffi.CSize.from_u64(#{n}u64), std.ffi.CSize.from_u64(8u64))
    #{indent}if #{out_var}_arr_raw == 0u64 { #{fail_stmt} }
    #{indent}let #{out_var}_arr = std.ffi.MutPtr.from_raw<u64>(#{out_var}_arr_raw)
    #{elem_encodes}
    #{indent}let #{out_var} = ErtsCall.make_tuple_from_array(api.enif_make_tuple_from_array, env_raw, std.ffi.Ptr.as_const(#{out_var}_arr), #{n}u32)
    #{indent}LibcAlloc.free(#{out_var}_arr_raw)
    """
    |> String.trim_trailing()
  end

  defp render_encode_stmt({:list, elem_type}, val_expr, out_var, indent, fail_stmt) do
    cleanup_fail = "LibcAlloc.free(#{out_var}_arr_raw); #{fail_stmt}"

    elem_enc =
      render_encode_stmt(
        elem_type,
        "#{val_expr}[#{out_var}_i]",
        "#{out_var}_el",
        indent <> "        ",
        cleanup_fail
      )

    """
    #{indent}let #{out_var}_len = #{val_expr}.len()
    #{indent}let #{out_var}: u64 = if #{out_var}_len == 0u64 {
    #{indent}    ErtsCall.make_list_from_array(api.enif_make_list_from_array, env_raw, .None, 0u32)
    #{indent}} else {
    #{indent}    let #{out_var}_arr_raw = LibcAlloc.calloc(std.ffi.CSize.from_u64(#{out_var}_len), std.ffi.CSize.from_u64(8u64))
    #{indent}    if #{out_var}_arr_raw == 0u64 { #{fail_stmt} }
    #{indent}    let #{out_var}_arr = std.ffi.MutPtr.from_raw<u64>(#{out_var}_arr_raw)
    #{indent}    let #{out_var}_i: u64 = 0u64
    #{indent}    while #{out_var}_i < #{out_var}_len {
    #{elem_enc}
    #{indent}        #{out_var}_arr.write_at(#{out_var}_i, #{out_var}_el)
    #{indent}        #{out_var}_i = #{out_var}_i + 1u64
    #{indent}    }
    #{indent}    let #{out_var}_res = ErtsCall.make_list_from_array(api.enif_make_list_from_array, env_raw, .Some(std.ffi.Ptr.as_const(#{out_var}_arr)), #{out_var}_len.to_u32())
    #{indent}    LibcAlloc.free(#{out_var}_arr_raw)
    #{indent}    #{out_var}_res
    #{indent}}
    """
    |> String.trim_trailing()
  end

  defp render_encode_stmt({:map, k_type, v_type}, val_expr, out_var, indent, fail_stmt) do
    cleanup_fail =
      "LibcAlloc.free(#{out_var}_ks_raw); LibcAlloc.free(#{out_var}_vs_raw); #{fail_stmt}"

    k_enc = render_encode_stmt(k_type, "#{out_var}_k", "#{out_var}_kt", indent <> "        ", cleanup_fail)
    v_enc = render_encode_stmt(v_type, "#{out_var}_v", "#{out_var}_vt", indent <> "        ", cleanup_fail)

    """
    #{indent}let #{out_var}_len = #{val_expr}.len()
    #{indent}let #{out_var}: u64 = if #{out_var}_len == 0u64 {
    #{indent}    ErtsCall.make_new_map(api.enif_make_new_map, env_raw)
    #{indent}} else {
    #{indent}    let #{out_var}_ks_raw = LibcAlloc.calloc(std.ffi.CSize.from_u64(#{out_var}_len), std.ffi.CSize.from_u64(8u64))
    #{indent}    let #{out_var}_vs_raw = LibcAlloc.calloc(std.ffi.CSize.from_u64(#{out_var}_len), std.ffi.CSize.from_u64(8u64))
    #{indent}    if #{out_var}_ks_raw == 0u64 || #{out_var}_vs_raw == 0u64 {
    #{indent}        if #{out_var}_ks_raw != 0u64 { LibcAlloc.free(#{out_var}_ks_raw) }
    #{indent}        if #{out_var}_vs_raw != 0u64 { LibcAlloc.free(#{out_var}_vs_raw) }
    #{indent}        #{fail_stmt}
    #{indent}    }
    #{indent}    let #{out_var}_ks = std.ffi.MutPtr.from_raw<u64>(#{out_var}_ks_raw)
    #{indent}    let #{out_var}_vs = std.ffi.MutPtr.from_raw<u64>(#{out_var}_vs_raw)
    #{indent}    let #{out_var}_i: u64 = 0u64
    #{indent}    for #{out_var}_k in #{val_expr}.keys_view() {
    #{indent}        let .Some(#{out_var}_v) = #{val_expr}.get_view(#{out_var}_k) else { #{cleanup_fail} }
    #{k_enc}
    #{v_enc}
    #{indent}        #{out_var}_ks.write_at(#{out_var}_i, #{out_var}_kt)
    #{indent}        #{out_var}_vs.write_at(#{out_var}_i, #{out_var}_vt)
    #{indent}        #{out_var}_i = #{out_var}_i + 1u64
    #{indent}    }
    #{indent}    let #{out_var}_map: u64 = 0u64
    #{indent}    let #{out_var}_ok = ErtsCall.make_map_from_arrays(api.enif_make_map_from_arrays, env_raw, std.ffi.Ptr.as_const(#{out_var}_ks), std.ffi.Ptr.as_const(#{out_var}_vs), std.ffi.CSize.from_u64(#{out_var}_len), mut #{out_var}_map)
    #{indent}    LibcAlloc.free(#{out_var}_ks_raw)
    #{indent}    LibcAlloc.free(#{out_var}_vs_raw)
    #{indent}    if #{out_var}_ok == 0i32 { #{fail_stmt} }
    #{indent}    #{out_var}_map
    #{indent}}
    """
    |> String.trim_trailing()
  end

  defp render_reachability_anchors(specs) do
    specs
    |> Enum.flat_map(fn
      %{kind: k, c_sym: c_sym} when k in [:identity, :thread_type] ->
        ["        let _ = #{c_sym}(.None, 0i32, .None)"]

      %{kind: :typed, c_sym: c_sym, inner_c_sym: inner_c_sym} ->
        [
          "        let _ = #{c_sym}(.None, 0i32, .None)",
          "        let _ = #{inner_c_sym}(0u64, 0i32, 0u64, 0u64)"
        ]
    end)
    |> Enum.join("\n")
  end

  defp render_func_table_entries(specs) do
    specs
    |> Enum.with_index()
    |> Enum.map_join("\n", fn {spec, idx} ->
      flags = Map.fetch!(@schedule_flags, spec.schedule)

      """
                  funcs_ptr.write_at(
                      #{idx}u64,
                      ErlNifFunc {
                          name: cstr_ptr(c"#{spec.name_str}"),
                          arity: #{spec.arity}u32,
                          fptr: NifSymbols.#{spec.sym_fn}(),
                          flags: #{flags},
                      },
                  )
      """
      |> String.trim_trailing()
    end)
  end
end
