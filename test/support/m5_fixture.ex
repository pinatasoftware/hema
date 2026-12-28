defmodule Hema.M5User do
  defstruct [:name, :age, :favorite]
end

defmodule Hema.M5Fixture do
  @moduledoc false

  use Hema,
    otp_app: :hema,
    package: :hema_m5,
    path: "test/fixtures/hema_m5",
    mode: :release,
    enums: [
      {:color, blood_type: "hema_m5.ops.Color", variants: [:red, :green, :blue]},
      {:event,
       blood_type: "hema_m5.ops.Event",
       variants: [:ping, {:score, :i64}, {:click, [:i64, :i64]}]}
    ],
    structs: [
      {:user,
       blood_type: "hema_m5.ops.User",
       elixir_module: Hema.M5User,
       fields: [name: :string, age: :u32, favorite: {:enum, :color}]}
    ],
    resources: [
      {:kv_store,
       blood_type: "hema_m5.ops.KvStore",
       owned: true,
       dtor: "hema_m5.ops.kv_dtor"}
    ],
    nifs: [
      {:sum_signed, 3, blood: "hema_m5.ops.sum_signed", args: [:i8, :i16, :i32], returns: :i64},
      {:echo_u8, 1, blood: "hema_m5.ops.echo_u8", args: [:u8], returns: :u8},
      {:echo_u16, 1, blood: "hema_m5.ops.echo_u16", args: [:u16], returns: :u16},
      {:echo_u32, 1, blood: "hema_m5.ops.echo_u32", args: [:u32], returns: :u32},
      {:echo_u64, 1, blood: "hema_m5.ops.echo_u64", args: [:u64], returns: :u64},
      {:echo_i8, 1, blood: "hema_m5.ops.echo_i8", args: [:i8], returns: :i8},
      {:echo_i16, 1, blood: "hema_m5.ops.echo_i16", args: [:i16], returns: :i16},
      {:echo_i32, 1, blood: "hema_m5.ops.echo_i32", args: [:i32], returns: :i32},
      {:echo_pid, 1, blood: "hema_m5.ops.echo_pid", args: [:pid], returns: :pid},
      {:pair_with_term, 2,
       blood: "hema_m5.ops.pair_with_term",
       args: [:string, :term],
       returns: {:tuple, [:string, :term]}},
      {:iolist_xor, 2,
       blood: "hema_m5.ops.iolist_len_and_xor",
       args: [:iolist, :u8],
       returns: :binary},
      {:slice_window, 3,
       blood: "hema_m5.ops.slice_window",
       args: [:binary, :u64, :u64],
       returns: {:subbinary, 0}},
      {:parse_positive_result, 1,
       blood: "hema_m5.ops.parse_positive_result",
       args: [:i64],
       returns: {:result, :i64, :string}},
      {:promote_user, 1,
       blood: "hema_m5.ops.promote_user",
       args: [{:struct, :user}],
       returns: {:struct, :user}},
      {:handle_event, 1,
       blood: "hema_m5.ops.handle_event",
       args: [{:enum, :event}],
       returns: {:enum, :event}},
      {:kv_new, 1,
       blood: "hema_m5.ops.kv_new",
       args: [:i64],
       returns: {:new_resource, :kv_store}},
      {:kv_put, 3,
       blood: "hema_m5.ops.kv_put",
       args: [{:resource_mut, :kv_store}, :string, :string],
       returns: :u64},
      {:kv_get, 2,
       blood: "hema_m5.ops.kv_get",
       args: [{:resource, :kv_store}, :string],
       returns: {:option, :string}},
      {:kv_log_len, 1,
       blood: "hema_m5.ops.kv_log_len",
       args: [{:resource, :kv_store}],
       returns: :u64},
      {:stream_events, 2,
       blood: "hema_m5.ops.stream_events",
       args: [:pid, :i64],
       send: {:enum, :event},
       returns: :bool,
       schedule: :dirty_cpu}
    ]
end
