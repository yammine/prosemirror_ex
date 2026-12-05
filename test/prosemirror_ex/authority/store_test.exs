defmodule ProsemirrorEx.Authority.StoreTest do
  use ExUnit.Case, async: true

  import ProsemirrorEx.TestHelpers

  alias ProsemirrorEx.Authority.{Server, Store}
  alias ProsemirrorEx.Model.{Fragment, Node, Schema, Slice}
  alias ProsemirrorEx.Transform.{ReplaceStep, Step, Transform}

  defmodule AgentStore do
    @behaviour Store

    @impl true
    def init(opts), do: {:ok, opts}

    @impl true
    def load(opts) do
      {:ok, Agent.get(Keyword.fetch!(opts, :agent), & &1)}
    end

    @impl true
    def append_steps(opts, new_version, steps_json, client_ids, doc_json) do
      Agent.update(Keyword.fetch!(opts, :agent), fn prev ->
        prev = prev || %{steps: [], step_client_ids: [], version: 0, doc_json: nil}

        %{
          prev
          | version: new_version,
            doc_json: doc_json,
            steps: prev.steps ++ steps_json,
            step_client_ids: prev.step_client_ids ++ client_ids
        }
      end)

      :ok
    end

    @impl true
    def save_snapshot(opts, version, doc_json) do
      Agent.update(Keyword.fetch!(opts, :agent), fn prev ->
        Map.merge(prev || %{}, %{snapshot_called: true, version: version, doc_json: doc_json})
      end)

      :ok
    end
  end

  defmodule MinimalStore do
    @behaviour Store

    @impl true
    def load(opts), do: {:ok, Keyword.get(opts, :initial)}

    @impl true
    def append_steps(opts, _new_version, _steps_json, _client_ids, _doc_json) do
      Keyword.get(opts, :append_result, :ok)
    end
  end

  defmodule RaisingStore do
    @behaviour Store

    @impl true
    def load(_opts), do: {:ok, nil}

    @impl true
    def append_steps(_opts, _v, _steps, _cids, _doc), do: raise("disk failure")
  end

  defmodule SlowLoadStore do
    @behaviour Store

    @impl true
    def init(opts), do: {:ok, opts}

    @impl true
    def load(opts) do
      parent = Keyword.fetch!(opts, :parent)
      send(parent, {:load_started, self()})

      receive do
        {:release_load, result} -> result
      after
        2_000 -> {:error, :load_timeout}
      end
    end

    @impl true
    def append_steps(_opts, _v, _steps, _cids, _doc), do: :ok
  end

  defmodule SnapshotTrackingStore do
    @behaviour Store

    @impl true
    def init(opts), do: {:ok, opts}

    @impl true
    def load(_opts), do: {:ok, nil}

    @impl true
    def append_steps(opts, new_version, steps_json, client_ids, doc_json) do
      agent = Keyword.fetch!(opts, :agent)

      Agent.update(agent, fn state ->
        %{
          state
          | appends: state.appends ++ [{new_version, steps_json, client_ids, doc_json}]
        }
      end)

      :ok
    end

    @impl true
    def save_snapshot(opts, version, doc_json) do
      agent = Keyword.fetch!(opts, :agent)

      Agent.get_and_update(agent, fn state ->
        next = %{state | snapshots: state.snapshots ++ [{version, doc_json}]}

        case Map.get(state, :snapshot_error) do
          nil -> {:ok, next}
          :raise -> {:raise, next}
          err -> {err, next}
        end
      end)
      |> case do
        :raise -> raise("snapshot boom")
        other -> other
      end
    end
  end

  defmodule FencedStore do
    @behaviour Store

    @impl true
    def init(opts), do: {:ok, opts}

    @impl true
    def load(_opts), do: {:ok, nil}

    @impl true
    def append_steps(opts, _new_version, _steps_json, _client_ids, _doc_json) do
      Keyword.get(opts, :result, {:error, :stale_authority})
    end
  end

  defmodule LazyAppendStore do
    @behaviour Store

    @impl true
    def init(opts), do: {:ok, opts}

    @impl true
    def load(opts) do
      agent = Keyword.fetch!(opts, :agent)
      {:ok, Agent.get(agent, &Map.get(&1, :initial))}
    end

    @impl true
    def append_steps(opts, new_version, steps_json, client_ids) do
      agent = Keyword.fetch!(opts, :agent)

      Agent.get_and_update(agent, fn state ->
        case Map.get(state, :append_result, :ok) do
          :ok ->
            next = %{
              state
              | appends: state.appends ++ [{new_version, steps_json, client_ids}]
            }

            {:ok, next}

          err ->
            {err, state}
        end
      end)
    end

    @impl true
    def save_snapshot(opts, version, doc_json) do
      agent = Keyword.fetch!(opts, :agent)

      Agent.update(agent, fn state ->
        %{state | snapshots: state.snapshots ++ [{version, doc_json}]}
      end)

      :ok
    end
  end

  defmodule InvalidNoAppendStore do
    def init(opts), do: {:ok, opts}
    def load(_opts), do: {:ok, nil}
  end

  defp make_step_json(schema, text, pos) do
    ReplaceStep.new(pos, pos, Slice.new(Fragment.from(Schema.text(schema, text)), 0, 0))
    |> Step.to_json()
  end

  describe "Authority.Store persistence & hydration" do
    test "persists on receive_steps and transform, restores across restarts, and skips cold save_snapshot" do
      {:ok, agent} = Agent.start_link(fn -> nil end)
      on_exit(fn -> if Process.alive?(agent), do: Agent.stop(agent) end)

      schema = test_schema()
      {doc_node, _} = doc([p(["hello"])])
      store = {AgentStore, [agent: agent]}

      {:ok, srv1} = Server.start_link(schema: schema, doc: doc_node, store: store)
      assert Agent.get(agent, & &1) == nil

      # Empty batch does not persist
      assert {:ok, 0} = Server.receive_steps(srv1, "c1", 0, [])
      assert Agent.get(agent, & &1) == nil

      step1 = make_step_json(schema, " world", 6)
      assert {:ok, 1} = Server.receive_steps(srv1, "c1", 0, [step1])

      assert {:ok, 2} =
               Server.transform(srv1, "srv", fn d ->
                 Transform.new(d) |> Transform.insert(12, Schema.text(schema, "!"))
               end)

      {expected_doc, 2} = Server.get_doc(srv1)
      GenServer.stop(srv1, :normal)

      saved = Agent.get(agent, & &1)
      refute Map.has_key?(saved, :snapshot_called)
      assert saved.version == 2
      assert length(saved.steps) == 2

      # Restart with same store
      srv2 = start_supervised!({Server, schema: schema, store: store}, id: :restored)
      assert {^expected_doc, 2} = Server.get_doc(srv2)
      assert Server.first_version(srv2) == 0
      assert {:ok, [_, _], ["c1", "srv"]} = Server.steps_since(srv2, 0)
    end

    test "hydrates string-keyed store snapshots and trims excess steps to max_history" do
      schema = test_schema()
      s1 = make_step_json(schema, "b", 2)
      s2 = make_step_json(schema, "c", 3)
      s3 = make_step_json(schema, "d", 4)
      doc3 = Node.to_json(elem(doc([p(["abcd"])]), 0))

      saved = %{
        "doc" => doc3,
        "version" => 3,
        "steps" => [s1, s2, s3],
        "client_ids" => ["c1", "c2", "c3"]
      }

      srv =
        start_supervised!(
          {Server, schema: schema, max_history: 2, store: {MinimalStore, initial: saved}}
        )

      assert Server.get_version(srv) == 3
      assert Server.first_version(srv) == 1
      assert {:error, :history_unavailable} = Server.steps_since(srv, 0)
      assert {:ok, [^s2, ^s3], ["c2", "c3"]} = Server.steps_since(srv, 1)
    end

    test "rolls back state and skips broadcast when append_steps fails or raises" do
      schema = test_schema()
      {doc_node, _} = doc([p(["hello"])])
      step_json = make_step_json(schema, "!", 6)

      srv_err =
        start_supervised!(
          {Server,
           schema: schema,
           doc: doc_node,
           store: {MinimalStore, append_result: {:error, :disk_full}}},
          id: :err_store
        )

      assert :ok = Server.subscribe(srv_err)

      assert {:error, {:store_failed, :disk_full}} =
               Server.receive_steps(srv_err, "c1", 0, [step_json])

      assert Server.get_version(srv_err) == 0
      assert {doc_json, 0} = Server.get_doc(srv_err)
      assert doc_json == Node.to_json(doc_node)
      refute_receive {:authority_update, _}, 50

      srv_raise =
        start_supervised!({Server, schema: schema, doc: doc_node, store: RaisingStore},
          id: :raise_store
        )

      assert {:error, {:store_failed, "disk failure"}} =
               Server.receive_steps(srv_raise, "c1", 0, [step_json])

      assert Process.alive?(srv_raise)
      assert Server.get_version(srv_raise) == 0
    end

    test "hydrate: :async does not block start_link/1 on Store.load/1 and serves calls once hydrated" do
      schema = test_schema()
      doc5 = Node.to_json(elem(doc([p(["hydrated"])]), 0))
      saved = %{doc_json: doc5, version: 5, steps: [], step_client_ids: []}

      # start_link returns immediately even though SlowLoadStore blocks waiting for :release_load
      {:ok, srv} =
        Server.start_link(
          schema: schema,
          hydrate: :async,
          store: {SlowLoadStore, parent: self()}
        )

      assert_receive {:load_started, ^srv}, 500

      # Queue a get_doc call while hydration is in progress
      caller = Task.async(fn -> Server.get_doc(srv) end)
      send(srv, {:release_load, {:ok, saved}})

      assert {^doc5, 5} = Task.await(caller, 1_000)
      assert :ok = GenServer.stop(srv, :normal)
    end

    test "hydrate: :async stops cleanly with {:shutdown, {:hydration_failed, reason}} if Store.load/1 fails" do
      schema = test_schema()
      Process.flag(:trap_exit, true)

      {:ok, srv} =
        Server.start_link(
          schema: schema,
          hydrate: :async,
          store: {SlowLoadStore, parent: self()}
        )

      ref = Process.monitor(srv)
      assert_receive {:load_started, ^srv}, 500
      send(srv, {:release_load, {:error, :db_unreachable}})

      assert_receive {:DOWN, ^ref, :process, ^srv,
                      {:shutdown, {:hydration_failed, :db_unreachable}}},
                     1_000
    end

    test "hydrate: :async corrupt store under DynamicSupervisor does not restart-loop or kill healthy sibling" do
      schema = test_schema()
      {doc_node, _} = doc([p(["healthy"])])

      {:ok, sup} =
        DynamicSupervisor.start_link(
          strategy: :one_for_one,
          max_restarts: 3,
          max_seconds: 5
        )

      on_exit(fn -> if Process.alive?(sup), do: DynamicSupervisor.stop(sup) end)

      {:ok, healthy} =
        DynamicSupervisor.start_child(sup, {Server, schema: schema, doc: doc_node})

      healthy_ref = Process.monitor(healthy)

      corrupt_saved = %{"doc" => %{"type" => "nonexistent_node"}, "version" => 1}

      {:ok, corrupt} =
        DynamicSupervisor.start_child(
          sup,
          {Server, schema: schema, hydrate: :async, store: {SlowLoadStore, parent: self()}}
        )

      corrupt_ref = Process.monitor(corrupt)
      assert_receive {:load_started, ^corrupt}, 500
      send(corrupt, {:release_load, {:ok, corrupt_saved}})

      assert_receive {:DOWN, ^corrupt_ref, :process, ^corrupt,
                      {:shutdown, {:hydration_failed, _reason}}},
                     1_000

      # Give the supervisor time to ensure no restart storm occurs
      Process.sleep(100)
      assert Process.alive?(sup)
      assert Process.alive?(healthy)
      refute_receive {:DOWN, ^healthy_ref, :process, ^healthy, _}, 0
      assert %{active: 1} = DynamicSupervisor.count_children(sup)
      assert {:ok, 1} = Server.receive_steps(healthy, "c1", 0, [make_step_json(schema, "!", 8)])
    end

    test "snapshot_every calls Store.save_snapshot/3 periodically and on graceful idle/normal shutdown" do
      {:ok, agent} = Agent.start_link(fn -> %{appends: [], snapshots: []} end)
      on_exit(fn -> if Process.alive?(agent), do: Agent.stop(agent) end)

      schema = test_schema()
      {doc_node, _} = doc([p(["a"])])

      {:ok, srv} =
        Server.start_link(
          schema: schema,
          doc: doc_node,
          snapshot_every: 2,
          idle_timeout: 120,
          store: {SnapshotTrackingStore, agent: agent}
        )

      # Step 1: below threshold -> no snapshot yet
      assert {:ok, 1} = Server.receive_steps(srv, "c1", 0, [make_step_json(schema, "b", 2)])
      assert Agent.get(agent, & &1.snapshots) == []

      # Step 2: hits snapshot_every: 2 -> snapshot saved at version 2
      assert {:ok, 2} = Server.receive_steps(srv, "c1", 1, [make_step_json(schema, "c", 3)])
      assert [{2, snap2}] = Agent.get(agent, & &1.snapshots)
      assert Node.text_content(Node.from_json(schema, snap2)) == "abc"

      # Step 3: unsnapshotted step pending, then let idle_timeout shut server down gracefully
      assert {:ok, 3} = Server.receive_steps(srv, "c1", 2, [make_step_json(schema, "d", 4)])
      assert length(Agent.get(agent, & &1.snapshots)) == 1

      ref = Process.monitor(srv)
      assert_receive {:DOWN, ^ref, :process, ^srv, :normal}, 1_000

      # Graceful idle shutdown persisted final snapshot at version 3
      assert [{2, _}, {3, snap3}] = Agent.get(agent, & &1.snapshots)
      assert Node.text_content(Node.from_json(schema, snap3)) == "abcd"
    end

    test "snapshot_every persists final snapshot on DynamicSupervisor.terminate_child/2 shutdown and ignores :normal non-parent exits" do
      {:ok, agent} = Agent.start_link(fn -> %{appends: [], snapshots: []} end)
      on_exit(fn -> if Process.alive?(agent), do: Agent.stop(agent) end)

      sup = start_supervised!(DynamicSupervisor)
      schema = test_schema()
      {doc_node, _} = doc([p(["a"])])

      {:ok, srv} =
        DynamicSupervisor.start_child(
          sup,
          {Server,
           schema: schema,
           doc: doc_node,
           snapshot_every: 10,
           store: {SnapshotTrackingStore, agent: agent}}
        )

      assert {:ok, 1} = Server.receive_steps(srv, "c1", 0, [make_step_json(schema, "b", 2)])
      assert Agent.get(agent, & &1.snapshots) == []

      # Normal exit from a non-parent linked process leaves the trap_exit server alive
      linked =
        spawn(fn ->
          Process.link(srv)
          exit(:normal)
        end)

      linked_ref = Process.monitor(linked)
      assert_receive {:DOWN, ^linked_ref, :process, ^linked, :normal}, 500
      assert Process.alive?(srv)
      assert Server.get_version(srv) == 1

      # Supervisor shutdown triggers terminate/2 and flushes unsnapshotted steps
      srv_ref = Process.monitor(srv)
      assert :ok = DynamicSupervisor.terminate_child(sup, srv)
      assert_receive {:DOWN, ^srv_ref, :process, ^srv, :shutdown}, 500

      assert [{1, snap1}] = Agent.get(agent, & &1.snapshots)
      assert Node.text_content(Node.from_json(schema, snap1)) == "ab"
    end

    test "trap_exit server propagates abnormal exits from linked non-parent helpers without flushing snapshot" do
      {:ok, agent} = Agent.start_link(fn -> %{appends: [], snapshots: []} end)
      on_exit(fn -> if Process.alive?(agent), do: Agent.stop(agent) end)

      schema = test_schema()
      {doc_node, _} = doc([p(["a"])])

      {:ok, srv} =
        Server.start(
          schema: schema,
          doc: doc_node,
          snapshot_every: 10,
          store: {SnapshotTrackingStore, agent: agent}
        )

      assert {:ok, 1} = Server.receive_steps(srv, "c1", 0, [make_step_json(schema, "b", 2)])
      srv_ref = Process.monitor(srv)

      # Abnormal exit from a linked helper process must NOT be silently swallowed
      spawn(fn ->
        Process.link(srv)
        exit(:linked_helper_crash)
      end)

      assert_receive {:DOWN, ^srv_ref, :process, ^srv, :linked_helper_crash}, 500
      assert Agent.get(agent, & &1.snapshots) == []
    end

    test "4-arity Store.append_steps/4 skips eager Node.to_json between snapshots and still fires periodic and shutdown snapshots" do
      {:ok, agent} = Agent.start_link(fn -> %{appends: [], snapshots: []} end)
      on_exit(fn -> if Process.alive?(agent), do: Agent.stop(agent) end)

      schema = test_schema()
      {doc_node, _} = doc([p(["a"])])

      # Store missing both append_steps/4 and append_steps/5 is rejected
      assert {:error, {:invalid_store, InvalidNoAppendStore}} =
               Server.start(schema: schema, doc: doc_node, store: InvalidNoAppendStore)

      {:ok, srv} =
        Server.start_link(
          schema: schema,
          doc: doc_node,
          snapshot_every: 2,
          store: {LazyAppendStore, agent: agent}
        )

      # Step 1: persisted via append_steps/4 without computing doc_json (cache stays nil)
      s1 = make_step_json(schema, "b", 2)
      assert {:ok, 1} = Server.receive_steps(srv, "c1", 0, [s1])
      assert :sys.get_state(srv).doc_json_cache == nil
      assert %{appends: [{1, [^s1], ["c1"]}], snapshots: []} = Agent.get(agent, & &1)

      # Step 2: hits snapshot_every: 2 -> lazily computes doc_json and saves snapshot + populates cache
      s2 = make_step_json(schema, "c", 3)
      assert {:ok, 2} = Server.receive_steps(srv, "c2", 1, [s2])
      assert {2, snap2} = :sys.get_state(srv).doc_json_cache
      assert %{snapshots: [{2, ^snap2}]} = Agent.get(agent, & &1)
      assert Node.text_content(Node.from_json(schema, snap2)) == "abc"

      # Step 3: unsnapshotted, doc_json stays lazy nil until graceful shutdown flushes snapshot
      s3 = make_step_json(schema, "d", 4)
      assert {:ok, 3} = Server.receive_steps(srv, "c3", 2, [s3])
      assert :sys.get_state(srv).doc_json_cache == nil

      assert :ok = GenServer.stop(srv, :normal)
      assert %{snapshots: [{2, _}, {3, snap3}]} = Agent.get(agent, & &1)
      assert Node.text_content(Node.from_json(schema, snap3)) == "abcd"
    end

    test "snapshot_every skips cleanly when Store does not export save_snapshot/3 and survives snapshot errors" do
      schema = test_schema()
      {doc_node, _} = doc([p(["a"])])

      # MinimalStore does not implement optional save_snapshot/3
      srv_min =
        start_supervised!(
          {Server, schema: schema, doc: doc_node, snapshot_every: 1, store: {MinimalStore, []}},
          id: :min_snap
        )

      assert {:ok, 1} = Server.receive_steps(srv_min, "c1", 0, [make_step_json(schema, "b", 2)])
      assert Server.get_version(srv_min) == 1

      # Raising save_snapshot/3 does not crash server or roll back already-appended step
      {:ok, agent} =
        Agent.start_link(fn -> %{appends: [], snapshots: [], snapshot_error: :raise} end)

      on_exit(fn -> if Process.alive?(agent), do: Agent.stop(agent) end)

      srv_boom =
        start_supervised!(
          {Server,
           schema: schema,
           doc: doc_node,
           snapshot_every: 1,
           store: {SnapshotTrackingStore, agent: agent}},
          id: :boom_snap
        )

      assert {:ok, 1} = Server.receive_steps(srv_boom, "c1", 0, [make_step_json(schema, "b", 2)])
      assert Process.alive?(srv_boom)
      assert Server.get_version(srv_boom) == 1
    end

    test "stale_authority fencing stops gracefully without respawning, broadcasting, or flushing snapshots" do
      schema = test_schema()
      {doc_node, _} = doc([p(["fence"])])
      step_json = make_step_json(schema, "!", 6)

      # 1. receive_steps fenced out
      {:ok, srv1} = Server.start(schema: schema, doc: doc_node, store: FencedStore)
      assert :ok = Server.subscribe(srv1)
      ref1 = Process.monitor(srv1)

      assert {:error, :stale_authority} = Server.receive_steps(srv1, "c1", 0, [step_json])
      assert_receive {:DOWN, ^ref1, :process, ^srv1, {:shutdown, {:stale_authority, 0}}}, 500
      refute_receive {:authority_update, _}, 50

      # 2. transform fenced out
      {:ok, srv2} = Server.start(schema: schema, doc: doc_node, store: FencedStore)
      assert :ok = Server.subscribe(srv2)
      ref2 = Process.monitor(srv2)

      assert {:error, :stale_authority} =
               Server.transform(srv2, "srv", fn d ->
                 Transform.new(d) |> Transform.insert(6, Schema.text(schema, "!"))
               end)

      assert_receive {:DOWN, ^ref2, :process, ^srv2, {:shutdown, {:stale_authority, 0}}}, 500
      refute_receive {:authority_update, _}, 50

      # 3. Under DynamicSupervisor with restart: :transient and snapshot_every, fenced node
      # retires cleanly without respawning and does NOT flush a stale snapshot on terminate.
      {:ok, agent} = Agent.start_link(fn -> %{appends: [], snapshots: [], append_result: :ok} end)
      on_exit(fn -> if Process.alive?(agent), do: Agent.stop(agent) end)

      sup = start_supervised!(DynamicSupervisor, id: :fenced_sup)

      {:ok, srv3} =
        DynamicSupervisor.start_child(
          sup,
          {Server,
           schema: schema,
           doc: doc_node,
           snapshot_every: 10,
           store: {LazyAppendStore, agent: agent}}
        )

      assert {:ok, 1} = Server.receive_steps(srv3, "c1", 0, [step_json])
      Agent.update(agent, &Map.put(&1, :append_result, {:error, :stale_authority}))

      ref3 = Process.monitor(srv3)

      assert {:error, :stale_authority} =
               Server.receive_steps(srv3, "c1", 1, [make_step_json(schema, "?", 7)])

      assert_receive {:DOWN, ^ref3, :process, ^srv3, {:shutdown, {:stale_authority, 1}}}, 500
      Process.sleep(50)
      assert %{active: 0} = DynamicSupervisor.count_children(sup)
      assert Agent.get(agent, & &1.snapshots) == []
    end

    test "crash_on_store_error: true stops on unexpected exceptions/exits while preserving clean error rollback" do
      schema = test_schema()
      {doc_node, _} = doc([p(["safe"])])
      step_json = make_step_json(schema, "!", 5)

      # Explicit clean {:error, :disk_full} rolls back safely without stopping even with crash_on_store_error: true
      srv_clean =
        start_supervised!(
          {Server,
           schema: schema,
           doc: doc_node,
           crash_on_store_error: true,
           store: {MinimalStore, append_result: {:error, :disk_full}}},
          id: :clean_err
        )

      assert {:error, {:store_failed, :disk_full}} =
               Server.receive_steps(srv_clean, "c1", 0, [step_json])

      assert Process.alive?(srv_clean)
      assert Server.get_version(srv_clean) == 0

      # Unexpected raise stops the server when crash_on_store_error: true
      {:ok, srv_crash} =
        Server.start(
          schema: schema,
          doc: doc_node,
          crash_on_store_error: true,
          store: RaisingStore
        )

      ref = Process.monitor(srv_crash)

      assert {:error, {:store_failed, "disk failure"}} =
               Server.receive_steps(srv_crash, "c1", 0, [step_json])

      assert_receive {:DOWN, ^ref, :process, ^srv_crash, {:store_error, "disk failure"}}, 500
    end
  end
end
