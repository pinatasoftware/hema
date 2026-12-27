defmodule Hema.CalcFixture do
  @moduledoc false

  use Hema,
    otp_app: :hema,
    package: :hema_calc,
    path: "test/fixtures/hema_calc",
    mode: :release,
    nifs: [
      {:identity, 1, kind: :identity},
      {:constant_answer, 0, blood: "hema_calc.ops.constant_answer", args: [], returns: :i64},
      {:add, 2, blood: "hema_calc.ops.add_i64", args: [:i64, :i64], returns: :i64, fails: :overflow},
      {:sub, 2, blood: "hema_calc.ops.sub_i64", args: [:i64, :i64], returns: :i64, fails: :overflow},
      {:mul, 2, blood: "hema_calc.ops.mul_i64", args: [:i64, :i64], returns: :i64, fails: :overflow},
      {:dirty_add, 2,
       blood: "hema_calc.ops.add_i64",
       args: [:i64, :i64],
       returns: :i64,
       fails: :overflow,
       schedule: :dirty_cpu},
      {:risky_div, 2, blood: "hema_calc.ops.risky_div", args: [:i64, :i64], returns: :i64}
    ]
end
