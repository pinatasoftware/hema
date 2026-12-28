defmodule MyCalc.Native do
  use Hema,
    otp_app: :my_app,
    package: :my_calc,
    path: "native/my_calc",
    nifs: [
      {:identity, kind: :identity},
      {:add, blood: "my_calc.ops.add_i64"},
      {:add_bang, blood: "my_calc.ops.add_i64", returns: :i64},
      {:risky_div, blood: "my_calc.ops.risky_div"}
    ]
end
