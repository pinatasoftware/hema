defmodule Bench do
  @moduledoc """
  hema against the same functions in Rustler (and in pure Elixir, for context).

  Each workload is a Benchee *input* and each implementation a *function*, so
  every table compares the implementations on identical inputs. Run with
  `bench/run.sh` (three rounds; medians are written to `bench/results/median.md`)
  or call `Bench.run/1` with a fresh TSV path.
  """

  @config [
    time: 2,
    warmup: 1,
    formatters: [{Benchee.Formatters.Console, [extended_statistics: false]}]
  ]

  # Deterministic inputs, built once per run.
  defmodule Inputs do
    defstruct [
      :a,
      :b,
      :floats,
      :bin_1m,
      :points,
      :k,
      :text_1m,
      :words_10k,
      :lookup_word,
      :collatz_limit
    ]

    def build do
      lcg = fn i -> rem(i * 7919 + 13, 10_000) end

      %__MODULE__{
        a: 20,
        b: 22,
        floats: Enum.map(0..99_999, fn i -> lcg.(i) / 10_000 end),
        bin_1m: :binary.copy(:binary.list_to_bin(Enum.to_list(0..255)), 4096),
        points:
          Enum.map(0..9999, fn i ->
            %HBench.Point{x: lcg.(i) / 10_000, y: lcg.(i + 1) / 10_000}
          end),
        k: 1.5,
        text_1m: String.duplicate("the quick brown fox jumps over the lazy dog ", 24_000),
        words_10k: Enum.map(0..9999, fn i -> "word-#{rem(i * 31 + 7, 64)}" end),
        lookup_word: "word-17",
        collatz_limit: 100_000
      }
    end

    @doc "The shared workloads as Benchee inputs (tagged tuples)."
    def workloads(inputs) do
      %{
        "add (i64 + i64)" => {:add, inputs.a, inputs.b},
        "sum 100k floats" => {:sum, inputs.floats},
        "xor 1 MB binary" => {:xor, inputs.bin_1m},
        "scale 10k points" => {:scale, inputs.points, inputs.k},
        "split 1 MB text on spaces" => {:words, inputs.text_1m},
        "upcase 1 MB binary" => {:upcase, inputs.bin_1m},
        "join 10k words with ," => {:join, inputs.words_10k},
        "frequencies of 10k words" => {:frequencies, inputs.words_10k},
        "collatz to 100k" => {:collatz, inputs.collatz_limit},
        "kept table lookup" => {:table_lookup, inputs.words_10k, inputs.lookup_word}
      }
    end
  end

  def groups(inputs) do
    workloads = Inputs.workloads(inputs)
    native = ["hema", "Rustler"]

    [
      {"sequential", 1, native ++ ["Elixir"], workloads},
      {"counter", 1, native, %{"kept counter bump" => {:counter_bump}}},
      {"parallel16", 16, native, Map.take(workloads, ["add (i64 + i64)", "xor 1 MB binary"])}
    ]
  end

  def run(path) do
    IO.puts(
      "schedulers=#{:erlang.system_info(:schedulers_online)} OTP=#{:erlang.system_info(:otp_release)} Elixir=#{System.version()} path=#{path}"
    )

    inputs = Inputs.build()
    verify(inputs)
    jobs = functions(inputs.words_10k)

    rows =
      for {group, parallel, names, workloads} <- groups(inputs) do
        suite =
          Benchee.run(Map.take(jobs, names), @config ++ [inputs: workloads, parallel: parallel])

        for scenario <- suite.scenarios do
          [
            group,
            "\t",
            scenario.job_name,
            "\t",
            scenario.input_name,
            "\t",
            to_string(scenario.run_time_data.statistics.average),
            "\n"
          ]
        end
      end

    File.write!(path, [Bench.Results.header(), "\n", rows], [:exclusive])
  end

  def verify(inputs) do
    jobs = functions(inputs.words_10k)

    for {group, _, names, workloads} <- groups(inputs), {label, input} <- workloads do
      results = Enum.map(names, fn name -> Map.fetch!(jobs, name).(input) end)

      unless length(Enum.uniq(results)) == 1,
        do: raise("implementations disagree on #{group}: #{label}")
    end

    IO.puts("Verified all workloads against Rustler and, except for the counter, Elixir.")
  end

  defp functions(words) do
    table_hema = HBench.table_new(words)
    table_rust = HBenchRust.table_new(words)
    table_elixir = Enum.frequencies(words)
    counter_hema = HBench.counter_new(0)
    counter_rust = HBenchRust.counter_new(0)

    hema = fn
      {:add, a, b} -> HBench.add(a, b)
      {:sum, xs} -> HBench.sum(xs)
      {:xor, b} -> HBench.xor(b)
      {:scale, ps, k} -> HBench.scale(ps, k)
      {:words, t} -> HBench.words(t)
      {:upcase, b} -> HBench.upcase(b)
      {:join, ps} -> HBench.join(ps)
      {:frequencies, ws} -> HBench.frequencies(ws)
      {:collatz, n} -> HBench.collatz(n)
      {:table_lookup, _, w} -> HBench.table_lookup(table_hema, w)
      {:counter_bump} -> HBench.counter_bump(counter_hema, 1)
    end

    rust = fn
      {:add, a, b} -> HBenchRust.add(a, b)
      {:sum, xs} -> HBenchRust.sum(xs)
      {:xor, b} -> HBenchRust.xor(b)
      {:scale, ps, k} -> HBenchRust.scale(ps, k)
      {:words, t} -> HBenchRust.words(t)
      {:upcase, b} -> HBenchRust.upcase(b)
      {:join, ps} -> HBenchRust.join(ps)
      {:frequencies, ws} -> HBenchRust.frequencies(ws)
      {:collatz, n} -> HBenchRust.collatz(n)
      {:table_lookup, _, w} -> HBenchRust.table_lookup(table_rust, w)
      {:counter_bump} -> HBenchRust.counter_bump(counter_rust, 1)
    end

    elixir = fn
      {:add, a, b} -> HBench.Elixir.add(a, b)
      {:sum, xs} -> HBench.Elixir.sum(xs)
      {:xor, b} -> HBench.Elixir.xor(b)
      {:scale, ps, k} -> HBench.Elixir.scale(ps, k)
      {:words, t} -> HBench.Elixir.words(t)
      {:upcase, b} -> HBench.Elixir.upcase(b)
      {:join, ps} -> HBench.Elixir.join(ps)
      {:frequencies, ws} -> HBench.Elixir.frequencies(ws)
      {:collatz, n} -> HBench.Elixir.collatz(n)
      {:table_lookup, _, w} -> Map.fetch!(table_elixir, w)
    end

    %{"hema" => hema, "Rustler" => rust, "Elixir" => elixir}
  end
end
