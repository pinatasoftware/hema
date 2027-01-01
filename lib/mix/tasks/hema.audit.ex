defmodule Mix.Tasks.Hema.Audit do
  use Mix.Task

  @shortdoc "Audit the current application's compiled Hema bindings"
  @moduledoc """
  Compiles the current application and reads Hema metadata from its BEAM files.
  Discovery does not load modules. Normal compilation can run load hooks.
  Recompile older bindings with `mix compile --force` after upgrading Hema.

      mix hema.audit
      mix hema.audit --fail-on-findings
      mix hema.audit --baseline before.tsv --current after.tsv --tolerance 5

  The report shows boundary types, effective scheduling, Blood target needs,
  known I/O effects and permissions (host layers supplied by Hema). These are
  not package-wide grants. Missing target analysis is marked unknown.
  With `skip_compilation?: true`, scheduling is unknown even for explicit
  schedules because the precompiled library's registration is unverified.
  Copy and blocking warnings are static estimates. Even pure scalar calls
  can block. Measure worst-case inputs and use `:dirty_cpu` for long CPU work.

  Findings are advisory unless `--fail-on-findings` is set. Timing comparison
  independently fails on regressions above the allowed percentage (default
  zero, inclusive limit). Supply both UTF-8 TSV files without headers, one
  row per reported NIF, with its exact identifier, a tab and finite positive
  microseconds per call. Missing, extra, duplicate or invalid rows fail.
  Manual `use Hema` modules without `nifs:` have no signature metadata.
  Each produces a warning and makes coverage incomplete. Both
  `--fail-on-findings` and timing comparison fail in that case.
  Without bindings the task succeeds unless comparing timings.

  From `examples/calc_demo`, run `mix hema.audit`. For a small reproducible
  workload, run this command twice, changing before.tsv to after.tsv for
  the second run, then use the comparison command above.

      mix run -e '
        counter = MyApp.Store.new(0)
        calls = [
          {"MyApp.Store.new/1", fn -> MyApp.Store.new(0) end},
          {"MyApp.Store.get/1", fn -> MyApp.Store.get(counter) end},
          {"MyApp.Store.inc/2", fn -> MyApp.Store.inc(counter, 1) end},
          {"MyCalc.Native.identity/1", fn -> MyCalc.Native.identity(1) end},
          {"MyCalc.Native.add/2", fn -> MyCalc.Native.add(1, 2) end},
          {"MyCalc.Native.add_bang/2", fn -> MyCalc.Native.add_bang(1, 2) end},
          {"MyCalc.Native.risky_div/2", fn -> MyCalc.Native.risky_div(6, 2) end}
        ]
        File.write!("before.tsv", for {id, call} <- calls do
          {us, _} = :timer.tc(fn -> for _ <- 1..10000, do: call.() end)
          [id, 9, to_string(us / 10000), 10]
        end)
      '

  This sample includes loop overhead. Use comparable machines, inputs and
  repeated measurements for CI.
  """

  alias Hema.Audit

  @impl true
  def run(args) do
    opts = options!(args)
    Mix.Task.run("compile")
    {rows, unavailable} = Audit.discover(Mix.Project.compile_path())

    if rows == [] and unavailable == [],
      do: IO.puts("No Hema NIFs found in the current application.")

    for module <- unavailable do
      IO.puts(
        "warning: #{inspect(module)} uses Hema without `nifs:`. Manual NIF signatures are unavailable."
      )
    end

    count =
      Enum.reduce(rows, length(unavailable), fn row, n ->
        {text, warnings} = Audit.Report.render(row)
        IO.puts(text)
        n + length(warnings)
      end)

    coverage = if unavailable == [], do: "", else: " (incomplete coverage)"
    IO.puts("#{length(rows)} NIFs, #{count} static findings#{coverage}")

    if opts[:baseline] do
      if unavailable != [], do: Mix.raise("Cannot compare timings with incomplete NIF coverage")
      Audit.Timings.compare!(Enum.map(rows, & &1.id), opts)
    end

    if opts[:fail_on_findings] && count > 0,
      do: Mix.raise("Hema audit failed with #{count} findings")
  end

  defp options!(args) do
    switches = [
      fail_on_findings: [:boolean, :keep],
      baseline: [:string, :keep],
      current: [:string, :keep],
      tolerance: [:string, :keep]
    ]

    {opts, rest, invalid} = OptionParser.parse(args, strict: switches)

    if rest != [] or invalid != [] or opts != Enum.uniq_by(opts, &elem(&1, 0)) do
      Mix.raise("Invalid or duplicate hema.audit arguments. See mix help hema.audit")
    end

    if Keyword.has_key?(opts, :baseline) != Keyword.has_key?(opts, :current) or
         (opts[:tolerance] != nil and opts[:baseline] == nil) do
      Mix.raise("Timing comparison requires --baseline and --current")
    end

    opts
  end
end
