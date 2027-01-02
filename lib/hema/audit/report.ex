defmodule Hema.Audit.Report do
  @moduledoc false
  alias Hema.Effects

  def render(row) do
    costs =
      for {label, types} <- [
            {"in", row[:args] || []},
            {"out", [row[:returns] || :term]},
            {"send", [row[:send]]}
          ],
          types != [nil] do
        {label, Enum.flat_map(types, &cost(&1, row.types)) |> Enum.uniq()}
      end

    copies =
      Enum.map_join(costs, "; ", fn {label, items} ->
        label <>
          ": " <>
          if(items == [], do: "no bulk copy", else: Enum.map_join(items, ", ", &elem(&1, 1)))
      end)

    risks = for {_, items} <- costs, {risk, _} <- items, do: risk
    warnings = findings(row, risks)

    lines =
      [
        "#{row.id} #{signature(row)} schedule=#{inspect(row.schedule)}",
        "  " <> effects(row.needs),
        "  copies: " <> copies
      ] ++ Enum.map(warnings, &("  warning: " <> &1))

    {Enum.join(lines, "\n"), warnings}
  end

  defp signature(%{kind: :identity}), do: "(:term) -> :term"
  defp signature(%{kind: :thread_type}), do: "() -> :i32 (thread_type)"

  defp signature(row) do
    args = Enum.map_join(row.args, ", ", &inspect(&1, limit: :infinity))
    send = if row.send, do: " send=#{inspect(row.send, limit: :infinity)}", else: ""

    "#{row.blood}(#{args}) -> #{inspect(row.returns, limit: :infinity)} fails=#{inspect(row.fails)} timeslice=#{row.timeslice}#{send}"
  end

  defp effects(:unknown), do: "needs=unknown io=unknown permissions=unknown"

  defp effects(needs) do
    "needs=#{inspect(needs)} io=#{inspect(Enum.filter(needs, &Effects.io_effect?/1))} permissions=#{inspect(Effects.layers_for_needs(needs))}"
  end

  defp findings(row, risks) do
    io = row.needs != :unknown and Enum.any?(row.needs, &Effects.io_effect?/1)

    for {true, message} <- [
          {row.schedule == :unknown,
           "Scheduling unavailable. Verify the precompiled library's NIF registration."},
          {row.needs == :unknown,
           "Effects unavailable. Check blood show --sig #{row[:blood]} and recompile."},
          {io and row.schedule != :dirty_io,
           "I/O may block this scheduler. Use schedule: :dirty_io or :auto."},
          {row.schedule == :normal and :bulk in risks,
           "Size-dependent conversion may block a normal scheduler. Bound payload sizes or use schedule: :dirty_cpu for heavy conversion."},
          {row.schedule == :normal and :lock in risks,
           "Resource mutex contention may block a normal scheduler. Shorten critical sections and measure wait time."}
        ],
        do: message
  end

  defp cost(type, _) when type in [:binary, :string], do: [{:bulk, "#{type} bytes copied"}]
  defp cost(:binary_slice, _), do: [{:fixed, "zero-copy binary slice"}]
  defp cost(:iolist_slice, _), do: [{:fixed, "zero-copy binary or flattened iolist slice"}]
  defp cost(:iolist, _), do: [{:bulk, "iolist flattening possible and bytes copied"}]
  defp cost(type, _) when type in [:atom, :existing_atom], do: [{:fixed, "atom name conversion"}]
  defp cost({:subbinary, index}, _), do: [{:fixed, "zero-copy slice of argv[#{index}]"}]
  defp cost({:binary_out, index}, _), do: [{:fixed, "direct output binary sized from argv[#{index}]"}]
  defp cost({:new_resource, _}, _), do: [{:fixed, "resource allocation"}]
  defp cost({kind, _}, _) when kind in [:resource, :resource_mut], do: [{:lock, "resource mutex"}]
  defp cost({:list, elem}, types), do: [{:bulk, "list traversal and rebuild"} | cost(elem, types)]

  defp cost({:map, k, v}, types),
    do: [{:bulk, "map traversal and rebuild"} | cost(k, types) ++ cost(v, types)]

  defp cost({kind, _} = key, types) when kind in [:struct, :enum] do
    {children, rest} = Map.pop(types, key, [])
    [{:fixed, "#{kind} conversion"} | Enum.flat_map(children, &cost(&1, rest))]
  end

  defp cost({:tuple, fields}, types),
    do: [{:fixed, "tuple conversion"} | Enum.flat_map(fields, &cost(&1, types))]

  defp cost({tag, value}, types) when tag in [:option, :result], do: cost(value, types)
  defp cost({:result, ok, error}, types), do: cost(ok, types) ++ cost(error, types)
  defp cost(_, _), do: []
end
