# hema 0.3.0 benchmarks

On this machine, hema took less time than Rustler on **6 of 11 single-process workloads**. It was fastest among all three implementations for word frequencies, Collatz, and summing 100k floats, and beat Rustler on scaling 10k structs (`0.74×`), joining 10k strings (`0.61×`), and splitting 1 MB text (`0.26×`).

Compared to [hema 0.1.0](../bench/results/0.1.0/), `scale 10k points` fell from `4891 µs` to `715 µs` (`6.8×` faster), 16-process `add` fell from `4.55 µs` to `0.130 µs` (`35×` faster, bringing the Rustler ratio from `56.8×` down to `1.63×`), sequential `add` fell from `0.134 µs` to `0.070 µs`, `kept counter bump` fell from `0.146 µs` to `0.080 µs`, and the 1 MB binary workloads sped up `2.0–2.6×`. Rustler remains fastest on the two large binary workloads because it borrows BEAM binaries zero-copy while hema's `:binary` codec copies into Blood and back. These results describe this benchmark, not a general ranking.

## How to read the numbers

Each cell is **microseconds per call**, including conversion between BEAM terms and native values. Lower is better. We take Benchee's mean time per call for each round and report the **median of those three means**, not the median of individual calls. The ratio divides hema's time by Rustler's before rounding. A ratio of 0.5 means half the time; 2 means twice the time.

## Sequential

| Workload | hema (µs) | Rustler (µs) | Elixir (µs) | hema/Rustler time ratio |
|---|---:|---:|---:|---:|
| add (i64 + i64) | 0.070 | 0.039 | 0.026 | 1.803 |
| collatz to 100k | 15436.412 | 19342.633 | 35651.333 | 0.798 |
| frequencies of 10k words | 267.424 | 584.935 | 739.842 | 0.457 |
| join 10k words with , | 263.047 | 428.424 | 219.103 | 0.614 |
| kept table lookup | 0.139 | 0.090 | 0.045 | 1.534 |
| scale 10k points | 714.995 | 964.944 | 352.495 | 0.741 |
| split 1 MB text on spaces | 9839.992 | 38043.835 | 5687.444 | 0.259 |
| sum 100k floats | 617.685 | 760.527 | 666.777 | 0.812 |
| upcase 1 MB binary | 698.162 | 36.683 | 40966.687 | 19.032 |
| xor 1 MB binary | 249.686 | 14.039 | 15946.823 | 17.786 |

## Counter (one process)

| Workload | hema (µs) | Rustler (µs) | hema/Rustler time ratio |
|---|---:|---:|---:|
| kept counter bump | 0.080 | 0.068 | 1.180 |

## 16 concurrent processes

| Workload | hema (µs) | Rustler (µs) | hema/Rustler time ratio |
|---|---:|---:|---:|
| add (i64 + i64) | 0.130 | 0.080 | 1.632 |
| xor 1 MB binary | 621.622 | 25.441 | 24.434 |

With 16 callers, Benchee pools timing samples from concurrent BEAM processes. These are per-call times under contention, **not** aggregate operations per second. The measured path includes the harness dispatch. In particular, `add` is not an isolated measurement of hema's trap handling.

## What the workloads measure

- **Binary I/O:** XOR and ASCII uppercase use 1,048,576 bytes (0–255 repeated 4,096 times). [Rustler](../bench/native/hbench_rust/src/lib.rs) borrows the input and writes uppercase bytes directly into an `OwnedBinary`. The hema `:binary` codec copies input into a Blood `Vec<u8>` via `memcpy` and copies a returned vector into a BEAM binary via `memcpy`. The result includes that difference in data movement.
- **Text and maps:** The split input is 1,056,000 bytes of ASCII with a trailing space. Rust builds an owned `String` for each field. Join and frequency counting use 10,000 strings with 64 distinct keys. The Rust frequency map reserves capacity for the full input. These are comparisons of the implementations shown, not best-case limits for either language.
- **Numbers and structs:** Sum takes a list of 100,000 floats. Scale reads and returns 10,000 two-field `HBench.Point` structs. Collatz returns the longest stopping time for starting values from 1 through 100,000. Only the last workload does substantial computation with scalar input and output.
- **Resources:** Construction is outside the timer. The hema owned table uses a mutex around access; the Rust table is immutable behind `ResourceArc`. Both native counters use a mutex. The Elixir lookup uses a map; there is no Elixir counter row because a local integer would not provide the same shared mutation semantics.

Both NIFs use normal schedulers here to measure the same call path. **Do not copy the long-running cases into request handlers.** Calls that occupy a scheduler for milliseconds can delay other processes. Use an appropriate dirty scheduler or split long work into shorter calls and measure that configuration separately.

## Reproduce

Run from a checkout containing [the standalone benchmark](../bench/) with Blood, Erlang/OTP, Elixir, Hex and Rust/Cargo on `PATH`:

```sh
./bench/run.sh
```

The script builds both NIFs and writes three TSV files to a fresh directory under `bench/results/`. To regenerate the tables from the [recorded round means](../bench/results/0.3.0/) without timing the workloads again, run from the repository root:

```sh
cd bench
mix deps.get
mix run --no-start results/median_test.exs
mix run --no-start results/median.exs results/0.3.0
```

Both paths write `bench/results/median.md`. The renderer rejects missing rounds, duplicate entries and incomplete comparisons. The raw TSV files store nanoseconds, before rounding for display.

- **Host (2027-01-02):** Linux x86-64, Intel Core i5-14400 (6 P-cores and 4 E-cores), 16 online BEAM schedulers, JIT enabled. No CPU pinning. Small differences can change with scheduling and host load.
- **Build:** hema 0.3.0 from this checkout (library source at `eda51a2`), Blood 0.0.24, Rustler 0.38.0, rustc 1.99.1, OTP 29.1.1, Elixir 1.20.4, Benchee 1.5.1. Both native builds use release mode, with overflow checks enabled in Rust. Build time is excluded.
- **Protocol:** Three fresh BEAM runs, each with 1 second of warmup and 2 seconds of measurement per scenario. The [driver](../bench/lib/bench.ex) checks results before timing. [Blood](../bench/native/hbench/work.blood), Rustler and [Elixir](../bench/lib/hbench_elixir.ex) use the same deterministic inputs. No other NIF library was measured.
