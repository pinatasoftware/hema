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

  @erts_api_fields [
    "enif_get_long",
    "enif_make_long",
    "enif_get_ulong",
    "enif_make_ulong",
    "enif_make_int",
    "enif_get_double",
    "enif_make_double",
    "enif_make_badarg",
    "enif_raise_exception",
    "enif_make_atom",
    "enif_get_atom_length",
    "enif_get_atom",
    "enif_make_new_atom_len",
    "enif_make_existing_atom_len",
    "enif_inspect_binary",
    "enif_inspect_iolist_as_binary",
    "enif_make_new_binary",
    "enif_make_sub_binary",
    "enif_get_tuple",
    "enif_make_tuple_from_array",
    "enif_get_list_length",
    "enif_get_list_cell",
    "enif_make_list_from_array",
    "enif_is_map",
    "enif_get_map_size",
    "enif_get_map_value",
    "enif_make_new_map",
    "enif_make_map_from_arrays",
    "enif_map_iterator_create",
    "enif_map_iterator_destroy",
    "enif_map_iterator_get_pair",
    "enif_map_iterator_next",
    "enif_get_local_pid",
    "enif_alloc_env",
    "enif_free_env",
    "enif_send",
    "enif_init_resource_type",
    "enif_alloc_resource",
    "enif_release_resource",
    "enif_make_resource",
    "enif_get_resource",
    "enif_mutex_create",
    "enif_mutex_destroy",
    "enif_mutex_lock",
    "enif_mutex_unlock",
    "enif_consume_timeslice",
    "enif_thread_type"
  ]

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
      "blood_cdylib_last_trap",
      "blood_last_trap_code",
      "blood_last_trap_msg",
      "calloc",
      "dlsym",
      "free",
      "getpagesize",
      "hema_gen_*",
      "memcpy",
      "mmap",
      "munmap",
      "nif_init",
      "strlen"
    ]
  end

  @doc """
  Validates normalized NIF/resource specs and writes `hema_nif_gen.blood` only if contents changed.
  Returns `{:ok, generated_path, changed?}`.
  """
  @spec write_if_changed!(Hema.Config.t(), String.t(), map()) :: {:ok, String.t(), boolean()}
  def write_if_changed!(%Hema.Config{} = config, package_dir, effect_analyses \\ %{}) do
    {source, warnings} =
      generate_with_warnings(
        config.module,
        config.package,
        config.nifs,
        config.resources,
        effect_analyses,
        config.structs,
        config.enums
      )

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
  Normalizes and validates a list of struct specifications.
  """
  @spec normalize_structs!(list()) :: [map()]
  def normalize_structs!(structs) when is_list(structs) do
    normalized = Enum.map(structs, &normalize_struct!/1)

    dups =
      normalized
      |> Enum.frequencies_by(& &1.name)
      |> Enum.filter(fn {_k, c} -> c > 1 end)

    if dups != [] do
      raise ArgumentError, "Duplicate Hema struct names: #{inspect(Enum.map(dups, &elem(&1, 0)))}"
    end

    normalized
  end

  @doc """
  Normalizes and validates a list of enum specifications.
  """
  @spec normalize_enums!(list()) :: [map()]
  def normalize_enums!(enums) when is_list(enums) do
    normalized = Enum.map(enums, &normalize_enum!/1)

    dups =
      normalized
      |> Enum.frequencies_by(& &1.name)
      |> Enum.filter(fn {_k, c} -> c > 1 end)

    if dups != [] do
      raise ArgumentError, "Duplicate Hema enum names: #{inspect(Enum.map(dups, &elem(&1, 0)))}"
    end

    normalized
  end

  @doc """
  Normalizes and validates a list of NIF specifications.
  """
  @spec normalize_nifs!(list(), list(), list(), list()) :: [map()]
  def normalize_nifs!(nifs, resources \\ [], structs \\ [], enums \\ [])

  def normalize_nifs!(nifs, resources, structs, enums) when is_list(nifs) and nifs != [] do
    res_specs = normalize_resources!(resources)
    struct_specs = normalize_structs!(structs)
    enum_specs = normalize_enums!(enums)

    ctx = %{
      res_names: MapSet.new(res_specs, & &1.name),
      resources: Map.new(res_specs, &{&1.name, &1}),
      struct_names: MapSet.new(struct_specs, & &1.name),
      enum_names: MapSet.new(enum_specs, & &1.name),
      structs: Map.new(struct_specs, &{&1.name, &1}),
      enums: Map.new(enum_specs, &{&1.name, &1})
    }

    Enum.each(struct_specs, fn s ->
      Enum.each(s.fields, fn {_fname, ftype} -> validate_value_type!(ftype, ctx) end)
    end)

    Enum.each(enum_specs, fn e ->
      Enum.each(e.variants, fn v ->
        Enum.each(v.payloads, &validate_value_type!(&1, ctx))
      end)
    end)

    normalized = Enum.map(nifs, &normalize_nif!(&1, ctx))

    dups =
      normalized
      |> Enum.frequencies_by(&{&1.name, &1.arity})
      |> Enum.filter(fn {_k, count} -> count > 1 end)

    if dups != [] do
      raise ArgumentError, "Duplicate Hema NIF entries: #{inspect(Enum.map(dups, &elem(&1, 0)))}"
    end

    normalized
  end

  def normalize_nifs!(other, _resources, _structs, _enums) do
    raise ArgumentError, "Hema :nifs must be a non-empty list of NIF specs, got: #{inspect(other)}"
  end

  @doc """
  Renders deterministic pure-Blood source code for `hema_nif_gen.blood`.
  """
  @spec generate(module(), String.t(), list(), list(), map(), list(), list()) :: String.t()
  def generate(module, package, nifs, resources \\ [], effect_analyses \\ %{}, structs \\ [], enums \\ []) do
    {source, _warnings} =
      generate_with_warnings(module, package, nifs, resources, effect_analyses, structs, enums)

    source
  end

  @doc """
  Renders deterministic pure-Blood source code and returns `{source, warnings}`
  (including effect-aware scheduling warnings when I/O effects run on `:normal`).
  """
  @spec generate_with_warnings(module(), String.t(), list(), list(), map(), list(), list()) ::
          {String.t(), [String.t()]}
  def generate_with_warnings(
        module,
        package,
        nifs,
        resources \\ [],
        effect_analyses \\ %{},
        structs \\ [],
        enums \\ []
      )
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

    struct_specs = normalize_structs!(structs)
    enum_specs = normalize_enums!(enums)
    raw_specs = normalize_nifs!(nifs, resources, structs, enums)

    atoms = codec_atoms(struct_specs, enum_specs, raw_specs)
    all_api_fields = @erts_api_fields ++ Enum.map(res_specs, & &1.api_field) ++ Enum.map(atoms, &elem(&1, 1))

    type_ctx = %{
      atoms: Map.new(atoms),
      structs: Map.new(struct_specs, &{&1.name, &1}),
      enums: Map.new(enum_specs, &{&1.name, &1})
    }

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
    key_hash = fnv1a64("#{module}\0#{package}")
    slot_addr = 0x5E7A00000000 + Bitwise.bsl(Bitwise.band(key_hash, 0x0FFFFFFF), 16)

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

    priv const HEMA_SLOT_MAGIC: u64 = 0x48454D41534C5431u64
    priv const HEMA_SLOT_KEY: u64 = 0x#{Integer.to_string(key_hash, 16)}u64

    priv fn hema_slot_addr() -> u64 { 0x#{Integer.to_string(slot_addr, 16)}u64 }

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
    priv struct ErlNifPid {
        pid: u64
    }

    @derive(Copy)
    @repr(C)
    priv struct ErtsApi {
    #{Enum.map_join(all_api_fields, "\n", &"    #{&1}: u64")}
    }

    #{all_api_fields |> Enum.with_index() |> Enum.map_join("\n", fn {field, idx} -> "priv const SLOT_#{field}: u64 = #{idx}u64" end)}

    #{render_resource_boxes(res_specs)}

    priv shareable extern service LibcAlloc {
        fn calloc(count: std.ffi.CSize, size: std.ffi.CSize) -> u64 = "calloc";
        fn free(ptr: u64) = "free";
        fn mmap(addr: u64, len: std.ffi.CSize, prot: i32, flags: i32, fd: i32, offset: i64) -> u64 = "mmap";
        fn munmap(addr: u64, len: std.ffi.CSize) -> i32 = "munmap";
        fn getpagesize() -> u32 = "getpagesize";
        fn dlsym(handle: u64, symbol: std.ffi.CStr) -> u64 = "dlsym";
        fn memcpy(@ptr mut dst: [u8], src: u64, n: std.ffi.CSize) -> u64 = "memcpy";
        fn memcpy_to(dst: u64, @ptr src: [u8], n: std.ffi.CSize) -> u64 = "memcpy";
        fn memcpy_raw(dst: u64, src: u64, n: std.ffi.CSize) -> u64 = "memcpy";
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
        @indirect fn get_ulong(fp: u64, env: u64, term: u64, mut out: std.ffi.CULong) -> i32;
        @indirect fn make_ulong(fp: u64, env: u64, value: std.ffi.CULong) -> u64;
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
        @indirect fn inspect_iolist_as_binary(fp: u64, env: u64, term: u64, mut bin: ErlNifBinary) -> i32;
        @indirect fn make_new_binary(fp: u64, env: u64, size: std.ffi.CSize, mut term_out: u64) -> u64;
        @indirect fn make_sub_binary(fp: u64, env: u64, bin_term: u64, pos: std.ffi.CSize, size: std.ffi.CSize) -> u64;
        @indirect fn get_tuple(fp: u64, env: u64, term: u64, mut arity: i32, mut arr_out: u64) -> i32;
        @indirect fn make_tuple_from_array(fp: u64, env: u64, arr: std.ffi.Ptr<u64>, cnt: u32) -> u64;
        @indirect fn make_tuple_from_slice(fp: u64, env: u64, @ptr arr: [u64], cnt: u32) -> u64;
        @indirect fn get_list_length(fp: u64, env: u64, term: u64, mut len: u32) -> i32;
        @indirect fn get_list_cell(fp: u64, env: u64, term: u64, mut head: u64, mut tail: u64) -> i32;
        @indirect fn make_list_from_array(fp: u64, env: u64, arr: Option<std.ffi.Ptr<u64>>, cnt: u32) -> u64;
        @indirect fn is_map(fp: u64, env: u64, term: u64) -> i32;
        @indirect fn get_map_size(fp: u64, env: u64, term: u64, mut sz: std.ffi.CSize) -> i32;
        @indirect fn get_map_value(fp: u64, env: u64, map: u64, key: u64, mut val: u64) -> i32;
        @indirect fn make_new_map(fp: u64, env: u64) -> u64;
        @indirect fn make_map_from_arrays(fp: u64, env: u64, ks: std.ffi.Ptr<u64>, vs: std.ffi.Ptr<u64>, cnt: std.ffi.CSize, mut out: u64) -> i32;
        @indirect fn make_map_from_slice(fp: u64, env: u64, @ptr ks: [u64], @ptr vs: [u64], cnt: std.ffi.CSize, mut out: u64) -> i32;
        @indirect fn map_iter_create(fp: u64, env: u64, map: u64, mut iter: ErlNifMapIterator, entry: u32) -> i32;
        @indirect fn map_iter_destroy(fp: u64, env: u64, mut iter: ErlNifMapIterator);
        @indirect fn map_iter_get_pair(fp: u64, env: u64, mut iter: ErlNifMapIterator, mut k: u64, mut v: u64) -> i32;
        @indirect fn map_iter_next(fp: u64, env: u64, mut iter: ErlNifMapIterator) -> i32;
        @indirect fn get_local_pid(fp: u64, env: u64, term: u64, mut pid: ErlNifPid) -> i32;
        @indirect fn alloc_env(fp: u64) -> u64;
        @indirect fn free_env(fp: u64, env: u64);
        @indirect fn send(fp: u64, caller_env: u64, mut to_pid: ErlNifPid, msg_env: u64, msg: u64) -> i32;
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
    #{render_inner_call_decls(specs)}
        @indirect fn run_dtor_inner(fp: u64, data_raw: u64);
    }

    priv shareable extern service NifSymbols {
        @c_symbol("hema_gen_load") fn load() -> std.ffi.CFn<u64>;
        @c_symbol("hema_gen_load_dynamic") fn load_dynamic() -> std.ffi.CFn<u64>;
        @c_symbol("hema_gen_unload_dynamic") fn unload_dynamic() -> std.ffi.CFn<u64>;
        @c_symbol("hema_gen_unload") fn unload() -> std.ffi.CFn<u64>;
    #{render_resource_symbol_decls(res_specs)}
    #{render_symbol_decls(specs)}
    #{for s <- specs, s.kind != :identity, into: "", do: ~s|    @c_symbol("#{s.c_sym}_dynamic") fn #{s.sym_fn}_dynamic() -> std.ffi.CFn<u64>;\n|}
    }

    priv fn cstr_ptr(s: std.ffi.CStr) -> std.ffi.Ptr<u8> needs { std.Unsafe } {
        std.ffi.Ptr.from_raw<u8>(std.ffi.CStr.as_ptr(s))
    }

    priv fn badarg_dynamic(env_raw: u64) -> u64 needs { LibcAlloc, ErtsCall } {
        let fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_badarg")
        if fp == 0u64 { return 0u64 }
        ErtsCall.make_badarg(fp, env_raw)
    }

    priv fn hema_slot_flags_new() -> i32 {
        if std.os.target() is .MacOs { 0x1002i32 } else { 0x100022i32 }
    }

    priv fn hema_slot_page_size() -> u64 needs { LibcAlloc } {
        let page_size = LibcAlloc.getpagesize().to_u64()
        if page_size < 24u64 || hema_slot_addr() % page_size != 0u64 { return 0u64 }
        page_size
    }

    priv fn slot_matches() -> bool needs { std.Unsafe } {
        let base = std.ffi.Ptr.from_raw<u64>(hema_slot_addr())
        base.read_at(0u64) == HEMA_SLOT_MAGIC && base.read_at(2u64) == HEMA_SLOT_KEY
    }

    // Reserve a fresh, exclusively owned private writable page at hema_slot_addr().
    // Linux uses MAP_FIXED_NOREPLACE; macOS uses a non-fixed hint. Neither can
    // overwrite an existing mapping, so any occupied address falls back to dlsym
    // without touching or inspecting the existing mapping.
    priv fn reserve_api_slot() -> bool needs { LibcAlloc, std.Unsafe } {
        let page_size = hema_slot_page_size()
        if page_size == 0u64 { return false }
        let size = std.ffi.CSize.from_u64(page_size)
        let page = LibcAlloc.mmap(hema_slot_addr(), size, 3i32, hema_slot_flags_new(), -1i32, 0i64)
        if page == hema_slot_addr() {
            publish_api_raw(0u64)
            return true
        }
        if page != 0xFFFF_FFFF_FFFF_FFFFu64 {
            let _ = LibcAlloc.munmap(page, size)
        }
        false
    }

    priv fn release_api_slot() needs { LibcAlloc, std.Unsafe } {
        let page_size = hema_slot_page_size()
        if page_size == 0u64 { return () }
        let base = std.ffi.MutPtr.from_raw<u64>(hema_slot_addr())
        base.write_at(1u64, 0u64)
        base.write_at(0u64, 0u64)
        let _ = LibcAlloc.munmap(hema_slot_addr(), std.ffi.CSize.from_u64(page_size))
    }

    priv fn publish_api_raw(api_raw: u64) needs { std.Unsafe } {
        let base = std.ffi.MutPtr.from_raw<u64>(hema_slot_addr())
        base.write_at(1u64, api_raw)
        base.write_at(2u64, HEMA_SLOT_KEY)
        base.write_at(0u64, HEMA_SLOT_MAGIC)
    }

    priv fn load_api_raw(env_raw: u64) -> u64 needs { LibcAlloc, ErtsCall, std.Unsafe } {
        if slot_matches() {
            let cached = std.ffi.Ptr.from_raw<u64>(hema_slot_addr()).read_at(1u64)
            if cached != 0u64 { return cached }
        }
        load_api_dynamic(env_raw)
    }

    priv fn load_api_dynamic(env_raw: u64) -> u64 needs { LibcAlloc, ErtsCall } {
        let priv_data_fp = LibcAlloc.dlsym(rtld_default(), c"enif_priv_data")
        if priv_data_fp == 0u64 { return 0u64 }
        ErtsCall.priv_data(priv_data_fp, env_raw)
    }

    priv fn raise_blood_trap(api: std.ffi.Ptr<u64>, env_raw: u64, code: i32) -> u64
        needs { std.Unsafe, LibcAlloc, BloodRtHooks, ErtsCall }
    {
        let tag_term = api.read_at(SLOT_atom_blood_trap)
        let code_term = ErtsCall.make_int(api.read_at(SLOT_enif_make_int), env_raw, code)
        let msg_term: u64 = match BloodRtHooks.last_trap_msg() {
            .Some(msg_ptr) => {
                let msg_len = LibcAlloc.strlen(msg_ptr).to_u64()
                let bin_term: u64 = 0u64
                let dst_raw = ErtsCall.make_new_binary(
                    api.read_at(SLOT_enif_make_new_binary),
                    env_raw,
                    std.ffi.CSize.from_u64(msg_len),
                    mut bin_term,
                )
                if dst_raw != 0u64 {
                    if msg_len > 0u64 {
                        LibcAlloc.memcpy_raw(dst_raw, msg_ptr.raw(), std.ffi.CSize.from_u64(msg_len))
                    }
                    bin_term
                } else {
                    api.read_at(SLOT_atom_oom)
                }
            }
            .None => api.read_at(SLOT_atom_no_message)
        }

        let arr: [u64; 3] = [tag_term, code_term, msg_term]
        let tuple_term = ErtsCall.make_tuple_from_slice(
            api.read_at(SLOT_enif_make_tuple_from_array),
            env_raw,
            arr,
            3u32,
        )
        ErtsCall.raise_exception(api.read_at(SLOT_enif_raise_exception), env_raw, tuple_term)
    }

    // ---- Core ERTS Term Codecs (Pure Blood) ----

    priv fn decode_i64(api: std.ffi.Ptr<u64>, env_raw: u64, term: u64) -> Option<i64> needs { std.Unsafe, ErtsCall } {
        let out = std.ffi.CLong.from_i64(0i64)
        if ErtsCall.get_long(api.read_at(SLOT_enif_get_long), env_raw, term, mut out) == 0i32 { return .None }
        .Some(out.to_i64())
    }

    priv fn encode_i64(api: std.ffi.Ptr<u64>, env_raw: u64, v: i64) -> Option<u64> needs { std.Unsafe, ErtsCall } {
        .Some(ErtsCall.make_long(api.read_at(SLOT_enif_make_long), env_raw, std.ffi.CLong.from_i64(v)))
    }

    priv fn decode_i32(api: std.ffi.Ptr<u64>, env_raw: u64, term: u64) -> Option<i32> needs { std.Unsafe, ErtsCall } {
        let .Some(v) = decode_i64(api, env_raw, term) else { return .None }
        if v < -2147483648i64 || v > 2147483647i64 { return .None }
        .Some(v.to_i32())
    }

    priv fn encode_i32(api: std.ffi.Ptr<u64>, env_raw: u64, v: i32) -> Option<u64> needs { std.Unsafe, ErtsCall } {
        encode_i64(api, env_raw, v.to_i64())
    }

    priv fn decode_i16(api: std.ffi.Ptr<u64>, env_raw: u64, term: u64) -> Option<i16> needs { std.Unsafe, ErtsCall } {
        let .Some(v) = decode_i64(api, env_raw, term) else { return .None }
        if v < -32768i64 || v > 32767i64 { return .None }
        .Some(v.to_i16())
    }

    priv fn encode_i16(api: std.ffi.Ptr<u64>, env_raw: u64, v: i16) -> Option<u64> needs { std.Unsafe, ErtsCall } {
        encode_i64(api, env_raw, v.to_i64())
    }

    priv fn decode_i8(api: std.ffi.Ptr<u64>, env_raw: u64, term: u64) -> Option<i8> needs { std.Unsafe, ErtsCall } {
        let .Some(v) = decode_i64(api, env_raw, term) else { return .None }
        if v < -128i64 || v > 127i64 { return .None }
        .Some(v.to_i8())
    }

    priv fn encode_i8(api: std.ffi.Ptr<u64>, env_raw: u64, v: i8) -> Option<u64> needs { std.Unsafe, ErtsCall } {
        encode_i64(api, env_raw, v.to_i64())
    }

    priv fn decode_u64(api: std.ffi.Ptr<u64>, env_raw: u64, term: u64) -> Option<u64> needs { std.Unsafe, ErtsCall } {
        let out = std.ffi.CULong.from_u64(0u64)
        if ErtsCall.get_ulong(api.read_at(SLOT_enif_get_ulong), env_raw, term, mut out) == 0i32 { return .None }
        .Some(out.to_u64())
    }

    priv fn encode_u64(api: std.ffi.Ptr<u64>, env_raw: u64, v: u64) -> Option<u64> needs { std.Unsafe, ErtsCall } {
        .Some(ErtsCall.make_ulong(api.read_at(SLOT_enif_make_ulong), env_raw, std.ffi.CULong.from_u64(v)))
    }

    priv fn decode_u32(api: std.ffi.Ptr<u64>, env_raw: u64, term: u64) -> Option<u32> needs { std.Unsafe, ErtsCall } {
        let .Some(v) = decode_u64(api, env_raw, term) else { return .None }
        if v > 4294967295u64 { return .None }
        .Some(v.to_u32())
    }

    priv fn encode_u32(api: std.ffi.Ptr<u64>, env_raw: u64, v: u32) -> Option<u64> needs { std.Unsafe, ErtsCall } {
        encode_u64(api, env_raw, v.to_u64())
    }

    priv fn decode_u16(api: std.ffi.Ptr<u64>, env_raw: u64, term: u64) -> Option<u16> needs { std.Unsafe, ErtsCall } {
        let .Some(v) = decode_u64(api, env_raw, term) else { return .None }
        if v > 65535u64 { return .None }
        .Some(v.to_u16())
    }

    priv fn encode_u16(api: std.ffi.Ptr<u64>, env_raw: u64, v: u16) -> Option<u64> needs { std.Unsafe, ErtsCall } {
        encode_u64(api, env_raw, v.to_u64())
    }

    priv fn decode_u8(api: std.ffi.Ptr<u64>, env_raw: u64, term: u64) -> Option<u8> needs { std.Unsafe, ErtsCall } {
        let .Some(v) = decode_u64(api, env_raw, term) else { return .None }
        if v > 255u64 { return .None }
        .Some(v.to_u8())
    }

    priv fn encode_u8(api: std.ffi.Ptr<u64>, env_raw: u64, v: u8) -> Option<u64> needs { std.Unsafe, ErtsCall } {
        encode_u64(api, env_raw, v.to_u64())
    }

    priv fn decode_pid(api: std.ffi.Ptr<u64>, env_raw: u64, term: u64) -> Option<u64> needs { std.Unsafe, ErtsCall } {
        let pid = ErlNifPid { pid: 0u64 }
        if ErtsCall.get_local_pid(api.read_at(SLOT_enif_get_local_pid), env_raw, term, mut pid) == 0i32 { return .None }
        .Some(pid.pid)
    }

    priv fn encode_pid(_api: std.ffi.Ptr<u64>, _env_raw: u64, pid: u64) -> Option<u64> {
        .Some(pid)
    }

    priv fn decode_f64(api: std.ffi.Ptr<u64>, env_raw: u64, term: u64) -> Option<f64> needs { std.Unsafe, ErtsCall } {
        let out: f64 = 0.0f64
        if ErtsCall.get_double(api.read_at(SLOT_enif_get_double), env_raw, term, mut out) == 0i32 { return .None }
        .Some(out)
    }

    priv fn encode_f64(api: std.ffi.Ptr<u64>, env_raw: u64, v: f64) -> Option<u64> needs { std.Unsafe, ErtsCall } {
        if !std.f64.is_finite(v) { return .None }
        .Some(ErtsCall.make_double(api.read_at(SLOT_enif_make_double), env_raw, v))
    }

    priv fn decode_atom(api: std.ffi.Ptr<u64>, env_raw: u64, term: u64) -> Option<str>
        needs { std.Unsafe, LibcAlloc, ErtsCall }
    {
        let atom_len: u32 = 0u32
        if ErtsCall.get_atom_length(api.read_at(SLOT_enif_get_atom_length), env_raw, term, mut atom_len, ERL_NIF_UTF8) == 0i32 {
            return .None
        }
        let n = atom_len.to_u64()
        let buf_size = n + 1u64
        let buf_raw = LibcAlloc.calloc(std.ffi.CSize.from_u64(1u64), std.ffi.CSize.from_u64(buf_size))
        if buf_raw == 0u64 { return .None }
        let buf_mut = std.ffi.MutPtr.from_raw<u8>(buf_raw)
        let rc = ErtsCall.get_atom(api.read_at(SLOT_enif_get_atom), env_raw, term, buf_mut, buf_size.to_u32(), ERL_NIF_UTF8)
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

    priv fn encode_atom(api: std.ffi.Ptr<u64>, env_raw: u64, s: str) -> Option<u64>
        needs { std.Unsafe, LibcAlloc, ErtsCall }
    {
        let n = s.len()
        let out_term: u64 = 0u64
        if n == 0u64 {
            if ErtsCall.make_new_atom_len(
                api.read_at(SLOT_enif_make_new_atom_len),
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
            api.read_at(SLOT_enif_make_new_atom_len),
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

    priv fn encode_existing_atom(api: std.ffi.Ptr<u64>, env_raw: u64, s: str) -> Option<u64>
        needs { std.Unsafe, LibcAlloc, ErtsCall }
    {
        let n = s.len()
        let out_term: u64 = 0u64
        if n == 0u64 {
            if ErtsCall.make_existing_atom_len(
                api.read_at(SLOT_enif_make_existing_atom_len),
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
            api.read_at(SLOT_enif_make_existing_atom_len),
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

    priv fn decode_bool(api: std.ffi.Ptr<u64>, env_raw: u64, term: u64) -> Option<bool>
        needs { std.Unsafe, LibcAlloc, ErtsCall }
    {
        if term == api.read_at(SLOT_atom_true) { return .Some(true) }
        if term == api.read_at(SLOT_atom_false) { return .Some(false) }
        .None
    }

    priv fn encode_bool(api: std.ffi.Ptr<u64>, env_raw: u64, v: bool) -> Option<u64> needs { std.Unsafe, ErtsCall } {
        if v {
            .Some(api.read_at(SLOT_atom_true))
        } else {
            .Some(api.read_at(SLOT_atom_false))
        }
    }

    priv fn make_tagged_tuple2(api: std.ffi.Ptr<u64>, env_raw: u64, tag: u64, payload: u64) -> u64
        needs { std.Unsafe, LibcAlloc, ErtsCall }
    {
        let arr: [u64; 2] = [tag, payload]
        ErtsCall.make_tuple_from_slice(api.read_at(SLOT_enif_make_tuple_from_array), env_raw, arr, 2u32)
    }

    priv fn make_ok_tuple(api: std.ffi.Ptr<u64>, env_raw: u64, val: u64) -> u64
        needs { std.Unsafe, LibcAlloc, ErtsCall }
    {
        make_tagged_tuple2(api, env_raw, api.read_at(SLOT_atom_ok), val)
    }

    priv fn make_error_atom_tuple(api: std.ffi.Ptr<u64>, env_raw: u64, reason: u64) -> u64
        needs { std.Unsafe, LibcAlloc, ErtsCall }
    {
        make_tagged_tuple2(api, env_raw, api.read_at(SLOT_atom_error), reason)
    }

    priv fn decode_binary(api: std.ffi.Ptr<u64>, env_raw: u64, term: u64) -> Option<Vec<u8>>
        needs { std.Unsafe, ErtsCall, LibcAlloc }
    {
        let bin = ErlNifBinary {
            size: std.ffi.CSize.from_u64(0u64),
            data_raw: 0u64,
            ref_bin: 0u64,
            spare0: 0u64,
            spare1: 0u64,
        }
        if ErtsCall.inspect_binary(api.read_at(SLOT_enif_inspect_binary), env_raw, term, mut bin) == 0i32 {
            return .None
        }
        let n = bin.size.to_u64()
        if n > 0u64 && bin.data_raw == 0u64 { return .None }
        if n <= 32u64 {
            let out: Vec<u8> = Vec.with_capacity(n)
            if n > 0u64 {
                let data_ptr = std.ffi.Ptr.from_raw<u8>(bin.data_raw)
                let i: u64 = 0u64
                while i < n {
                    out.push(data_ptr.read_at(i))
                    i = i + 1u64
                }
            }
            return .Some(move out)
        }
        let out: Vec<u8> = Vec.filled<u8>(n, 0u8)
        LibcAlloc.memcpy(mut std.Vec.slice_mut(mut out, 0u64, n), bin.data_raw, std.ffi.CSize.from_u64(n))
        .Some(move out)
    }

    priv fn encode_binary(api: std.ffi.Ptr<u64>, env_raw: u64, data: Vec<u8>) -> Option<u64>
        needs { std.Unsafe, ErtsCall, LibcAlloc }
    {
        let n = data.len()
        let bin_term: u64 = 0u64
        let dst_raw = ErtsCall.make_new_binary(
            api.read_at(SLOT_enif_make_new_binary),
            env_raw,
            std.ffi.CSize.from_u64(n),
            mut bin_term,
        )
        if n > 0u64 {
            if dst_raw == 0u64 { return .None }
            LibcAlloc.memcpy_to(dst_raw, data, std.ffi.CSize.from_u64(n))
        }
        .Some(bin_term)
    }

    priv fn decode_iolist(api: std.ffi.Ptr<u64>, env_raw: u64, term: u64) -> Option<Vec<u8>>
        needs { std.Unsafe, ErtsCall, LibcAlloc }
    {
        let bin = ErlNifBinary {
            size: std.ffi.CSize.from_u64(0u64),
            data_raw: 0u64,
            ref_bin: 0u64,
            spare0: 0u64,
            spare1: 0u64,
        }
        if ErtsCall.inspect_iolist_as_binary(api.read_at(SLOT_enif_inspect_iolist_as_binary), env_raw, term, mut bin) == 0i32 {
            return .None
        }
        let n = bin.size.to_u64()
        if n > 0u64 && bin.data_raw == 0u64 { return .None }
        if n <= 32u64 {
            let out: Vec<u8> = Vec.with_capacity(n)
            if n > 0u64 {
                let data_ptr = std.ffi.Ptr.from_raw<u8>(bin.data_raw)
                let i: u64 = 0u64
                while i < n {
                    out.push(data_ptr.read_at(i))
                    i = i + 1u64
                }
            }
            return .Some(move out)
        }
        let out: Vec<u8> = Vec.filled<u8>(n, 0u8)
        LibcAlloc.memcpy(mut std.Vec.slice_mut(mut out, 0u64, n), bin.data_raw, std.ffi.CSize.from_u64(n))
        .Some(move out)
    }

    priv fn decode_string(api: std.ffi.Ptr<u64>, env_raw: u64, term: u64) -> Option<str>
        needs { std.Unsafe, ErtsCall, LibcAlloc }
    {
        let .Some(bytes) = decode_binary(api, env_raw, term) else { return .None }
        try {
            .Some(std.text.from_utf8(bytes)?)
        } catch {
            std.Malformed { .. } => .None
        }
    }

    priv fn encode_string(api: std.ffi.Ptr<u64>, env_raw: u64, s: str) -> Option<u64>
        needs { std.Unsafe, ErtsCall, LibcAlloc }
    {
        let n = s.len()
        let bin_term: u64 = 0u64
        let dst_raw = ErtsCall.make_new_binary(
            api.read_at(SLOT_enif_make_new_binary),
            env_raw,
            std.ffi.CSize.from_u64(n),
            mut bin_term,
        )
        if n > 0u64 {
            if dst_raw == 0u64 { return .None }
            LibcAlloc.memcpy_to(dst_raw, s, std.ffi.CSize.from_u64(n))
        }
        .Some(bin_term)
    }

    #{render_struct_codecs(struct_specs, type_ctx)}

    #{render_enum_codecs(enum_specs, type_ctx)}

    #{render_send_helpers(specs, type_ctx)}

    #{render_resource_dtors(res_specs)}

    @c_fn("hema_gen_load")
    priv fn hema_gen_load(
        env: Option<std.ffi.Ptr<u8>>,
        priv_data: Option<std.ffi.MutPtr<u64>>,
        _load_info: u64,
    ) -> i32 {
        provide { std.Unsafe } {
            provide { LibcAlloc, ErtsCall, NifSymbols } {
                let rc = load_binding(env, priv_data, true)
                if rc != 0i32 { release_api_slot() }
                rc
            }
        }
    }

    @c_fn("hema_gen_load_dynamic")
    priv fn hema_gen_load_dynamic(
        env: Option<std.ffi.Ptr<u8>>,
        priv_data: Option<std.ffi.MutPtr<u64>>,
        _load_info: u64,
    ) -> i32 {
        provide { std.Unsafe } {
            provide { LibcAlloc, ErtsCall, NifSymbols } {
                load_binding(env, priv_data, false)
            }
        }
    }

    priv fn load_binding(
        env: Option<std.ffi.Ptr<u8>>,
        priv_data: Option<std.ffi.MutPtr<u64>>,
        use_slot: bool,
    ) -> i32 needs { std.Unsafe, LibcAlloc, ErtsCall, NifSymbols } {
        let .Some(env_ptr) = env else { return 1i32 }
        let env_raw = env_ptr.raw()
        let .Some(priv_slot) = priv_data else { return 1i32 }

                let get_long_fp = LibcAlloc.dlsym(rtld_default(), c"enif_get_long")
                let make_long_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_long")
                let get_ulong_fp = LibcAlloc.dlsym(rtld_default(), c"enif_get_ulong")
                let make_ulong_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_ulong")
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
                let inspect_iolist_fp = LibcAlloc.dlsym(rtld_default(), c"enif_inspect_iolist_as_binary")
                let make_new_binary_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_new_binary")
                let make_sub_binary_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_sub_binary")
                let get_tuple_fp = LibcAlloc.dlsym(rtld_default(), c"enif_get_tuple")
                let make_tuple_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_tuple_from_array")
                let get_list_len_fp = LibcAlloc.dlsym(rtld_default(), c"enif_get_list_length")
                let get_list_cell_fp = LibcAlloc.dlsym(rtld_default(), c"enif_get_list_cell")
                let make_list_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_list_from_array")
                let is_map_fp = LibcAlloc.dlsym(rtld_default(), c"enif_is_map")
                let get_map_size_fp = LibcAlloc.dlsym(rtld_default(), c"enif_get_map_size")
                let get_map_value_fp = LibcAlloc.dlsym(rtld_default(), c"enif_get_map_value")
                let make_new_map_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_new_map")
                let make_map_arrays_fp = LibcAlloc.dlsym(rtld_default(), c"enif_make_map_from_arrays")
                let map_iter_create_fp = LibcAlloc.dlsym(rtld_default(), c"enif_map_iterator_create")
                let map_iter_destroy_fp = LibcAlloc.dlsym(rtld_default(), c"enif_map_iterator_destroy")
                let map_iter_get_pair_fp = LibcAlloc.dlsym(rtld_default(), c"enif_map_iterator_get_pair")
                let map_iter_next_fp = LibcAlloc.dlsym(rtld_default(), c"enif_map_iterator_next")
                let get_local_pid_fp = LibcAlloc.dlsym(rtld_default(), c"enif_get_local_pid")
                let alloc_env_fp = LibcAlloc.dlsym(rtld_default(), c"enif_alloc_env")
                let free_env_fp = LibcAlloc.dlsym(rtld_default(), c"enif_free_env")
                let send_fp = LibcAlloc.dlsym(rtld_default(), c"enif_send")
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

                if get_long_fp == 0u64 || make_long_fp == 0u64
                    || get_ulong_fp == 0u64 || make_ulong_fp == 0u64 || make_int_fp == 0u64
                    || get_double_fp == 0u64 || make_double_fp == 0u64
                    || make_badarg_fp == 0u64 || raise_exception_fp == 0u64
                    || make_atom_fp == 0u64 || get_atom_len_fp == 0u64 || get_atom_fp == 0u64
                    || make_new_atom_len_fp == 0u64 || make_existing_atom_len_fp == 0u64
                    || inspect_binary_fp == 0u64 || inspect_iolist_fp == 0u64
                    || make_new_binary_fp == 0u64 || make_sub_binary_fp == 0u64
                    || get_tuple_fp == 0u64 || make_tuple_fp == 0u64
                    || get_list_len_fp == 0u64 || get_list_cell_fp == 0u64 || make_list_fp == 0u64
                    || is_map_fp == 0u64 || get_map_size_fp == 0u64 || get_map_value_fp == 0u64
                    || make_new_map_fp == 0u64 || make_map_arrays_fp == 0u64
                    || map_iter_create_fp == 0u64 || map_iter_destroy_fp == 0u64
                    || map_iter_get_pair_fp == 0u64 || map_iter_next_fp == 0u64
                    || get_local_pid_fp == 0u64 || alloc_env_fp == 0u64
                    || free_env_fp == 0u64 || send_fp == 0u64
                    || init_rt_fp == 0u64 || alloc_res_fp == 0u64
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
                        enif_get_ulong: get_ulong_fp,
                        enif_make_ulong: make_ulong_fp,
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
                        enif_inspect_iolist_as_binary: inspect_iolist_fp,
                        enif_make_new_binary: make_new_binary_fp,
                        enif_make_sub_binary: make_sub_binary_fp,
                        enif_get_tuple: get_tuple_fp,
                        enif_make_tuple_from_array: make_tuple_fp,
                        enif_get_list_length: get_list_len_fp,
                        enif_get_list_cell: get_list_cell_fp,
                        enif_make_list_from_array: make_list_fp,
                        enif_is_map: is_map_fp,
                        enif_get_map_size: get_map_size_fp,
                        enif_get_map_value: get_map_value_fp,
                        enif_make_new_map: make_new_map_fp,
                        enif_make_map_from_arrays: make_map_arrays_fp,
                        enif_map_iterator_create: map_iter_create_fp,
                        enif_map_iterator_destroy: map_iter_destroy_fp,
                        enif_map_iterator_get_pair: map_iter_get_pair_fp,
                        enif_map_iterator_next: map_iter_next_fp,
                        enif_get_local_pid: get_local_pid_fp,
                        enif_alloc_env: alloc_env_fp,
                        enif_free_env: free_env_fp,
                        enif_send: send_fp,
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
    #{Enum.map_join(atoms, "\n", fn {name, field} ->
      ~s|                    #{field}: ErtsCall.make_atom(make_atom_fp, env_raw, c"#{name}"),|
    end)}
                    },
                )
                priv_slot.write(api_raw)
                if use_slot { publish_api_raw(api_raw) }
                0i32
    }

    @c_fn("hema_gen_unload")
    priv fn hema_gen_unload(
        _env: Option<std.ffi.Ptr<u8>>,
        priv_data: Option<std.ffi.Ptr<u8>>,
    ) {
        provide { std.Unsafe } {
            provide { LibcAlloc } {
                if priv_data is .Some(p) {
                    let base = std.ffi.MutPtr.from_raw<u64>(hema_slot_addr())
                    if slot_matches() && base.read_at(1u64) == p.raw() {
                        release_api_slot()
                    }
                }
                free_binding(priv_data)
            }
        }
    }

    @c_fn("hema_gen_unload_dynamic")
    priv fn hema_gen_unload_dynamic(
        _env: Option<std.ffi.Ptr<u8>>,
        priv_data: Option<std.ffi.Ptr<u8>>,
    ) {
        provide { LibcAlloc } { free_binding(priv_data) }
    }

    priv fn free_binding(priv_data: Option<std.ffi.Ptr<u8>>) needs { LibcAlloc } {
        if priv_data is .Some(p) {
            LibcAlloc.free(p.raw())
        }
    }

    #{render_nif_functions(specs, res_specs, type_ctx)}

    @export("nif_init")
    pub fn nif_init() -> Option<std.ffi.Ptr<u8>> {
        // Keep all generated `@c_fn` callbacks reachable for `@c_symbol(...)`.
        if false {
            let _ = hema_gen_load(.None, .None, 0u64)
            hema_gen_unload(.None, .None)
            let _ = hema_gen_load_dynamic(.None, .None, 0u64)
            hema_gen_unload_dynamic(.None, .None)
    #{render_resource_anchors(res_specs)}
    #{render_reachability_anchors(specs)}
    #{for s <- specs, s.kind != :identity, into: "", do: "        let _ = #{s.c_sym}_dynamic(.None, 0i32, .None)\n"}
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

                let use_slot = reserve_api_slot()
                let funcs_ptr = std.ffi.MutPtr.from_raw<ErlNifFunc>(funcs_raw)
                if use_slot {
    #{render_func_table_entries(specs, "")}
                } else {
    #{render_func_table_entries(specs, "_dynamic")}
                }

                std.ffi.MutPtr.from_raw<ErlNifEntry>(entry_raw).write(
                    ErlNifEntry {
                        major: ERL_NIF_MAJOR_VERSION,
                        minor: ERL_NIF_MINOR_VERSION,
                        name: cstr_ptr(c"#{erl_mod_name}"),
                        num_of_funcs: #{length(specs)}i32,
                        funcs: std.ffi.Ptr.as_const(funcs_ptr),
                        load: if use_slot { NifSymbols.load() } else { NifSymbols.load_dynamic() },
                        reload: std.ffi.CFn.null<u64>(),
                        upgrade: std.ffi.CFn.null<u64>(),
                        unload: if use_slot { NifSymbols.unload() } else { NifSymbols.unload_dynamic() },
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

  defp fnv1a64(key) do
    for <<byte <- key>>, reduce: 0xCBF29CE484222325 do
      hash -> Bitwise.band(Bitwise.bxor(hash, byte) * 0x100000001B3, 0xFFFFFFFFFFFFFFFF)
    end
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

    owned = Keyword.get(opts, :owned, false)

    unless is_boolean(owned) do
      raise ArgumentError, "Hema resource :owned must be a boolean, got: #{inspect(owned)}"
    end

    immutable = Keyword.get(opts, :immutable, false)

    unless is_boolean(immutable) do
      raise ArgumentError, "Hema resource :immutable must be a boolean, got: #{inspect(immutable)}"
    end

    %{
      name: name,
      name_str: name_str,
      blood_type: blood_type,
      dtor: dtor,
      owned: owned,
      immutable: immutable,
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

  defp normalize_struct!({name, opts}) when is_atom(name) and is_list(opts) do
    name_str = Atom.to_string(name)

    unless Regex.match?(~r/^[a-z][a-z0-9_]*$/, name_str) do
      raise ArgumentError, "Hema struct name must be a snake_case atom, got: #{inspect(name)}"
    end

    blood_type = Keyword.fetch!(opts, :blood_type)

    unless is_binary(blood_type) and Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_.]*$/, blood_type) do
      raise ArgumentError, "Hema struct :blood_type is invalid: #{inspect(blood_type)}"
    end

    elixir_module = Keyword.get(opts, :elixir_module)

    if elixir_module != nil and not is_atom(elixir_module) do
      raise ArgumentError, "Hema struct :elixir_module must be a module atom, got: #{inspect(elixir_module)}"
    end

    fields = Keyword.fetch!(opts, :fields)

    unless is_list(fields) and fields != [] and
             Enum.all?(fields, fn
               {fname, _ftype} when is_atom(fname) ->
                 Regex.match?(~r/^[a-z_][a-z0-9_]*$/, Atom.to_string(fname))

               _ ->
                 false
             end) do
      raise ArgumentError,
            "Hema struct :fields must be a non-empty keyword list of {field_atom, type}, got: #{inspect(fields)}"
    end

    %{
      name: name,
      name_str: name_str,
      blood_type: blood_type,
      elixir_module: elixir_module,
      fields: fields
    }
  end

  defp normalize_struct!(other) do
    raise ArgumentError,
          "Hema struct entry must be {name_atom, keyword_opts}, got: #{inspect(other)}"
  end

  defp normalize_enum!({name, opts}) when is_atom(name) and is_list(opts) do
    name_str = Atom.to_string(name)

    unless Regex.match?(~r/^[a-z][a-z0-9_]*$/, name_str) do
      raise ArgumentError, "Hema enum name must be a snake_case atom, got: #{inspect(name)}"
    end

    blood_type = Keyword.fetch!(opts, :blood_type)

    unless is_binary(blood_type) and Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_.]*$/, blood_type) do
      raise ArgumentError, "Hema enum :blood_type is invalid: #{inspect(blood_type)}"
    end

    variants =
      opts
      |> Keyword.fetch!(:variants)
      |> case do
        vs when is_list(vs) and vs != [] -> Enum.map(vs, &normalize_enum_variant!/1)
        other -> raise ArgumentError, "Hema enum :variants must be a non-empty list, got: #{inspect(other)}"
      end

    %{
      name: name,
      name_str: name_str,
      blood_type: blood_type,
      variants: variants
    }
  end

  defp normalize_enum!(other) do
    raise ArgumentError,
          "Hema enum entry must be {name_atom, keyword_opts}, got: #{inspect(other)}"
  end

  defp normalize_enum_variant!(tag) when is_atom(tag) do
    normalize_enum_variant!({tag, :unit})
  end

  defp normalize_enum_variant!({tag, payload}) when is_atom(tag) do
    normalize_enum_variant!({tag, payload, []})
  end

  defp normalize_enum_variant!({tag, payload, vopts}) when is_atom(tag) and is_list(vopts) do
    tag_str = Atom.to_string(tag)

    unless Regex.match?(~r/^[a-z][a-z0-9_]*$/, tag_str) do
      raise ArgumentError, "Hema enum variant tag must be a snake_case atom, got: #{inspect(tag)}"
    end

    blood_variant = Keyword.get(vopts, :blood_variant, Macro.camelize(tag_str))

    unless is_binary(blood_variant) and Regex.match?(~r/^[A-Z][A-Za-z0-9_]*$/, blood_variant) do
      raise ArgumentError, "Hema enum :blood_variant is invalid: #{inspect(blood_variant)}"
    end

    payloads =
      case payload do
        :unit -> []
        list when is_list(list) and list != [] -> list
        single -> [single]
      end

    %{tag: tag_str, blood_variant: blood_variant, payloads: payloads}
  end

  defp normalize_enum_variant!(other) do
    raise ArgumentError, "Invalid Hema enum variant spec: #{inspect(other)}"
  end

  defp normalize_nif!({name, arity, opts}, ctx)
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

        Enum.each(args, &validate_arg_type!(&1, ctx))

        dup_owned_imm =
          args
          |> Enum.flat_map(fn
            {:resource, rname} ->
              r = Map.fetch!(ctx.resources, rname)
              if r.owned and r.immutable, do: [rname], else: []

            _ ->
              []
          end)
          |> Enum.frequencies()
          |> Enum.filter(fn {_k, c} -> c > 1 end)

        if dup_owned_imm != [] do
          raise ArgumentError,
                "Hema NIF #{name}/#{arity}: owned immutable resource #{inspect(elem(hd(dup_owned_imm), 0))} cannot appear more than once in :args"
        end

        returns = Keyword.get(opts, :returns, :i64)
        validate_return_type!(returns, ctx, arity)

        fails = normalize_fails!(Keyword.get(opts, :fails))
        timeslice = Keyword.get(opts, :timeslice, false)
        trap_free = Keyword.get(opts, :trap_free, false)

        unless is_boolean(trap_free) do
          raise ArgumentError, "Hema NIF :trap_free must be a boolean, got: #{inspect(trap_free)}"
        end

        send_type = Keyword.get(opts, :send)

        if send_type != nil do
          validate_return_elem_type!(send_type, ctx)
        end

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
          trap_free: trap_free,
          send: send_type,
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

  defp normalize_nif!(other, _ctx) do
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

  @scalar_arg_types [:i8, :i16, :i32, :i64, :u8, :u16, :u32, :u64, :f64, :bool, :atom, :binary, :iolist, :string, :pid, :term]
  @scalar_ret_types [:i8, :i16, :i32, :i64, :u8, :u16, :u32, :u64, :f64, :bool, :atom, :existing_atom, :binary, :string, :pid, :term]

  defp validate_arg_type!(type, ctx) do
    case type do
      t when t in @scalar_arg_types ->
        :ok

      t when t in [:binary_slice, :iolist_slice] ->
        :ok

      {:option, inner} ->
        validate_value_type!(inner, ctx)

      {:tuple, elems} when is_list(elems) and elems != [] ->
        Enum.each(elems, &validate_value_type!(&1, ctx))

      {:list, elem} ->
        validate_value_type!(elem, ctx)

      {:map, k, v} ->
        validate_map_key_type!(k)
        validate_value_type!(v, ctx)

      {:struct, sname} ->
        unless MapSet.member?(ctx.struct_names, sname) do
          raise ArgumentError, "Unknown Hema struct #{inspect(sname)} in :args"
        end

      {:enum, ename} ->
        unless MapSet.member?(ctx.enum_names, ename) do
          raise ArgumentError, "Unknown Hema enum #{inspect(ename)} in :args"
        end

      {:resource, rname} ->
        unless MapSet.member?(ctx.res_names, rname) do
          raise ArgumentError, "Unknown Hema resource #{inspect(rname)} in :args"
        end

      {:resource_mut, rname} ->
        unless MapSet.member?(ctx.res_names, rname) do
          raise ArgumentError, "Unknown Hema resource #{inspect(rname)} in :args"
        end

        if Map.fetch!(ctx.resources, rname).immutable do
          raise ArgumentError,
                "Hema resource #{inspect(rname)} is declared `immutable: true` and cannot be bound as `{:resource_mut, #{inspect(rname)}}`"
        end

      other ->
        raise ArgumentError, "Unsupported Hema arg type: #{inspect(other)}"
    end
  end

  defp validate_return_type!(type, ctx, arity) do
    case type do
      :ok ->
        :ok

      t when t in @scalar_ret_types ->
        :ok

      {:option, inner} ->
        validate_return_elem_type!(inner, ctx)

      {:subbinary, arg_idx} when is_integer(arg_idx) and arg_idx >= 0 and arg_idx < arity ->
        :ok

      {:subbinary, arg_idx} ->
        raise ArgumentError,
              "Hema {:subbinary, #{inspect(arg_idx)}} index must be within 0..#{arity - 1}"

      {:binary_out, arg_idx} when is_integer(arg_idx) and arg_idx >= 0 and arg_idx < arity ->
        :ok

      {:binary_out, arg_idx} ->
        raise ArgumentError,
              "Hema {:binary_out, #{inspect(arg_idx)}} index must be within 0..#{arity - 1}"

      {:result, {:result, _}} ->
        raise ArgumentError, "Nested {:result, {:result, ...}} is not supported"

      {:result, inner} ->
        validate_return_type!(inner, ctx, arity)

      {:result, ok_type, err_type} ->
        validate_return_elem_type!(ok_type, ctx)
        validate_return_elem_type!(err_type, ctx)

      {:tuple, elems} when is_list(elems) and elems != [] ->
        Enum.each(elems, &validate_return_elem_type!(&1, ctx))

      {:list, elem} ->
        validate_return_elem_type!(elem, ctx)

      {:map, k, v} ->
        validate_map_key_type!(k)
        validate_return_elem_type!(v, ctx)

      {:struct, sname} ->
        unless MapSet.member?(ctx.struct_names, sname) do
          raise ArgumentError, "Unknown Hema struct #{inspect(sname)} in :returns"
        end

      {:enum, ename} ->
        unless MapSet.member?(ctx.enum_names, ename) do
          raise ArgumentError, "Unknown Hema enum #{inspect(ename)} in :returns"
        end

      {:new_resource, rname} ->
        unless MapSet.member?(ctx.res_names, rname) do
          raise ArgumentError, "Unknown Hema resource #{inspect(rname)} in :returns"
        end

      other ->
        raise ArgumentError, "Unsupported Hema return type: #{inspect(other)}"
    end
  end

  defp validate_value_type!(t, _ctx) when t in @scalar_arg_types, do: :ok
  defp validate_value_type!({:option, inner}, ctx), do: validate_value_type!(inner, ctx)

  defp validate_value_type!({:tuple, elems}, ctx) when is_list(elems) and elems != [] do
    Enum.each(elems, &validate_value_type!(&1, ctx))
  end

  defp validate_value_type!({:list, elem}, ctx), do: validate_value_type!(elem, ctx)

  defp validate_value_type!({:map, k, v}, ctx) do
    validate_map_key_type!(k)
    validate_value_type!(v, ctx)
  end

  defp validate_value_type!({:struct, sname}, ctx) do
    unless MapSet.member?(ctx.struct_names, sname) do
      raise ArgumentError, "Unknown Hema struct #{inspect(sname)}"
    end
  end

  defp validate_value_type!({:enum, ename}, ctx) do
    unless MapSet.member?(ctx.enum_names, ename) do
      raise ArgumentError, "Unknown Hema enum #{inspect(ename)}"
    end
  end

  defp validate_value_type!(other, _ctx) do
    raise ArgumentError, "Unsupported Hema nested value type: #{inspect(other)}"
  end

  defp validate_return_elem_type!(t, _ctx) when t in @scalar_ret_types, do: :ok
  defp validate_return_elem_type!({:option, inner}, ctx), do: validate_return_elem_type!(inner, ctx)

  defp validate_return_elem_type!({:result, ok_t, err_t}, ctx) do
    validate_return_elem_type!(ok_t, ctx)
    validate_return_elem_type!(err_t, ctx)
  end

  defp validate_return_elem_type!({:tuple, elems}, ctx) when is_list(elems) and elems != [] do
    Enum.each(elems, &validate_return_elem_type!(&1, ctx))
  end

  defp validate_return_elem_type!({:list, elem}, ctx), do: validate_return_elem_type!(elem, ctx)

  defp validate_return_elem_type!({:map, k, v}, ctx) do
    validate_map_key_type!(k)
    validate_return_elem_type!(v, ctx)
  end

  defp validate_return_elem_type!({:struct, sname}, ctx) do
    unless MapSet.member?(ctx.struct_names, sname) do
      raise ArgumentError, "Unknown Hema struct #{inspect(sname)}"
    end
  end

  defp validate_return_elem_type!({:enum, ename}, ctx) do
    unless MapSet.member?(ctx.enum_names, ename) do
      raise ArgumentError, "Unknown Hema enum #{inspect(ename)}"
    end
  end

  defp validate_return_elem_type!(other, _ctx) do
    raise ArgumentError, "Unsupported Hema nested return type: #{inspect(other)}"
  end

  defp validate_map_key_type!(k) when k in [:i8, :i16, :i32, :i64, :u8, :u16, :u32, :u64, :bool, :atom, :string], do: :ok

  defp validate_map_key_type!(other) do
    raise ArgumentError,
          "Unsupported Hema map key type #{inspect(other)} (supported: integer types, :bool, :atom, :string)"
  end

  defp blood_type_str(:i8, _ctx), do: "i8"
  defp blood_type_str(:i16, _ctx), do: "i16"
  defp blood_type_str(:i32, _ctx), do: "i32"
  defp blood_type_str(:i64, _ctx), do: "i64"
  defp blood_type_str(:u8, _ctx), do: "u8"
  defp blood_type_str(:u16, _ctx), do: "u16"
  defp blood_type_str(:u32, _ctx), do: "u32"
  defp blood_type_str(:u64, _ctx), do: "u64"
  defp blood_type_str(:f64, _ctx), do: "f64"
  defp blood_type_str(:bool, _ctx), do: "bool"
  defp blood_type_str(:atom, _ctx), do: "str"
  defp blood_type_str(:existing_atom, _ctx), do: "str"
  defp blood_type_str(:binary, _ctx), do: "Vec<u8>"
  defp blood_type_str(:iolist, _ctx), do: "Vec<u8>"
  defp blood_type_str(:string, _ctx), do: "str"
  defp blood_type_str(:pid, _ctx), do: "u64"
  defp blood_type_str(:term, _ctx), do: "u64"
  defp blood_type_str({:option, inner}, ctx), do: "Option<#{blood_type_str(inner, ctx)}>"

  defp blood_type_str({:result, ok_t, err_t}, ctx) do
    "Result<#{blood_type_str(ok_t, ctx)}, #{blood_type_str(err_t, ctx)}>"
  end

  defp blood_type_str({:tuple, elems}, ctx) do
    "(#{Enum.map_join(elems, ", ", &blood_type_str(&1, ctx))})"
  end

  defp blood_type_str({:list, elem}, ctx), do: "Vec<#{blood_type_str(elem, ctx)}>"
  defp blood_type_str({:map, k, v}, ctx), do: "Map<#{blood_type_str(k, ctx)}, #{blood_type_str(v, ctx)}>"
  defp blood_type_str({:struct, sname}, ctx), do: Map.fetch!(ctx.structs, sname).blood_type
  defp blood_type_str({:enum, ename}, ctx), do: Map.fetch!(ctx.enums, ename).blood_type

  # ---- Struct, Enum & Send Helper Codegen ----

  defp codec_atoms(structs, enums, specs) do
    keys =
      Enum.flat_map(structs, fn s ->
        fields = Enum.map(s.fields, fn {key, _} -> Atom.to_string(key) end)
        if s.elixir_module, do: ["__struct__", Atom.to_string(s.elixir_module) | fields], else: fields
      end)

    tags = for e <- enums, v <- e.variants, do: v.tag

    reasons =
      for %{returns: {:result, _}, fails: fails} <- specs, kind <- fails do
        {_, reason} = fail_pattern_and_reason(kind)
        reason
      end

    # Reserve the names used directly by shared scalar and result helpers.
    shared = ~w(true false ok error nil blood_trap oom no_message)

    {entries, _} =
      (shared ++ Enum.sort(keys ++ tags ++ reasons))
      |> Enum.uniq()
      |> Enum.map_reduce(MapSet.new(), fn name, used ->
        slug = if name == "__struct__", do: "struct", else: String.downcase(name)
        base = "atom_" <> String.replace(slug, ~r/[^a-z0-9_]/, "_")
        field = unique_atom_field(base, used, 1)
        {{name, field}, MapSet.put(used, field)}
      end)

    Enum.sort(entries)
  end

  defp unique_atom_field(base, used, index) do
    field = if index == 1, do: base, else: "#{base}_#{index}"
    if MapSet.member?(used, field), do: unique_atom_field(base, used, index + 1), else: field
  end

  defp render_struct_codecs([], _ctx), do: ""

  defp render_struct_codecs(struct_specs, ctx) do
    Enum.map_join(struct_specs, "\n\n", fn s ->
      struct_check =
        if s.elixir_module do
          mod_str = Atom.to_string(s.elixir_module)

          """
                  let st_term: u64 = 0u64
                  if ErtsCall.get_map_value(api.read_at(SLOT_enif_get_map_value), env_raw, term, api.read_at(SLOT_#{Map.fetch!(ctx.atoms, "__struct__")}), mut st_term) == 0i32 {
                      return .None
                  }
                  if st_term != api.read_at(SLOT_#{Map.fetch!(ctx.atoms, mod_str)}) {
                      return .None
                  }
          """
          |> String.trim_trailing()
        else
          ""
        end

      field_decodes =
        Enum.map_join(s.fields, "\n", fn {fname, ftype} ->
          fstr = Atom.to_string(fname)
          dec = render_decode_stmt(ftype, "f_#{fstr}_t", "f_#{fstr}", "        ", "return .None", ctx)

          """
                  let f_#{fstr}_t: u64 = 0u64
                  if ErtsCall.get_map_value(api.read_at(SLOT_enif_get_map_value), env_raw, term, api.read_at(SLOT_#{Map.fetch!(ctx.atoms, fstr)}), mut f_#{fstr}_t) == 0i32 {
                      return .None
                  }
          #{dec}
          """
          |> String.trim_trailing()
        end)

      field_inits =
        Enum.map_join(s.fields, ", ", fn {fname, _ftype} ->
          fstr = Atom.to_string(fname)
          "#{fstr}: move f_#{fstr}"
        end)

      field_encodes =
        Enum.map_join(s.fields, "\n", fn {name, type} ->
          render_encode_stmt(type, "val.#{name}", "enc_#{name}", "        ", "return .None", ctx)
        end)

      entries = for {name, _} <- s.fields, do: {Atom.to_string(name), "enc_#{name}"}

      entries =
        if s.elixir_module do
          [{"__struct__", "api.read_at(SLOT_#{Map.fetch!(ctx.atoms, Atom.to_string(s.elixir_module))})"} | entries]
        else
          entries
        end

      total_entries = length(entries)
      keys = Enum.map_join(entries, ", ", fn {name, _} -> "api.read_at(SLOT_#{Map.fetch!(ctx.atoms, name)})" end)
      values = Enum.map_join(entries, ", ", fn {_, value} -> value end)

      """
      priv fn decode_struct_#{s.name_str}(api: std.ffi.Ptr<u64>, env_raw: u64, term: u64) -> Option<#{s.blood_type}>
          needs { std.Unsafe, LibcAlloc, ErtsCall }
      {
          if ErtsCall.is_map(api.read_at(SLOT_enif_is_map), env_raw, term) == 0i32 { return .None }
      #{struct_check}
      #{field_decodes}
          .Some(#{s.blood_type} { #{field_inits} })
      }

      priv fn encode_struct_#{s.name_str}(api: std.ffi.Ptr<u64>, env_raw: u64, val: #{s.blood_type}) -> Option<u64>
          needs { std.Unsafe, LibcAlloc, ErtsCall }
      {
      #{field_encodes}
          let ks: [u64; #{total_entries}] = [#{keys}]
          let vs: [u64; #{total_entries}] = [#{values}]
          let out_map: u64 = 0u64
          let ok = ErtsCall.make_map_from_slice(
              api.read_at(SLOT_enif_make_map_from_arrays),
              env_raw,
              ks,
              vs,
              std.ffi.CSize.from_u64(#{total_entries}u64),
              mut out_map,
          )
          if ok == 0i32 { return .None }
          .Some(out_map)
      }
      """
      |> String.trim_trailing()
    end)
  end

  defp render_enum_codecs([], _ctx), do: ""

  defp render_enum_codecs(enum_specs, ctx) do
    Enum.map_join(enum_specs, "\n\n", fn e ->
      unit_variants = Enum.filter(e.variants, &(&1.payloads == []))
      payload_variants = Enum.filter(e.variants, &(&1.payloads != []))

      unit_decode_block =
        Enum.map_join(unit_variants, "\n", fn v ->
          ~s|        if term == api.read_at(SLOT_#{Map.fetch!(ctx.atoms, v.tag)}) { return .Some(#{e.blood_type}.#{v.blood_variant}) }|
        end)

      payload_decode_block =
        if payload_variants == [] do
          ""
        else
          arms =
            Enum.map_join(payload_variants, "\n", fn v ->
              n = length(v.payloads)

              decs =
                v.payloads
                |> Enum.with_index(1)
                |> Enum.map_join("\n", fn {pt, idx} ->
                  render_decode_stmt(pt, "t_arr.read_at(#{idx}u64)", "p_#{v.tag}_#{idx}", "                ", "return .None", ctx)
                end)

              ctor_args = Enum.map_join(1..n, ", ", &"move p_#{v.tag}_#{&1}")

              """
                          if tag_term == api.read_at(SLOT_#{Map.fetch!(ctx.atoms, v.tag)}) && t_arity == #{n + 1}i32 {
              #{decs}
                              return .Some(#{e.blood_type}.#{v.blood_variant}(#{ctor_args}))
                          }
              """
              |> String.trim_trailing()
            end)

          """
                  let t_arity: i32 = 0i32
                  let t_arr_raw: u64 = 0u64
                  if ErtsCall.get_tuple(api.read_at(SLOT_enif_get_tuple), env_raw, term, mut t_arity, mut t_arr_raw) != 0i32 && t_arity >= 2i32 && t_arr_raw != 0u64 {
                      let t_arr = std.ffi.Ptr.from_raw<u64>(t_arr_raw)
                      let tag_term = t_arr.read_at(0u64)
          #{arms}
                  }
          """
          |> String.trim_trailing()
        end

      encode_arms =
        Enum.map_join(e.variants, "\n", fn v ->
          case v.payloads do
            [] ->
              ~s|            .#{v.blood_variant} => .Some(api.read_at(SLOT_#{Map.fetch!(ctx.atoms, v.tag)}))|

            payloads ->
              n = length(payloads)
              bind_vars = Enum.map_join(1..n, ", ", &"ev_#{&1}")
              values = Enum.map_join(1..n, ", ", &"et_#{&1}")

              encs =
                payloads
                |> Enum.with_index(1)
                |> Enum.map_join("\n", fn {pt, idx} ->
                  render_encode_stmt(pt, "ev_#{idx}", "et_#{idx}", "                ", "return .None", ctx)
                end)

              """
                          .#{v.blood_variant}(#{bind_vars}) => {
              #{encs}
                              let t_arr: [u64; #{n + 1}] = [api.read_at(SLOT_#{Map.fetch!(ctx.atoms, v.tag)}), #{values}]
                              let out_t = ErtsCall.make_tuple_from_slice(api.read_at(SLOT_enif_make_tuple_from_array), env_raw, t_arr, #{n + 1}u32)
                              .Some(out_t)
                          }
              """
              |> String.trim_trailing()
          end
        end)

      """
      priv fn decode_enum_#{e.name_str}(api: std.ffi.Ptr<u64>, env_raw: u64, term: u64) -> Option<#{e.blood_type}>
          needs { std.Unsafe, LibcAlloc, ErtsCall }
      {
      #{unit_decode_block}
      #{payload_decode_block}
          .None
      }

      priv fn encode_enum_#{e.name_str}(api: std.ffi.Ptr<u64>, env_raw: u64, val: #{e.blood_type}) -> Option<u64>
          needs { std.Unsafe, LibcAlloc, ErtsCall }
      {
          match val {
      #{encode_arms}
          }
      }
      """
      |> String.trim_trailing()
    end)
  end

  defp render_send_helpers(specs, ctx) do
    specs
    |> Enum.filter(&(Map.get(&1, :kind) == :typed and Map.get(&1, :send) != nil))
    |> Enum.map_join("\n\n", fn spec ->
      msg_ty = blood_type_str(spec.send, ctx)
      fail_stmt = "ErtsCall.free_env(api.read_at(SLOT_enif_free_env), env_raw); return false"
      enc = render_encode_stmt(spec.send, "msg", "msg_term", "        ", fail_stmt, ctx)

      """
      priv fn hema_send_#{spec.name_str}_#{spec.arity}(
          api: std.ffi.Ptr<u64>,
          caller_env: u64,
          target_pid: u64,
          msg: #{msg_ty},
      ) -> bool needs { std.Unsafe, LibcAlloc, ErtsCall } {
          let env_raw = ErtsCall.alloc_env(api.read_at(SLOT_enif_alloc_env))
          if env_raw == 0u64 { return false }
      #{enc}
          let pid_box = ErlNifPid { pid: target_pid }
          let sent = ErtsCall.send(api.read_at(SLOT_enif_send), caller_env, mut pid_box, env_raw, msg_term)
          ErtsCall.free_env(api.read_at(SLOT_enif_free_env), env_raw)
          sent != 0i32
      }
      """
      |> String.trim_trailing()
    end)
  end

  # ---- Resource Codegen ----

  defp render_resource_boxes([]), do: ""

  defp render_resource_boxes(res_specs) do
    Enum.map_join(res_specs, "\n\n", fn r ->
      payload_field = if r.owned, do: "handle: u64", else: "data: #{r.blood_type}"
      mtx_field = if r.immutable, do: "", else: "    mtx: u64\n"

      """
      @derive(Copy)
      @repr(C)
      priv struct #{r.box_type} {
      #{mtx_field}    #{payload_field}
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

      if r.dtor != nil or r.owned do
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
      has_inner? = r.dtor != nil or r.owned

      inner_fn =
        cond do
          r.owned ->
            dtor_body =
              case {r.dtor, Map.get(r, :host_layers, [])} do
                {nil, _} ->
                  "        let _ = val"

                {dtor_fn, []} ->
                  "        #{dtor_fn}(val)"

                {dtor_fn, layers} ->
                  "        provide { #{Enum.join(layers, ", ")} } { #{dtor_fn}(val) }"
              end

            """
            @c_fn("#{r.dtor_inner_c_sym}")
            priv fn #{r.dtor_inner_c_sym}(box_raw: u64) {
                provide { std.Unsafe } {
                    if box_raw == 0u64 { return () }
                    let bx = std.ffi.Ptr.from_raw<#{r.box_type}>(box_raw).read()
                    if bx.handle == 0u64 { return () }
                    let .Some(val) = std.hot.try_box_into_inner<#{r.blood_type}>(bx.handle) else { return () }
            #{dtor_body}
                }
            }
            """
            |> String.trim_trailing()

          r.dtor != nil ->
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

          true ->
            ""
        end

      call_dtor =
        if has_inner? do
          """
                      let dtor_fp = NifSymbols.#{r.dtor_inner_sym_fn}().raw()
                      ErtsCall.run_dtor_inner(dtor_fp, obj_ptr.raw())
          """
          |> String.trim_trailing()
        else
          ""
        end

      mtx_destroy =
        if r.immutable do
          ""
        else
          """
                      let bx = std.ffi.Ptr.from_raw<#{r.box_type}>(obj_ptr.raw()).read()
                      if bx.mtx != 0u64 {
                          let destroy_fp = LibcAlloc.dlsym(rtld_default(), c"enif_mutex_destroy")
                          if destroy_fp != 0u64 {
                              ErtsCall.mutex_destroy(destroy_fp, bx.mtx)
                          }
                      }
          """
          |> String.trim_trailing()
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
      #{call_dtor}
      #{mtx_destroy}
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
      if r.dtor != nil or r.owned, do: base ++ ["        #{r.dtor_inner_c_sym}(0u64)"], else: base
    end)
    |> Enum.join("\n")
  end

  # ---- NIF Symbol & Function Codegen ----

  defp render_symbol_decls(specs) do
    specs
    |> Enum.flat_map(fn
      %{kind: k, c_sym: c_sym, sym_fn: sym_fn} when k in [:identity, :thread_type] ->
        [~s|    @c_symbol("#{c_sym}") fn #{sym_fn}() -> std.ffi.CFn<u64>;|]

      %{kind: :typed, c_sym: c_sym, sym_fn: sym_fn, inner_c_sym: inner_c_sym, inner_sym_fn: inner_sym_fn} = spec ->
        if direct_trap_free?(spec) do
          [~s|    @c_symbol("#{c_sym}") fn #{sym_fn}() -> std.ffi.CFn<u64>;|]
        else
          [
            ~s|    @c_symbol("#{c_sym}") fn #{sym_fn}() -> std.ffi.CFn<u64>;|,
            ~s|    @c_symbol("#{inner_c_sym}") fn #{inner_sym_fn}() -> std.ffi.CFn<u64>;|
          ]
        end
    end)
    |> Enum.join("\n")
  end

  defp render_nif_functions(specs, res_specs, type_ctx) do
    res_map = Map.new(res_specs, &{&1.name, &1})
    Enum.map_join(specs, "\n\n", &render_nif_function(&1, res_map, type_ctx))
  end

  defp render_nif_function(%{kind: :identity, c_sym: c_sym}, _res_map, _type_ctx) do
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

  defp render_nif_function(%{kind: :thread_type, c_sym: c_sym}, _res_map, _type_ctx) do
    render_api_wrappers(c_sym, :thread_type)
  end

  defp render_nif_function(
         %{
           kind: :typed,
           name_str: name_str,
           arity: arity,
           blood: blood_fn,
           args: arg_types,
           returns: ret_type,
           fails: fails,
           timeslice: timeslice,
           trap_free: trap_free,
           send: send_type,
           host_layers: host_layers,
           c_sym: c_sym,
           inner_c_sym: inner_c_sym,
           inner_sym_fn: inner_sym_fn
         },
         res_map,
         type_ctx
       ) do
    argv_bind =
      if arity == 0 do
        ""
      else
        """
                    if argv_raw == 0u64 { return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw) }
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

            code =
              cond do
                r.owned and r.immutable ->
                  """
                              let #{var}_obj: u64 = 0u64
                              if ErtsCall.get_resource(api.read_at(SLOT_enif_get_resource), env_raw, argv_ptr.read_at(#{idx}u64), api.read_at(SLOT_#{r.api_field}), mut #{var}_obj) == 0i32 || #{var}_obj == 0u64 {
                                  return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                              }
                              let #{var}_handle = std.ffi.Ptr.from_raw<#{r.box_type}>(#{var}_obj).read().handle
                              let #{var}_opt: Option<#{r.blood_type}> = {
                                  let found: Option<#{r.blood_type}> = .None
                                  let done: bool = false
                                  while !done {
                                      match std.hot.try_box_claim<#{r.blood_type}>(#{var}_handle) {
                                          .Claimed { value } => {
                                              found = .Some(move value)
                                              done = true
                                          }
                                          .Busy => {}
                                          .Invalid => {
                                              done = true
                                          }
                                      }
                                  }
                                  move found
                              }
                              let .Some(#{var}) = move #{var}_opt else {
                                  return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                              }
                              defer { let _ = std.hot.try_box_put<#{r.blood_type}>(#{var}_handle, move #{var}) }
                  """

                r.owned ->
                  """
                              let #{var}_obj: u64 = 0u64
                              if ErtsCall.get_resource(api.read_at(SLOT_enif_get_resource), env_raw, argv_ptr.read_at(#{idx}u64), api.read_at(SLOT_#{r.api_field}), mut #{var}_obj) == 0i32 || #{var}_obj == 0u64 {
                                  return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                              }
                              let #{var}_box_ptr = std.ffi.MutPtr.from_raw<#{r.box_type}>(#{var}_obj)
                              let #{var}_mtx = #{var}_box_ptr.read().mtx
                              if #{var}_mtx != 0u64 { ErtsCall.mutex_lock(api.read_at(SLOT_enif_mutex_lock), #{var}_mtx) }
                              defer { if #{var}_mtx != 0u64 { ErtsCall.mutex_unlock(api.read_at(SLOT_enif_mutex_unlock), #{var}_mtx) } }
                              let #{var}_handle = #{var}_box_ptr.read().handle
                              let .Some(#{var}) = std.hot.try_box_take<#{r.blood_type}>(#{var}_handle) else {
                                  return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                              }
                              defer { let _ = std.hot.try_box_put<#{r.blood_type}>(#{var}_handle, move #{var}) }
                  """

                r.immutable ->
                  """
                              let #{var}_obj: u64 = 0u64
                              if ErtsCall.get_resource(api.read_at(SLOT_enif_get_resource), env_raw, argv_ptr.read_at(#{idx}u64), api.read_at(SLOT_#{r.api_field}), mut #{var}_obj) == 0i32 || #{var}_obj == 0u64 {
                                  return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                              }
                              let #{var} = std.ffi.Ptr.from_raw<#{r.box_type}>(#{var}_obj).read().data
                  """

                true ->
                  """
                              let #{var}_obj: u64 = 0u64
                              if ErtsCall.get_resource(api.read_at(SLOT_enif_get_resource), env_raw, argv_ptr.read_at(#{idx}u64), api.read_at(SLOT_#{r.api_field}), mut #{var}_obj) == 0i32 || #{var}_obj == 0u64 {
                                  return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                              }
                              let #{var}_box_ptr = std.ffi.MutPtr.from_raw<#{r.box_type}>(#{var}_obj)
                              let #{var}_mtx = #{var}_box_ptr.read().mtx
                              if #{var}_mtx != 0u64 { ErtsCall.mutex_lock(api.read_at(SLOT_enif_mutex_lock), #{var}_mtx) }
                              defer { if #{var}_mtx != 0u64 { ErtsCall.mutex_unlock(api.read_at(SLOT_enif_mutex_unlock), #{var}_mtx) } }
                              let #{var} = #{var}_box_ptr.read().data
                  """
              end

            {stmts ++ [String.trim_trailing(code)], cargs ++ [var], writebacks, unlocks}

          {:resource_mut, rname} ->
            r = Map.fetch!(res_map, rname)

            if r.owned do
              code = """
                          let #{var}_obj: u64 = 0u64
                          if ErtsCall.get_resource(api.read_at(SLOT_enif_get_resource), env_raw, argv_ptr.read_at(#{idx}u64), api.read_at(SLOT_#{r.api_field}), mut #{var}_obj) == 0i32 || #{var}_obj == 0u64 {
                              return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                          }
                          let #{var}_box_ptr = std.ffi.MutPtr.from_raw<#{r.box_type}>(#{var}_obj)
                          let #{var}_mtx = #{var}_box_ptr.read().mtx
                          if #{var}_mtx != 0u64 { ErtsCall.mutex_lock(api.read_at(SLOT_enif_mutex_lock), #{var}_mtx) }
                          defer { if #{var}_mtx != 0u64 { ErtsCall.mutex_unlock(api.read_at(SLOT_enif_mutex_unlock), #{var}_mtx) } }
                          let #{var}_handle = #{var}_box_ptr.read().handle
                          let .Some(#{var}) = std.hot.try_box_take<#{r.blood_type}>(#{var}_handle) else {
                              return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                          }
                          defer { let _ = std.hot.try_box_put<#{r.blood_type}>(#{var}_handle, move #{var}) }
              """

              {stmts ++ [String.trim_trailing(code)], cargs ++ ["mut #{var}"], writebacks, unlocks}
            else
              code = """
                          let #{var}_obj: u64 = 0u64
                          if ErtsCall.get_resource(api.read_at(SLOT_enif_get_resource), env_raw, argv_ptr.read_at(#{idx}u64), api.read_at(SLOT_#{r.api_field}), mut #{var}_obj) == 0i32 || #{var}_obj == 0u64 {
                              return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                          }
                          let #{var}_box_ptr = std.ffi.MutPtr.from_raw<#{r.box_type}>(#{var}_obj)
                          let #{var}_mtx = #{var}_box_ptr.read().mtx
                          if #{var}_mtx != 0u64 { ErtsCall.mutex_lock(api.read_at(SLOT_enif_mutex_lock), #{var}_mtx) }
                          defer { if #{var}_mtx != 0u64 { ErtsCall.mutex_unlock(api.read_at(SLOT_enif_mutex_unlock), #{var}_mtx) } }
                          let #{var}_box = #{var}_box_ptr.read()
                          let #{var} = #{var}_box.data
              """

              wb =
                "            #{var}_box_ptr.write(#{r.box_type} { mtx: #{var}_mtx, data: #{var} })"

              {stmts ++ [String.trim_trailing(code)], cargs ++ ["mut #{var}"], writebacks ++ [wb], unlocks}
            end

          other when other in [:binary_slice, :iolist_slice] ->
            {stmts, cargs ++ [var], writebacks, unlocks}

          other ->
            code =
              render_decode_stmt(
                other,
                "argv_ptr.read_at(#{idx}u64)",
                var,
                "            ",
                "return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)",
                type_ctx
              )

            {stmts ++ [code], cargs ++ [var], writebacks, unlocks}
        end
      end)

    out_idx = binary_out_arg_idx(ret_type)

    call_arg_exprs =
      if out_idx != nil do
        call_arg_exprs ++ ["mut hema_out_buf"]
      else
        call_arg_exprs
      end

    call_arg_exprs =
      if timeslice do
        call_arg_exprs ++
          ["{ pct: i32 => ErtsCall.consume_timeslice(api.read_at(SLOT_enif_consume_timeslice), env_raw, pct) != 0i32 }"]
      else
        call_arg_exprs
      end

    call_arg_exprs =
      if send_type != nil do
        msg_ty = blood_type_str(send_type, type_ctx)

        call_arg_exprs ++
          ["{ target_pid: u64, hema_msg: #{msg_ty} => hema_send_#{name_str}_#{arity}(api, env_raw, target_pid, hema_msg) }"]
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
                  "return make_error_atom_tuple(api, env_raw, api.read_at(SLOT_#{Map.fetch!(type_ctx.atoms, reason)}))"
                else
                  "return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)"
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

    encode_block = render_return_encode(ret_type, "hema_ret", res_map, type_ctx)
    wb_block = if post_writebacks == [], do: "", else: Enum.join(post_writebacks, "\n") <> "\n"
    _ = unlock_defers

    slice_args = slice_arg_entries(arg_types)

    if trap_free and slice_args == [] and out_idx == nil do
      direct_argv_bind =
        if arity == 0 do
          ""
        else
          """
                      let .Some(argv_ptr) = argv else { return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw) }
          """
        end

      direct_body =
        """
                    if argc != #{arity}i32 { return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw) }
        #{direct_argv_bind}#{Enum.join(decode_stmts, "\n")}
        #{call_block}
        #{wb_block}#{encode_block}
        """
        |> String.trim_trailing()

      render_api_wrappers(c_sym, {:direct_trap_free, direct_body})
    else
      inner_params = render_inner_params(slice_args, out_idx != nil)
      small_slice_fast? = trap_free and length(slice_args) == 1 and out_idx == nil

      wrapper_spec = %{
        arity: arity,
        slice_args: slice_args,
        binary_out_idx: out_idx,
        inner_sym_fn: inner_sym_fn,
        trap_free: trap_free,
        small_slice_body:
          if small_slice_fast? do
            {s_idx, _} = hd(slice_args)
            body_fn = "#{c_sym}_slice_body"

            {s_idx, body_fn,
             """
             @inline
             priv fn #{body_fn}(env_raw: u64, api: std.ffi.Ptr<u64>, argv_ptr: std.ffi.Ptr<u64>, arg_#{s_idx}: [u8]) -> u64
                 needs { std.Unsafe, LibcAlloc, ErtsCall }
             {
             #{Enum.join(decode_stmts, "\n")}
             #{call_block}
             #{wb_block}#{encode_block}
             }
             """
             |> String.trim_trailing()}
          else
            nil
          end
      }

      {helper_block, inner_body} =
        case wrapper_spec.small_slice_body do
          {s_idx, body_fn, helper_code} ->
            {helper_code <> "\n\n",
             """
                             let api = std.ffi.Ptr.from_raw<u64>(api_raw)
                             if argc != #{arity}i32 { return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw) }
                             if argv_raw == 0u64 { return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw) }
                             let argv_ptr = std.ffi.Ptr.from_raw<u64>(argv_raw)
                             #{body_fn}(env_raw, api, argv_ptr, arg_#{s_idx})
             """
             |> String.trim_trailing()}

          nil ->
            {"",
             """
                             let api = std.ffi.Ptr.from_raw<u64>(api_raw)
                             if argc != #{arity}i32 { return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw) }
             #{argv_bind}#{Enum.join(decode_stmts, "\n")}
             #{call_block}
             #{wb_block}#{encode_block}
             """
             |> String.trim_trailing()}
        end

      """
      #{helper_block}@c_fn("#{inner_c_sym}")
      priv fn #{inner_c_sym}(#{inner_params}) -> u64 {
          provide { std.Unsafe } {
              provide { LibcAlloc, ErtsCall } {
      #{inner_body}
              }
          }
      }

      #{render_api_wrappers(c_sym, wrapper_spec)}
      """
      |> String.trim_trailing()
    end
  end

  defp direct_trap_free?(%{kind: :typed, trap_free: true, args: args, returns: ret}) do
    slice_arg_entries(args) == [] and binary_out_arg_idx(ret) == nil
  end

  defp direct_trap_free?(_), do: false

  defp render_api_wrappers(c_sym, inner) do
    Enum.map_join([{"", "load_api_raw"}, {"_dynamic", "load_api_dynamic"}], "\n\n", fn {suffix, lookup} ->
      render_api_wrapper(c_sym <> suffix, inner, lookup)
    end)
  end

  defp render_api_wrapper(c_sym, :thread_type, lookup) do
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
                let api_raw = #{lookup}(env_raw)
                if api_raw == 0u64 { return badarg_dynamic(env_raw) }
                let api = std.ffi.Ptr.from_raw<u64>(api_raw)
                let thr = ErtsCall.thread_type(api.read_at(SLOT_enif_thread_type))
                ErtsCall.make_int(api.read_at(SLOT_enif_make_int), env_raw, thr)
            }
        }
    }
    """
    |> String.trim_trailing()
  end

  defp render_api_wrapper(c_sym, {:direct_trap_free, direct_body}, lookup) do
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
                let env_raw = env_ptr.raw()
                let api_raw = #{lookup}(env_raw)
                if api_raw == 0u64 { return badarg_dynamic(env_raw) }
                let api = std.ffi.Ptr.from_raw<u64>(api_raw)
    #{direct_body}
            }
        }
    }
    """
    |> String.trim_trailing()
  end

  defp render_api_wrapper(
         c_sym,
         %{slice_args: [], binary_out_idx: nil, inner_sym_fn: inner_sym_fn},
         lookup
       ) do
    """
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
                let api_raw = #{lookup}(env_raw)
                if api_raw == 0u64 { return badarg_dynamic(env_raw) }
                let argv_raw: u64 = match argv {
                    .Some(p) => p.raw()
                    .None => 0u64
                }
                let inner_fp = NifSymbols.#{inner_sym_fn}().raw()
                let out_term = ErtsCall.run_nif_inner(inner_fp, env_raw, argc, argv_raw, api_raw)
                if BloodRtHooks.cdylib_last_trap() != 0i32 {
                    let api = std.ffi.Ptr.from_raw<u64>(api_raw)
                    return raise_blood_trap(api, env_raw, BloodRtHooks.last_trap_code())
                }
                out_term
            }
        }
    }
    """
    |> String.trim_trailing()
  end

  defp render_api_wrapper(
         c_sym,
         %{
           arity: arity,
           slice_args: slice_args,
           binary_out_idx: out_idx,
           inner_sym_fn: inner_sym_fn,
           trap_free: trap_free,
           small_slice_body: small_slice_body
         },
         lookup
       ) do
    inspect_stmts =
      Enum.map_join(slice_args, "\n", fn {idx, kind} ->
        {call_fn, slot} =
          case kind do
            :binary_slice -> {"inspect_binary", "SLOT_enif_inspect_binary"}
            :iolist_slice -> {"inspect_iolist_as_binary", "SLOT_enif_inspect_iolist_as_binary"}
          end

        """
                    let arg_#{idx}_bin = ErlNifBinary {
                        size: std.ffi.CSize.from_u64(0u64),
                        data_raw: 0u64,
                        ref_bin: 0u64,
                        spare0: 0u64,
                        spare1: 0u64,
                    }
                    if ErtsCall.#{call_fn}(api.read_at(#{slot}), env_raw, argv_ptr.read_at(#{idx}u64), mut arg_#{idx}_bin) == 0i32 {
                        return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                    }
                    let arg_#{idx}_n = arg_#{idx}_bin.size.to_u64()
                    if arg_#{idx}_n > 0u64 && arg_#{idx}_bin.data_raw == 0u64 {
                        return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                    }
                    let arg_#{idx}_ptr = if arg_#{idx}_n == 0u64 { 0u64 } else { arg_#{idx}_bin.data_raw }
        """
        |> String.trim_trailing()
      end)

    out_stmts =
      if out_idx != nil do
        already_inspected? = Enum.any?(slice_args, fn {idx, _} -> idx == out_idx end)

        size_setup =
          if already_inspected? do
            "            let hema_out_size = arg_#{out_idx}_bin.size"
          else
            """
                        let hema_out_src_bin = ErlNifBinary {
                            size: std.ffi.CSize.from_u64(0u64),
                            data_raw: 0u64,
                            ref_bin: 0u64,
                            spare0: 0u64,
                            spare1: 0u64,
                        }
                        if ErtsCall.inspect_binary(api.read_at(SLOT_enif_inspect_binary), env_raw, argv_ptr.read_at(#{out_idx}u64), mut hema_out_src_bin) == 0i32 {
                            return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                        }
                        let hema_out_size = hema_out_src_bin.size
            """
            |> String.trim_trailing()
          end

        """
        #{size_setup}
                    let hema_out_term: u64 = 0u64
                    let hema_out_raw = ErtsCall.make_new_binary(
                        api.read_at(SLOT_enif_make_new_binary),
                        env_raw,
                        hema_out_size,
                        mut hema_out_term,
                    )
                    if hema_out_size.to_u64() > 0u64 && hema_out_raw == 0u64 {
                        return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                    }
                    let hema_out_ptr = if hema_out_size.to_u64() == 0u64 { 0u64 } else { hema_out_raw }
        """
        |> String.trim_trailing()
      else
        ""
      end

    call_fn = inner_call_name(length(slice_args), out_idx != nil)

    extra_args =
      (if out_idx != nil, do: ["hema_out_term"], else: []) ++
        Enum.flat_map(slice_args, fn {idx, _} -> ["arg_#{idx}_ptr", "arg_#{idx}_bin.size"] end) ++
        if(out_idx != nil, do: ["hema_out_ptr", "hema_out_size"], else: [])

    trap_check =
      if trap_free do
        ""
      else
        """
                    if BloodRtHooks.cdylib_last_trap() != 0i32 {
                        return raise_blood_trap(api, env_raw, BloodRtHooks.last_trap_code())
                    }
        """
        |> String.trim_trailing()
      end

    provides =
      if trap_free, do: "LibcAlloc, ErtsCall, NifSymbols", else: "LibcAlloc, BloodRtHooks, ErtsCall, NifSymbols"

    small_slice_block =
      case small_slice_body do
        {s_idx, body_fn, _} ->
          """
                      if arg_#{s_idx}_n <= 64u64 {
                          let arg_#{s_idx}_stack: [u8; 64] = [0u8; 64]
                          if arg_#{s_idx}_n > 0u64 {
                              let arg_#{s_idx}_src = std.ffi.Ptr.from_raw<u8>(arg_#{s_idx}_bin.data_raw)
                              let arg_#{s_idx}_i: u64 = 0u64
                              while arg_#{s_idx}_i < arg_#{s_idx}_n {
                                  arg_#{s_idx}_stack[arg_#{s_idx}_i] = arg_#{s_idx}_src.read_at(arg_#{s_idx}_i)
                                  arg_#{s_idx}_i = arg_#{s_idx}_i + 1u64
                              }
                          }
                          return #{body_fn}(env_raw, api, argv_ptr, arg_#{s_idx}_stack[0u64..arg_#{s_idx}_n])
                      }
          """
          |> String.trim_trailing()

        nil ->
          ""
      end

    """
    @c_fn("#{c_sym}")
    priv fn #{c_sym}(
        env: Option<std.ffi.Ptr<u8>>,
        argc: i32,
        argv: Option<std.ffi.Ptr<u64>>,
    ) -> u64 {
        provide { std.Unsafe } {
            provide { #{provides} } {
                let .Some(env_ptr) = env else { return 0u64 }
                let env_raw = env_ptr.raw()
                let api_raw = #{lookup}(env_raw)
                if api_raw == 0u64 { return badarg_dynamic(env_raw) }
                let api = std.ffi.Ptr.from_raw<u64>(api_raw)
                if argc != #{arity}i32 { return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw) }
                let .Some(argv_ptr) = argv else { return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw) }
                let argv_raw = argv_ptr.raw()
    #{inspect_stmts}
    #{small_slice_block}
    #{out_stmts}
                let inner_fp = NifSymbols.#{inner_sym_fn}().raw()
                let out_term = ErtsCall.#{call_fn}(inner_fp, env_raw, argc, argv_raw, api_raw, #{Enum.join(extra_args, ", ")})
    #{trap_check}
                out_term
            }
        }
    }
    """
    |> String.trim_trailing()
  end

  defp slice_arg_entries(arg_types) do
    arg_types
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {kind, idx} when kind in [:binary_slice, :iolist_slice] -> [{idx, kind}]
      _ -> []
    end)
  end

  defp binary_out_arg_idx({:binary_out, idx}), do: idx
  defp binary_out_arg_idx({:result, {:binary_out, idx}}), do: idx
  defp binary_out_arg_idx(_), do: nil

  defp inner_call_name(0, false), do: "run_nif_inner"
  defp inner_call_name(s, false), do: "run_nif_inner_s#{s}"
  defp inner_call_name(s, true), do: "run_nif_inner_s#{s}_out"

  defp render_inner_params(slice_args, has_out?) do
    base = ["env_raw: u64", "argc: i32", "argv_raw: u64", "api_raw: u64"]
    out_term = if has_out?, do: ["hema_out_term: u64"], else: []
    slices = Enum.map(slice_args, fn {idx, _} -> "arg_#{idx}: [u8]" end)
    out_buf = if has_out?, do: ["mut hema_out_buf: [u8]"], else: []
    Enum.join(base ++ out_term ++ slices ++ out_buf, ", ")
  end

  defp render_inner_call_decls(specs) do
    specs
    |> Enum.filter(&(&1.kind == :typed))
    |> Enum.map(fn s -> {length(slice_arg_entries(s.args)), binary_out_arg_idx(s.returns) != nil} end)
    |> Enum.reject(&(&1 == {0, false}))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map_join("\n", fn {s_count, has_out?} ->
      name = inner_call_name(s_count, has_out?)
      base = ["fp: u64", "env_raw: u64", "argc: i32", "argv_raw: u64", "api_raw: u64"]
      out_term = if has_out?, do: ["out_term: u64"], else: []

      slice_params =
        if s_count > 0 do
          Enum.flat_map(0..(s_count - 1), fn i -> ["p#{i}: u64", "n#{i}: std.ffi.CSize"] end)
        else
          []
        end

      out_buf = if has_out?, do: ["out_p: u64", "out_n: std.ffi.CSize"], else: []
      "    @indirect fn #{name}(#{Enum.join(base ++ out_term ++ slice_params ++ out_buf, ", ")}) -> u64;"
    end)
  end

  defp fail_pattern_and_reason(:overflow), do: {"std.Overflow", "overflow"}
  defp fail_pattern_and_reason(:not_found), do: {"std.NotFound", "not_found"}
  defp fail_pattern_and_reason(:io), do: {"std.sys.IoError { .. }", "io_error"}
  defp fail_pattern_and_reason(:malformed), do: {"std.Malformed { .. }", "malformed"}

  # ---- Recursive Decode Codegen ----

  defp render_decode_stmt(:term, term_expr, var, indent, _fail_stmt, _ctx) do
    "#{indent}let #{var}: u64 = #{term_expr}"
  end

  defp render_decode_stmt(scalar, term_expr, var, indent, fail_stmt, _ctx)
       when scalar in [:i8, :i16, :i32, :i64, :u8, :u16, :u32, :u64, :f64, :bool, :atom, :binary, :iolist, :string, :pid] do
    "#{indent}let .Some(#{var}) = decode_#{scalar}(api, env_raw, #{term_expr}) else { #{fail_stmt} }"
  end

  defp render_decode_stmt({:struct, sname}, term_expr, var, indent, fail_stmt, ctx) do
    s = Map.fetch!(ctx.structs, sname)
    "#{indent}let .Some(#{var}) = decode_struct_#{s.name_str}(api, env_raw, #{term_expr}) else { #{fail_stmt} }"
  end

  defp render_decode_stmt({:enum, ename}, term_expr, var, indent, fail_stmt, ctx) do
    e = Map.fetch!(ctx.enums, ename)
    "#{indent}let .Some(#{var}) = decode_enum_#{e.name_str}(api, env_raw, #{term_expr}) else { #{fail_stmt} }"
  end

  defp render_decode_stmt({:option, inner}, term_expr, var, indent, fail_stmt, ctx) do
    inner_ty = blood_type_str(inner, ctx)
    inner_decode = render_decode_stmt(inner, "#{var}_raw", "#{var}_val", indent <> "    ", fail_stmt, ctx)

    """
    #{indent}let #{var}_raw: u64 = #{term_expr}
    #{indent}let #{var}: Option<#{inner_ty}> = if #{var}_raw == api.read_at(SLOT_atom_nil) {
    #{indent}    .None
    #{indent}} else {
    #{inner_decode}
    #{indent}    .Some(move #{var}_val)
    #{indent}}
    """
    |> String.trim_trailing()
  end

  defp render_decode_stmt({:tuple, elems}, term_expr, var, indent, fail_stmt, ctx) do
    n = length(elems)

    elem_decodes =
      elems
      |> Enum.with_index()
      |> Enum.map_join("\n", fn {et, i} ->
        render_decode_stmt(et, "#{var}_arr.read_at(#{i}u64)", "#{var}_e#{i}", indent, fail_stmt, ctx)
      end)

    elem_vars = Enum.map_join(0..(n - 1), ", ", &"move #{var}_e#{&1}")

    """
    #{indent}let #{var}_arity: i32 = 0i32
    #{indent}let #{var}_arr_raw: u64 = 0u64
    #{indent}if ErtsCall.get_tuple(api.read_at(SLOT_enif_get_tuple), env_raw, #{term_expr}, mut #{var}_arity, mut #{var}_arr_raw) == 0i32 || #{var}_arity != #{n}i32 || #{var}_arr_raw == 0u64 {
    #{indent}    #{fail_stmt}
    #{indent}}
    #{indent}let #{var}_arr = std.ffi.Ptr.from_raw<u64>(#{var}_arr_raw)
    #{elem_decodes}
    #{indent}let #{var} = (#{elem_vars})
    """
    |> String.trim_trailing()
  end

  defp render_decode_stmt({:list, elem_type}, term_expr, var, indent, fail_stmt, ctx) do
    elem_ty = blood_type_str(elem_type, ctx)

    elem_decode =
      render_decode_stmt(elem_type, "#{var}_hd", "#{var}_el", indent <> "    ", fail_stmt, ctx)

    """
    #{indent}let #{var}_len: u32 = 0u32
    #{indent}if ErtsCall.get_list_length(api.read_at(SLOT_enif_get_list_length), env_raw, #{term_expr}, mut #{var}_len) == 0i32 {
    #{indent}    #{fail_stmt}
    #{indent}}
    #{indent}let #{var}: Vec<#{elem_ty}> = Vec.with_capacity(#{var}_len.to_u64())
    #{indent}let #{var}_cur: u64 = #{term_expr}
    #{indent}let #{var}_i: u32 = 0u32
    #{indent}while #{var}_i < #{var}_len {
    #{indent}    let #{var}_hd: u64 = 0u64
    #{indent}    let #{var}_tl: u64 = 0u64
    #{indent}    if ErtsCall.get_list_cell(api.read_at(SLOT_enif_get_list_cell), env_raw, #{var}_cur, mut #{var}_hd, mut #{var}_tl) == 0i32 {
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

  defp render_decode_stmt({:map, k_type, v_type}, term_expr, var, indent, fail_stmt, ctx) do
    k_ty = blood_type_str(k_type, ctx)
    v_ty = blood_type_str(v_type, ctx)
    cleanup_fail = "ErtsCall.map_iter_destroy(api.read_at(SLOT_enif_map_iterator_destroy), env_raw, mut #{var}_iter); #{fail_stmt}"

    k_decode = render_decode_stmt(k_type, "#{var}_kt", "#{var}_k", indent <> "    ", cleanup_fail, ctx)
    v_decode = render_decode_stmt(v_type, "#{var}_vt", "#{var}_v", indent <> "    ", cleanup_fail, ctx)

    """
    #{indent}if ErtsCall.is_map(api.read_at(SLOT_enif_is_map), env_raw, #{term_expr}) == 0i32 {
    #{indent}    #{fail_stmt}
    #{indent}}
    #{indent}let #{var}_sz = std.ffi.CSize.from_u64(0u64)
    #{indent}if ErtsCall.get_map_size(api.read_at(SLOT_enif_get_map_size), env_raw, #{term_expr}, mut #{var}_sz) == 0i32 {
    #{indent}    #{fail_stmt}
    #{indent}}
    #{indent}let #{var}: Map<#{k_ty}, #{v_ty}> = Map.new()
    #{indent}if #{var}_sz.to_u64() > 0u64 {
    #{indent}    let #{var}_iter = ErlNifMapIterator { w0: 0u64, w1: 0u64, w2: 0u64, w3: 0u64, w4: 0u64, w5: 0u64, w6: 0u64 }
    #{indent}    if ErtsCall.map_iter_create(api.read_at(SLOT_enif_map_iterator_create), env_raw, #{term_expr}, mut #{var}_iter, ERL_NIF_MAP_ITERATOR_FIRST) == 0i32 {
    #{indent}        #{fail_stmt}
    #{indent}    }
    #{indent}    let #{var}_kt: u64 = 0u64
    #{indent}    let #{var}_vt: u64 = 0u64
    #{indent}    while ErtsCall.map_iter_get_pair(api.read_at(SLOT_enif_map_iterator_get_pair), env_raw, mut #{var}_iter, mut #{var}_kt, mut #{var}_vt) != 0i32 {
    #{k_decode}
    #{v_decode}
    #{indent}        #{var}.insert(move #{var}_k, move #{var}_v)
    #{indent}        let _ = ErtsCall.map_iter_next(api.read_at(SLOT_enif_map_iterator_next), env_raw, mut #{var}_iter)
    #{indent}    }
    #{indent}    ErtsCall.map_iter_destroy(api.read_at(SLOT_enif_map_iterator_destroy), env_raw, mut #{var}_iter)
    #{indent}}
    """
    |> String.trim_trailing()
  end

  # ---- Recursive Encode Codegen ----

  defp render_resource_alloc_block(r, val_expr, final_expr) do
    cond do
      r.owned and r.immutable ->
        """
                    let .Ok(res_handle) = std.hot.try_box_new_shared<#{r.blood_type}>(move #{val_expr}) else {
                        return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                    }
                    let res_obj = ErtsCall.alloc_resource(
                        api.read_at(SLOT_enif_alloc_resource),
                        api.read_at(SLOT_#{r.api_field}),
                        std.ffi.CSize.from_u64(std.mem.size_of<#{r.box_type}>()),
                    )
                    if res_obj == 0u64 {
                        let _ = std.hot.try_box_drop<#{r.blood_type}>(res_handle)
                        return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                    }
                    std.ffi.MutPtr.from_raw<#{r.box_type}>(res_obj).write(
                        #{r.box_type} { handle: res_handle },
                    )
                    let res_term = ErtsCall.make_resource(api.read_at(SLOT_enif_make_resource), env_raw, res_obj)
                    ErtsCall.release_resource(api.read_at(SLOT_enif_release_resource), res_obj)
                    #{final_expr}
        """
        |> String.trim_trailing()

      r.owned ->
        """
                    let .Ok(res_handle) = std.hot.try_box_new_shared<#{r.blood_type}>(move #{val_expr}) else {
                        return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                    }
                    let res_obj = ErtsCall.alloc_resource(
                        api.read_at(SLOT_enif_alloc_resource),
                        api.read_at(SLOT_#{r.api_field}),
                        std.ffi.CSize.from_u64(std.mem.size_of<#{r.box_type}>()),
                    )
                    if res_obj == 0u64 {
                        let _ = std.hot.try_box_drop<#{r.blood_type}>(res_handle)
                        return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                    }
                    let res_mtx = ErtsCall.mutex_create(api.read_at(SLOT_enif_mutex_create), c"hema_res_#{r.name_str}")
                    if res_mtx == 0u64 {
                        let _ = std.hot.try_box_drop<#{r.blood_type}>(res_handle)
                        ErtsCall.release_resource(api.read_at(SLOT_enif_release_resource), res_obj)
                        return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                    }
                    std.ffi.MutPtr.from_raw<#{r.box_type}>(res_obj).write(
                        #{r.box_type} { mtx: res_mtx, handle: res_handle },
                    )
                    let res_term = ErtsCall.make_resource(api.read_at(SLOT_enif_make_resource), env_raw, res_obj)
                    ErtsCall.release_resource(api.read_at(SLOT_enif_release_resource), res_obj)
                    #{final_expr}
        """
        |> String.trim_trailing()

      r.immutable ->
        """
                    let res_obj = ErtsCall.alloc_resource(
                        api.read_at(SLOT_enif_alloc_resource),
                        api.read_at(SLOT_#{r.api_field}),
                        std.ffi.CSize.from_u64(std.mem.size_of<#{r.box_type}>()),
                    )
                    if res_obj == 0u64 { return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw) }
                    std.ffi.MutPtr.from_raw<#{r.box_type}>(res_obj).write(
                        #{r.box_type} { data: #{val_expr} },
                    )
                    let res_term = ErtsCall.make_resource(api.read_at(SLOT_enif_make_resource), env_raw, res_obj)
                    ErtsCall.release_resource(api.read_at(SLOT_enif_release_resource), res_obj)
                    #{final_expr}
        """
        |> String.trim_trailing()

      true ->
        """
                    let res_obj = ErtsCall.alloc_resource(
                        api.read_at(SLOT_enif_alloc_resource),
                        api.read_at(SLOT_#{r.api_field}),
                        std.ffi.CSize.from_u64(std.mem.size_of<#{r.box_type}>()),
                    )
                    if res_obj == 0u64 { return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw) }
                    let res_mtx = ErtsCall.mutex_create(api.read_at(SLOT_enif_mutex_create), c"hema_res_#{r.name_str}")
                    if res_mtx == 0u64 {
                        ErtsCall.release_resource(api.read_at(SLOT_enif_release_resource), res_obj)
                        return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                    }
                    std.ffi.MutPtr.from_raw<#{r.box_type}>(res_obj).write(
                        #{r.box_type} { mtx: res_mtx, data: #{val_expr} },
                    )
                    let res_term = ErtsCall.make_resource(api.read_at(SLOT_enif_make_resource), env_raw, res_obj)
                    ErtsCall.release_resource(api.read_at(SLOT_enif_release_resource), res_obj)
                    #{final_expr}
        """
        |> String.trim_trailing()
    end
  end

  defp render_return_encode(:ok, val_expr, _res_map, _ctx) do
    """
                let _ = #{val_expr}
                api.read_at(SLOT_atom_ok)
    """
    |> String.trim_trailing()
  end

  defp render_return_encode({:result, :ok}, val_expr, _res_map, _ctx) do
    """
                let _ = #{val_expr}
                api.read_at(SLOT_atom_ok)
    """
    |> String.trim_trailing()
  end

  defp render_return_encode({:binary_out, _arg_idx}, val_expr, _res_map, _ctx) do
    """
                let _ = #{val_expr}
                hema_out_term
    """
    |> String.trim_trailing()
  end

  defp render_return_encode({:result, {:binary_out, _arg_idx}}, val_expr, _res_map, _ctx) do
    """
                let _ = #{val_expr}
                make_ok_tuple(api, env_raw, hema_out_term)
    """
    |> String.trim_trailing()
  end

  defp render_return_encode({:subbinary, arg_idx}, val_expr, _res_map, _ctx) do
    """
                let sub_src_term = argv_ptr.read_at(#{arg_idx}u64)
                let sub_bin = ErlNifBinary {
                    size: std.ffi.CSize.from_u64(0u64),
                    data_raw: 0u64,
                    ref_bin: 0u64,
                    spare0: 0u64,
                    spare1: 0u64,
                }
                if ErtsCall.inspect_binary(api.read_at(SLOT_enif_inspect_binary), env_raw, sub_src_term, mut sub_bin) == 0i32 {
                    return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                }
                let sub_total = sub_bin.size.to_u64()
                let sub_pos = #{val_expr}.0
                let sub_len = #{val_expr}.1
                if sub_pos > sub_total || sub_len > sub_total - sub_pos {
                    return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)
                }
                ErtsCall.make_sub_binary(
                    api.read_at(SLOT_enif_make_sub_binary),
                    env_raw,
                    sub_src_term,
                    std.ffi.CSize.from_u64(sub_pos),
                    std.ffi.CSize.from_u64(sub_len),
                )
    """
    |> String.trim_trailing()
  end

  defp render_return_encode({:result, {:subbinary, arg_idx}}, val_expr, res_map, ctx) do
    inner = render_return_encode({:subbinary, arg_idx}, val_expr, res_map, ctx)
    "            let hema_sub_term = {\n#{inner}\n            }\n            make_ok_tuple(api, env_raw, hema_sub_term)"
  end

  defp render_return_encode({:result, {:new_resource, rname}}, val_expr, res_map, _ctx) do
    r = Map.fetch!(res_map, rname)
    render_resource_alloc_block(r, val_expr, "make_ok_tuple(api, env_raw, res_term)")
  end

  defp render_return_encode({:result, inner}, val_expr, _res_map, ctx) do
    code =
      render_encode_stmt(
        inner,
        val_expr,
        "hema_out_term",
        "            ",
        "return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)",
        ctx
      )

    "#{code}\n            make_ok_tuple(api, env_raw, hema_out_term)"
  end

  defp render_return_encode({:new_resource, rname}, val_expr, res_map, _ctx) do
    r = Map.fetch!(res_map, rname)
    render_resource_alloc_block(r, val_expr, "res_term")
  end

  defp render_return_encode(type, val_expr, _res_map, ctx) do
    code =
      render_encode_stmt(
        type,
        val_expr,
        "hema_out_term",
        "            ",
        "return ErtsCall.make_badarg(api.read_at(SLOT_enif_make_badarg), env_raw)",
        ctx
      )

    "#{code}\n            hema_out_term"
  end

  defp render_encode_stmt(:term, val_expr, out_var, indent, _fail_stmt, _ctx) do
    "#{indent}let #{out_var}: u64 = #{val_expr}"
  end

  defp render_encode_stmt(scalar, val_expr, out_var, indent, fail_stmt, _ctx)
       when scalar in [:i8, :i16, :i32, :i64, :u8, :u16, :u32, :u64, :f64, :bool, :atom, :existing_atom, :binary, :string, :pid] do
    "#{indent}let .Some(#{out_var}) = encode_#{scalar}(api, env_raw, #{val_expr}) else { #{fail_stmt} }"
  end

  defp render_encode_stmt({:struct, sname}, val_expr, out_var, indent, fail_stmt, ctx) do
    s = Map.fetch!(ctx.structs, sname)
    "#{indent}let .Some(#{out_var}) = encode_struct_#{s.name_str}(api, env_raw, #{val_expr}) else { #{fail_stmt} }"
  end

  defp render_encode_stmt({:enum, ename}, val_expr, out_var, indent, fail_stmt, ctx) do
    e = Map.fetch!(ctx.enums, ename)
    "#{indent}let .Some(#{out_var}) = encode_enum_#{e.name_str}(api, env_raw, #{val_expr}) else { #{fail_stmt} }"
  end

  defp render_encode_stmt({:option, inner}, val_expr, out_var, indent, fail_stmt, ctx) do
    inner_enc =
      render_encode_stmt(inner, "#{out_var}_val", "#{out_var}_enc", indent <> "        ", fail_stmt, ctx)

    """
    #{indent}let #{out_var}: u64 = match #{val_expr} {
    #{indent}    .None => api.read_at(SLOT_atom_nil)
    #{indent}    .Some(#{out_var}_val) => {
    #{inner_enc}
    #{indent}        #{out_var}_enc
    #{indent}    }
    #{indent}}
    """
    |> String.trim_trailing()
  end

  defp render_encode_stmt({:result, ok_t, err_t}, val_expr, out_var, indent, fail_stmt, ctx) do
    ok_enc =
      render_encode_stmt(ok_t, "#{out_var}_ok", "#{out_var}_ok_t", indent <> "        ", fail_stmt, ctx)

    err_enc =
      render_encode_stmt(err_t, "#{out_var}_err", "#{out_var}_err_t", indent <> "        ", fail_stmt, ctx)

    """
    #{indent}let #{out_var}: u64 = match #{val_expr} {
    #{indent}    .Ok(#{out_var}_ok) => {
    #{ok_enc}
    #{indent}        make_ok_tuple(api, env_raw, #{out_var}_ok_t)
    #{indent}    }
    #{indent}    .Err(#{out_var}_err) => {
    #{err_enc}
    #{indent}        make_tagged_tuple2(api, env_raw, api.read_at(SLOT_atom_error), #{out_var}_err_t)
    #{indent}    }
    #{indent}}
    """
    |> String.trim_trailing()
  end

  defp render_encode_stmt({:tuple, elems}, val_expr, out_var, indent, fail_stmt, ctx) do
    n = length(elems)
    values = Enum.map_join(0..(n - 1), ", ", &"#{out_var}_e#{&1}")

    elem_encodes =
      elems
      |> Enum.with_index()
      |> Enum.map_join("\n", fn {et, i} ->
        render_encode_stmt(et, "#{val_expr}.#{i}", "#{out_var}_e#{i}", indent, fail_stmt, ctx)
      end)

    """
    #{elem_encodes}
    #{indent}let #{out_var}_arr: [u64; #{n}] = [#{values}]
    #{indent}let #{out_var} = ErtsCall.make_tuple_from_slice(api.read_at(SLOT_enif_make_tuple_from_array), env_raw, #{out_var}_arr, #{n}u32)
    """
    |> String.trim_trailing()
  end

  defp render_encode_stmt({:list, elem_type}, val_expr, out_var, indent, fail_stmt, ctx) do
    cleanup_fail = "LibcAlloc.free(#{out_var}_arr_raw); #{fail_stmt}"

    elem_enc =
      render_encode_stmt(
        elem_type,
        "#{val_expr}[#{out_var}_i]",
        "#{out_var}_el",
        indent <> "        ",
        cleanup_fail,
        ctx
      )

    """
    #{indent}let #{out_var}_len = #{val_expr}.len()
    #{indent}let #{out_var}: u64 = if #{out_var}_len == 0u64 {
    #{indent}    ErtsCall.make_list_from_array(api.read_at(SLOT_enif_make_list_from_array), env_raw, .None, 0u32)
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
    #{indent}    let #{out_var}_res = ErtsCall.make_list_from_array(api.read_at(SLOT_enif_make_list_from_array), env_raw, .Some(std.ffi.Ptr.as_const(#{out_var}_arr)), #{out_var}_len.to_u32())
    #{indent}    LibcAlloc.free(#{out_var}_arr_raw)
    #{indent}    #{out_var}_res
    #{indent}}
    """
    |> String.trim_trailing()
  end

  defp render_encode_stmt({:map, k_type, v_type}, val_expr, out_var, indent, fail_stmt, ctx) do
    cleanup_fail =
      "LibcAlloc.free(#{out_var}_ks_raw); LibcAlloc.free(#{out_var}_vs_raw); #{fail_stmt}"

    k_enc = render_encode_stmt(k_type, "#{out_var}_k", "#{out_var}_kt", indent <> "        ", cleanup_fail, ctx)
    v_enc = render_encode_stmt(v_type, "#{out_var}_v", "#{out_var}_vt", indent <> "        ", cleanup_fail, ctx)

    """
    #{indent}let #{out_var}_len = #{val_expr}.len()
    #{indent}let #{out_var}: u64 = if #{out_var}_len == 0u64 {
    #{indent}    ErtsCall.make_new_map(api.read_at(SLOT_enif_make_new_map), env_raw)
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
    #{indent}    let #{out_var}_ok = ErtsCall.make_map_from_arrays(api.read_at(SLOT_enif_make_map_from_arrays), env_raw, std.ffi.Ptr.as_const(#{out_var}_ks), std.ffi.Ptr.as_const(#{out_var}_vs), std.ffi.CSize.from_u64(#{out_var}_len), mut #{out_var}_map)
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

      %{kind: :typed, c_sym: c_sym, inner_c_sym: inner_c_sym, args: args, returns: ret} = spec ->
        s_count = length(slice_arg_entries(args))
        has_out? = binary_out_arg_idx(ret) != nil

        cond do
          direct_trap_free?(spec) ->
            ["        let _ = #{c_sym}(.None, 0i32, .None)"]

          s_count == 0 and not has_out? ->
            [
              "        let _ = #{c_sym}(.None, 0i32, .None)",
              "        let _ = #{inner_c_sym}(0u64, 0i32, 0u64, 0u64)"
            ]

          true ->
            out_term = if has_out?, do: ["0u64"], else: []
            in_args = List.duplicate("_hema_anchor_ro", s_count)
            out_args = if has_out?, do: ["mut _hema_anchor_rw"], else: []

            setup =
              (if s_count > 0, do: ["        let _hema_anchor_ro: [u8; 1] = [0u8]"], else: []) ++
                if has_out?, do: ["        let _hema_anchor_rw: [u8; 1] = [0u8]"], else: []

            [
              "        let _ = #{c_sym}(.None, 0i32, .None)",
              "        {",
              Enum.join(setup, "\n"),
              "        let _ = #{inner_c_sym}(#{Enum.join(["0u64", "0i32", "0u64", "0u64"] ++ out_term ++ in_args ++ out_args, ", ")})",
              "        }"
            ]
        end
    end)
    |> Enum.join("\n")
  end

  defp render_func_table_entries(specs, suffix) do
    specs
    |> Enum.with_index()
    |> Enum.map_join("\n", fn {spec, idx} ->
      flags = Map.fetch!(@schedule_flags, spec.schedule)
      symbol = if spec.kind == :identity, do: spec.sym_fn, else: spec.sym_fn <> suffix

      """
                      funcs_ptr.write_at(
                          #{idx}u64,
                          ErlNifFunc {
                              name: cstr_ptr(c"#{spec.name_str}"),
                              arity: #{spec.arity}u32,
                              fptr: NifSymbols.#{symbol}(),
                              flags: #{flags},
                          },
                      )
      """
      |> String.trim_trailing()
    end)
  end
end
