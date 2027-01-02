# hema 0.4.0 benchmarks

On this machine, hema took less time than Rustler on **8 of 11 single-process workloads** and **9 of 13 total workloads** (including 16-process concurrent `xor 1 MB`). It was fastest among all three implementations for word frequencies, joining 10k strings, summing 100k floats, and Collatz, and beat Rustler on `xor 1 MB` (`0.78×` sequential, `0.71×` across 16 processes), `kept counter bump` (`0.87×`), `scale 10k points` (`0.75×`), and splitting 1 MB text (`0.28×`).

Compared to [hema 0.1.0](../bench/results/0.1.0/) and [hema 0.3.0](../bench/results/0.3.0/):
- **`xor 1 MB binary`**: `648 µs` → `250 µs` → **`11.1 µs`** (`58×` faster than 0.1.0; `29%` faster than Rustler)
- **`xor 1 MB binary` (16 processes)**: `1031 µs` → `622 µs` → **`17.9 µs`** (`58×` faster than 0.1.0; `42%` faster than Rustler)
- **`upcase 1 MB binary`**: `1393 µs` → `698 µs` → **`39.7 µs`** (`35×` faster than 0.1.0; within `1.09×` of Rustler)
- **`add (i64 + i64)`**: `0.134 µs` → `0.070 µs` → **`0.046 µs`** (`2.9×` faster; within `6 ns` of Rustler); 16-process `add`: `4.55 µs` → `0.130 µs` → **`0.094 µs`** (`48×` faster)
- **`kept counter bump`**: `0.146 µs` → `0.080 µs` → **`0.060 µs`** (`2.4×` faster; `15%` faster than Rustler)
- **`scale 10k points`**: `4891 µs` → `715 µs` → **`696 µs`** (`7.0×` faster; `33%` faster than Rustler)

The remaining small gaps on `add` (`+6 ns`), `upcase` (`+3.2 µs`), and `kept table lookup` (`155 ns` vs `87 ns`) are driven by Blood `0.0.30`'s per-`@c_fn` `_setjmp` guard and `std.hot` claim/put leasing for cross-thread owned heap values. These results describe this benchmark, not a general ranking.

## How to read the numbers

Each cell is **microseconds per call**, including conversion between BEAM terms and native values. Lower is better. We take Benchee's mean time per call for each round and report the **median of those three means**, not the median of individual calls. The ratio divides hema's time by Rustler's before rounding. A ratio of 0.5 means half the time; 2 means twice the time.

## Sequential

| Workload | hema (µs) | Rustler (µs) | Elixir (µs) | hema/Rustler time ratio |
|---|---:|---:|---:|---:|
| add (i64 + i64) | 0.046 | 0.040 | 0.026 | 1.149 |
| collatz to 100k | 16473.044 | 19072.670 | 35042.351 | 0.864 |
| frequencies of 10k words | 229.746 | 564.384 | 759.990 | 0.407 |
| join 10k words with , | 213.302 | 414.220 | 256.908 | 0.515 |
| kept table lookup | 0.155 | 0.087 | 0.044 | 1.778 |
| scale 10k points | 696.391 | 928.855 | 355.567 | 0.750 |
| split 1 MB text on spaces | 10406.952 | 37591.665 | 5656.639 | 0.277 |
| sum 100k floats | 601.899 | 770.679 | 662.452 | 0.781 |
| upcase 1 MB binary | 39.650 | 36.442 | 41208.679 | 1.088 |
| xor 1 MB binary | 11.139 | 14.359 | 15778.461 | 0.776 |

## Counter (one process)

| Workload | hema (µs) | Rustler (µs) | hema/Rustler time ratio |
|---|---:|---:|---:|
| kept counter bump | 0.060 | 0.069 | 0.871 |

## 16 concurrent processes

| Workload | hema (µs) | Rustler (µs) | hema/Rustler time ratio |
|---|---:|---:|---:|
| add (i64 + i64) | 0.094 | 0.080 | 1.165 |
| xor 1 MB binary | 17.881 | 25.345 | 0.705 |

With 16 callers, Benchee pools timing samples from concurrent BEAM processes. These are per-call times under contention, **not** aggregate operations per second. The measured path includes the harness dispatch.

## What the workloads measure

- **Binary I/O:** XOR and ASCII uppercase use 1,048,576 bytes (0–255 repeated 4,096 times). Both [Rustler](../bench/native/hbench_rust/src/lib.rs) and hema (`:binary_slice` + `{:binary_out, 0}`) borrow the BEAM input binary zero-copy and write uppercase bytes directly into a freshly allocated BEAM binary in a single pass.
- **Text and maps:** The split input is 1,056,000 bytes of ASCII with a trailing space. Rust builds an owned `String` for each field. Join and frequency counting use 10,000 strings with 64 distinct keys. The Rust frequency map reserves capacity for the full input. These are comparisons of the implementations shown, not best-case limits for either language.
- **Numbers and structs:** `add` performs overflow-checked 64-bit addition in both implementations (`std.i64.checked_add` with `fails: :overflow` + `trap_free: true` in hema; checked `+` in Rustler). Sum takes a list of 100,000 floats. Scale reads and returns 10,000 two-field `HBench.Point` structs. Collatz returns the longest stopping time for starting values from 1 through 100,000.
- **Resources:** Construction is outside the timer. Both `table` implementations are immutable (no mutex: `immutable: true` in hema, `ResourceArc<Table>` in Rustler); both counters use a mutex with overflow-checked increments. The Elixir lookup uses a map; there is no Elixir counter row because a local integer would not provide the same shared mutation semantics.

Both NIFs use normal schedulers here to measure the same call path. **Do not copy the long-running cases into request handlers.** Calls that occupy a scheduler for milliseconds can delay other processes. Use an appropriate dirty scheduler or split long work into shorter calls and measure that configuration separately.

## Reproduce

Run from a checkout containing [the standalone benchmark](../bench/) with Blood, Erlang/OTP, Elixir, Hex and Rust/Cargo on `PATH`:

```sh
./bench/run.sh
```

The script builds both NIFs and writes three TSV files to a fresh directory under `bench/results/`. To regenerate the tables from the [recorded round means](../bench/results/0.4.0/) without timing the workloads again, run from the repository root:

```sh
cd bench
mix deps.get
mix run --no-start results/median_test.exs
mix run --no-start results/median.exs results/0.4.0
```

Both paths write `bench/results/median.md`. The renderer rejects missing rounds, duplicate entries and incomplete comparisons. The raw TSV files store nanoseconds, before rounding for display.

- **Host (2027-01-02):** Linux x86-64, Intel Core i5-14400 (6 P-cores and 4 E-cores), 16 online BEAM schedulers, JIT enabled. No CPU pinning. Small differences can change with scheduling and host load.
- **Build:** hema 0.4.0 from this checkout (library source at `c376189`), Blood 0.0.30, Rustler 0.38.0, rustc 1.99.1, OTP 29.1.1, Elixir 1.20.4, Benchee 1.5.1. Both native builds use release mode, with overflow checks enabled in both Blood and Rust. Build time is excluded.
- **Protocol:** Three fresh BEAM runs, each with 1 second of warmup and 2 seconds of measurement per scenario. The [driver](../bench/lib/bench.ex) checks results before timing. [Blood](../bench/native/hbench/work.blood), Rustler and [Elixir](../bench/lib/hbench_elixir.ex) use the same deterministic inputs. No other NIF library was measured.
