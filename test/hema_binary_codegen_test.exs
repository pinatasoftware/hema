defmodule Hema.BinaryCodegenTest do
  use ExUnit.Case, async: true

  setup do
    source =
      Hema.Codegen.generate(
        Hema.BinaryFixture,
        "binary_fixture",
        [
          {:echo, 1, blood: "binary_fixture.ops.echo", args: [:binary], returns: :binary},
          {:flatten, 1, blood: "binary_fixture.ops.flatten", args: [:iolist], returns: :binary},
          {:greet, 1, blood: "binary_fixture.ops.greet", args: [:string], returns: :string}
        ],
        [],
        %{},
        [],
        []
      )

    %{source: source}
  end

  defp body(source, declaration) do
    [_, rest] = String.split(source, declaration, parts: 2)
    hd(String.split(rest, "\n}", parts: 2))
  end

  test "binary codecs copy in bulk through LibcAlloc", %{source: source} do
    service = body(source, "extern service LibcAlloc")
    decode = body(source, "priv fn decode_binary(")
    decode_iolist = body(source, "priv fn decode_iolist(")
    encode = body(source, "priv fn encode_binary(")
    encode_str = body(source, "priv fn encode_string(")

    assert "memcpy" in Hema.Codegen.required_ffi_symbols()
    assert service =~ "fn memcpy(@ptr mut dst: [u8], src: u64,"
    assert service =~ "fn memcpy_to(dst: u64, @ptr src: [u8],"
    assert decode =~ "LibcAlloc.memcpy(mut std.Vec.slice_mut(mut out, 0u64, n), bin.data_raw,"

    assert decode_iolist =~
             "LibcAlloc.memcpy(mut std.Vec.slice_mut(mut out, 0u64, n), bin.data_raw,"

    assert decode_iolist =~ "needs { std.Unsafe, ErtsCall, LibcAlloc }"
    assert encode =~ "LibcAlloc.memcpy_to(dst_raw, data,"
    assert encode_str =~ "LibcAlloc.memcpy_to(dst_raw, s,"
    # Short payloads keep the byte loop: two libc calls cost more than a few iterations.
    for codec <- [decode, decode_iolist] do
      assert [before, rest] = String.split(codec, "if n <= 32u64 {", parts: 2)
      refute before =~ "memcpy"
      assert rest =~ "Vec.with_capacity(n)"
      assert rest =~ "while i < n {"
      assert [small, large] = String.split(rest, "return .Some(move out)", parts: 2)
      refute small =~ "memcpy"
      assert large =~ "Vec.filled<u8>(n, 0u8)"
      assert large =~ "LibcAlloc.memcpy("
    end

    refute encode =~ "while i < n {"
    refute encode_str =~ "while i < n {"
  end

  test "trap messages copy contiguous bytes and preserve the OOM fallback", %{source: source} do
    trap = body(source, "priv fn raise_blood_trap(")

    assert trap =~ "LibcAlloc.memcpy_raw(dst_raw, msg_ptr.raw(), std.ffi.CSize.from_u64(msg_len))"
    refute trap =~ "msg_ptr.read_at("
    assert trap =~ "api.read_at(SLOT_atom_oom)"
  end

  test "zero-copy binary_slice and binary_out pass raw slices across the inner @c_fn boundary" do
    source =
      Hema.Codegen.generate(
        Hema.ZeroCopyFixture,
        "zc_fixture",
        [
          {:xor, 1, blood: "zc_fixture.ops.xor", args: [:binary_slice], returns: :u8},
          {:upcase, 1,
           blood: "zc_fixture.ops.upcase", args: [:binary_slice], returns: {:binary_out, 0}}
        ],
        [],
        %{},
        [],
        []
      )

    assert source =~ "run_nif_inner_s1("
    assert source =~ "run_nif_inner_s1_out("
    assert source =~ "priv fn hema_gen_xor_1_inner(env_raw: u64, argc: i32, argv_raw: u64, api_raw: u64, arg_0: [u8]) -> u64"

    assert source =~
             "priv fn hema_gen_upcase_1_inner(env_raw: u64, argc: i32, argv_raw: u64, api_raw: u64, hema_out_term: u64, arg_0: [u8], mut hema_out_buf: [u8]) -> u64"

    assert source =~ "zc_fixture.ops.upcase(arg_0, mut hema_out_buf)"
    assert Hema.Signature.map_blood_type!("[u8]", :arg, false, %{}, :xor) == :binary_slice
  end
end
