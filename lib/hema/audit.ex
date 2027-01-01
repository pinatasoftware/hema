defmodule Hema.Audit do
  @moduledoc false

  alias Hema.{Codegen, Effects}

  def metadata(specs, analyses, structs, enums) do
    types =
      Map.new(
        Codegen.normalize_structs!(structs),
        &{{:struct, &1.name}, Keyword.values(&1.fields)}
      )

    variants =
      Map.new(
        Codegen.normalize_enums!(enums),
        &{{:enum, &1.name}, Enum.flat_map(&1.variants, fn v -> v.payloads end)}
      )

    rows =
      Enum.map(specs, fn spec ->
        blood = spec[:blood]

        row =
          Map.take(spec, [
            :name,
            :arity,
            :kind,
            :blood,
            :args,
            :returns,
            :fails,
            :send,
            :timeslice
          ])

        analysis = analyses[blood]

        effects =
          cond do
            analysis -> analysis.needs
            blood -> :unknown
            true -> []
          end

        schedule =
          if is_nil(analyses) do
            :unknown
          else
            {schedule, _} = Effects.resolve_schedule(spec.schedule, blood, spec.name, analysis)
            schedule
          end

        Map.merge(row, %{schedule: schedule, needs: effects})
      end)

    %{bindings: rows, types: Map.merge(types, variants)}
  end

  def discover(dir) do
    modules =
      for file <- File.ls!(dir) |> Enum.sort(),
          String.ends_with?(file, ".beam"),
          {:ok, {module, [attributes: attrs]}} =
            :beam_lib.chunks(String.to_charlist(Path.join(dir, file)), [:attributes]),
          data <- Keyword.get(attrs, :hema_audit, []),
          do: {module, data}

    unavailable = for {module, :unavailable} <- modules, do: module

    rows =
      for {module, %{bindings: bindings, types: types}} <- modules, row <- bindings do
        Map.merge(row, %{id: "#{inspect(module)}.#{row.name}/#{row.arity}", types: types})
      end

    {Enum.sort_by(rows, & &1.id), unavailable}
  end
end
