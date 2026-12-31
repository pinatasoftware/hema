# hema 0.1.0 benchmarks

On this machine, hema took less time than Rustler on **5 of 11 single-process workloads**. It was fastest among all three implementations for word frequencies, joining strings and Collatz. Elixir beat both NIFs on splitting text, despite hema taking only 28% of Rustler’s time there.

Rustler was fastest on the two large binary workloads. For XOR, hema took 648 µs per call versus 14 µs for Rustler. The gap also widened for small calls under contention: with 16 processes, adding two integers took 4.55 µs per call in hema versus 0.08 µs in Rustler. These results describe this benchmark, not a general ranking.

## How to read the numbers

Each cell is **microseconds per call**, including conversion between BEAM terms and native values. Lower is better. We take Benchee's mean time per call for each round and report the **median of those three means**, not the median of individual calls. The ratio divides hema's time by Rustler's before rounding. A ratio of 0.5 means half the time; 2 means twice the time.

## Sequential

| Workload | hema (µs) | Rustler (µs) | Elixir (µs) | hema/Rustler time ratio |
|---|---:|---:|---:|---:|
| add (i64 + i64) | 0.134 | 0.039 | 0.026 | 3.463 |
| collatz to 100k | 15397.457 | 18819.447 | 34833.017 | 0.818 |
| frequencies of 10k words | 223.448 | 545.645 | 748.417 | 0.410 |
| join 10k words with , | 244.794 | 383.733 | 257.103 | 0.638 |
| kept table lookup | 0.205 | 0.087 | 0.045 | 2.373 |
| scale 10k points | 4890.847 | 892.732 | 350.409 | 5.479 |
| split 1 MB text on spaces | 10462.006 | 37083.621 | 5553.182 | 0.282 |
| sum 100k floats | 621.445 | 771.329 | 613.297 | 0.806 |
| upcase 1 MB binary | 1393.239 | 36.329 | 40112.255 | 38.351 |
| xor 1 MB binary | 648.403 | 14.190 | 15785.190 | 45.696 |

## Counter (one process)

| Workload | hema (µs) | Rustler (µs) | hema/Rustler time ratio |
|---|---:|---:|---:|
| kept counter bump | 0.146 | 0.070 | 2.086 |

## 16 concurrent processes

| Workload | hema (µs) | Rustler (µs) | hema/Rustler time ratio |
|---|---:|---:|---:|
| add (i64 + i64) | 4.547 | 0.080 | 56.807 |
| xor 1 MB binary | 1030.987 | 24.316 | 42.400 |

With 16 callers, Benchee pools timing samples from concurrent BEAM processes. These are per-call times under contention, **not** aggregate operations per second. The measured path includes the harness dispatch. In particular, `add` is not an isolated measurement of hema's trap handling.

## What the workloads measure

- **Binary I/O:** XOR and ASCII uppercase use 1,048,576 bytes (0–255 repeated 4,096 times). [Rustler](../bench/native/hbench_rust/src/lib.rs) borrows the input and writes uppercase bytes directly into an `OwnedBinary`. The hema `:binary` codec copies input into a Blood `Vec<u8>` and copies a returned vector into a BEAM binary. The result includes that difference in data movement.
- **Text and maps:** The split input is 1,056,000 bytes of ASCII with a trailing space. Rust builds an owned `String` for each field. Join and frequency counting use 10,000 strings with 64 distinct keys. The Rust frequency map reserves capacity for the full input. These are comparisons of the implementations shown, not best-case limits for either language.
- **Numbers and structs:** Sum takes a list of 100,000 floats. Scale reads and returns 10,000 two-field `HBench.Point` structs. Collatz returns the longest stopping time for starting values from 1 through 100,000. Only the last workload does substantial computation with scalar input and output.
- **Resources:** Construction is outside the timer. The hema owned table uses a mutex around access; the Rust table is immutable behind `ResourceArc`. Both native counters use a mutex. The Elixir lookup uses a map; there is no Elixir counter row because a local integer would not provide the same shared mutation semantics.

Both NIFs use normal schedulers here to measure the same call path. **Do not copy the long-running cases into request handlers.** Calls that occupy a scheduler for milliseconds can delay other processes. Use an appropriate dirty scheduler or split long work into shorter calls and measure that configuration separately.

## Reproduce

Run from a checkout containing [the standalone benchmark](../bench/) with Blood, Erlang/OTP, Elixir, Hex and Rust/Cargo on `PATH`:

```sh
./bench/run.sh
```

The script builds both NIFs and writes three TSV files to a fresh directory under `bench/results/`. To regenerate the tables from the [recorded round means](../bench/results/0.1.0/) without timing the workloads again, run from the repository root:

```sh
cd bench
mix deps.get
mix run --no-start results/median_test.exs
mix run --no-start results/median.exs results/0.1.0
```

Both paths write `bench/results/median.md`. The renderer rejects missing rounds, duplicate entries and incomplete comparisons. The raw TSV files store nanoseconds, before rounding for display.

- **Host (2026-12-31):** Linux x86-64, Intel Core i5-14400 (6 P-cores and 4 E-cores), 16 online BEAM schedulers, JIT enabled. No CPU pinning. Small differences can change with scheduling and host load.
- **Build:** hema 0.1.0 from this checkout (library source at `89da5bd`), Blood 0.0.24, Rustler 0.38.0, rustc 1.99.1, OTP 29.1.1, Elixir 1.20.4, Benchee 1.5.1. Both native builds use release mode, with overflow checks enabled in Rust. Build time is excluded.
- **Protocol:** Three fresh BEAM runs, each with 1 second of warmup and 2 seconds of measurement per scenario. The [driver](../bench/lib/bench.ex) checks results before timing. [Blood](../bench/native/hbench/work.blood), Rustler and [Elixir](../bench/lib/hbench_elixir.ex) use the same deterministic inputs. No other NIF library was measured.