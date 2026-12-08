defmodule CollabDemo.DocServerTest do
  use ExUnit.Case, async: true

  alias CollabDemo.DocServer
  alias ProsemirrorEx.Model.{Node, Schema}
  alias ProsemirrorEx.Transform
  alias ProsemirrorEx.Transform.Step

  defp insert_text_step(schema, doc, pos, text) do
    tr = Transform.new(doc) |> Transform.insert(pos, Schema.text(schema, text))
    [step] = Transform.steps(tr)
    {Step.to_json(step), tr.doc}
  end

  defp start_isolated_server(opts \\ []) do
    unique_id = {:doc_server, System.unique_integer([:positive])}

    server_opts =
      Keyword.merge(
        [name: nil, id: unique_id, broadcaster: nil],
        opts
      )

    start_supervised!({DocServer, server_opts})
  end

  describe "build_schema/0 and initial_doc/1" do
    test "builds Tiptap StarterKit schema with camelCase wire names and expected attrs" do
      schema = DocServer.build_schema()

      assert Map.keys(schema.marks) |> Enum.sort() == [
               "bold",
               "code",
               "italic",
               "link",
               "strike",
               "underline"
             ]

      ordered_list = schema.nodes["orderedList"]
      assert ordered_list != nil
      assert ordered_list.attrs["start"].default == 1

      heading = schema.nodes["heading"]
      assert heading != nil
      assert heading.attrs["level"].default == 1

      code_block = schema.nodes["codeBlock"]
      assert code_block != nil
      assert code_block.attrs["language"].default == nil

      for node_name <-
            ~w(doc paragraph heading blockquote bulletList orderedList listItem horizontalRule codeBlock hardBreak text) do
        assert Map.has_key?(schema.nodes, node_name), "expected node #{node_name} in schema"
      end
    end

    test "initial_doc/1 produces valid heading + paragraph document" do
      schema = DocServer.build_schema()
      doc = DocServer.initial_doc(schema)

      assert Node.check(doc) == :ok
      assert doc.type.name == "doc"
      assert Node.child_count(doc) == 2

      heading = Node.child(doc, 0)
      assert heading.type.name == "heading"
      assert heading.attrs["level"] == 1
      assert Node.text_content(heading) == "Collaborative Editing Demo"

      paragraph = Node.child(doc, 1)
      assert paragraph.type.name == "paragraph"
      assert Node.text_content(paragraph) == "Type in either editor — changes sync in real time."
    end
  end

  describe "child_spec/1 and isolated startup" do
    test "child_spec/1 defaults restart to :transient and derives id" do
      spec = DocServer.child_spec([])
      assert spec.id == DocServer
      assert spec.restart == :transient
      assert spec.start == {DocServer, :start_link, [[]]}

      named_spec = DocServer.child_spec(name: :custom_doc)
      assert named_spec.id == :custom_doc
      assert named_spec.restart == :transient

      custom_id_spec = DocServer.child_spec(id: :my_id, name: nil, restart: :temporary)
      assert custom_id_spec.id == :my_id
      assert custom_id_spec.restart == :temporary
    end

    test "child_spec/1 and start_link/1 accept non-list legacy arguments like :ok" do
      expected = %{
        id: DocServer,
        restart: :transient,
        start: {DocServer, :start_link, [[]]}
      }

      assert DocServer.child_spec(:ok) == expected
      assert Supervisor.child_spec({DocServer, :ok}, []) == expected

      default_pid = Process.whereis(DocServer)
      assert is_pid(default_pid)
      assert {:error, {:already_started, ^default_pid}} = DocServer.start_link(:ok)
    end

    test "rejects conflicting :doc and :doc_json options instead of silently dropping :doc" do
      schema = DocServer.build_schema()
      doc = DocServer.initial_doc(schema)
      doc_json = Node.to_json(doc)
      parent = self()

      {_pid, ref} =
        spawn_monitor(fn ->
          Process.flag(:trap_exit, true)

          result =
            DocServer.start_link(name: nil, broadcaster: nil, doc: doc, doc_json: doc_json)

          send(parent, {:start_link_result, result})
        end)

      assert_receive {:start_link_result,
                      {:error, {:invalid_option, "Pass either :doc or :doc_json, not both"}}},
                     5_000

      assert_receive {:DOWN, ^ref, :process, _, :normal}, 5_000
    end

    test "name: nil starts multiple isolated unnamed processes" do
      s1 = start_isolated_server()
      s2 = start_isolated_server()

      assert is_pid(s1)
      assert is_pid(s2)
      assert s1 != s2

      {doc1, v1} = DocServer.get_doc(s1)
      {doc2, v2} = DocServer.get_doc(s2)

      assert v1 == 0
      assert v2 == 0
      assert doc1 == doc2
    end

    test "application-supervised default CollabDemo.DocServer is alive" do
      assert Process.whereis(DocServer) != nil
      {doc_json, version} = DocServer.get_doc()
      assert is_map(doc_json)
      assert version == DocServer.get_version()
    end
  end

  describe "receive_steps/4-5, forwarded opts, PhoenixPubSub broadcast, and catch_up_on_mismatch" do
    defmodule TestStore do
      @behaviour ProsemirrorEx.Authority.Store

      @impl true
      def init(opts), do: {:ok, %{test_pid: Keyword.fetch!(opts, :test_pid)}}

      @impl true
      def load(%{test_pid: pid}) do
        send(pid, :store_loaded)
        {:ok, nil}
      end

      @impl true
      def append_steps(_state, _version, _steps, _client_ids, _doc_json), do: :ok

      @impl true
      def save_snapshot(%{test_pid: pid}, version, doc_json) do
        send(pid, {:snapshot_saved, version, doc_json})
        :ok
      end
    end

    test "accepts valid steps, updates doc & version, and broadcasts {:authority_update, payload}" do
      topic = "collab:test:#{System.unique_integer([:positive])}"
      :ok = Phoenix.PubSub.subscribe(CollabDemo.PubSub, topic)

      server = start_isolated_server(broadcaster: nil, pubsub: CollabDemo.PubSub)
      # Start a second server using the default PhoenixPubSub broadcaster on the test topic
      pubsub_server =
        start_supervised!(
          {DocServer,
           name: nil, id: {:pubsub_srv, topic}, pubsub: CollabDemo.PubSub, topic: topic}
        )

      schema = DocServer.build_schema()
      initial = DocServer.initial_doc(schema)
      {step_json, expected_doc} = insert_text_step(schema, initial, 27, "!")

      assert {:ok, 1} = DocServer.receive_steps(pubsub_server, "client-a", 0, [step_json])
      assert DocServer.get_version(pubsub_server) == 1

      {doc_json, 1} = DocServer.get_doc(pubsub_server)
      assert doc_json == Node.to_json(expected_doc)

      assert_receive {:authority_update,
                      %{version: 1, steps: [^step_json], client_ids: ["client-a"]}}

      # Isolated server without broadcaster remains untouched at version 0
      assert DocServer.get_version(server) == 0
    end

    test "catch_up_on_mismatch returns missed steps and client_ids atomically" do
      server = start_isolated_server()
      schema = DocServer.build_schema()
      doc0 = DocServer.initial_doc(schema)

      {step1_json, doc1} = insert_text_step(schema, doc0, 27, " A")
      {step2_json, _doc2} = insert_text_step(schema, doc1, 29, " B")

      assert {:ok, 1} = DocServer.receive_steps(server, "client-a", 0, [step1_json])
      assert {:ok, 2} = DocServer.receive_steps(server, "client-b", 1, [step2_json])

      # Stale client at version 0 receives atomic catch-up payload
      assert {:error,
              {:version_mismatch,
               %{
                 version: 2,
                 steps: [^step1_json, ^step2_json],
                 client_ids: ["client-a", "client-b"]
               }}} = DocServer.receive_steps(server, "client-c", 0, [step1_json])
    end

    test "steps_since/2 returns 3-tuple and respects max_history trimming" do
      server = start_isolated_server(max_history: 1)
      schema = DocServer.build_schema()
      doc0 = DocServer.initial_doc(schema)

      {step1_json, doc1} = insert_text_step(schema, doc0, 27, "1")
      {step2_json, _doc2} = insert_text_step(schema, doc1, 28, "2")

      assert {:ok, 1} = DocServer.receive_steps(server, "client-a", 0, [step1_json])
      assert {:ok, 2} = DocServer.receive_steps(server, "client-b", 1, [step2_json])

      assert {:ok, [^step2_json], ["client-b"]} = DocServer.steps_since(server, 1)
      assert {:error, :history_unavailable} = DocServer.steps_since(server, 0)

      assert {:error, :history_unavailable} =
               DocServer.receive_steps(server, "c", 0, [step1_json])

      assert {:error, :invalid_version} = DocServer.steps_since(server, 3)
    end

    test "rejects invalid version and invalid step JSON" do
      server = start_isolated_server()

      assert {:error, :invalid_version} = DocServer.receive_steps(server, "c1", -1, [])
      assert {:error, :invalid_version} = DocServer.receive_steps(server, "c1", 99, [])
      assert {:error, :invalid_version} = DocServer.receive_steps(server, "c1", "0", [])

      assert {:error, {:invalid_step, _msg}} =
               DocServer.receive_steps(server, "c1", 0, [%{"stepType" => "nonexistent"}])

      assert {:error, {:invalid_step, _msg}} =
               DocServer.receive_steps(server, "c1", 0, "not-a-list")
    end

    test "accepts Tiptap StarterKit camelCase node steps (bulletList, codeBlock, horizontalRule)" do
      server = start_isolated_server()
      schema = DocServer.build_schema()
      doc0 = DocServer.initial_doc(schema)
      end_pos = doc0.content.size

      bullet_list =
        Schema.node(schema, "bulletList", nil, [
          Schema.node(schema, "listItem", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Item 1")])
          ])
        ])

      code_block =
        Schema.node(schema, "codeBlock", %{"language" => "elixir"}, [
          Schema.text(schema, "IO.puts(:ok)")
        ])

      hr = Schema.node(schema, "horizontalRule")

      tr =
        doc0
        |> Transform.new()
        |> Transform.insert(end_pos, [bullet_list, code_block, hr])

      steps_json = Enum.map(Transform.steps(tr), &Step.to_json/1)

      assert {:ok, 1} = DocServer.receive_steps(server, "tiptap-client", 0, steps_json)
      {doc_json, 1} = DocServer.get_doc(server)
      assert doc_json == Node.to_json(tr.doc)
    end

    test "receive_steps/5 forwards :idempotency_key for safe retries and conflict detection" do
      topic = "collab:idem:#{System.unique_integer([:positive])}"
      :ok = Phoenix.PubSub.subscribe(CollabDemo.PubSub, topic)

      server =
        start_supervised!(
          {DocServer, name: nil, id: {:idem_srv, topic}, pubsub: CollabDemo.PubSub, topic: topic}
        )

      schema = DocServer.build_schema()
      doc0 = DocServer.initial_doc(schema)
      {step1_json, doc1} = insert_text_step(schema, doc0, 27, " A")
      {step2_json, _doc2} = insert_text_step(schema, doc1, 29, " B")

      assert {:ok, 1} =
               DocServer.receive_steps(server, "client-a", 0, [step1_json],
                 idempotency_key: "req-1"
               )

      assert_receive {:authority_update,
                      %{version: 1, steps: [^step1_json], client_ids: ["client-a"]}}

      # Another client advances the document to version 2
      assert {:ok, 2} = DocServer.receive_steps(server, "client-b", 1, [step2_json])

      assert_receive {:authority_update,
                      %{version: 2, steps: [^step2_json], client_ids: ["client-b"]}}

      # Retrying client-a's batch with the same idempotency_key returns {:ok, 1}
      # without advancing version or re-broadcasting
      assert {:ok, 1} =
               DocServer.receive_steps(server, "client-a", 0, [step1_json],
                 idempotency_key: "req-1"
               )

      assert DocServer.get_version(server) == 2
      refute_receive {:authority_update, _}

      # Reusing the key for a different client is rejected
      assert {:error, :idempotency_conflict} =
               DocServer.receive_steps(server, "client-c", 0, [step1_json],
                 idempotency_key: "req-1"
               )
    end

    test "forwards :hydrate, :snapshot_every, :crash_on_store_error, and :idle_with_subscribers" do
      server =
        start_isolated_server(
          store: {TestStore, test_pid: self()},
          hydrate: :async,
          snapshot_every: 2,
          crash_on_store_error: true,
          idle_with_subscribers: true
        )

      assert_receive :store_loaded, 1_000

      schema = DocServer.build_schema()
      doc0 = DocServer.initial_doc(schema)
      {step1_json, doc1} = insert_text_step(schema, doc0, 27, "1")
      {step2_json, doc2} = insert_text_step(schema, doc1, 28, "2")

      assert {:ok, 1} = DocServer.receive_steps(server, "c1", 0, [step1_json])
      refute_receive {:snapshot_saved, _, _}

      assert {:ok, 2} = DocServer.receive_steps(server, "c1", 1, [step2_json])
      expected_doc_json = Node.to_json(doc2)
      assert_receive {:snapshot_saved, 2, ^expected_doc_json}, 1_000
    end
  end
end
