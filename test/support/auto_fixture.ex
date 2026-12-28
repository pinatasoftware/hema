defmodule Hema.AutoProfile do
  defstruct [:name, :mood]
end

defmodule Hema.AutoFixture do
  @moduledoc false

  use Hema,
    otp_app: :hema,
    package: :hema_auto,
    path: "test/fixtures/hema_auto",
    mode: :release,
    enums: [
      {:mood, blood_type: "hema_auto.ops.Mood", variants: [:calm, {:excited, :u32}]}
    ],
    structs: [
      {:profile,
       blood_type: "hema_auto.ops.Profile",
       elixir_module: Hema.AutoProfile,
       fields: [name: :string, mood: {:enum, :mood}]}
    ],
    resources: [
      {:bag, blood_type: "hema_auto.ops.Bag", owned: true}
    ],
    nifs: [
      {:identity, kind: :identity},
      {:add_checked, blood: "hema_auto.ops.add_checked"},
      {:add_checked_bang, blood: "hema_auto.ops.add_checked", returns: :i64},
      {:greet, blood: "hema_auto.ops.greet"},
      {:noop, blood: "hema_auto.ops.noop"},
      {:opt_list, blood: "hema_auto.ops.opt_list"},
      {:bump_profile, blood: "hema_auto.ops.bump_profile"},
      {:bag_new, blood: "hema_auto.ops.bag_new"},
      {:bag_push, blood: "hema_auto.ops.bag_push"},
      {:bag_len, blood: "hema_auto.ops.bag_len"},
      {:coop_work, blood: "hema_auto.ops.coop_work"},
      {:notify_mood, blood: "hema_auto.ops.notify_mood", args: [:pid, :u32]}
    ]
end
