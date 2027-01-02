defmodule Hema.CodecAtomsTest do
  use ExUnit.Case, async: true

  defp generate do
    nifs = [
      {:convert, 2,
       blood: "demo.ops.convert",
       args: [{:struct, :point}, :bool],
       returns: {:result, :bool, {:option, :i64}}},
      {:checked, 1,
       blood: "demo.ops.checked", args: [:i64], returns: {:result, :i64}, fails: :overflow}
    ]

    structs = [
      {:point,
       blood_type: "demo.ops.Point", elixir_module: Demo.Point, fields: [x: :f64, y: :f64]}
    ]

    enums = [
      {:event,
       blood_type: "demo.ops.Event", variants: [:x, :struct, :elixir_demo_point, {:score, :i64}]}
    ]

    Hema.Codegen.generate(Demo, "demo", nifs, [], %{}, structs, enums)
  end

  test "static terms are resolved once in sorted order with distinct, stable API fields" do
    source = generate()
    assert source == generate()
    [_, load] = String.split(source, "fn hema_gen_load(", parts: 2)
    [load | _] = String.split(load, "priv_slot.write(api_raw)")

    entries =
      Regex.scan(
        ~r/(atom_[a-z0-9_]+): ErtsCall.make_atom\(make_atom_fp, env_raw, c"([^"]+)"\)/,
        load,
        capture: :all_but_first
      )

    names = Enum.map(entries, &List.last/1)
    fields = Enum.map(entries, &hd/1)

    assert names ==
             Enum.sort(
               ~w(Elixir.Demo.Point __struct__ blood_trap elixir_demo_point error false nil no_message ok oom overflow score struct true x y)
             )

    assert fields == Enum.uniq(fields)

    for field <- fields do
      assert source =~ "#{field}: u64"
      assert source =~ "priv const SLOT_#{field}: u64 ="
      assert source =~ "api.read_at(SLOT_#{field})"
    end

    refute source =~ "ErtsCall.make_atom(api.read_at(SLOT_enif_make_atom)"
    assert source =~ "term == api.read_at(SLOT_atom_true)"
    assert source =~ "term == api.read_at(SLOT_atom_x)"
    assert source =~ "make_error_atom_tuple(api, env_raw, api.read_at(SLOT_atom_overflow))"
  end

  test "struct encoders use fixed key and value arrays" do
    source = generate()
    [_, encoder] = String.split(source, "priv fn encode_struct_point(", parts: 2)
    [encoder | _] = String.split(encoder, "\n}")
    refute encoder =~ "LibcAlloc.calloc"
    refute encoder =~ "LibcAlloc.free"
    assert encoder =~
             "let ks: [u64; 3] = [api.read_at(SLOT_atom_struct), api.read_at(SLOT_atom_x), api.read_at(SLOT_atom_y)]"

    assert encoder =~
             "let vs: [u64; 3] = [api.read_at(SLOT_atom_elixir_demo_point), enc_x, enc_y]"
    assert source =~ "@ptr ks: [u64], @ptr vs: [u64]"
  end

  test "ten thousand struct round trips keep process memory stable after GC" do
    user = %Hema.M5User{name: "Ada", age: 36, favorite: :red}
    expected = %Hema.M5User{name: "Ada (vip)", age: 37, favorite: :green}
    :erlang.garbage_collect()
    {:memory, before} = :erlang.process_info(self(), :memory)

    for _ <- 1..10_000 do
      assert Hema.M5Fixture.promote_user(user) === expected
    end

    :erlang.garbage_collect()
    {:memory, current} = :erlang.process_info(self(), :memory)
    assert current - before < 256 * 1024
  end

  test "result, enum payload and ordinary tuple encoders use fixed arrays" do
    source = generate()
    assert source =~ "let arr: [u64; 2] = [tag, payload]"
    assert source =~ "let t_arr: [u64; 2] = [api.read_at(SLOT_atom_score), et_1]"
    assert source =~ "@ptr arr: [u64]"

    tuple =
      Hema.Codegen.generate(Demo, "demo", [
        {:pair, 0, blood: "demo.ops.pair", args: [], returns: {:tuple, [:i64, :bool]}}
      ])

    assert tuple =~ "let hema_out_term_arr: [u64; 2] = [hema_out_term_e0, hema_out_term_e1]"
  end
end
