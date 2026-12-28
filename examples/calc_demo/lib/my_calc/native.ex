defmodule MyCalc.Native do
  use Hema,
    otp_app: :my_app,
    package: :my_calc,
    path: "native/my_calc",
    nifs: [
      {:identity, 1, kind: :identity},
      {:add, 2, blood: "my_calc.ops.add_i64", args: [:i64, :i64], returns: :i64, fails: :overflow},
      {:risky_div, 2, blood: "my_calc.ops.risky_div", args: [:i64, :i64], returns: :i64}
    ]
end
