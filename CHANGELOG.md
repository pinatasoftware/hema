# Changelog

All notable changes to Hema are documented here.

## 0.4.0 (2027-01-02)

### Toolchain

- **Upgraded to Blood `0.0.30`:** Updated CI (Linux x86_64, Linux arm64, macOS arm64), `mix hema.new` default toolchain, manifests, and tests from Blood `0.0.24` to `0.0.30`.

### Performance & New Features

- **Zero-copy binary slices & direct output binaries:** Added `:binary_slice` (auto-inferred from Blood `[u8]`), `:iolist_slice`, and `{:binary_out, arg_idx}` (allocates the BEAM output binary upfront and passes `mut [u8]` directly into Blood with zero extra copy). `xor 1 MB` drops from `250 µs` to `11.1 µs` (`22×` faster, `0.78×` of Rustler; 16-proc `xor 1 MB` drops from `622 µs` to `17.9 µs`, `0.71×` of Rustler), and `upcase 1 MB` drops from `698 µs` to `39.7 µs` (`18×` faster).
- **Pointer-based `ErtsApi` table (`Ptr<u64>` + `SLOT_*` offsets):** Eliminates the per-call 504+ byte `ErtsApi` struct copy across all NIF wrappers and codecs.
- **Lock-free `immutable: true` resources:** Resources marked `immutable: true` omit `ErlNifMutex` creation, locking, unlocking, and destruction (enforcing at compile time that no NIF binds `{:resource_mut, _}`). `owned: true, immutable: true` resources claim safely via `std.hot.try_box_claim`.
- **Single-boundary `trap_free: true` fast path:** Opt-in option for provably non-trapping Blood functions (e.g., functions using checked `fails:` effects instead of trapping arithmetic) that inlines the NIF directly into a single `@c_fn` without an inner trampoline or `cdylib_last_trap()` check, plus a `<= 64 B` stack-buffer fast path for single `:binary_slice` NIFs. `add (i64 + i64)` drops from `70 ns` to `46 ns` (`94 ns` across 16 processes), and `kept counter bump` drops from `80 ns` to `60 ns` (`0.87×` of Rustler).

## 0.3.0 (2027-01-02)

### Performance

- **Exclusively owned API slot page:** Eliminates per-call `dlsym("enif_priv_data")` serialization by publishing the `ErtsApi` pointer in a 64 KiB-aligned slot page reserved via `MAP_FIXED_NOREPLACE` (Linux) or non-fixed `mmap` hint (macOS) and sized via `getpagesize()`. Any occupied or misaligned address falls back cleanly to `dlsym` without touching existing mappings. 16-process `add` drops from `4.55 µs` to `0.130 µs` (`35×` faster); sequential `add` drops from `0.134 µs` to `0.070 µs`.
- **Deferred outer-wrapper `ErtsApi` copy:** Outer NIF wrappers now materialize `ErtsApi` only on the trap path.
- **Bulk `memcpy` for binary, iolist, string, and trap-message codecs:** `decode_binary` and `decode_iolist` copy payloads larger than 32 bytes in bulk with `memcpy` (keeping the byte loop for `<= 32` bytes), while `encode_binary`, `encode_string`, and trap messages copy in bulk via `memcpy`. 1 MB binary workloads are `2.0–2.6×` faster.
- **Cached static codec atoms & stack-allocated struct/tuple encoding:** Resolves static struct keys, module names, enum tags, failure reasons, and shared scalar atoms once in `load` and stores their terms in `ErtsApi`. Fixed-size tuples, struct maps, and trap tuples now build on the stack via `make_tuple_from_slice` / `make_map_from_slice` with zero per-call `calloc`/`free`. `scale 10k points` drops from `4.89 ms` to `0.715 ms` (`6.8×` faster, `0.74×` of Rustler).

### Upgrade notes

- Existing Blood `package.blood` manifests must add `"getpagesize"`, `"memcpy"`, `"mmap"`, and `"munmap"` to `ffi.symbols` (see `Hema.Codegen.required_ffi_symbols/0`). `mix hema.new` now renders `ffi.symbols` directly from `Hema.Codegen.required_ffi_symbols/0`.

## 0.2.0 (2027-01-01)

- Added `mix hema.audit` to inspect compiled Hema NIF bindings, scheduling, copies, and timing regressions.
- Added calibrated CPU dispatch and bounded cooperative yielding (`Hema.Scheduler`).
- Added demand-driven typed event streaming (`Hema.Stream`).
- Published initial benchmark harness and three-round comparison against Rustler and Elixir.
- Excluded native build artifacts from Hex releases.

## 0.1.0 (2026-12-31)

- Initial MIT-licensed release: pure-Blood BEAM NIF registration, codecs, BEAM resources (inline `Copy` and `owned: true`), nested `@c_fn` trap firewall, automatic Blood signature and effect inference, incremental Mix compilation, `mix hema.new` / `mix hema.clean`, and Linux `x86_64`, Linux `arm64`, and macOS `arm64` support.
