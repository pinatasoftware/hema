# Hema

[![CI](https://github.com/pinatasoftware/hema/actions/workflows/ci.yml/badge.svg)](https://github.com/pinatasoftware/hema/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**Pure Blood NIFs for the BEAM (Erlang & Elixir).**

Hema lets you write native functions in the [Blood](https://github.com/anomalyco/blood) programming language and load them directly into the BEAM from Mix—with **zero C/C++ shims, zero generated C glue, and no intermediate native runtimes**.

Application code stays in idiomatic, typed Blood unaware of ERTS internals. Hema handles pure-Blood NIF registration code generation, incremental builds, trap interception, term codecs, BEAM resources, and effect-aware scheduler selection.

<p align="center">
  <a href="docs/assets/hema-promo.mp4">
    <img src="docs/assets/hema-promo.gif" alt="Hema in 10 seconds: a Blood NIF built by Mix, called from iex, returning {:ok, 42}" width="960">
  </a>
</p>
<p align="center"><sub>▶ <a href="docs/assets/hema-promo.mp4">Watch in full quality</a> · MP4, 1080p60, 10 s, with sound · rendered with <a href="https://github.com/anomalyco/bloodshot">Bloodshot</a></sub></p>

---

## Highlights

- **Pure Blood & Elixir end-to-end:** Everything native—including generated NIF entry points and codecs—is written in Blood and compiled directly via `blood build --emit cdylib`.
- **Direct BEAM ABI integration:** Exports `nif_init`, resolves `enif_*` symbols dynamically from the hosting BEAM process at load time, and loads via `:erlang.load_nif/2`.
- **Pure-Blood trap firewall (~10 ns overhead):** Generated nested `@c_fn` wrappers intercept Blood runtime traps (`integer_overflow`, `division_by_zero`, `bounds_check`, `assertion_failed`) and translate them into catchable `{:blood_trap, code, msg}` Erlang exceptions so `0` (`THE_NON_VALUE`) is never returned to BEAM.
- **Automatic signature & effect inference:** Introspects Blood's compiler-verified signatures via `blood --json show --sig` to infer NIF arities, `args:`, `returns:`, `fails:`, `timeslice:`, `send:`, least-privilege `std.sys.*` layers, and dirty I/O scheduling (`schedule: :auto`)—with zero type repetition in Elixir.
- **Incremental Mix workflow & multi-NIF isolation:** SHA-256 fingerprinting over sources, manifests, flags, target triple, and compiler version; `@external_resource` tracking; `mix hema.clean`; precompiled loading (`skip_compilation?: true`); and automatic `--rt-prefix` isolation so multiple Blood NIF libraries coexist cleanly in one VM.

---

## Benchmarks

[Compare hema, Rustler and Elixir](https://github.com/pinatasoftware/hema/blob/main/docs/benchmarks.md)
across binary, text, numeric and resource workloads. The standalone `bench/`
project includes the Rustler baseline; hema itself does not require Rust.

## Installation

Add `hema` to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:hema, "~> 0.4.0"}
  ]
end
```

Install the [Blood](https://github.com/anomalyco/blood/releases) compiler (`0.0.30` or compatible) so `blood` is available in `PATH` (or configure `blood: {:bin, "/path/to/blood"}` in `use Hema`). When using precompiled artifacts (`skip_compilation?: true`), the Blood compiler is not required.

---

## Quick Start

> A complete runnable Mix project matching this guide is included in [`examples/calc_demo/`](https://github.com/pinatasoftware/hema/tree/main/examples/calc_demo).

You can scaffold a new Blood NIF package and Elixir binding module in one command:

```sh
mix hema.new my_calc
```

Or create the files manually:

### 1. Write pure Blood logic (`native/my_calc/ops.blood`)

Your Blood functions take and return ordinary typed values with no ERTS boilerplate:

```blood
namespace my_calc.ops

pub fn add_i64(a: i64, b: i64) -> i64 fails { std.Overflow } {
    std.i64.checked_add(a, b)?
}

pub fn risky_div(a: i64, b: i64) -> i64 {
    a / b
}
```

### 2. Declare the Blood package (`native/my_calc/package.blood`)

```blood
Package {
    name: "my_calc"
    src: "."
    toolchain: "0.0.30"
    caps: []
    ffi: Ffi {
        symbols: [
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
            "strlen",
        ]
    }
}
```

### 3. Bind and load in Elixir (`use Hema`)

Hema automatically infers arities, argument/return types, `fails:` effects, and trailing `timeslice`/`send` callbacks from the Blood compiler—explicit options are only needed when overriding a mapping (e.g., `:atom`, `:pid`, `:iolist`, or raising `ArgumentError` instead of `{:error, reason}`):

```elixir
defmodule MyCalc.Native do
  use Hema,
    otp_app: :my_app,
    package: :my_calc,
    path: "native/my_calc",
    nifs: [
      {:identity, kind: :identity},
      {:add, blood: "my_calc.ops.add_i64"},
      {:add_bang, blood: "my_calc.ops.add_i64", returns: :i64},
      {:risky_div, blood: "my_calc.ops.risky_div"}
    ]
end
```

At compile time, Hema generates `hema_nif_gen.blood` inside the Blood package, builds `priv/native/libmy_calc.so` incrementally, injects `:erlang.nif_error(:nif_not_loaded)` stubs, and wires `@on_load`.

```elixir
MyCalc.Native.add(20, 22)
#=> {:ok, 42}

MyCalc.Native.add(9_223_372_036_854_775_807, 1)
#=> {:error, :overflow}

MyCalc.Native.add_bang(9_223_372_036_854_775_807, 1)
#=> ** (ArgumentError) argument error

MyCalc.Native.risky_div(10, 0)
#=> ** (ErlangError) Erlang error: {:blood_trap, 2, "division_by_zero"}
```

---

## Type Codecs

| Hema Type Spec | Elixir Term | Blood Type | Validation & Notes |
|---|---|---|---|
| `:i8` / `:i16` / `:i32` / `:i64` | `integer()` | `i8` / `i16` / `i32` / `i64` | Exact signed range bounds; out-of-range raises `ArgumentError` |
| `:u8` / `:u16` / `:u32` / `:u64` | `non_neg_integer()` | `u8` / `u16` / `u32` / `u64` | Exact unsigned range bounds via `enif_get_ulong` / `enif_make_ulong` |
| `:f64` | `float()` | `f64` | Rejects `NaN`/`Infinity` on return |
| `:bool` | `boolean()` | `bool` | Strictly `:true` / `:false` |
| `:atom` | `atom()` | `str` | UTF-8 atom encoding |
| `:existing_atom` | `atom()` (return) | `str` | Uses `enif_make_existing_atom_len` to avoid unbounded atom creation |
| `:binary` | `binary()` | `Vec<u8>` | Preserves empty, NUL-containing, and arbitrary byte payloads (copied via `memcpy`) |
| `:binary_slice` | `binary()` (arg) | `[u8]` | Zero-copy borrowed BEAM binary slice (also auto-inferred from Blood `[u8]`) |
| `:iolist` | `iodata()` (arg) | `Vec<u8>` | Decodes binaries, charlists, and nested iodata via `enif_inspect_iolist_as_binary` |
| `:iolist_slice` | `iodata()` (arg) | `[u8]` | Zero-copy binary or flattened iolist slice via `enif_inspect_iolist_as_binary` |
| `{:binary_out, arg_idx}` | `binary()` (return) | `mut [u8]` (trailing param) | Allocates a BEAM binary sized from `argv[arg_idx]` and passes it as a direct writable slice |
| `{:subbinary, arg_idx}` | `binary()` (return) | `(u64, u64)` (`(pos, len)`) | Bounds-checked zero-copy slice of `argv[arg_idx]` via `enif_make_sub_binary` |
| `:string` | `String.t()` | `str` | Validated UTF-8; invalid byte sequences raise `ArgumentError` |
| `:pid` | `pid()` | `u64` | Local BEAM PID validated via `enif_get_local_pid` |
| `:term` | `term()` | `u64` | Opaque BEAM term pass-through with zero conversion |
| `{:tuple, [...]}` | `tuple()` | `(T1, T2, ...)` | Recursive; enforces exact arity and element types |
| `{:list, elem}` | `list()` | `Vec<T>` | Recursive; supports empty lists, rejects improper lists |
| `{:map, k, v}` | `map()` | `Map<K, V>` | Recursive via `enif_map_iterator_*` |
| `{:option, elem}` | `val \| nil` | `Option<T>` | Recursive; maps `nil` <-> `.None` and values <-> `.Some(v)` |
| `:ok` | `:ok` (return) | `()` | For side-effecting / unit Blood functions |
| `{:result, T}` | `{:ok, val} \| {:error, reason}` (return) | `T fails { ... }` | Maps Blood `fails:` (`:overflow`, `:not_found`, `:io`, `:malformed`) to `:error` tuples (`{:result, :ok}` returns `:ok \| {:error, reason}`) |
| `{:result, ok_t, err_t}` | `{:ok, ok} \| {:error, err}` (return) | `Result<Ok, Err>` | Maps Blood `std.Result<T, E>` with arbitrary typed error payloads |
| `{:struct, :name}` | `%Mod{}` or `%{...}` | Blood `struct` | Declared via `structs:`; validates `__struct__` when `elixir_module:` is set |
| `{:enum, :name}` | `:tag` or `{:tag, ...}` | Blood `enum` | Declared via `enums:`; supports unit, single-payload, and multi-payload variants |
| `{:new_resource, :name}` | `reference()` (return) | `T` | Allocates a BEAM GC-managed resource (inline `Copy` or `owned: true` heap-boxed) |
| `{:resource, :name}` | `reference()` (arg) | `T` | Mutex-locked read access to a BEAM resource |
| `{:resource_mut, :name}` | `reference()` (arg) | `mut T` | Mutex-locked mutable access to a BEAM resource |

---

## Resources, Schedulers & Precompiled Loading

### BEAM Resources with GC Destructors

Declare native stateful `@repr(C)` types with `resources:` and bind them with `{:new_resource, :counter}`, `{:resource_mut, :counter}`, and `{:resource, :counter}`:

```blood
namespace my_store.state

@derive(Copy)
@repr(C)
pub struct Counter {
    pub value: i64
}

pub fn new(initial: i64) -> Counter {
    Counter { value: initial }
}

pub fn inc(mut c: Counter, delta: i64) -> i64 {
    c.value = c.value + delta
    c.value
}

pub fn get(c: Counter) -> i64 {
    c.value
}

pub fn counter_dtor(_c: Counter) {
}
```

```elixir
defmodule MyApp.Store do
  use Hema,
    otp_app: :my_app,
    package: :my_store,
    path: "native/my_store",
    resources: [
      {:counter, blood_type: "my_store.state.Counter", dtor: "my_store.state.counter_dtor"}
    ],
    nifs: [
      {:new, 1, blood: "my_store.state.new", args: [:i64], returns: {:new_resource, :counter}},
      {:inc, 2, blood: "my_store.state.inc", args: [{:resource_mut, :counter}, :i64], returns: :i64},
      {:get, 1, blood: "my_store.state.get", args: [{:resource, :counter}], returns: :i64}
    ]
end
```

Each resource instance is guarded by an `ErlNifMutex`, and its Blood `dtor` runs inside the trap firewall when BEAM garbage-collects the reference.

For arbitrary **non-`Copy`** Blood structs holding heap collections (`Map`, `Vec`, `str`), set `owned: true` on the resource entry—Hema automatically manages ownership through Blood's cross-thread `std.hot` slot table and drops all heap state cleanly in the GC destructor:

```elixir
resources: [
  {:kv_store, blood_type: "my_store.state.KvStore", owned: true, dtor: "my_store.state.kv_dtor"}
]
```

### Structs, Enums & Async Messaging (`enif_send`)

Declare `structs:` and `enums:` in `use Hema` to map Elixir structs (`%MyUser{}`), atom-keyed maps, and tagged tuples directly to Blood `struct`/`enum` types. Add `send: msg_type` on any NIF to inject a pure-Blood `(u64, MsgType) -> bool` callback backed by `enif_alloc_env` + `enif_send` + `enif_free_env` for streaming typed messages to any local BEAM `pid`:

```elixir
enums: [
  {:event, blood_type: "my_app.ops.Event", variants: [:ping, {:score, :i64}, {:click, [:i64, :i64]}]}
],
nifs: [
  {:stream_events, 2,
   blood: "my_app.ops.stream_events",
   args: [:pid, :i64],
   send: {:enum, :event},
   returns: :bool,
   schedule: :dirty_cpu}
]
```

### Dirty Schedulers, Timeslicing & Effect Analysis

- `schedule: :normal` (default) — runs on a normal BEAM scheduler.
- `schedule: :dirty_cpu` — runs on a dirty CPU scheduler (`ERL_NIF_DIRTY_JOB_CPU_BOUND`).
- `schedule: :dirty_io` — runs on a dirty I/O scheduler (`ERL_NIF_DIRTY_JOB_IO_BOUND`).
- `schedule: :auto` — inspects the Blood function's effect row and automatically promotes I/O-capable effects (`std.sys.Fs`, `std.sys.Net`, `std.sys.Process`, `std.sys.Stdio`, `std.sys.Env`, `std.sys.Clock`, `std.sys.Host`) to `:dirty_io`. Pure CPU-heavy functions still require `:dirty_cpu` or cooperative timeslicing.
- `timeslice: true` — injects a pure-Blood `fn(i32) -> bool` callback backed by `enif_consume_timeslice` so long-running loops can yield cooperatively.

### Precompiled Artifacts & Target Triples

Set `target:` to forward `--target <triple>` to `blood build`, or `skip_compilation?: true` + `load_from:` to load a prebuilt binary without requiring the Blood compiler at runtime or build time:

```elixir
defmodule MyApp.Precompiled do
  use Hema,
    otp_app: :my_app,
    package: :my_calc,
    skip_compilation?: true,
    load_from: {:my_app, "priv/native/libmy_calc"}
end
```

---

## Development & Testing

Verified toolchains in CI (Linux `x86_64`, Linux `arm64`, and macOS `arm64`):
- **Blood** `0.0.30`
- **Erlang/OTP** `29.1.1` (ERTS `17.1`)
- **Elixir** `1.20.4`

```sh
# Build all Blood NIFs and run the full ExUnit integration suite
mix test --warnings-as-errors

# Run native Blood type-checks and unit tests
(cd native/hema_native && blood check && blood test)

# Scaffold a new Blood NIF package and Elixir module
mix hema.new my_calc

# Remove compiled native libraries and incremental build fingerprints
mix hema.clean
```

---

## Platform Support & Runtime Notes

| Target Triple | Status | Notes |
|---|---|---|
| `x86_64-unknown-linux-gnu` | **Proven (CI verified)** | Full integration suite and `examples/calc_demo` verified on `ubuntu-24.04` (OTP 29 / Elixir 1.20 / Blood 0.0.30). |
| `aarch64-unknown-linux-gnu` | **Proven (CI verified)** | Full integration suite and `examples/calc_demo` verified on `ubuntu-24.04-arm` (`RTLD_DEFAULT = 0`, ELF `.so`). |
| `aarch64-apple-darwin` | **Proven (CI verified)** | Full integration suite and `examples/calc_demo` verified on macOS Apple Silicon (`RTLD_DEFAULT = -2`, Mach-O `.so`). |
| `x86_64-pc-windows-msvc` | **Not yet implemented** | Requires `TWinDynNifCallbacks*` passed to `nif_init` and LLP64 `enif_*_int64` bindings. |

> **Lifecycle note:** Because Blood `0.0.30` allocates a process-level `pthread_key_t` for thread-local arenas without calling `pthread_key_delete` on library unload, treat allocating Blood NIF libraries as VM-lifetime modules rather than hot-purging them in production.

---

## License

Licensed under the **MIT License** (`SPDX-License-Identifier: MIT`). See [LICENSE](LICENSE) for the full text.
