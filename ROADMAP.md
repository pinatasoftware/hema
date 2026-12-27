# Hema Roadmap

Incremental milestones for building Hema (Pure Blood NIF integration for the BEAM). Each milestone must be validated end-to-end on real BEAM and Blood toolchains before advancing.

---

## M0 — Vertical Proof of Viability (Linux `x86_64`)

**Goal:** Prove that BEAM can load and execute NIFs compiled directly from Blood with zero C code.

- Verify OTP/ERTS NIF ABI contract (`erl_nif.h`, `erl_nif_api_funcs.h`, `beam.smp` dynamic symbols) and Blood `0.0.24` FFI/`cdylib` behavior; document findings in `docs/m0.md` and `docs/architecture.md`.
- Build a minimal Mix project (`hema`) with a Blood native package (`native/hema_native`) compiled via `blood build --emit cdylib`.
- Verify exported `nif_init` symbol via `nm -D` / `readelf -Ws`.
- Register and validate `Hema.Native.identity/1` first in a disposable BEAM process with timeout, preserving original load errors.
- Implement `Hema.Native.add/2` with strict separation between private ERTS/FFI code and pure typed Blood logic (`add_i64` with explicit overflow checking).
- Validate invalid arguments, out-of-`i64` operands, overflow, post-error VM health, and multi-process concurrency under ExUnit.
- Audit all source files and build artifacts to confirm zero C code is introduced.

**Exit gate:** Clean checkout runs a single documented Mix command that compiles Blood, loads the `.so`, passes all ExUnit tests, and passes the zero-C audit.

---

## M1 — Runtime Safety & Lifecycle Hardening

**Goal:** Understand and harden the boundary between Blood's `cdylib` runtime and BEAM's VM lifecycle.

- Investigate Blood traps in a disposable BEAM VM: test whether a nested `@c_fn` wrapper + `blood_cdylib_last_trap()` can intercept a Blood trap inside Blood and translate it into `enif_raise_exception(env, :blood_trap)` so `0` (`THE_NON_VALUE`) is never returned to BEAM.
- Investigate foreign-thread registration (`blood_thread_enter`/`blood_thread_leave`), per-thread arena adoption under sustained BEAM scheduler activity, and behavior across normal vs. dirty schedulers.
- Test NIF module reload/upgrade refusal and clean `unload` / GC behavior (`priv_data` cleanup, memory stability across repeated calls).
- Evaluate whether Blood's future compiler releases support ELF `--allow-shlib-undefined` or process-global read-only cells to eliminate per-call `dlsym("enif_priv_data")`.

**Exit gate:** Written safety report distinguishing hard guarantees from non-guarantees (never claiming VM isolation beyond what is experimentally proven).

---

## M2 — Developer Ergonomics & Mix Workflow

**Goal:** Deliver a Rustler-like authoring experience in Mix while respecting Blood's actual language capabilities.

- Design `use Hema, otp_app: :my_app, ...` macro with `@on_load`, `:code.purge(__MODULE__)`, safe atomic artifact replacement in `priv/native`, and `@external_resource` tracking.
- Implement incremental compilation (skip unnecessary rebuilds when Blood sources and manifest are unchanged; clean rebuild on changes).
- Design Blood-native registration generation (pure Blood code generation or explicit declarative registration DSL—grounded strictly in Blood's verified compiler features, without assuming Rust-style proc macros).
- Support configurable build modes (`--dev` / `--release`), `--rt-prefix` collision avoidance when multiple Blood NIF libraries are loaded in one BEAM instance, and clear diagnostics when `blood` is missing or mismatched.

**Exit gate:** A downstream consumer Elixir module can define and load a Blood NIF library with minimal boilerplate via `use Hema`.

---

## M3 — Core Types, Resources & Schedulers

**Goal:** Expand Hema from integer primitives to real-world BEAM data types and execution models.

- **Term codecs (pure Blood):** booleans, atoms, binaries (zero-copy inspection + owned allocation), UTF-8 strings, tuples, lists, and maps.
- **BEAM Resources:** `enif_open_resource_type` / `enif_init_resource_type`, typed resource handles with Blood destructor callbacks (`dtor`) and linear/affine ownership discipline.
- **Dirty schedulers:** `ERL_NIF_DIRTY_JOB_CPU_BOUND` and `ERL_NIF_DIRTY_JOB_IO_BOUND` flags on `ErlNifFunc`, plus `enif_consume_timeslice`.
- **Effect-aware scheduling research:** Evaluate whether Blood's typed effect system (`needs { std.sys.Fs, std.sys.Net, ... }`) can statically flag I/O-capable NIFs for dirty I/O schedulers, while documenting that effect-free pure functions can still be CPU-heavy and require dirty CPU scheduling or timeslicing.

**Exit gate:** Integration test suite covering all core term types, resource GC/destructor lifecycle, and dirty scheduler execution.

---

## M4 — Cross-Platform & Precompilation Support

**Goal:** Extend beyond Linux `x86_64` once the Linux contract is stable.

- Linux `aarch64` (`aarch64-unknown-linux-gnu`) and macOS `aarch64` (`aarch64-apple-darwin`, Mach-O `-undefined dynamic_lookup` vs. `dlsym`).
- Windows `x86_64` (`TWinDynNifCallbacks*` passed to `nif_init`).
- Optional precompiled artifact loading (`skip_compilation?: true`, `load_from: ...`).
