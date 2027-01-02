# Hema Architecture

This document records the technical findings from studying **Rustler 0.38.0**, the **Blood 0.0.24** compiler/FFI/runtime (compared against Blood `dev`), and **Erlang/OTP 29.1.1 (ERTS 17.1)** on Linux `x86_64`, and explains the resulting architecture for Hema.

---

## 1. Reference Architecture: Rustler 0.38.0

Study of `rusterlium/rustler` (tag `rustler-0.38.0`) identified four load-bearing pillars:

1. **Unified FFI & Sys Layer (`rustler::sys`)**
   - Since v0.35 (continuing in v0.38), `rustler_sys` is no longer a standalone crate; it lives inside `rustler/src/sys/{types,functions,nif_filler}.rs`.
   - `ERL_NIF_TERM` is modeled as a raw unsigned machine word (`usize`), never wrapped in a struct on the C ABI boundary where calling conventions might diverge.
   - `ErlNifEntry` and `ErlNifFunc` are `#[repr(C)]` mirrors of `erl_nif.h`.

2. **Dynamic ERTS Symbol Resolution (`nif_filler.rs`)**
   - On Unix (Linux/macOS), Rustler 0.38 does **not** rely on unresolved link-time references to `enif_*`. Instead, inside `nif_init()`, it calls `dlopen(NULL, RTLD_GLOBAL | RTLD_NOLOAD | RTLD_NOW)` (via `libloading`) and populates a global `static mut DYN_NIF_CALLBACKS` table via `dlsym` (`DlsymNifFiller`).
   - On Windows, BEAM passes `TWinDynNifCallbacks*` directly as the argument to `nif_init(callbacks)`.
   - All `enif_*` calls dispatch indirectly through that function pointer table.

3. **Entry-Point & NIF Registration (`rustler_codegen/src/{init,nif}.rs`)**
   - `#[rustler::nif]` generates an `extern "C" fn(env, argc, argv) -> ERL_NIF_TERM` wrapper that decodes arguments, runs user Rust code inside `std::panic::catch_unwind`, encodes the result, and applies `NifReturned` (returning a term, calling `enif_make_badarg`, or calling `enif_raise_exception`).
   - Functions register themselves via `inventory::submit!`.
   - `rustler::init!("Elixir.MyMod")` emits `#[no_mangle] extern "C" fn nif_init() -> *const ErlNifEntry`, builds a heap-allocated `Box<[ErlNifFunc]>`, intentionally leaks it (`std::mem::forget(nif_funcs)`) so its address stays valid for the lifetime of the loaded library, stores the `ErlNifEntry` in a `static mut`, and returns its pointer.

4. **Mix & Elixir Integration (`rustler_mix/lib/rustler*.ex`)**
   - `use Rustler, otp_app: :my_app` invokes the native build during compilation, copies the resulting `.so`/`.dll` into `priv/native/` (unlinking any pre-existing artifact before copying so a running VM does not fault on overwritten mapped pages), registers `@external_resource` paths, and injects `@on_load` calling `:code.purge(__MODULE__)` followed by `:erlang.load_nif(load_path, load_data)`.
   - Elixir stub functions raise via `:erlang.nif_error(:nif_not_loaded)`.

### What Transfers to Hema vs. What Does Not

| Concern | Rustler 0.38 (Rust) | Hema (Blood 0.0.24) |
|---|---|---|
| Native compilation unit | `cargo rustc` (`cdylib`) | `blood build --emit cdylib` |
| Exporting `nif_init` | `#[no_mangle] extern "C" fn nif_init` | `@export("nif_init") pub fn nif_init(...)` |
| Resolving `enif_*` on Linux | `dlopen(NULL, ...)` + `dlsym` into `DYN_NIF_CALLBACKS` | `dlsym(RTLD_DEFAULT, ...)` + `@indirect` `extern service` |
| Storing `ErlNifEntry` / `ErlNifFunc[]` | `static mut` + `std::mem::forget(Box<[ErlNifFunc]>)` | `calloc` in `nif_init` (library lifetime; Blood has no user `static mut`) |
| Caching `enif_*` function pointers | `static mut DYN_NIF_CALLBACKS` | BEAM `priv_data` initialized in `load` callback, freed in `unload` (generated wrappers use the API slot page when available) |
| Attribute macros / link-time inventory | `#[rustler::nif]` proc macros + `inventory` | Not available in Blood 0.0.24; explicit registration in M0, Blood codegen planned for M2 |
| Fault containment | `std::panic::catch_unwind` -> Erlang exception | Blood traps `_longjmp` to `@export`/`@c_fn` firewall and return `0` (invalid `ERL_NIF_TERM`); M0 prevents traps on all input/overflow paths; trap interception is a post-M0 research item |

---

## 2. Blood 0.0.24 Compiler, FFI, and Runtime Findings

All facts below were verified directly against the installed `blood 0.0.24` toolchain (`v0.0.24`, commit `41b020de`) and compared against `anomalyco/blood` `dev` (commit `16304ca3`).

### 2.1 Capability-Gated FFI (`package.blood`)

- Any package using `extern service`, `@export`, `@c_fn`, `@c_symbol`, `@indirect`, or `std.Unsafe` must declare an `ffi: Ffi { symbols: [...] }` block in `package.blood`.
- `@indirect` is never matched by a `*` glob and must be listed explicitly in `ffi.symbols`.
- `std.Unsafe` is only grantable in local packages declaring `ffi` (never in pure packages or ungranted external dependencies).

Generated bindings require `memcpy` in `ffi.symbols`. Binary terms still incur one copy into Blood and one copy back to the BEAM. Decoders copy payloads longer than 32 bytes in bulk with `memcpy`; shorter payloads keep a byte loop because two libc calls cost more than a few iterations (measured on 10k short strings: +12-16% without the threshold, -4-8% with it). Binary and string encoders copy in bulk. String inputs use the same binary decoder, and iolist operations that return binaries use the same encoder. Iolist flattening and UTF-8 validation still apply. Borrowing BEAM memory for zero-copy inputs is a separate future change.

### 2.2 C ABI Primitives Available in `std.ffi`

- `@repr(C)` structs/unions and `@repr(transparent)` single-word handles.
- `std.ffi.Ptr<T>` and `std.ffi.MutPtr<T>`: 8-byte transparent pointers on `x86_64`. `null`, `is_null`, `raw` require no capability; `from_raw`, `read`, `write`, `add`, `byte_add`, `read_at`, `write_at` require `needs { std.Unsafe }`.
- `std.ffi.CFn<F>`: 8-byte transparent C function pointer. Populated at link time with `@c_symbol("name")` (zero allocation, zero lookup) or `CFn.null()`.
- `std.ffi.CStr`: NUL-terminated `const char *`. `c"..."` literals live statically in `.rodata` with zero heap/arena allocation; `CStr.as_ptr(c)` yields the raw `u64` address.
- Target-sized C scalars: `std.ffi.CLong`, `std.ffi.CULong`, `std.ffi.CSize`, `std.ffi.CSsize`.

### 2.3 Exports (`@export` vs `@c_fn`) and Reachability

- `@export("sym")` publishes `"sym"` in the `cdylib` ELF version script (`global:` allowlist), keeping all other symbols local (`local: *;`).
- `@c_fn("sym")` emits a C-callable symbol internal to the library whose address can be taken with `@c_symbol("sym")` inside an `extern service`. Because Blood performs whole-program reachability closure (`close.blood`), referencing a `@c_fn` solely through `@c_symbol` requires keeping the Blood function reachable (e.g. an unreachable `if false { ... }` call inside `nif_init`, matching the pattern used in `std/rt/thread.blood` and `std/sys/signals/linux_tid.blood`).
- Non-nullable pointer parameters (`Ptr<T>`, `MutPtr<T>`, `CStr`, structs) trap on `NULL` at `@export`/`@c_fn` entry. Parameters that C/BEAM may pass as `NULL` (or should be guarded safely) must be typed `Option<std.ffi.Ptr<T>>` / `Option<std.ffi.MutPtr<T>>`.

### 2.4 Critical Compiler & Linker Constraints (Verified from Source)

1. **ELF `CDylib` enforces `-Wl,--no-undefined` (`compiler/drive_core/link_policy.blood:2051`)**
   - `blood build --emit cdylib` unconditionally passes `-shared`, `-Wl,--no-undefined`, `-Wl,--exclude-libs,ALL`, and `--version-script=<ver>` on Linux ELF.
   - `compiler/drive_core/workspace/manifest/parse.blood:536` strictly allowlists `ld_flags` (`-pthread`, `-L<confined>`, `-Wl,-rpath,<safe>`, Wasm-only switches, and Windows-only switches) and refuses linker overrides such as `-Wl,--allow-shlib-undefined` or `-Wl,--unresolved-symbols=ignore-all`.
   - **Consequence:** A Blood `cdylib` on Linux cannot have unresolved link-time references to `enif_*` symbols defined in the host `beam.smp` executable.
   - **Solution:** Link against glibc's `dlsym` (Blood automatically links `-ldl` and `-lpthread` on Linux GNU in `link_platform_args`) and invoke ERTS symbols through `@indirect` `extern service` calls—matching Rustler 0.38's own `DlsymNifFiller` architecture.

2. **No module-level mutable `static` globals in user packages (`compiler/syntax/parse/item.blood:329`)**
   - Top-level Blood items are `fn`, `struct`, `enum`, `const`, `trait`, `service`, `layer`, `bundle`, `impl`, `type`, `test`, and `prop`. There is no mutable `static` global item in `Realm.User`.
   - **Consequence:**
     - `ErlNifEntry` and `ErlNifFunc[]` cannot reside in a mutable static global; they are allocated once with `calloc` during `nif_init` with library lifetime.
     - Resolved `enif_*` function pointers cannot be cached in a Blood `static mut`. Instead, the `load` callback resolves all required `enif_*` symbols into a heap-allocated `ErtsApi` struct and stores it in BEAM's per-module `priv_data` (freed in `unload`). Generated wrappers cache this pointer as described below. Pure passthrough NIFs like `identity/1` require zero `dlsym` calls on the happy path.
     - The load callback resolves static codec atoms once with `enif_make_atom` and stores their terms alongside the function pointers in `ErtsApi`. Struct encoders pass fixed-size stack arrays of keys and values to `enif_make_map_from_arrays`. Dynamic atoms still use the length-aware ERTS calls `enif_make_new_atom_len` and `enif_make_existing_atom_len`.

3. **Foreign Threads (`compiler/llvm/ffi/cdylib_embed.blood`)**
   - Blood's `RtMode.Library` (`--emit cdylib`) explicitly supports being `dlopen`ed by a foreign host and invoked from foreign OS threads (such as BEAM scheduler threads).
   - A call that performs no Blood arena/heap allocations touches no thread-exit key and incurs zero allocator overhead.
   - If a call allocates on a foreign thread, Blood lazily adopts a thread-local arena block, rewinds its watermark on wrapper exit (`@__blood_arena_scratch_reset`), and attaches a `pthread_key_create` destructor (`@__blood_arena_thread_dtor`) so the arena and buffer cache are automatically freed when the foreign thread exits.
   - Five host hooks are exported alongside `@export` symbols: `blood_thread_enter`, `blood_thread_leave`, `blood_last_trap_code`, `blood_last_trap_msg`, and `blood_cdylib_last_trap` (renamable via `--rt-prefix`).

4. **Trap Firewall (`compiler/llvm/ffi/cdylib_embed.blood`)**
   - Every guarded `@export`/`@c_fn` wrapper opens a `_setjmp` boundary (`@__blood_export_jmp`). A trap `_longjmp`s to that boundary, unwinds Blood frames/arenas/locks, records the trap kind (`@__blood_trap_code`) and 1 KiB message (`@__blood_export_err`), and returns a **zero sentinel** (`0`).
   - Provably trap-free pure leaves omit `_setjmp` and only call `@__blood_trap_guard_reset()`.
   - Because returning `0` to BEAM as an `ERL_NIF_TERM` is invalid (`THE_NON_VALUE`), M0 must ensure that no reachable NIF path traps (explicit `argc`/null checks, `Option<Ptr<...>>`, and `std.i64.checked_add` instead of trapping `+`).
   - Intercepting traps from inside Blood before returning control to BEAM (e.g., testing nested `@c_fn` boundaries or `blood_cdylib_last_trap()`) is deferred to post-M0 runtime safety research.

5. **Comparison: Blood `v0.0.24` vs. `dev`**
   - Audited diff between `v0.0.24` (`41b020de`) and `dev` (`16304ca3`) across `docs/guide/{ffi,traps}.md`, `std/ffi/`, `compiler/llvm/ffi/`, `compiler/llvm/unit/export.blood`, `compiler/drive_core/link_policy.blood`, and `compiler/drive_core/workspace/manifest/parse.blood`:
   - No changes to `std/ffi/`, `cdylib_embed.blood`, ELF `-Wl,--no-undefined`, `manifest` `ld_flags` allowlist, or the `@export`/`@c_fn`/`@indirect` contract.
   - Differences are minor: `dev` makes `test` a reserved keyword in `traps.md`, removes the unused `ContReserve` bare hook from `export.blood`, adds a Windows Clang spawn hint fix, and improves manifest error diagnostics. None affect Hema's Linux `x86_64` NIF contract.

### API slot page

Looking up `enif_priv_data` with `dlsym` serializes callers. In a v0.2.0 experiment on an i5-14400 with 16 schedulers, a trivial NIF took 160 ns per call with one caller and 582 ns with 16 callers. Reading a published pointer took 86 ns and 6.8 ns respectively. These are median elapsed times divided by 1.6 million direct calls after warmup and a start barrier, so the 16-caller figures measure aggregate throughput.

Blood 0.0.24 lacks mutable globals and rejects unresolved ERTS symbols. As a workaround, Hema hashes the module name, a NUL byte and the package name with FNV-1a 64. The low 28 bits select a 64 KiB-aligned slot in `0x5E7A00000000..0x6E79FFFF0000`, which aligns on 4 KiB (x86_64/arm64 Linux), 16 KiB (macOS arm64), and 64 KiB (arm64 Linux) hosts. At `nif_init`, Linux requests a single host page with `MAP_FIXED_NOREPLACE`; macOS uses a non-fixed address hint (`MAP_PRIVATE | MAP_ANON`). Neither can overwrite an existing mapping.

Hema uses the slot path only when `mmap` returns the exact requested address—proving fresh, exclusive ownership of a private writable anonymous page. Any misplaced mapping is immediately released with `munmap`, and any already-occupied or misaligned address selects the `dlsym` fallback callbacks (`*_dynamic`) without ever reading, writing, replacing (`MAP_FIXED`), or unmapping that address. Existing manifests need the symbols listed by `Hema.Codegen.required_ffi_symbols/0` (`mmap`, `munmap`, `getpagesize`).

On a freshly acquired page, `nif_init` writes a zero pointer at +8, the full key at +16, and the magic value `HEMASLT1` at +0. After `load` builds the complete `ErtsApi` table and stores it in `priv_data`, it publishes the `api_raw` pointer into the exclusively owned page. If `load` fails before returning `0`, it clears and unmaps its owned page so a later load can acquire the slot cleanly. Because OTP only calls `unload` once all calls and resources for that library instance have finished (immediately before `dlclose`), `unload` clears its own pointer and unmaps the owned page before freeing `priv_data`. Replace this workaround with module-level mutable storage in Blood when available.

---

## 3. OTP 29.1.1 (ERTS 17.1) NIF Contract (Linux `x86_64`)

Verified directly from `<ERL_ROOT>/erts-17.1/include/{erl_nif.h,erl_nif_api_funcs.h,erl_drv_nif.h,erl_int_sizes_config.h}` and `nm -D beam.smp`:

- **NIF interface version:** `2.18` (`ERL_NIF_MAJOR_VERSION = 2`, `ERL_NIF_MINOR_VERSION = 18`).
- **Minimum ERTS version:** `"erts-14.0"`.
- **VM variant:** `"beam.vanilla"`.
- **`ERL_NIF_TERM`:** `unsigned long` (`u64`, 8 bytes, align 8) on LP64 Linux `x86_64`.
- **`ErlNifFunc`:** `sizeof = 32`, `align = 8` (`name` @ 0, `arity` @ 8, `fptr` @ 16, `flags` @ 24).
- **`ErlNifEntry`:** `sizeof = 96`, `align = 8` (`major` @ 0, `minor` @ 4, `name` @ 8, `num_of_funcs` @ 16, `funcs` @ 24, `load` @ 32, `reload` @ 40, `upgrade` @ 48, `unload` @ 56, `vm_variant` @ 64, `options` @ 72, `sizeof_ErlNifResourceTypeInit` @ 80, `min_erts` @ 88).
- **`ErlNifResourceTypeInit`:** `sizeof = 40`, `align = 8` (`dtor` @ 0, `stop` @ 8, `down` @ 16, `members` @ 24, `dyncall` @ 32).
- **Real symbols vs. macros/inlines on LP64 (`SIZEOF_LONG == 8`):**
  - **Real exported `beam.smp` symbols:** `enif_priv_data`, `enif_alloc`, `enif_free`, `enif_get_long`, `enif_get_ulong`, `enif_make_long`, `enif_make_ulong`, `enif_make_badarg`, `enif_raise_exception`, `enif_has_pending_exception`, `enif_is_exception`, `enif_make_tuple`, `enif_make_list`, etc.
  - **Header-only macros / `static __inline__` (NOT dynamic symbols in `beam.smp`):**
    - `enif_get_int64` -> macro for `enif_get_long`
    - `enif_get_uint64` -> macro for `enif_get_ulong`
    - `enif_make_int64` -> macro for `enif_make_long`
    - `enif_make_uint64` -> macro for `enif_make_ulong`
    - `enif_make_tuple1..9`, `enif_make_list1..9` -> `static __inline__` helpers
    - `enif_make_pid`, `enif_compare_pids`, `enif_select_read`, `enif_select_write`, `enif_select_error` -> `#define` macros

---

## 4. Hema M0 Architecture Diagram

```
Elixir (Mix + ExUnit)
 ├── mix.exs (custom Mix compiler :hema_blood -> runs `blood build --emit cdylib`)
 ├── test/support/native.ex (@on_load -> :erlang.load_nif/2; stubs raise :nif_not_loaded)
 └── priv/native/libhema_native.so  (compiled directly from Blood, zero C code)
        │
        ├── @export("nif_init")          [native/hema_native/erts.blood — private low-level ABI]
        │    ├─ allocates ErlNifFunc[2] + ErlNifEntry via calloc
        │    ├─ binds @c_symbol("hema_nif_identity"), @c_symbol("hema_nif_add"),
        │    │        @c_symbol("hema_nif_load"), @c_symbol("hema_nif_unload")
        │    └─ returns Ptr<ErlNifEntry> to BEAM
        │
        ├── @c_fn("hema_nif_load")       resolves enif_get_long, enif_make_long,
        │                                enif_make_badarg via dlsym(RTLD_DEFAULT, ...)
        │                                into ErtsApi* stored in BEAM priv_data
        ├── @c_fn("hema_nif_unload")     frees ErtsApi* priv_data
        │
        ├── @c_fn("hema_nif_identity")   validates argc/argv; returns argv[0] directly
        └── @c_fn("hema_nif_add")        decodes i64 args via enif_get_long,
             │                           delegates to pure Blood function,
             │                           encodes result via enif_make_long or
             │                           returns enif_make_badarg on error/overflow
             ▼
        [native/hema_native/math.blood — pure typed Blood application logic]
             pub fn add_i64(a: i64, b: i64) -> i64 fails { std.Overflow }
```
