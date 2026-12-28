defmodule MyApp.Store do
  use Hema,
    otp_app: :my_app,
    package: :my_store,
    path: "native/my_store",
    resources: [
      {:counter, blood_type: "my_store.state.Counter", dtor: "my_store.state.counter_dtor"}
    ],
    nifs: [
      {:new, blood: "my_store.state.new"},
      {:inc, blood: "my_store.state.inc"},
      {:get, blood: "my_store.state.get"}
    ]
end
