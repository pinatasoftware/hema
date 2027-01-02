defmodule HBench.Point do
  @moduledoc "A point in the plane. Decoded from the same struct by hema and Rustler."
  defstruct [:x, :y]
end

defmodule HBench do
  @moduledoc """
  The benchmark workloads bound through hema (`native/hbench/work.blood`).
  """

  use Hema,
    otp_app: :bench,
    package: :hbench,
    path: "native/hbench",
    mode: :release,
    structs: [
      {:point,
       blood_type: "hbench.work.Point", elixir_module: HBench.Point, fields: [x: :f64, y: :f64]}
    ],
    resources: [
      {:table,
       blood_type: "hbench.work.Table",
       owned: true,
       immutable: true,
       dtor: "hbench.work.table_dtor"},
      {:counter, blood_type: "hbench.work.Counter", dtor: "hbench.work.counter_dtor"}
    ],
    nifs: [
      {:add, 2,
       blood: "hbench.work.add", args: [:i64, :i64], returns: :i64, fails: :overflow, trap_free: true},
      {:sum, 1, blood: "hbench.work.sum", args: [{:list, :f64}], returns: :f64},
      {:xor, 1, blood: "hbench.work.xor", args: [:binary_slice], returns: :u8, trap_free: true},
      {:scale, 2,
       blood: "hbench.work.scale",
       args: [{:list, {:struct, :point}}, :f64],
       returns: {:list, {:struct, :point}}},
      {:words, 1, blood: "hbench.work.words", args: [:string], returns: {:list, :string}},
      {:upcase, 1,
       blood: "hbench.work.upcase",
       args: [:binary_slice],
       returns: {:binary_out, 0},
       trap_free: true},
      {:join, 1, blood: "hbench.work.join", args: [{:list, :string}], returns: :binary},
      {:frequencies, 1,
       blood: "hbench.work.frequencies", args: [{:list, :string}], returns: {:map, :string, :u64}},
      {:collatz, 1, blood: "hbench.work.collatz", args: [:u64], returns: :u64},
      {:table_new, 1,
       blood: "hbench.work.table_new", args: [{:list, :string}], returns: {:new_resource, :table}},
      {:table_lookup, 2,
       blood: "hbench.work.table_lookup",
       args: [{:resource, :table}, :binary_slice],
       returns: :u64,
       trap_free: true},
      {:counter_new, 1,
       blood: "hbench.work.counter_new", args: [:i64], returns: {:new_resource, :counter}},
      {:counter_bump, 2,
       blood: "hbench.work.counter_bump",
       args: [{:resource_mut, :counter}, :i64],
       returns: :i64,
       fails: :overflow,
       trap_free: true}
    ]
end
