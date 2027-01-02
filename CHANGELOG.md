# Changelog

All notable changes to Hema are documented here.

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
