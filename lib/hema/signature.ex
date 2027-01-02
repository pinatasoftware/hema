defmodule Hema.Signature do
  @moduledoc """
  Parses Blood function signatures emitted by `blood --json show --sig <fn>` and
  infers Hema NIF specs (`arity`, `args`, `returns`, `fails`, `timeslice`, `send`).

  Supports arbitrary nested generics (`Vec<Option<str>>`, `Map<str, i64>`,
  `Result<i64, str>`, tuples `(str, i64, bool)`), declared Hema `structs:`,
  `enums:`, and `resources:` (distinguishing `mut` resource borrows from
  read-only borrows and resource constructors), plus trailing `timeslice`
  (`i32 -> bool`) and `send` (`(u64, Msg) -> bool`) closures.
  """

  @type param :: %{
          name: String.t(),
          mut?: boolean(),
          move?: boolean(),
          type: String.t()
        }

  @type parsed_sig :: %{
          params: [param()],
          return_type: String.t() | nil,
          needs: [String.t()],
          fails: [String.t()]
        }

  @doc """
  Parses a Blood function signature string (e.g. `"pub fn add(a: i64, b: i64) -> i64 fails { std.Overflow }"`)
  into structured params, return type, needs, and fails.
  """
  @spec parse(String.t()) :: {:ok, parsed_sig()} | {:error, String.t()}
  def parse(sig) when is_binary(sig) do
    sig = String.trim(sig)

    with {:ok, params_str, rest} <- extract_param_list(sig),
         {:ok, params} <- parse_params(params_str),
         {ret_str, effects_str} <- split_return_and_effects(rest) do
      needs = extract_braced_row(effects_str, "needs")
      fails = extract_braced_row(effects_str, "fails")

      {:ok,
       %{
         params: params,
         return_type: ret_str,
         needs: needs,
         fails: fails
       }}
    end
  end

  @doc """
  Infers missing NIF specification options (`arity`, `args`, `returns`, `fails`,
  `timeslice`, `send`) from a Blood function signature string and declared
  `resources:`, `structs:`, and `enums:` specs.

  Explicit user options in `opts` always take precedence over inferred values.
  """
  @spec infer_nif_opts(atom(), integer() | nil, keyword(), String.t(), map()) ::
          {atom(), non_neg_integer(), keyword()}
  def infer_nif_opts(name, explicit_arity, opts, sig_text, type_ctx)
      when is_atom(name) and is_list(opts) and is_binary(sig_text) and is_map(type_ctx) do
    {:ok, parsed} =
      case parse(sig_text) do
        {:ok, p} -> {:ok, p}
        {:error, reason} -> raise ArgumentError, "Failed to parse Blood signature for #{name}: #{reason} (#{inspect(sig_text)})"
      end

    {regular_params, inferred_timeslice, inferred_send} =
      extract_trailing_callbacks(parsed.params, type_ctx)

    timeslice = Keyword.get(opts, :timeslice, inferred_timeslice)
    send_type = Keyword.get(opts, :send, inferred_send)

    inferred_args =
      Enum.map(regular_params, fn param ->
        map_blood_type!(param.type, :arg, param.mut?, type_ctx, name)
      end)

    args = Keyword.get(opts, :args, inferred_args)
    arity = explicit_arity || length(args)

    inferred_fails = map_blood_fails!(parsed.fails, name)

    fails =
      if Keyword.has_key?(opts, :fails) do
        Keyword.get(opts, :fails)
      else
        case inferred_fails do
          [] -> nil
          [single] -> single
          many -> many
        end
      end

    inferred_base_ret =
      case parsed.return_type do
        nil -> :ok
        "()" -> :ok
        rt -> map_blood_type!(rt, :return, false, type_ctx, name)
      end

    returns =
      if Keyword.has_key?(opts, :returns) do
        Keyword.get(opts, :returns)
      else
        has_fails? = fails != nil and fails != []

        if has_fails? and not match?({:result, _, _}, inferred_base_ret) do
          {:result, inferred_base_ret}
        else
          inferred_base_ret
        end
      end

    merged =
      opts
      |> Keyword.put(:args, args)
      |> Keyword.put(:returns, returns)
      |> then(fn kw -> if fails != nil, do: Keyword.put(kw, :fails, fails), else: kw end)
      |> then(fn kw -> if timeslice, do: Keyword.put(kw, :timeslice, true), else: kw end)
      |> then(fn kw -> if send_type != nil, do: Keyword.put(kw, :send, send_type), else: kw end)

    {name, arity, merged}
  end

  @doc """
  Maps a Blood type expression string into a Hema type spec given position (`:arg` or `:return`),
  mutability (`mut?`), and declared `resources`/`structs`/`enums`.
  """
  @spec map_blood_type!(String.t(), :arg | :return, boolean(), map(), atom()) :: term()
  def map_blood_type!(raw_type, pos, mut?, type_ctx, nif_name) do
    type = String.trim(raw_type)

    cond do
      type == "()" ->
        :ok

      type == "i8" -> :i8
      type == "i16" -> :i16
      type == "i32" -> :i32
      type == "i64" -> :i64
      type == "u8" -> :u8
      type == "u16" -> :u16
      type == "u32" -> :u32
      type == "u64" -> :u64
      type == "f64" -> :f64
      type == "bool" -> :bool
      type == "str" -> :string
      type == "[u8]" and pos == :arg and not mut? -> :binary_slice

      String.starts_with?(type, "(") and String.ends_with?(type, ")") ->
        inner = String.slice(type, 1..-2//1)
        elems = split_top_level(inner, ?,) |> Enum.map(&map_blood_type!(&1, pos, false, type_ctx, nif_name))
        {:tuple, elems}

      match?({:ok, "Vec", [_]}, parse_generic(type)) ->
        {:ok, "Vec", [elem]} = parse_generic(type)

        if String.trim(elem) == "u8" do
          :binary
        else
          {:list, map_blood_type!(elem, pos, false, type_ctx, nif_name)}
        end

      match?({:ok, "Option", [_]}, parse_generic(type)) ->
        {:ok, "Option", [inner]} = parse_generic(type)
        {:option, map_blood_type!(inner, pos, false, type_ctx, nif_name)}

      match?({:ok, "Result", [_, _]}, parse_generic(type)) ->
        {:ok, "Result", [ok_t, err_t]} = parse_generic(type)

        {:result, map_blood_type!(ok_t, :return, false, type_ctx, nif_name),
         map_blood_type!(err_t, :return, false, type_ctx, nif_name)}

      match?({:ok, "Map", [_, _]}, parse_generic(type)) ->
        {:ok, "Map", [k_t, v_t]} = parse_generic(type)

        {:map, map_blood_type!(k_t, pos, false, type_ctx, nif_name),
         map_blood_type!(v_t, pos, false, type_ctx, nif_name)}

      true ->
        resolve_named_type!(type, pos, mut?, type_ctx, nif_name)
    end
  end

  # ---- Internal Parsing ----

  defp extract_trailing_callbacks(params, type_ctx) do
    do_extract_trailing(Enum.reverse(params), false, nil, type_ctx)
  end

  defp do_extract_trailing([param | rest], ts, send_t, type_ctx) do
    cond do
      send_t == nil and match?({:ok, _}, parse_send_closure(param.type, type_ctx)) ->
        {:ok, msg_spec} = parse_send_closure(param.type, type_ctx)
        do_extract_trailing(rest, ts, msg_spec, type_ctx)

      not ts and timeslice_closure?(param.type) ->
        do_extract_trailing(rest, true, send_t, type_ctx)

      true ->
        {Enum.reverse([param | rest]), ts, send_t}
    end
  end

  defp do_extract_trailing([], ts, send_t, _type_ctx), do: {[], ts, send_t}

  defp timeslice_closure?(type_str) do
    t = String.trim(type_str)
    Regex.match?(~r/^(\(\s*i32\s*\)|i32)\s*->\s*bool$/, t)
  end

  defp parse_send_closure(type_str, type_ctx) do
    t = String.trim(type_str)

    case Regex.run(~r/^\((.+)\)\s*->\s*bool$/, t) do
      [_, inner] ->
        case split_top_level(inner, ?,) do
          [first, msg_raw] ->
            if String.trim(first) == "u64" do
              {:ok, map_blood_type!(msg_raw, :return, false, type_ctx, :send)}
            else
              :error
            end

          _ ->
            :error
        end

      _ ->
        :error
    end
  end

  defp resolve_named_type!(type, pos, mut?, type_ctx, nif_name) do
    short = type |> String.split(".") |> List.last()

    cond do
      r = find_by_blood_type(Map.get(type_ctx, :resources, []), type, short) ->
        case {pos, mut?} do
          {:return, _} -> {:new_resource, r.name}
          {:arg, true} -> {:resource_mut, r.name}
          {:arg, false} -> {:resource, r.name}
        end

      s = find_by_blood_type(Map.get(type_ctx, :structs, []), type, short) ->
        {:struct, s.name}

      e = find_by_blood_type(Map.get(type_ctx, :enums, []), type, short) ->
        {:enum, e.name}

      true ->
        raise ArgumentError,
              "Hema could not infer type `#{type}` for NIF `#{nif_name}`. " <>
                "Declare it in `resources:`, `structs:`, or `enums:`, or specify `args:`/`returns:` explicitly."
    end
  end

  defp find_by_blood_type(specs, full, short) when is_map(specs) do
    specs |> Map.values() |> find_by_blood_type(full, short)
  end

  defp find_by_blood_type(specs, full, short) when is_list(specs) do
    Enum.find(specs, fn spec ->
      spec.blood_type == full or (spec.blood_type |> String.split(".") |> List.last()) == short
    end)
  end

  defp map_blood_fails!(fails, nif_name) do
    Enum.map(fails, fn raw ->
      case String.trim(raw) do
        "std.Overflow" -> :overflow
        "Overflow" -> :overflow
        "std.NotFound" -> :not_found
        "NotFound" -> :not_found
        "std.sys.IoError" -> :io
        "IoError" -> :io
        "std.Malformed" -> :malformed
        "Malformed" -> :malformed
        other ->
          raise ArgumentError,
                "Hema cannot auto-infer unsupported Blood `fails` type `#{other}` for NIF `#{nif_name}`"
      end
    end)
  end

  defp extract_param_list(sig) do
    case :binary.match(sig, "(") do
      {open_idx, 1} ->
        after_open = binary_part(sig, open_idx + 1, byte_size(sig) - open_idx - 1)
        find_matching_paren_scan(after_open, after_open, 0, 0)

      :nomatch ->
        {:error, "missing parameter list '('"}
    end
  end

  defp find_matching_paren_scan(_orig, <<>>, _depth, _idx),
    do: {:error, "unterminated parameter list ')'"}

  defp find_matching_paren_scan(orig, <<ch, rest::binary>>, depth, idx) do
    case {ch, depth} do
      {?(, d} -> find_matching_paren_scan(orig, rest, d + 1, idx + 1)
      {?), 0} -> {:ok, binary_part(orig, 0, idx), rest}
      {?), d} -> find_matching_paren_scan(orig, rest, d - 1, idx + 1)
      _ -> find_matching_paren_scan(orig, rest, depth, idx + 1)
    end
  end

  defp parse_params(params_str) do
    trimmed = String.trim(params_str)

    if trimmed == "" do
      {:ok, []}
    else
      parsed =
        trimmed
        |> split_top_level(?,)
        |> Enum.map(&parse_single_param!/1)

      {:ok, parsed}
    end
  rescue
    e in ArgumentError -> {:error, Exception.message(e)}
  end

  defp parse_single_param!(raw) do
    s = String.trim(raw)

    case split_top_level_first(s, ?:) do
      {lhs, rhs} ->
        tokens = lhs |> String.trim() |> String.split(~r/\s+/, trim: true)
        mut? = "mut" in tokens
        move? = "move" in tokens
        pname = List.last(tokens) || "_"
        %{name: pname, mut?: mut?, move?: move?, type: String.trim(rhs)}

      :nomatch ->
        raise ArgumentError, "malformed parameter `#{s}`"
    end
  end

  defp split_return_and_effects(rest) do
    s = String.trim(rest)

    if String.starts_with?(s, "->") do
      after_arrow = s |> String.trim_leading("->") |> String.trim_leading()
      {ret_raw, effects_raw} = split_before_effect_keyword(after_arrow)
      {String.trim(ret_raw), String.trim(effects_raw)}
    else
      {nil, s}
    end
  end

  defp split_before_effect_keyword(str) do
    do_split_effects(str, str, 0, 0, 0)
  end

  defp do_split_effects(orig, <<>>, _idx, _pdepth, _adepth), do: {orig, ""}

  defp do_split_effects(orig, bin, idx, pdepth, adepth) do
    if pdepth == 0 and adepth == 0 and
         (Regex.match?(~r/^(needs|fails|where)\s*\{/, bin) or
            Regex.match?(~r/^(needs|fails|where)\b/, bin)) do
      {binary_part(orig, 0, idx), bin}
    else
      <<ch, rest::binary>> = bin

      {np, na} =
        case ch do
          ?( -> {pdepth + 1, adepth}
          ?) -> {max(pdepth - 1, 0), adepth}
          ?< -> {pdepth, adepth + 1}
          ?> -> {pdepth, max(adepth - 1, 0)}
          _ -> {pdepth, adepth}
        end

      do_split_effects(orig, rest, idx + 1, np, na)
    end
  end

  defp parse_generic(type) do
    case :binary.match(type, "<") do
      {idx, 1} ->
        if String.ends_with?(type, ">") do
          head = binary_part(type, 0, idx) |> String.trim() |> String.split(".") |> List.last()
          inner = binary_part(type, idx + 1, byte_size(type) - idx - 2)
          {:ok, head, split_top_level(inner, ?,)}
        else
          :error
        end

      :nomatch ->
        :error
    end
  end

  defp split_top_level(str, sep) do
    do_split_top(str, sep, 0, 0, [], [])
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp do_split_top(<<>>, _sep, _pd, _ad, cur, acc) do
    Enum.reverse([IO.iodata_to_binary(Enum.reverse(cur)) | acc])
  end

  defp do_split_top(<<ch, rest::binary>>, sep, 0, 0, cur, acc) when ch == sep do
    do_split_top(rest, sep, 0, 0, [], [IO.iodata_to_binary(Enum.reverse(cur)) | acc])
  end

  defp do_split_top(<<ch, rest::binary>>, sep, pd, ad, cur, acc) do
    {np, na} =
      case ch do
        ?( -> {pd + 1, ad}
        ?) -> {max(pd - 1, 0), ad}
        ?< -> {pd, ad + 1}
        ?> -> {pd, max(ad - 1, 0)}
        _ -> {pd, ad}
      end

    do_split_top(rest, sep, np, na, [ch | cur], acc)
  end

  defp split_top_level_first(str, sep) do
    do_split_first(str, str, sep, 0, 0, 0)
  end

  defp do_split_first(_orig, <<>>, _sep, _pd, _ad, _idx), do: :nomatch

  defp do_split_first(orig, <<ch, rest::binary>>, sep, 0, 0, idx) when ch == sep do
    {binary_part(orig, 0, idx), rest}
  end

  defp do_split_first(orig, <<ch, rest::binary>>, sep, pd, ad, idx) do
    {np, na} =
      case ch do
        ?( -> {pd + 1, ad}
        ?) -> {max(pd - 1, 0), ad}
        ?< -> {pd, ad + 1}
        ?> -> {pd, max(ad - 1, 0)}
        _ -> {pd, ad}
      end

    do_split_first(orig, rest, sep, np, na, idx + 1)
  end

  defp extract_braced_row(sig, keyword) do
    case Regex.run(~r/\b#{keyword}\s*\{([^}]*)\}/, sig) do
      [_, inner] ->
        inner
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))

      nil ->
        []
    end
  end
end
