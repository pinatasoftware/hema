defmodule Hema.AuditTest do
  use ExUnit.Case

  test "reads the project's compiled bindings with inferred and explicit schedules" do
    {rows, unavailable} = Hema.Audit.discover(Mix.Project.compile_path())
    assert unavailable == [Hema.Native, Hema.SafetyProbe]
    ids = Enum.map(rows, & &1.id)
    assert ids == Enum.sort(Enum.uniq(ids))
    assert "Hema.CalcFixture.identity/1" in ids
    assert "Hema.TypesFixture.thread_type_normal/0" in ids
    get = fn id -> Enum.find(rows, &(&1.id == id)) end
    assert %{schedule: :normal} = get.("Hema.CalcFixture.add/2")
    assert %{schedule: :dirty_io, needs: needs} = get.("Hema.TypesFixture.file_byte_count/1")
    assert "std.sys.Fs" in needs
    assert %{schedule: :dirty_cpu, needs: []} = get.("Hema.CalcFixture.dirty_add/2")

    assert %{args: [:i64, :i64], returns: {:result, :i64}} =
             get.("Hema.AutoFixture.add_checked/2")

    assert %{returns: :i64} = get.("Hema.AutoFixture.add_checked_bang/2")
    assert Hema.Audit.discover(Path.dirname(Mix.Project.compile_path())) == {[], []}
  end

  test "explains copies, permissions and blocking risks without claiming measurements" do
    {rows, _} = Hema.Audit.discover(Mix.Project.compile_path())
    report = fn id -> rows |> Enum.find(&(&1.id == id)) |> Hema.Audit.Report.render() end
    {thread, []} = report.("Hema.TypesFixture.thread_type_normal/0")
    assert thread =~ "() -> :i32"
    {io, []} = report.("Hema.TypesFixture.file_byte_count/1")
    assert io =~ "schedule=:dirty_io"
    assert io =~ "std.sys.SystemFs"
    assert io =~ "std.sys.Fs"
    {nested, [_]} = report.("Hema.AutoFixture.bump_profile/1")
    assert nested =~ "string bytes"
    assert nested =~ "dirty_cpu"
    {list, [_]} = report.("Hema.TypesFixture.opt_list/1")
    assert list =~ "list traversal"
    assert list =~ "string bytes"
    {slice, [_]} = report.("Hema.M5Fixture.slice_window/3")
    assert slice =~ "binary bytes"
    assert slice =~ "zero-copy slice"
    {lock, [_]} = report.("Hema.TypesFixture.counter_get/1")
    assert lock =~ "mutex"
    row = Enum.find(rows, &(&1.id == "Hema.CalcFixture.add/2"))
    {unknown, [_]} = Hema.Audit.Report.render(%{row | needs: :unknown})
    assert unknown =~ "needs=unknown"
    assert unknown =~ "permissions=unknown"
    {pinned, [_]} = Hema.Audit.Report.render(%{row | needs: ["std.sys.Fs"]})
    assert pinned =~ "schedule: :dirty_io"
  end

  test "discovery in a fresh VM leaves fixture load hooks dormant" do
    dir = Mix.Project.compile_path()

    code = """
    false = :code.is_loaded(Hema.CalcFixture)
    {rows, _} = Hema.Audit.discover(hd(System.argv()))
    true = Enum.any?(rows, &(&1.id == "Hema.CalcFixture.add/2"))
    false = :code.is_loaded(Hema.CalcFixture)
    """

    assert {"", 0} = Hema.TestSupport.run_elixir(["-pa", dir, "-e", code, "--", dir])
  end

  @tag :tmp_dir
  test "precompiled bindings cannot verify auto or explicit scheduling", %{tmp_dir: dir} do
    on_exit(fn -> File.rm_rf!(dir) end)
    source = Path.join(dir, "precompiled.ex")

    File.write!(source, """
    defmodule Hema.PrecompiledAudit do
      use Hema, otp_app: :hema, package: :prebuilt, skip_compilation?: true,
        nifs: [
          {:add, 2, blood: "prebuilt.ops.add", args: [:i64, :i64], returns: :i64, schedule: :auto},
          {:identity, 1, kind: :identity, schedule: :dirty_cpu}
        ]
    end
    """)

    assert {:ok, _, _} =
             Kernel.ParallelCompiler.compile_to_path([source], dir, return_diagnostics: true)

    {rows, []} = Hema.Audit.discover(dir)
    assert length(rows) == 2

    for row <- rows do
      assert row.schedule == :unknown
      {text, [_ | _]} = Hema.Audit.Report.render(row)
      assert text =~ "schedule=:unknown"
    end
  end

  defp isolated_app(dir, modules, test) do
    on_exit(fn -> File.rm_rf!(dir) end)
    source = Mix.Project.compile_path()

    File.write!(Path.join(dir, "mix.exs"), """
    Code.prepend_path(#{inspect(source)})
    defmodule AuditFixture.MixProject do
      use Mix.Project
      def project, do: [app: :audit_fixture, version: "0.1.0", compilers: [], prune_code_paths: false]
    end
    """)

    Mix.Project.in_project(:audit_fixture, dir, fn _ ->
      target = Mix.Project.compile_path()
      File.mkdir_p!(target)

      for module <- modules do
        File.cp!(Path.join(source, "#{module}.beam"), Path.join(target, "#{module}.beam"))
      end

      test.()
    end)
  end

  @tag :tmp_dir
  test "manual-only bindings warn and fail both gates", %{tmp_dir: dir} do
    isolated_app(dir, [Hema.Native], fn ->
      output = ExUnit.CaptureIO.capture_io(fn -> run([]) end)
      assert output =~ "warning: Hema.Native"
      refute output =~ "No Hema NIFs"

      ExUnit.CaptureIO.capture_io(fn ->
        assert_raise Mix.Error, ~r/findings/, fn -> run(["--fail-on-findings"]) end

        assert_raise Mix.Error, ~r/incomplete/, fn ->
          run(["--baseline", "a", "--current", "b"])
        end
      end)
    end)
  end

  defp cli(args) do
    System.cmd("mix", ["hema.audit" | args], env: [{"MIX_ENV", "test"}], stderr_to_stdout: true)
  end

  defp run(args), do: Mix.Tasks.Hema.Audit.run(args)

  test "findings are advisory unless explicitly gated" do
    output = ExUnit.CaptureIO.capture_io(fn -> run([]) end)
    assert output =~ "Hema.AutoFixture.greet/1"
    assert output =~ "warning: Hema.Native"
    assert output =~ "warning: Hema.SafetyProbe"
    assert output =~ "incomplete"
    assert {failure, 1} = cli(["--fail-on-findings"])
    assert failure =~ "audit failed with"

    ExUnit.CaptureIO.capture_io(fn ->
      assert_raise Mix.Error, ~r/findings/, fn -> run(["--fail-on-findings"]) end
      assert_raise Mix.Error, ~r/incomplete/, fn -> run(["--baseline", "a", "--current", "b"]) end
      assert_raise Mix.Error, fn -> run(["--typo"]) end
    end)
  end

  @tag :tmp_dir
  test "timing gate compares complete data and rejects malformed or mismatched files", %{
    tmp_dir: dir
  } do
    isolated_app(dir, [Hema.CalcFixture], fn -> check_timings(dir) end)
  end

  defp check_timings(dir) do
    baseline = Path.join(dir, "baseline.tsv")
    current = Path.join(dir, "current.tsv")
    args = ["--baseline", baseline, "--current", current, "--tolerance", "15"]
    {bindings, []} = Hema.Audit.discover(Mix.Project.compile_path())
    [first | rest] = Enum.map(bindings, & &1.id)
    rows = Enum.map_join(rest, &"#{&1}\t10\n")
    File.write!(baseline, rows <> "#{first}\t100\n")
    File.write!(current, "#{first}\t115\n" <> rows)
    assert {pass, 0} = cli(args)
    assert pass =~ "timings passed"
    File.write!(current, rows <> "#{first}\t115.1\n")
    assert {failure, 1} = cli(args)
    assert failure =~ "#{first} regression"

    ExUnit.CaptureIO.capture_io(fn ->
      for extra <- ["#{first}\t10\n", "Extra.nif/1\t10\n"] do
        File.write!(current, rows <> "#{first}\t10\n" <> extra)
        assert_raise Mix.Error, fn -> run(args) end
      end

      for bad <- [
            "",
            "System.halt()",
            "0",
            "-1",
            "NaN",
            "1e999",
            "1x",
            "1\t2"
          ] do
        File.write!(current, rows <> "#{first}\t#{bad}\n")
        assert_raise Mix.Error, fn -> run(args) end
      end

      File.write!(current, rows)
      assert_raise Mix.Error, fn -> run(args) end
      File.write!(current, rows <> "#{first}\t10\n")

      for bad_baseline <- [rows, "", "System.halt()", rows <> "#{first}\t0\n", rows <> rows] do
        File.write!(baseline, bad_baseline)
        assert_raise Mix.Error, fn -> run(args) end
      end

      File.write!(baseline, rows <> "#{first}\t10\n")

      for flags <- [
            ["--baseline", baseline],
            ["--current", current],
            ["--tolerance", "5"],
            args ++ ["--current", current],
            ["--baseline", baseline, "--current", current, "--tolerance", "-1"]
          ] do
        assert_raise Mix.Error, fn -> run(flags) end
      end
    end)
  end
end
