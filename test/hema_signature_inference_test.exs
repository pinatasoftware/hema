defmodule Hema.SignatureInferenceTest do
  use ExUnit.Case, async: false

  alias Hema.{AutoFixture, AutoProfile, Signature}

  describe "Hema.Signature parser unit tests" do
    test "parses nested generics, mut params, unit return, effects, timeslice, and send closures" do
      ctx = %{
        resources: [%{name: :kv, blood_type: "pkg.Kv"}],
        structs: [%{name: :user, blood_type: "pkg.User"}],
        enums: [%{name: :ev, blood_type: "pkg.Event"}]
      }

      assert {:kv_put, 2, opts} =
               Signature.infer_nif_opts(
                 :kv_put,
                 nil,
                 [blood: "pkg.kv_put"],
                 "pub fn kv_put(mut store: Kv, k: str) -> u64 fails { std.Overflow }",
                 ctx
               )

      assert opts[:args] == [{:resource_mut, :kv}, :string]
      assert opts[:returns] == {:result, :u64}
      assert opts[:fails] == :overflow

      assert {:stream, 2, s_opts} =
               Signature.infer_nif_opts(
                 :stream,
                 nil,
                 [blood: "pkg.stream", args: [:pid, :i64]],
                 "pub fn stream(target: u64, n: i64, send_msg: (u64, Event) -> bool) -> bool",
                 ctx
               )

      assert s_opts[:args] == [:pid, :i64]
      assert s_opts[:returns] == :bool
      assert s_opts[:send] == {:enum, :ev}

      assert {:coop, 1, c_opts} =
               Signature.infer_nif_opts(
                 :coop,
                 nil,
                 [blood: "pkg.coop"],
                 "pub fn coop(n: i64, slice: i32 -> bool) -> Map<str, Vec<Option<User>>>",
                 ctx
               )

      assert c_opts[:args] == [:i64]
      assert c_opts[:timeslice] == true
      assert c_opts[:returns] == {:map, :string, {:list, {:option, {:struct, :user}}}}
    end
  end

  describe "live auto-inferred NIF module (Hema.AutoFixture)" do
    test "executes zero-boilerplate Blood NIFs inferred via blood --json show --sig" do
      assert AutoFixture.identity({:auto, 1}) === {:auto, 1}
      assert AutoFixture.greet("Blood") === "Hi, Blood!"
      assert AutoFixture.noop() === :ok

      # Inferred fails: :overflow -> {:ok, v} | {:error, :overflow} by default
      assert AutoFixture.add_checked(20, 22) === {:ok, 42}
      assert AutoFixture.add_checked(9_223_372_036_854_775_807, 1) === {:error, :overflow}

      # Explicit returns: :i64 overrides result wrapping -> raises ArgumentError on overflow
      assert AutoFixture.add_checked_bang(20, 22) == 42
      assert_raise ArgumentError, fn -> AutoFixture.add_checked_bang(9_223_372_036_854_775_807, 1) end

      # Nested generics inferred automatically
      assert AutoFixture.opt_list(["a", nil, "b"]) === ["a!", nil, "b!"]

      # Structs & enums inferred automatically
      p = %AutoProfile{name: "Ada", mood: :calm}
      assert AutoFixture.bump_profile(p) === %AutoProfile{name: "Ada", mood: {:excited, 1}}

      # Owned non-Copy resource new / mut / read inferred automatically
      bag = AutoFixture.bag_new()
      assert AutoFixture.bag_len(bag) == 0
      assert AutoFixture.bag_push(bag, "elixir") == 1
      assert AutoFixture.bag_push(bag, "blood") == 2
      assert AutoFixture.bag_len(bag) == 2

      # Timeslice closure inferred automatically (arity 1)
      assert AutoFixture.coop_work(8) >= 1

      # Send closure inferred automatically with explicit :pid arg override
      assert AutoFixture.notify_mood(self(), 99) === true
      assert_receive {:excited, 99}, 5_000
    end
  end
end
