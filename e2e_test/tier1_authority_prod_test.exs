defmodule ProsemirrorEx.E2E.Tier1AuthorityProdTest do
  use ExUnit.Case, async: false

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.Authority
  alias ProsemirrorEx.Authority.Server
  alias ProsemirrorEx.E2EHelper
  alias ProsemirrorEx.Model.{Fragment, Node, Schema, Slice}
  alias ProsemirrorEx.Transform
  alias ProsemirrorEx.Transform.{AddMarkStep, Mapping, ReplaceStep, Step}

  @moduletag :e2e
  @moduletag :tier1
  @moduletag :m2

  defp sample_doc(schema, text) do
    Schema.node(schema, "doc", nil, [
      Schema.node(schema, "paragraph", nil, [Schema.text(schema, text)])
    ])
  end

  defp insert_step(schema, pos, text) do
    ReplaceStep.new(pos, pos, Slice.new(Fragment.from(Schema.text(schema, text)), 0, 0))
  end

  defp compile_test_broadcaster! do
    broadcaster_mod = E2EHelper.require_module!(ProsemirrorEx.Authority.Broadcaster)
    callbacks = broadcaster_mod.behaviour_info(:callbacks)
    uniq = System.unique_integer([:positive])
    mod = Module.concat([ProsemirrorEx.E2E, "TestBroadcaster#{uniq}"])

    init_clause =
      if {:init, 1} in callbacks do
        "def init(opts), do: {:ok, opts}\n"
      else
        ""
      end

    broadcast_clause =
      cond do
        {:broadcast, 2} in callbacks ->
          """
          def broadcast(opts, payload) do
            target = Keyword.fetch!(opts, :target)
            send(target, {:broadcaster_event, opts, payload})
            :ok
          end
          """

        {:broadcast, 3} in callbacks ->
          """
          def broadcast(opts, _topic, payload) do
            target = Keyword.fetch!(opts, :target)
            send(target, {:broadcaster_event, opts, payload})
            :ok
          end
          """

        true ->
          flunk("Unexpected Broadcaster callbacks: #{inspect(callbacks)}")
      end

    code = """
    defmodule #{inspect(mod)} do
      @behaviour #{inspect(broadcaster_mod)}
      #{init_clause}
      #{broadcast_clause}
    end
    """

    Code.compile_string(code)
    mod
  end

  defp compile_test_store!(agent_pid) do
    store_mod = E2EHelper.require_module!(ProsemirrorEx.Authority.Store)
    callbacks = store_mod.behaviour_info(:callbacks)
    assert callbacks != []

    # When both append_steps/4 and append_steps/5 are optional callbacks, implement
    # only append_steps/5 here so snapshot-less doc persistence is tested cleanly.
    callbacks =
      if {:append_steps, 5} in callbacks do
        List.delete(callbacks, {:append_steps, 4})
      else
        callbacks
      end

    uniq = System.unique_integer([:positive])
    mod = Module.concat([ProsemirrorEx.E2E, "TestStore#{uniq}"])

    clauses =
      Enum.map_join(callbacks, "\n", fn
        {:init, 1} ->
          "def init(opts), do: {:ok, opts}"

        {:load, 1} ->
          """
          def load(opts) do
            agent = Keyword.fetch!(opts, :agent)
            Agent.get(agent, fn state ->
              case state do
                nil -> {:ok, nil}
                saved -> {:ok, saved}
              end
            end)
          end
          """

        {:load, 2} ->
          """
          def load(_doc_id, opts) do
            agent = Keyword.fetch!(opts, :agent)
            Agent.get(agent, fn state ->
              case state do
                nil -> {:ok, nil}
                saved -> {:ok, saved}
              end
            end)
          end
          """

        {:save_snapshot, 2} ->
          """
          def save_snapshot(opts, snapshot) do
            agent = Keyword.fetch!(opts, :agent)
            Agent.update(agent, fn _ -> snapshot end)
            :ok
          end
          """

        {:save_snapshot, 3} ->
          """
          def save_snapshot(opts, version, doc_json) do
            agent = Keyword.fetch!(opts, :agent)
            Agent.update(agent, fn prev ->
              Map.merge(prev || %{}, %{version: version, doc_json: doc_json})
            end)
            :ok
          end
          """

        {:append_steps, 3} ->
          """
          def append_steps(opts, steps_json, client_ids) do
            agent = Keyword.fetch!(opts, :agent)
            Agent.update(agent, fn prev ->
              prev = prev || %{steps: [], step_client_ids: [], version: 0}
              %{prev |
                steps: (prev[:steps] || []) ++ steps_json,
                step_client_ids: (prev[:step_client_ids] || []) ++ client_ids,
                version: (prev[:version] || 0) + length(steps_json)
              }
            end)
            :ok
          end
          """

        {:append_steps, 4} ->
          """
          def append_steps(opts, new_version, steps_json, client_ids) do
            agent = Keyword.fetch!(opts, :agent)
            Agent.update(agent, fn prev ->
              prev = prev || %{steps: [], step_client_ids: [], version: 0}
              %{prev |
                version: new_version,
                steps: (prev[:steps] || []) ++ steps_json,
                step_client_ids: (prev[:step_client_ids] || []) ++ client_ids
              }
            end)
            :ok
          end
          """

        {:append_steps, 5} ->
          """
          def append_steps(opts, new_version, steps_json, client_ids, doc_json) do
            agent = Keyword.fetch!(opts, :agent)
            Agent.update(agent, fn prev ->
              prev = prev || %{steps: [], step_client_ids: [], version: 0, doc_json: nil}
              Map.merge(prev, %{
                version: new_version,
                doc_json: doc_json,
                steps: (prev[:steps] || []) ++ steps_json,
                step_client_ids: (prev[:step_client_ids] || []) ++ client_ids
              })
            end)
            :ok
          end
          """

        {:save, 2} ->
          """
          def save(opts, state) do
            agent = Keyword.fetch!(opts, :agent)
            Agent.update(agent, fn _ -> state end)
            :ok
          end
          """

        {:persist, 2} ->
          """
          def persist(opts, state) do
            agent = Keyword.fetch!(opts, :agent)
            Agent.update(agent, fn _ -> state end)
            :ok
          end
          """

        other ->
          flunk("Unsupported Authority.Store callback #{inspect(other)} in E2E test adapter")
      end)

    code = """
    defmodule #{inspect(mod)} do
      @behaviour #{inspect(store_mod)}
      #{clauses}
    end
    """

    Code.compile_string(code)
    {mod, [agent: agent_pid]}
  end

  test "R3.5: custom Authority.Broadcaster receives updates on accepted non-empty steps only" do
    broadcaster = compile_test_broadcaster!()
    schema = E2EHelper.basic_schema()
    doc = sample_doc(schema, "hello")

    server =
      start_supervised!(
        {Server, schema: schema, doc: doc, broadcaster: {broadcaster, target: self()}}
      )

    step1 = Step.to_json(insert_step(schema, 6, "!"))
    assert {:ok, 1} = Server.receive_steps(server, "c1", 0, [step1])

    assert_receive {:broadcaster_event, _opts,
                    %{version: 1, steps: [^step1], client_ids: ["c1"]}},
                   500

    # Empty batch and version mismatch must not invoke broadcaster
    assert {:ok, 1} = Server.receive_steps(server, "c1", 1, [])
    assert {:error, :version_mismatch} = Server.receive_steps(server, "c2", 0, [step1])
    refute_receive {:broadcaster_event, _, _}, 50
  end

  test "R3.5: Authority.Broadcaster.PhoenixPubSub broadcasts step updates to PubSub subscribers" do
    pubsub_broadcaster =
      E2EHelper.require_module!(ProsemirrorEx.Authority.Broadcaster.PhoenixPubSub)

    E2EHelper.require_module!(Phoenix.PubSub)

    uniq = System.unique_integer([:positive])
    pubsub_name = Module.concat([ProsemirrorEx.E2E, "PubSub#{uniq}"])
    topic = "doc:#{uniq}"

    start_supervised!({Phoenix.PubSub, name: pubsub_name})
    assert :ok = apply(Phoenix.PubSub, :subscribe, [pubsub_name, topic])

    schema = E2EHelper.basic_schema()
    doc = sample_doc(schema, "pubsub")

    server =
      start_supervised!(
        {Server,
         schema: schema,
         doc: doc,
         broadcaster: {pubsub_broadcaster, pubsub: pubsub_name, topic: topic}}
      )

    step_json = Step.to_json(insert_step(schema, 7, "!"))
    assert {:ok, 1} = Server.receive_steps(server, "client_ps", 0, [step_json])

    assert_receive {tag, %{version: 1, steps: [^step_json], client_ids: ["client_ps"]}}, 500
    assert tag in [:authority_update, :new_steps]
  end

  test "R3.6: catch_up_on_mismatch: true atomically returns missed steps for single-roundtrip rebase" do
    schema = E2EHelper.basic_schema()
    doc = sample_doc(schema, "hello world")

    default_server = start_supervised!({Server, schema: schema, doc: doc}, id: :default_srv)
    step_a1 = insert_step(schema, 12, "!")
    assert {:ok, 1} = Server.receive_steps(default_server, "a", 0, [Step.to_json(step_a1)])

    assert {:error, :version_mismatch} =
             Server.receive_steps(default_server, "b", 0, [Step.to_json(step_a1)])

    catchup_server =
      start_supervised!(
        {Server, schema: schema, doc: doc, catch_up_on_mismatch: true},
        id: :catchup_srv
      )

    step_a2 = insert_step(schema, 13, "?")

    assert {:ok, 2} =
             Server.receive_steps(catchup_server, "a", 0, [
               Step.to_json(step_a1),
               Step.to_json(step_a2)
             ])

    stale_b = insert_step(schema, 1, "Hey ")

    assert {:error, {:version_mismatch, %{version: 2, steps: missed, client_ids: ["a", "a"]}}} =
             Server.receive_steps(catchup_server, "b", 0, [Step.to_json(stale_b)])

    assert length(missed) == 2

    mapping =
      Enum.reduce(missed, Mapping.new(), fn s_json, acc ->
        s = Step.from_json(schema, s_json)
        Mapping.append_map(acc, Step.step_map(s))
      end)

    rebased_b = Step.map(stale_b, mapping)
    assert rebased_b != nil
    assert {:ok, 3} = Server.receive_steps(catchup_server, "b", 2, [Step.to_json(rebased_b)])

    {doc_json, 3} = Server.get_doc(catchup_server)
    final_doc = E2EHelper.doc_from_json!(schema, doc_json)
    E2EHelper.assert_valid_doc!(final_doc)
    assert Node.text_content(final_doc) == "Hey hello world!?"
  end

  test "R3.7: warm history hydration via steps: and step_client_ids: in Authority.new/3 and Server" do
    schema = E2EHelper.basic_schema()
    doc0 = sample_doc(schema, "init")
    s1 = insert_step(schema, 5, " 1")
    doc1 = Step.apply(s1, doc0).doc
    s2 = insert_step(schema, 7, " 2")
    doc2 = Step.apply(s2, doc1).doc

    auth =
      Authority.new(schema, doc2,
        version: 12,
        steps: [s1, s2],
        step_client_ids: ["c1", "c2"]
      )

    assert Authority.version(auth) == 12
    assert Authority.first_version(auth) == 10
    assert {:ok, [^s1, ^s2], ["c1", "c2"]} = Authority.steps_since(auth, 10)

    server =
      start_supervised!(
        {Server,
         schema: schema, doc: doc2, version: 12, steps: [s1, s2], step_client_ids: ["c1", "c2"]}
      )

    assert Server.get_version(server) == 12
    assert Server.first_version(server) == 10

    s1_json = Step.to_json(s1)
    s2_json = Step.to_json(s2)
    assert {:ok, [^s1_json, ^s2_json], ["c1", "c2"]} = Server.steps_since(server, 10)

    s3_json = Step.to_json(insert_step(schema, 9, "!"))
    assert {:ok, 13} = Server.receive_steps(server, "c3", 12, [s3_json])

    assert {:ok, [^s1_json, ^s2_json, ^s3_json], ["c1", "c2", "c3"]} =
             Server.steps_since(server, 10)
  end

  test "R3.7: Authority.Store persists and restores document and history across Server restarts" do
    {:ok, agent} = Agent.start_link(fn -> nil end)
    on_exit(fn -> if Process.alive?(agent), do: Agent.stop(agent) end)

    store = compile_test_store!(agent)
    schema = E2EHelper.basic_schema()
    doc = sample_doc(schema, "persisted")

    {:ok, pid1} = Server.start_link(schema: schema, doc: doc, store: store)
    s1_json = Step.to_json(insert_step(schema, 10, "!"))
    s2_json = Step.to_json(AddMarkStep.new(1, 11, Schema.mark(schema, "em")))

    assert {:ok, 1} = Server.receive_steps(pid1, "c1", 0, [s1_json])
    assert {:ok, 2} = Server.receive_steps(pid1, "c2", 1, [s2_json])
    {expected_doc_json, 2} = Server.get_doc(pid1)
    GenServer.stop(pid1, :normal)

    # Restart with same store and confirm warm state is restored
    pid2 = start_supervised!({Server, schema: schema, store: store}, id: :restored_srv)
    assert {^expected_doc_json, 2} = Server.get_doc(pid2)
    assert Server.get_version(pid2) == 2

    s3_json = Step.to_json(insert_step(schema, 11, "?"))
    assert {:ok, 3} = Server.receive_steps(pid2, "c3", 2, [s3_json])
    {final_doc_json, 3} = Server.get_doc(pid2)
    E2EHelper.assert_valid_doc!(E2EHelper.doc_from_json!(schema, final_doc_json))
  end

  test "R3.8: child_spec/1 uses restart: :transient, :idle_timeout stops :normal, and :hibernate_after hibernates" do
    schema = E2EHelper.basic_schema()
    doc = sample_doc(schema, "lifecycle")

    spec = E2EHelper.call_or_fail!(Server, :child_spec, [[schema: schema, id: :transient_check]])
    assert spec[:restart] == :transient

    # Idle timeout exits :normal and transient supervisor does not restart it
    {:ok, sup} =
      Supervisor.start_link(
        [{Server, schema: schema, doc: doc, idle_timeout: 50, id: :idle_child}],
        strategy: :one_for_one
      )

    on_exit(fn -> if Process.alive?(sup), do: Supervisor.stop(sup) end)

    [{:idle_child, child_pid, :worker, [Server]}] = Supervisor.which_children(sup)
    ref = Process.monitor(child_pid)
    assert_receive {:DOWN, ^ref, :process, ^child_pid, :normal}, 800

    assert wait_until(
             fn ->
               match?(
                 [{:idle_child, :undefined, :worker, [Server]}],
                 Supervisor.which_children(sup)
               )
             end,
             500
           )

    # Hibernate after inactivity and wake on demand
    hib_server = start_supervised!({Server, schema: schema, doc: doc, hibernate_after: 20})

    hib_states = [
      {:current_function, {:erlang, :hibernate, 3}},
      {:current_function, {:gen_server, :loop_hibernate, 4}}
    ]

    assert wait_until(
             fn ->
               Process.info(hib_server, :current_function) in hib_states
             end,
             500
           )

    assert Process.info(hib_server, :current_function) in hib_states

    assert {_doc_json, 0} = Server.get_doc(hib_server)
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

  test "R3.9: before_receive hook (1-arity, 2-arity, MFA) and batch/byte guardrails authorize valid batches" do
    schema = E2EHelper.basic_schema()
    doc = sample_doc(schema, "guarded")
    step_json = Step.to_json(insert_step(schema, 8, "!"))

    # 1-arity before_receive
    hook_1 = fn ctx ->
      client_id = if is_map(ctx), do: Map.get(ctx, :client_id), else: ctx
      if client_id == "allowed", do: :ok, else: {:error, :unauthorized}
    end

    srv1 =
      start_supervised!(
        {Server,
         schema: schema,
         doc: doc,
         before_receive: hook_1,
         max_steps_per_batch: 2,
         max_step_bytes: 2_000},
        id: :guard_1
      )

    assert {:error, :unauthorized} = Server.receive_steps(srv1, "blocked", 0, [step_json])
    assert Server.get_version(srv1) == 0
    assert {:ok, 1} = Server.receive_steps(srv1, "allowed", 0, [step_json])

    # 2-arity before_receive
    hook_2 = fn client_id, _ctx ->
      if client_id == "editor", do: :ok, else: {:error, :forbidden}
    end

    srv2 =
      start_supervised!({Server, schema: schema, doc: doc, before_receive: hook_2}, id: :guard_2)

    assert {:error, :forbidden} = Server.receive_steps(srv2, "viewer", 0, [step_json])
    assert {:ok, 1} = Server.receive_steps(srv2, "editor", 0, [step_json])

    # MFA before_receive
    uniq = System.unique_integer([:positive])
    gate_mod = Module.concat([ProsemirrorEx.E2E, "AuthGate#{uniq}"])

    Code.compile_string("""
    defmodule #{inspect(gate_mod)} do
      def allow?(ctx_or_id, expected) do
        cid = if is_map(ctx_or_id), do: Map.get(ctx_or_id, :client_id), else: ctx_or_id
        if cid == expected, do: :ok, else: {:error, :mfa_denied}
      end
    end
    """)

    srv3 =
      start_supervised!(
        {Server, schema: schema, doc: doc, before_receive: {gate_mod, :allow?, ["mfa_ok"]}},
        id: :guard_3
      )

    assert {:error, :mfa_denied} = Server.receive_steps(srv3, "other", 0, [step_json])
    assert {:ok, 1} = Server.receive_steps(srv3, "mfa_ok", 0, [step_json])
  end

  test "R3.10: Authority.mapping_since/2, rebase_steps/3, and Server.transform/4 converge concurrent edits" do
    schema = E2EHelper.basic_schema()
    doc0 = sample_doc(schema, "hello world")

    # Pure Authority mapping_since & rebase_steps
    s1 = insert_step(schema, 12, "!")
    {:ok, auth1} = Authority.receive_steps(Authority.new(schema, doc0), "a", 0, [s1])

    mapping =
      case E2EHelper.call_or_fail!(Authority, :mapping_since, [auth1, 0]) do
        {:ok, %Mapping{} = m} -> m
        %Mapping{} = m -> m
      end

    assert Mapping.map(mapping, 1) == 1

    stale_b = insert_step(schema, 1, "Hey ")

    rebased_steps =
      case E2EHelper.call_or_fail!(Authority, :rebase_steps, [auth1, 0, [stale_b]]) do
        {:ok, steps} -> steps
        {:ok, steps, %Mapping{}} -> steps
      end

    assert {:ok, auth2} = Authority.receive_steps(auth1, "b", 1, rebased_steps)
    assert Node.text_content(Authority.doc(auth2)) == "Hey hello world!"

    # Server.transform/4 atomic mutation + broadcast
    server = start_supervised!({Server, schema: schema, doc: doc0})
    assert :ok = Server.subscribe(server)

    assert {:ok, 1} = Server.receive_steps(server, "a", 0, [Step.to_json(s1)])
    assert_receive {:authority_update, %{version: 1}}, 500

    transform_res =
      E2EHelper.call_or_fail!(Server, :transform, [
        server,
        "srv",
        fn current_doc ->
          Transform.new(current_doc)
          |> Transform.insert(1, Schema.text(schema, ">> "))
        end
      ])

    assert match?({:ok, 2}, transform_res) or match?({:ok, 2, _}, transform_res)
    assert_receive {:authority_update, %{version: 2, client_ids: ["srv"]}}, 500

    {doc_json, 2} = Server.get_doc(server)
    final_doc = E2EHelper.doc_from_json!(schema, doc_json)
    E2EHelper.assert_valid_doc!(final_doc)
    assert Node.text_content(final_doc) == ">> hello world!"
  end

  test "R3.11: optional :telemetry emits structured events for Authority.Server operations" do
    E2EHelper.require_module!(:telemetry)

    parent = self()
    uniq = System.unique_integer([:positive])
    handler_id = "e2e-authority-telemetry-#{uniq}"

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

    handler_fn = fn event, measurements, metadata, target ->
      send(target, {:telemetry_event, event, measurements, metadata})
    end

    on_exit(fn -> apply(:telemetry, :detach, [handler_id]) end)

    assert :ok =
             apply(:telemetry, :attach_many, [handler_id, candidate_events, handler_fn, parent])

    schema = E2EHelper.basic_schema()
    doc = sample_doc(schema, "telemetry")
    server = start_supervised!({Server, schema: schema, doc: doc})

    step_json = Step.to_json(insert_step(schema, 10, "!"))
    assert {:ok, 1} = Server.receive_steps(server, "c1", 0, [step_json])
    assert {_, 1} = Server.get_doc(server)
    assert {:ok, [^step_json], ["c1"]} = Server.steps_since(server, 0)

    events =
      Stream.repeatedly(fn ->
        receive do
          {:telemetry_event, ev, meas, meta} -> {ev, meas, meta}
        after
          100 -> nil
        end
      end)
      |> Enum.take_while(&(&1 != nil))

    assert Enum.any?(events, fn {ev, meas, meta} ->
             :receive_steps in ev and is_map(meas) and is_map(meta)
           end)
  end

  test "R3.12: examples/collab_demo DocServer migrates onto Authority.Server and demo tests pass if deps exist" do
    repo_root = Path.expand("..", __DIR__)
    collab_dir = Path.join(repo_root, "examples/collab_demo")
    doc_server_path = Path.join(collab_dir, "lib/collab_demo/doc_server.ex")
    assert File.exists?(doc_server_path)

    doc_server_src = File.read!(doc_server_path)
    ast = Code.string_to_quoted!(doc_server_src)
    assert ast != nil
    assert doc_server_src =~ "Authority.Server"
    refute doc_server_src =~ "Authority.receive_steps("

    demo_tests = Path.wildcard(Path.join(collab_dir, "test/**/*_test.exs"))
    assert demo_tests != []

    if File.dir?(Path.join(collab_dir, "deps")) do
      {output, status} = System.cmd("mix", ["test"], cd: collab_dir, stderr_to_stdout: true)
      assert status == 0, "Expected examples/collab_demo mix test to pass, got:\n#{output}"
    end
  end

  @tag :m5
  test "R5.5: retry idempotency returns original accepted version without duplicating steps" do
    schema = E2EHelper.basic_schema()
    doc0 = sample_doc(schema, "retry")
    s1 = insert_step(schema, 6, "!")
    s1_json = Step.to_json(s1)
    s2 = insert_step(schema, 7, "?")
    s2_json = Step.to_json(s2)

    # Pure Authority idempotency
    auth0 = Authority.new(schema, doc0)

    assert {:ok, auth1} =
             E2EHelper.call_or_fail!(Authority, :receive_steps, [
               auth0,
               "c1",
               0,
               [s1],
               [idempotency_key: "req-1"]
             ])

    assert {:ok, auth2} =
             E2EHelper.call_or_fail!(Authority, :receive_steps, [
               auth1,
               "c2",
               1,
               [s2],
               [idempotency_key: "req-2"]
             ])

    assert {:ok, auth_retry} =
             E2EHelper.call_or_fail!(Authority, :receive_steps, [
               auth2,
               "c1",
               0,
               [s1],
               [idempotency_key: "req-1"]
             ])

    assert Authority.version(auth_retry) == 2
    assert {:ok, [^s1, ^s2], ["c1", "c2"]} = Authority.steps_since(auth_retry, 0)

    # Server idempotency
    server = start_supervised!({Server, schema: schema, doc: doc0})
    assert :ok = Server.subscribe(server)

    assert {:ok, 1} =
             E2EHelper.call_or_fail!(Server, :receive_steps, [
               server,
               "c1",
               0,
               [s1_json],
               [idempotency_key: "srv-req-1"]
             ])

    assert_receive {:authority_update, %{version: 1}}, 500

    assert {:ok, 2} =
             E2EHelper.call_or_fail!(Server, :receive_steps, [
               server,
               "c2",
               1,
               [s2_json],
               [idempotency_key: "srv-req-2"]
             ])

    assert_receive {:authority_update, %{version: 2}}, 500

    # Duplicate retry from c1 at stale version 0 with same idempotency_key
    assert {:ok, 1} =
             E2EHelper.call_or_fail!(Server, :receive_steps, [
               server,
               "c1",
               0,
               [s1_json],
               [idempotency_key: "srv-req-1"]
             ])

    assert Server.get_version(server) == 2
    assert {:ok, [^s1_json, ^s2_json], ["c1", "c2"]} = Server.steps_since(server, 0)
    refute_receive {:authority_update, _}, 50
  end
end
