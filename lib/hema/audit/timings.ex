defmodule Hema.Audit.Timings do
  @moduledoc false

  def compare!([], _), do: Mix.raise("Cannot compare timings without Hema NIFs")

  def compare!(ids, opts) do
    tolerance = number!(opts[:tolerance] || "0", "--tolerance", true)
    baseline = read!(opts[:baseline], ids)
    current = read!(opts[:current], ids)

    regressions =
      for id <- ids, regression?(current[id], baseline[id], tolerance) do
        "#{id} regression: #{baseline[id].text} -> #{current[id].text} us/call"
      end

    if regressions != [], do: Mix.raise(Enum.join(regressions, "\n"))
    IO.puts("Hema timings passed (#{tolerance.text}% tolerance)")
  end

  defp read!(path, ids) do
    samples =
      path
      |> File.stream!()
      |> Stream.with_index(1)
      |> Enum.reduce(%{}, fn {line, n}, acc ->
        case :binary.split(String.trim_trailing(line, "\n") |> String.trim_trailing("\r"), "\t") do
          [id, value] ->
            if Map.has_key?(acc, id), do: Mix.raise("#{path}:#{n} duplicate NIF #{inspect(id)}")
            Map.put(acc, id, number!(value, "#{path}:#{n}", false))

          _ ->
            Mix.raise("#{path}:#{n} expected NIF and us/call separated by a tab")
        end
      end)

    keys = Enum.sort(Map.keys(samples))

    if keys != ids,
      do: Mix.raise("#{path} missing #{inspect(ids -- keys)}, unexpected #{inspect(keys -- ids)}")

    samples
  rescue
    e in File.Error -> Mix.raise(Exception.message(e))
  end

  # Cross-multiply decimal values so an exact tolerance boundary passes.
  defp regression?(now, base, pct) do
    now.n * base.d * 100 * pct.d > base.n * now.d * (100 * pct.d + pct.n)
  end

  defp number!(text, source, allow_zero) do
    case Float.parse(text) do
      {value, ""} when value > 0 ->
        [mantissa | exponent] = String.split(text, ["e", "E"])
        [whole | fraction] = String.split(mantissa, ".")
        digits = List.first(fraction, "")
        scale = byte_size(digits) - String.to_integer(List.first(exponent, "0"))
        n = String.to_integer(whole <> digits) * Integer.pow(10, max(0, -scale))
        %{text: text, n: n, d: Integer.pow(10, max(0, scale))}

      {+0.0, ""} when allow_zero ->
        if not Regex.match?(~r/^0+(?:[.]0+)?$/, text), do: Mix.raise("Invalid tolerance")
        %{text: text, n: 0, d: 1}

      _ ->
        Mix.raise("Invalid number at #{source}: #{inspect(text)}")
    end
  end
end
