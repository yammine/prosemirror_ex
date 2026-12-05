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
  end
end
