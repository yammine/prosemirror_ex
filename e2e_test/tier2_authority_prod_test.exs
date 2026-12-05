defmodule ProsemirrorEx.E2E.Tier2AuthorityProdTest do
  use ExUnit.Case, async: false

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.Authority
  alias ProsemirrorEx.Authority.Server
  alias ProsemirrorEx.E2EHelper
  alias ProsemirrorEx.Model.{Fragment, Node, Schema, Slice}
  alias ProsemirrorEx.Transform.{ReplaceStep, Step, Transform}

  @moduletag :e2e
  @moduletag :tier2
  @moduletag :m2

  defp sample_doc(schema, text) do
    Schema.node(schema, "doc", nil, [
      Schema.node(schema, "paragraph", nil, [Schema.text(schema, text)])
    ])
  end

  defp insert_step(schema, pos, text) do
    ReplaceStep.new(pos, pos, Slice.new(Fragment.from(Schema.text(schema, text)), 0, 0))
  end

  defp compile_failing_broadcaster!(mode) do
    broadcaster_mod = E2EHelper.require_module!(ProsemirrorEx.Authority.Broadcaster)
    callbacks = broadcaster_mod.behaviour_info(:callbacks)
    uniq = System.unique_integer([:positive])
    mod = Module.concat([ProsemirrorEx.E2E, "FailingBroadcaster#{uniq}"])

    init_clause =
      if {:init, 1} in callbacks do
        "def init(opts), do: {:ok, opts}\n"
      else
        ""
      end

    body =
      case mode do
        :error -> "{:error, :broadcast_down}"
        :raise -> ~S|raise "broadcaster boom"|
      end

    broadcast_clause =
      cond do
        {:broadcast, 2} in callbacks ->
          "def broadcast(_opts, _payload), do: #{body}"

        {:broadcast, 3} in callbacks ->
          "def broadcast(_opts, _topic, _payload), do: #{body}"

        true ->
          flunk("Unexpected Broadcaster callbacks: #{inspect(callbacks)}")
      end

    Code.compile_string("""
    defmodule #{inspect(mod)} do
      @behaviour #{inspect(broadcaster_mod)}
      #{init_clause}
      #{broadcast_clause}
    end
    """)

    mod
  end

  test "R3.5: broadcaster failure and PhoenixPubSub misconfiguration do not corrupt Authority state" do
    pubsub_broadcaster =
      E2EHelper.require_module!(ProsemirrorEx.Authority.Broadcaster.PhoenixPubSub)

    schema = E2EHelper.basic_schema()
    doc = sample_doc(schema, "safe")

    # Missing :pubsub or :topic for PhoenixPubSub broadcaster fails explicitly
    Process.flag(:trap_exit, true)

    on_exit(fn -> Process.flag(:trap_exit, false) end)

    start_res =
      try do
        Server.start_link(schema: schema, doc: doc, broadcaster: {pubsub_broadcaster, []})
      rescue
        e -> {:rescued, e}
      end

    case start_res do
      {:error, _} ->
        :ok

      {:rescued, _} ->
        :ok

      {:ok, bad_pid} ->
        # If validated lazily on broadcast, broadcasting must fail explicitly without corrupting state
        try do
          step = Step.to_json(insert_step(schema, 5, "!"))
          res = Server.receive_steps(bad_pid, "c1", 0, [step])
          assert match?({:error, _}, res)
          assert Process.alive?(bad_pid)
          assert Server.get_version(bad_pid) == 0
        after
          if Process.alive?(bad_pid), do: GenServer.stop(bad_pid, :normal)
        end
    end

    # Failing/raising custom broadcaster must not crash Server or corrupt canonical doc/version
    for mode <- [:error, :raise] do
      bad_broadcaster = compile_failing_broadcaster!(mode)

      {:ok, srv} =
        Server.start_link(schema: schema, doc: doc, broadcaster: {bad_broadcaster, []})

      try do
        step1 = Step.to_json(insert_step(schema, 5, "!"))
        res = Server.receive_steps(srv, "c1", 0, [step1])

        assert Process.alive?(srv)
        {doc_json, version} = Server.get_doc(srv)
        parsed_doc = E2EHelper.doc_from_json!(schema, doc_json)
        E2EHelper.assert_valid_doc!(parsed_doc)

        case {res, version} do
          {{:ok, 1}, 1} ->
            assert Node.text_content(parsed_doc) == "safe!"

          {{:error, _}, 0} ->
            assert Node.text_content(parsed_doc) == "safe"

          other ->
            flunk(
              "Expected reply/state to match ({{:ok, 1}, 1} or {{:error, _}, 0}), got: #{inspect(other)}"
            )
        end
      after
        if Process.alive?(srv), do: GenServer.stop(srv, :normal)
      end
    end
  end

  test "R3.6: catch_up_on_mismatch: true surfaces :history_unavailable when trimmed and handles invalid bounds" do
    schema = E2EHelper.basic_schema()
    doc = sample_doc(schema, "a")

    server =
      start_supervised!(
        {Server, schema: schema, doc: doc, max_history: 2, catch_up_on_mismatch: true}
      )

    for idx <- 1..4 do
      step = Step.to_json(insert_step(schema, idx + 1, "x"))
      assert {:ok, ^idx} = Server.receive_steps(server, "writer", idx - 1, [step])
    end

    assert Server.first_version(server) == 2

    # Stale client at version 0 (outside retained window 2..4) must NOT receive partial steps [2,3]
    stale_step = Step.to_json(insert_step(schema, 1, "y"))
    res = Server.receive_steps(server, "stale", 0, [stale_step])

    assert res == {:error, :history_unavailable} or
             match?({:error, {:history_unavailable, _}}, res) or
             match?({:error, {:version_mismatch, %{history_unavailable: true}}}, res)

    refute match?({:error, {:version_mismatch, %{steps: [_, _]}}}, res)

    # Non-integer version returns :invalid_version
    assert {:error, :invalid_version} = Server.receive_steps(server, "bad", "0", [stale_step])

    # Negative and future integer versions fail cleanly without crashing
    assert {:error, neg_reason} = Server.receive_steps(server, "neg", -1, [stale_step])

    assert neg_reason in [:invalid_version, :version_mismatch] or
             match?({:version_mismatch, _}, neg_reason)

    assert {:error, fut_reason} = Server.receive_steps(server, "fut", 99, [stale_step])

    assert fut_reason in [:invalid_version, :version_mismatch] or
             match?({:version_mismatch, _}, fut_reason)
  end

  test "R3.7: warm history hydration rejects mismatched, oversized, or non-step histories" do
    schema = E2EHelper.basic_schema()
    doc0 = sample_doc(schema, "hydrate")
    s1 = insert_step(schema, 8, "!")
    doc1 = Step.apply(s1, doc0).doc
    s2 = insert_step(schema, 9, "?")
    doc2 = Step.apply(s2, doc1).doc

    # Mismatched lengths between steps and step_client_ids
    assert_raise ArgumentError, fn ->
      Authority.new(schema, doc2, version: 5, steps: [s1, s2], step_client_ids: ["c1"])
    end

    # More steps than current version
    assert_raise ArgumentError, fn ->
      Authority.new(schema, doc2, version: 1, steps: [s1, s2], step_client_ids: ["c1", "c2"])
    end

    # Non-step elements in steps:
    assert_raise ArgumentError, fn ->
      Authority.new(schema, doc2, version: 2, steps: [:not_a_step], step_client_ids: ["c1"])
    end

    # Exceeding max_history
    assert_raise ArgumentError, fn ->
      Authority.new(schema, doc2,
        version: 5,
        max_history: 1,
        steps: [s1, s2],
        step_client_ids: ["c1", "c2"]
      )
    end

    # Server.start_link surfaces hydration validation error cleanly
    Process.flag(:trap_exit, true)
    on_exit(fn -> Process.flag(:trap_exit, false) end)

    res =
      try do
        Server.start_link(schema: schema, doc: doc2, version: 5, steps: [s1], step_client_ids: [])
      rescue
        e -> {:error, e}
      end

    assert match?({:error, _}, res)
  end

  test "R3.8: :idle_timeout resets on activity and :transient supervisor restarts only abnormal exits" do
    schema = E2EHelper.basic_schema()
    doc = sample_doc(schema, "keepalive")

    {:ok, sup} =
      Supervisor.start_link(
        [{Server, schema: schema, doc: doc, idle_timeout: 120, id: :keepalive_srv}],
        strategy: :one_for_one
      )

    on_exit(fn -> if Process.alive?(sup), do: Supervisor.stop(sup) end)

    [{:keepalive_srv, pid1, :worker, [Server]}] = Supervisor.which_children(sup)

    # Ping before timeout expires to keep process alive past idle_timeout
    for idx <- 1..3 do
      Process.sleep(60)
      assert Process.alive?(pid1)
      step_json = Step.to_json(insert_step(schema, idx + 9, "."))
      assert {:ok, ^idx} = Server.receive_steps(pid1, "c1", idx - 1, [step_json])
    end

    assert Process.alive?(pid1)

    # Abnormal :kill IS restarted by :transient supervisor
    ref_kill = Process.monitor(pid1)
    Process.exit(pid1, :kill)
    assert_receive {:DOWN, ^ref_kill, :process, ^pid1, :killed}, 800

    assert wait_until(
             fn ->
               case Supervisor.which_children(sup) do
                 [{:keepalive_srv, pid, :worker, [Server]}] when is_pid(pid) and pid != pid1 ->
                   true

                 _ ->
                   false
               end
             end,
             800
           )

    [{:keepalive_srv, pid2, :worker, [Server]}] = Supervisor.which_children(sup)
    assert is_pid(pid2) and pid2 != pid1

    # Inactivity leads to :normal exit and NO restart under :transient
    ref_idle = Process.monitor(pid2)
    assert_receive {:DOWN, ^ref_idle, :process, ^pid2, :normal}, 800

    assert wait_until(
             fn ->
               match?(
                 [{:keepalive_srv, :undefined, :worker, [Server]}],
                 Supervisor.which_children(sup)
               )
             end,
             800
           )
  end

  defp wait_until(fun, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    if fun.() do
      true
    else
      if System.monotonic_time(:millisecond) < deadline do
        Process.sleep(10)
        do_wait_until(fun, deadline)
      else
        false
      end
    end
  end

  test "R3.9: :max_steps_per_batch, :max_step_bytes, and before_receive reject BEFORE Step.from_json" do
    schema = E2EHelper.basic_schema()
    doc = sample_doc(schema, "dos")
    malformed_step = %{"stepType" => "nonexistent_step_type", "bogus" => true}
    oversized_text = String.duplicate("a", 512)

    oversized_step = %{
      "stepType" => "nonexistent_step_type",
      "pad" => oversized_text
    }

    server =
      start_supervised!(
        {Server,
         schema: schema,
         doc: doc,
         max_steps_per_batch: 1,
         max_step_bytes: 200,
         before_receive: fn ctx ->
           cid = if is_map(ctx), do: Map.get(ctx, :client_id), else: ctx
           if cid == "denied", do: {:error, :forbidden}, else: :ok
         end}
      )

    assert :ok = Server.subscribe(server)

    # 1. before_receive runs before Step.from_json (malformed step yields :forbidden, not :invalid_step)
    assert {:error, :forbidden} = Server.receive_steps(server, "denied", 0, [malformed_step])

    # 2. max_steps_per_batch runs before Step.from_json
    assert {:error, :batch_too_large} =
             Server.receive_steps(server, "allowed", 0, [malformed_step, malformed_step])

    # 3. max_step_bytes runs before Step.from_json (oversized malformed step yields size error, not :invalid_step)
    res_bytes = Server.receive_steps(server, "allowed", 0, [oversized_step])
    assert {:error, reason} = res_bytes
    assert reason != :invalid_step
    assert reason in [:step_too_large, :payload_too_large, :batch_too_large]

    assert Server.get_version(server) == 0
    refute_receive {:authority_update, _}, 50
  end

  test "R3.9: before_receive raising or returning unexpected term does not corrupt server state" do
    schema = E2EHelper.basic_schema()
    doc = sample_doc(schema, "resilient")
    valid_step = Step.to_json(insert_step(schema, 10, "!"))

    hook = fn ctx ->
      cid = if is_map(ctx), do: Map.get(ctx, :client_id), else: ctx

      case cid do
        "raise" -> raise "hook blew up"
        "weird" -> :unexpected_atom
        _ -> :ok
      end
    end

    server = start_supervised!({Server, schema: schema, doc: doc, before_receive: hook})

    assert {:error, _} = Server.receive_steps(server, "raise", 0, [valid_step])
    assert {:error, _} = Server.receive_steps(server, "weird", 0, [valid_step])
    assert Server.get_version(server) == 0

    assert {:ok, 1} = Server.receive_steps(server, "good", 0, [valid_step])
    {doc_json, 1} = Server.get_doc(server)
    assert Node.text_content(E2EHelper.doc_from_json!(schema, doc_json)) == "resilient!"
  end

  test "R3.10: mapping_since/2 and rebase_steps/3 handle invalid bounds, trimmed history, and dropped steps" do
    schema = E2EHelper.basic_schema()
    doc0 = sample_doc(schema, "abcdef")

    # Server deletes "bcd" (pos 2..5) and then appends "!" (pos 4..4) with max_history: 2
    s_del = ReplaceStep.new(2, 5, Slice.empty())
    s_ins = insert_step(schema, 4, "!")
    s_end = insert_step(schema, 5, "?")

    auth0 = Authority.new(schema, doc0, max_history: 2)
    {:ok, auth1} = Authority.receive_steps(auth0, "srv", 0, [s_del])

    # Bounds checks on mapping_since/2
    assert {:error, :invalid_version} =
             E2EHelper.call_or_fail!(Authority, :mapping_since, [auth1, -1])

    assert {:error, :invalid_version} =
             E2EHelper.call_or_fail!(Authority, :mapping_since, [auth1, 99])

    # Concurrent client step modifying strictly inside deleted "bcd" (3..4) drops cleanly (Step.map == nil)
    client_deleted_target =
      ReplaceStep.new(3, 4, Slice.new(Fragment.from(Schema.text(schema, "X")), 0, 0))

    client_surviving_step = insert_step(schema, 7, "!")

    rebased =
      case E2EHelper.call_or_fail!(Authority, :rebase_steps, [
             auth1,
             0,
             [client_deleted_target, client_surviving_step]
           ]) do
        {:ok, steps} -> steps
        {:ok, steps, _mapping} -> steps
      end

    assert length(rebased) == 1
    assert {:ok, auth2} = Authority.receive_steps(auth1, "cli", 1, rebased)
    assert Node.text_content(Authority.doc(auth2)) == "aef!"

    # Trimmed history past max_history: 2 returns :history_unavailable
    {:ok, auth3} = Authority.receive_steps(auth2, "srv", 2, [s_ins, s_end])
    assert Authority.first_version(auth3) == 2

    assert {:error, :history_unavailable} =
             E2EHelper.call_or_fail!(Authority, :mapping_since, [auth3, 0])

    assert {:error, :history_unavailable} =
             E2EHelper.call_or_fail!(Authority, :rebase_steps, [auth3, 0, [client_surviving_step]])
  end

  test "R3.10: Server.transform/4 failing, invalid, or raising callback rolls back without broadcast" do
    schema = E2EHelper.basic_schema()
    doc0 = sample_doc(schema, "atomic")
    server = start_supervised!({Server, schema: schema, doc: doc0})
    assert :ok = Server.subscribe(server)

    # 1. Transform with failing step / invalid position
    res1 =
      E2EHelper.call_or_fail!(Server, :transform, [
        server,
        "srv",
        fn current_doc ->
          Transform.new(current_doc)
          |> Transform.insert(999, Schema.text(schema, "boom"))
        end
      ])

    assert {:error, _} = res1

    # 2. Callback returning non-Transform invalid value
    res2 =
      E2EHelper.call_or_fail!(Server, :transform, [
        server,
        "srv",
        fn _current_doc -> :not_a_transform end
      ])

    assert {:error, _} = res2

    # 3. Callback raising explicitly
    res3 =
      E2EHelper.call_or_fail!(Server, :transform, [
        server,
        "srv",
        fn _current_doc -> raise "transform failed" end
      ])

    assert {:error, _} = res3

    assert Server.get_version(server) == 0
    {doc_json, 0} = Server.get_doc(server)
    assert Node.text_content(E2EHelper.doc_from_json!(schema, doc_json)) == "atomic"
    refute_receive {:authority_update, _}, 50
  end

  test "R3.11: :telemetry emits error metadata on mismatch/failure and Server runs with zero handlers" do
    schema = E2EHelper.basic_schema()
    doc = sample_doc(schema, "tele")
    server = start_supervised!({Server, schema: schema, doc: doc})

    # Zero-handler resilience
    step_json = Step.to_json(insert_step(schema, 5, "!"))
    assert {:ok, 1} = Server.receive_steps(server, "c1", 0, [step_json])

    E2EHelper.require_module!(:telemetry)
    parent = self()
    handler_id = "e2e-telemetry-err-#{System.unique_integer([:positive])}"

    candidate_events =
      for prefix <- [:authority, :authority_server],
          op <- [:receive_steps, :get_doc, :steps_since, :transform],
          suffix <- [nil, :start, :stop, :exception] do
        if suffix do
          [:prosemirror_ex, prefix, op, suffix]
        else
          [:prosemirror_ex, prefix, op]
        end
      end

    on_exit(fn -> apply(:telemetry, :detach, [handler_id]) end)

    assert :ok =
             apply(:telemetry, :attach_many, [
               handler_id,
               candidate_events,
               fn ev, meas, meta, pid -> send(pid, {:tele, ev, meas, meta}) end,
               parent
             ])

    # Trigger version mismatch and invalid step
    assert {:error, :version_mismatch} = Server.receive_steps(server, "c2", 0, [step_json])

    assert {:error, :invalid_step, _} =
             Server.receive_steps(server, "c2", 1, [%{"stepType" => "bad"}])

    events =
      Stream.repeatedly(fn ->
        receive do
          {:tele, ev, meas, meta} -> {ev, meas, meta}
        after
          100 -> nil
        end
      end)
      |> Enum.take_while(&(&1 != nil))

    assert Enum.any?(events, fn {ev, _meas, meta} ->
             :receive_steps in ev and
               ((Map.has_key?(meta, :status) and Map.get(meta, :status) != :ok) or
                  (Map.has_key?(meta, :result) and Map.get(meta, :result) != :ok) or
                  Map.has_key?(meta, :error) or
                  Map.has_key?(meta, :reason) or
                  :exception in ev)
           end)
  end

  @tag :m5
  test "R5.5: conflicting idempotency_key (wrong client or payload) and fresh key on stale version are rejected" do
    schema = E2EHelper.basic_schema()
    doc0 = sample_doc(schema, "idemp")
    s1 = Step.to_json(insert_step(schema, 6, "!"))
    s_diff = Step.to_json(insert_step(schema, 6, "?"))

    server = start_supervised!({Server, schema: schema, doc: doc0})

    assert {:ok, 1} =
             E2EHelper.call_or_fail!(Server, :receive_steps, [
               server,
               "c1",
               0,
               [s1],
               [idempotency_key: "key-1"]
             ])

    # Same key from a DIFFERENT client_id must NOT return c1's {:ok, 1}
    res_other_client =
      E2EHelper.call_or_fail!(Server, :receive_steps, [
        server,
        "c2",
        0,
        [s1],
        [idempotency_key: "key-1"]
      ])

    assert match?({:error, _}, res_other_client)

    # Same client & key at v0 but DIFFERENT step payload must be rejected as conflict/mismatch
    res_diff_payload =
      E2EHelper.call_or_fail!(Server, :receive_steps, [
        server,
        "c1",
        0,
        [s_diff],
        [idempotency_key: "key-1"]
      ])

    assert match?({:error, _}, res_diff_payload)

    # Fresh key at stale version 0 returns :version_mismatch
    res_fresh_stale =
      E2EHelper.call_or_fail!(Server, :receive_steps, [
        server,
        "c1",
        0,
        [s1],
        [idempotency_key: "key-2"]
      ])

    assert res_fresh_stale == {:error, :version_mismatch}
    assert Server.get_version(server) == 1
  end
end
