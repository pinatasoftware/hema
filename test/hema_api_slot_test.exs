defmodule Hema.ApiSlotTest do
  use ExUnit.Case, async: false

  alias Hema.Codegen

  defp generate(module, package) do
    Codegen.generate(module, package, [{:identity, 1, kind: :identity}], [], %{}, [], [])
  end

  defp address(source) do
    [_, hex] = Regex.run(~r/priv fn hema_slot_addr\(\) -> u64 \{ 0x([0-9A-F]+)u64 \}/, source)
    String.to_integer(hex, 16)
  end

  test "FNV-1a hashes the module, NUL separator and package deterministically with 64 KiB alignment" do
    source = generate(Hema.CalcFixture, "hema_calc")
    assert source == generate(Hema.CalcFixture, "hema_calc")
    assert address(source) == 0x6425738E0000
    assert rem(address(source), 65_536) == 0
    assert source =~ "0xFED7499D05AB738Eu64"
    assert source =~ "0x48454D41534C5431u64"
    refute address(generate(Hema.TypesFixture, "hema_calc")) == address(source)
  end

  test "256 sample keys have distinct 64 KiB-aligned addresses in the slot range" do
    addresses = for i <- 1..256, do: address(generate(Hema.Sample, "sample_#{i}"))

    assert Enum.all?(addresses, fn addr ->
             addr in 0x5E7A00000000..0x6E79FFFF0000 and rem(addr, 65_536) == 0
           end)

    assert length(Enum.uniq(addresses)) == 256
  end

  test "two generated libraries loaded in this VM use different slots" do
    assert Hema.CalcFixture.constant_answer() == 42
    assert Hema.TypesFixture.negate_bool(true) == false

    refute address(generate(Hema.CalcFixture, "hema_calc")) ==
             address(generate(Hema.TypesFixture, "hema_types"))
  end

  test "reservation requires exclusive fresh acquisition and never uses MAP_FIXED or pipe probing" do
    source = generate(Hema.CalcFixture, "hema_calc")

    for symbol <- ~w(mmap munmap getpagesize) do
      assert symbol in Codegen.required_ffi_symbols()
      assert source =~ ~s(= "#{symbol}";)
    end

    for forbidden <- ~w(mincore pipe write read close) do
      refute forbidden in Codegen.required_ffi_symbols()
      refute source =~ ~s(= "#{forbidden}";)
    end

    refute source =~ "0x32i32"
    refute source =~ "0x1012i32"
    refute source =~ "replace_slot_page"
    refute source =~ "slot_snapshot_matches"

    assert source =~ "hema_slot_addr() % page_size != 0u64"
    assert source =~ "0x100022i32"
    assert source =~ "0x1002i32"

    assert source =~
             ~r/if page == hema_slot_addr\(\) \{\s+publish_api_raw\(0u64\)\s+return true\s+\}\s+if page != 0xFFFF_FFFF_FFFF_FFFFu64 \{\s+let _ = LibcAlloc.munmap\(page, size\)\s+\}\s+false/
  end

  test "load publishes into owned slot or releases on error, and unload releases before free" do
    source = generate(Hema.CalcFixture, "hema_calc")

    assert source =~
             ~r/let rc = load_binding\(env, priv_data, true\)\s+if rc != 0i32 \{ release_api_slot\(\) \}/

    assert source =~ ~r/priv_slot.write\(api_raw\)\s+if use_slot \{ publish_api_raw\(api_raw\) \}/

    assert source =~
             ~r/write_at\(1u64, api_raw\)\s+.*write_at\(2u64, HEMA_SLOT_KEY\)\s+.*write_at\(0u64, HEMA_SLOT_MAGIC\)/

    assert source =~
             ~r/slot_matches\(\) && base\.read_at\(1u64\) == p\.raw\(\).*release_api_slot\(\).*free_binding\(priv_data\)/s
  end

  if Hema.TestSupport.host_target_triple() in [
       "x86_64-unknown-linux-gnu",
       "aarch64-unknown-linux-gnu"
     ] do
    test "Blood enforces exclusive slot ownership, leaves foreign mappings untouched, and selects dynamic fallback" do
      dir = Path.expand(".hema_slot_#{System.unique_integer([:positive])}")
      File.mkdir!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      File.cp!("test/fixtures/hema_calc/package.blood", Path.join(dir, "package.blood"))

      probe = """
      test "exclusive slot lifecycle and foreign-mapping isolation" {
          provide { std.Unsafe } {
              provide { LibcAlloc, ErtsCall, NifSymbols } {
                  // 1. Fresh acquisition succeeds and publishes safely.
                  assert reserve_api_slot()
                  let base = std.ffi.MutPtr.from_raw<u64>(hema_slot_addr())
                  assert base.read_at(1u64) == 0u64
                  assert slot_matches()
                  assert load_api_raw(0u64) == 0u64
                  publish_api_raw(42u64)
                  assert slot_matches()
                  assert load_api_raw(0u64) == 42u64

                  // 2. Second reservation while occupied must fail and never overwrite,
                  // even though the page carries our exact magic and key.
                  assert !reserve_api_slot()
                  assert base.read_at(1u64) == 42u64

                  // 3. Releasing our owned slot unmaps it so a clean reload can re-acquire.
                  release_api_slot()
                  assert reserve_api_slot()
                  assert base.read_at(1u64) == 0u64
                  release_api_slot()

                  // 4. Foreign writable mapping with sentinel data: nif_init selects dynamic
                  // callbacks and never touches or overwrites the foreign page.
                  let page_size = LibcAlloc.getpagesize().to_u64()
                  let size = std.ffi.CSize.from_u64(page_size)
                  let foreign = LibcAlloc.mmap(hema_slot_addr(), size, 3i32, hema_slot_flags_new(), -1i32, 0i64)
                  assert foreign == hema_slot_addr()
                  let fptr = std.ffi.MutPtr.from_raw<u64>(foreign)
                  fptr.write_at(0u64, 0xDEADBEEFu64)
                  fptr.write_at(1u64, 0xCAFEBABEu64)
                  assert !reserve_api_slot()
                  let .Some(entry_raw) = nif_init() else { assert false }
                  let entry = std.ffi.Ptr.from_raw<ErlNifEntry>(entry_raw.raw()).read()
                  assert entry.load.raw() == NifSymbols.load_dynamic().raw()
                  assert entry.unload.raw() == NifSymbols.unload_dynamic().raw()
                  assert fptr.read_at(0u64) == 0xDEADBEEFu64
                  assert fptr.read_at(1u64) == 0xCAFEBABEu64

                  // 5. Foreign mapping spoofed with our exact magic and key must STILL be
                  // rejected and left untouched.
                  fptr.write_at(0u64, HEMA_SLOT_MAGIC)
                  fptr.write_at(1u64, 0xDEADBEEFu64)
                  fptr.write_at(2u64, HEMA_SLOT_KEY)
                  assert !reserve_api_slot()
                  let .Some(entry_raw2) = nif_init() else { assert false }
                  let entry2 = std.ffi.Ptr.from_raw<ErlNifEntry>(entry_raw2.raw()).read()
                  assert entry2.load.raw() == NifSymbols.load_dynamic().raw()
                  assert entry2.unload.raw() == NifSymbols.unload_dynamic().raw()
                  assert fptr.read_at(1u64) == 0xDEADBEEFu64
                  assert LibcAlloc.munmap(foreign, size) == 0i32

                  // 6. Unreadable (PROT_NONE) foreign mapping must select dynamic fallback
                  // without faulting.
                  let unreadable = LibcAlloc.mmap(hema_slot_addr(), size, 0i32, hema_slot_flags_new(), -1i32, 0i64)
                  assert unreadable == hema_slot_addr()
                  assert !reserve_api_slot()
                  let .Some(entry_raw3) = nif_init() else { assert false }
                  let entry3 = std.ffi.Ptr.from_raw<ErlNifEntry>(entry_raw3.raw()).read()
                  assert entry3.load.raw() == NifSymbols.load_dynamic().raw()
                  assert LibcAlloc.munmap(unreadable, size) == 0i32
              }
          }
      }
      """

      source = generate(Hema.CalcFixture, "hema_calc")
      File.write!(Path.join(dir, Codegen.generated_filename()), [source, "\n", probe])

      {out, status} =
        System.cmd("blood", ["test"], cd: dir, env: [{"TMPDIR", dir}], stderr_to_stdout: true)

      assert status == 0, out
      assert out =~ "passed=1"
    end
  end

  test "only reserved slots use the guarded fast path, with dynamic lookup on a miss and deferred trap API copy" do
    source =
      Codegen.generate(Hema.CalcFixture, "hema_calc", [
        {:add, 2, blood: "hema_calc.ops.add_i64", args: [:i64, :i64], returns: :i64}
      ])

    assert source =~
             "base.read_at(0u64) == HEMA_SLOT_MAGIC && base.read_at(2u64) == HEMA_SLOT_KEY"

    assert source =~
             ~r/priv fn load_api_raw.*?if slot_matches\(\).*?let cached = .*?read_at\(1u64\).*?if cached != 0u64 \{ return cached \}.*?load_api_dynamic\(env_raw\)/s

    assert source =~ ~s|LibcAlloc.dlsym(rtld_default(), c"enif_priv_data")|
    assert source =~ "fptr: NifSymbols.nif_add_2_dynamic()"
    assert source =~ "let api_raw = load_api_dynamic(env_raw)"

    # Generated wrappers must never copy the ErtsApi struct by value; they pass Ptr<u64>.
    refute source =~ "Ptr.from_raw<ErtsApi>(api_raw).read()"

    assert source =~
             ~r/if BloodRtHooks\.cdylib_last_trap\(\) != 0i32 \{\s+let api = std\.ffi\.Ptr\.from_raw<u64>\(api_raw\)\s+return raise_blood_trap/
  end
end
