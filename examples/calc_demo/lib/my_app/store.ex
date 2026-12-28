defmodule MyApp.Store do
  use Hema,
    otp_app: :my_app,
    package: :my_store,
    path: "native/my_store",
    resources: [
      {:counter, blood_type: "my_store.state.Counter", dtor: "my_store.state.counter_dtor"}
    ],
    nifs: [
      {:new, 1, blood: "my_store.state.new", args: [:i64], returns: {:new_resource, :counter}},
      {:inc, 2, blood: "my_store.state.inc", args: [{:resource_mut, :counter}, :i64], returns: :i64},
      {:get, 1, blood: "my_store.state.get", args: [{:resource, :counter}], returns: :i64}
    ]
end
