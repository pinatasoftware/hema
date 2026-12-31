defmodule Bench.Results do
  @header "group\tjob_name\tinput_name\taverage_ns"
  @files ~w(round-1.tsv round-2.tsv round-3.tsv)

  def header, do: @header

  def render(dir) do
    files = File.ls!(dir) |> Enum.filter(&String.ends_with?(&1, ".tsv")) |> Enum.sort()

    if files != @files,
      do: raise(ArgumentError, "expected exactly #{Enum.join(@files, ", ")} in #{dir}")

    groups = Bench.groups(%Bench.Inputs{})

    expected =
      for {group, _, jobs, inputs} <- groups,
          job <- jobs,
          input <- Map.keys(inputs),
          into: MapSet.new(),
          do: {group, job, input}

    rounds = Enum.map(files, &read_round(Path.join(dir, &1), expected))

    [
      "Median of three round averages in µs per call. A hema/Rustler time ratio below 1 means hema was faster.\n\n",
      for {group, parallel, jobs, inputs} <- groups do
        title =
          case group do
            "sequential" -> "Sequential"
            "counter" -> "Counter (one process)"
            "parallel16" -> "#{parallel} concurrent processes"
          end

        [
          "## #{title}\n\n",
          "| Workload | ",
          Enum.map(jobs, &"#{&1} (µs) | "),
          "hema/Rustler time ratio |\n",
          "|---|",
          String.duplicate("---:|", length(jobs) + 1),
          "\n",
          for input <- Enum.sort(Map.keys(inputs)) do
            times =
              Map.new(jobs, fn job ->
                values = Enum.map(rounds, &Map.fetch!(&1, {group, job, input}))
                [_, median, _] = Enum.sort(values)
                {job, median}
              end)

            ratio = times["hema"] / times["Rustler"]

            [
              "| #{input} | ",
              Enum.map(jobs, &"#{format(times[&1] / 1000)} | "),
              format(ratio),
              " |\n"
            ]
          end,
          "\n"
        ]
      end
    ]
  end

  defp read_round(path, expected) do
    [header | rows] = File.read!(path) |> String.trim_trailing("\n") |> String.split("\n")
    if header != @header, do: raise(ArgumentError, "invalid header in #{path}")

    cells =
      Enum.reduce(rows, %{}, fn row, cells ->
        with [group, job, input, ns] <- String.split(row, "\t"),
             {value, ""} when value > 0 <- Float.parse(ns) do
          key = {group, job, input}

          if Map.has_key?(cells, key),
            do: raise(ArgumentError, "duplicate #{inspect(key)} in #{path}")

          Map.put(cells, key, value)
        else
          _ -> raise ArgumentError, "invalid row in #{path}: #{row}"
        end
      end)

    if MapSet.new(Map.keys(cells)) != expected,
      do: raise(ArgumentError, "missing or unexpected cells in #{path}")

    cells
  end

  defp format(value), do: :erlang.float_to_binary(value, decimals: 3)
end
