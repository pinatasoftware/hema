# Hema — Pure Blood for the BEAM

**Hema** brings a Rustler-style NIF workflow to the [Blood](https://github.com/anomalyco/blood) programming language for Erlang and Elixir on the BEAM.

- **Pure Blood & Elixir only:** zero handwritten or generated C, C++, or Rust code.
- **Direct BEAM integration:** compiles Blood packages directly via `blood build --emit cdylib` and loads them with `:erlang.load_nif/2`.
- **Nested `@c_fn` trap firewall (~10 ns overhead):** intercepts Blood runtime traps (`integer_overflow`, `division_by_zero`, `bounds_check`, `assertion_failed`) in pure Blood and raises catchable `{:blood_trap, code, msg}` Erlang exceptions instead of returning `0` (`THE_NON_VALUE`) to BEAM.
- **Incremental builds & multi-NIF isolation:** SHA-256 source/config fingerprinting, `@external_resource` tracking, and automatic `--rt-prefix` isolation so multiple Blood NIF libraries coexist cleanly in one BEAM VM.
- **Effect-aware scheduling:** inspects compiler-verified Blood `needs { ... }` rows via `blood --json show --sig` to wire least-privilege `std.sys.*` layers and auto-schedule I/O NIFs on BEAM dirty I/O schedulers (`schedule: :auto`).

---

## Quick Start

### 1. Write pure Blood logic (`native/my_calc/ops.blood`)

```blood
namespace my_calc.ops

pub fn add_i64(a: i64, b: i64) -> i64 fails { std.Overflow } {
    std.i64.checked_add(a, b)?
}
```

### 2. Declare `package.blood`

```blood
Package {
    name: "my_calc"
    src: "."
    toolchain: "0.0.24"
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
```

### 3. Bind and load in Elixir (`use Hema`)

```elixir
defmodule MyCalc.Native do
  use Hema,
    otp_app: :my_app,
    package: :my_calc,
    path: "native/my_calc",
    nifs: [
      {:identity, 1, kind: :identity},
      {:add, 2, blood: "my_calc.ops.add_i64", args: [:i64, :i64], returns: :i64, fails: :overflow}
    ]
end
```

Hema automatically generates `hema_nif_gen.blood` (pure Blood, zero C), compiles incrementally into `priv/native/libmy_calc.so`, defines `:erlang.nif_error(:nif_not_loaded)` stubs, and loads the library in `@on_load`.

---

## Supported Types, Resources & Schedulers

- **Scalars & atoms:** `:i64`, `:f64` (finite guard), `:bool` (strict `:true`/`:false`), `:atom` (UTF-8), `:existing_atom` (return).
- **Binaries & UTF-8 strings:** `:binary` (`Vec<u8>`), `:string` (`str`, rejects invalid UTF-8 with `ArgumentError`).
- **Compound types (recursive):** `{:tuple, [...]}`, `{:list, elem}` (rejects improper lists), `{:map, key, val}`.
- **BEAM Resources:** `resources: [{:counter, blood_type: "...", dtor: "..."}]` with `enif_init_resource_type`, per-resource `ErlNifMutex` locking, and trap-guarded Blood `dtor` invoked by BEAM GC.
- **Schedulers & timeslicing:** `schedule: :normal | :dirty_cpu | :dirty_io | :auto` and `timeslice: true` (injects a pure Blood `i32 -> bool` closure backed by `enif_consume_timeslice`).
- **Precompiled artifacts:** `skip_compilation?: true` + `load_from: {:my_app, "priv/native/libmy_calc"}`.

---

## Building & Testing

Tested toolchain on Linux `x86_64`: **Blood `0.0.24`**, **Erlang/OTP `29.1.1` (ERTS `17.1`)**, **Elixir `1.20.4`**.

```sh
# Clean build + full M0–M4 ExUnit integration suite
mix test --warnings-as-errors

# Blood unit tests
(cd native/hema_native && blood check && blood test)

# Clean built native artifacts and fingerprints
mix hema.clean
```

---

## Architecture & Milestone Reports

- [docs/architecture.md](docs/architecture.md) — Rustler 0.38 reference study, Blood 0.0.24 FFI/runtime/linker constraints, OTP 29 NIF ABI.
- [ROADMAP.md](ROADMAP.md) — Incremental milestones M0–M4.
- [docs/m0.md](docs/m0.md) — M0 vertical proof, ABI contract, symbol verification, and zero-C audit.
- [docs/m1.md](docs/m1.md) — M1 runtime safety: trap interception, dirty schedulers, `dlclose` TLS destructor hazard, latency benchmarks.
- [docs/m2.md](docs/m2.md) — M2 `use Hema`, incremental compilation, and pure-Blood registration codegen.
- [docs/m3.md](docs/m3.md) — M3 core codecs, BEAM resources + GC destructors, timeslicing, and effect-aware scheduling.
- [docs/m4.md](docs/m4.md) — M4 cross-platform foundations, precompiled loading, and honest platform matrix.
