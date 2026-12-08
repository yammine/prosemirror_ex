defmodule ProsemirrorEx.Authority.ServerTest do
  use ExUnit.Case, async: true

  import ProsemirrorEx.TestHelpers

  alias ProsemirrorEx.Authority.Server
  alias ProsemirrorEx.Model.{Fragment, MarkType, Node, Schema, Slice}

  alias ProsemirrorEx.Transform
  alias ProsemirrorEx.Transform.{AddMarkStep, Mapping, ReplaceStep, Step}

  defp make_schema, do: test_schema()

  defp make_insert_step_json(schema, text_str, pos) do
    text_node = Schema.text(schema, text_str)
    slice = Slice.new(Fragment.from(text_node), 0, 0)
    step = ReplaceStep.new(pos, pos, slice)
    ReplaceStep.to_json(step)
  end

  defp start_server(opts) do
    start_supervised!({Server, opts})
  end

  describe "start and get_doc" do
    test "starts server and returns initial doc as JSON" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      {doc_json, version} = Server.get_doc(server)
      assert version == 0
      assert doc_json["type"] == "doc"
      assert is_list(doc_json["content"])
    end

    test "starts server with default doc when none provided" do
      schema = make_schema()
      server = start_server(schema: schema)

      {doc_json, version} = Server.get_doc(server)
      assert version == 0
      assert doc_json["type"] == "doc"
    end

    test "starts server with JSON map :doc, :doc_json, and initial :version" do
      schema = make_schema()
      {doc_node, _} = doc([p(["snapshot"])])
      doc_json_in = Node.to_json(doc_node)

      s1 = start_server(schema: schema, doc: doc_json_in, version: 10, id: :s1)
      {doc_json_out, v1} = Server.get_doc(s1)
      assert v1 == 10
      assert Server.first_version(s1) == 10
      assert doc_json_out == doc_json_in

      s2 = start_server(schema: schema, doc_json: doc_json_in, version: 5, id: :s2)
      assert Server.get_version(s2) == 5
      assert Server.first_version(s2) == 5
    end

    test "supervises multiple named servers without manual child_spec" do
      schema = make_schema()
      s1 = start_supervised!({Server, schema: schema, name: :auth_doc_one})
      s2 = start_supervised!({Server, schema: schema, name: :auth_doc_two})

      assert Process.alive?(s1)
      assert Process.alive?(s2)
      assert s1 != s2
    end
  end

  describe "receive_steps" do
    test "client A sends steps at version 0 - accepted, returns new version" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      step_json = make_insert_step_json(schema, " world", 6)
      assert {:ok, 1} = Server.receive_steps(server, "clientA", 0, [step_json])

      {doc_json, version} = Server.get_doc(server)
      assert version == 1
      # Verify the doc content was updated
      paragraph = hd(doc_json["content"])
      text_content = Enum.map_join(paragraph["content"], "", & &1["text"])
      assert text_content == "hello world"
    end

    test "client B sends steps at stale version - rejected" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      step_json_a = make_insert_step_json(schema, " world", 6)
      {:ok, 1} = Server.receive_steps(server, "clientA", 0, [step_json_a])

      step_json_b = make_insert_step_json(schema, "!", 6)

      assert {:error, :version_mismatch} =
               Server.receive_steps(server, "clientB", 0, [step_json_b])
    end

    test "client B fetches steps_since, rebases, retries - accepted" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      # Client A inserts " world" at position 6
      step_json_a = make_insert_step_json(schema, " world", 6)
      {:ok, 1} = Server.receive_steps(server, "clientA", 0, [step_json_a])

      # Client B had pending step to insert "!" at position 6 (stale version 0)
      pending_step =
        ReplaceStep.new(6, 6, Slice.new(Fragment.from(Schema.text(schema, "!")), 0, 0))

      # Client B is rejected
      pending_json = ReplaceStep.to_json(pending_step)
      {:error, :version_mismatch} = Server.receive_steps(server, "clientB", 0, [pending_json])

      # Client B fetches missed steps
      {:ok, missed_steps_json, _client_ids} = Server.steps_since(server, 0)
      missed_steps = Enum.map(missed_steps_json, &Step.from_json(schema, &1))

      # Client B creates mapping from missed steps and rebases
      mapping =
        Enum.reduce(missed_steps, Mapping.new(), fn step, mapping ->
          Mapping.append_map(mapping, step.__struct__.step_map(step))
        end)

      rebased_steps =
        [pending_step]
        |> Enum.map(fn step -> step.__struct__.map(step, mapping) end)
        |> Enum.reject(&is_nil/1)

      assert length(rebased_steps) == 1

      # Client B retries with rebased steps
      rebased_json = Enum.map(rebased_steps, fn s -> s.__struct__.to_json(s) end)
      assert {:ok, 2} = Server.receive_steps(server, "clientB", 1, rebased_json)

      # Verify final document
      {doc_json, version} = Server.get_doc(server)
      assert version == 2
      paragraph = hd(doc_json["content"])
      text_content = Enum.map_join(paragraph["content"], "", & &1["text"])
      assert text_content == "hello world!"
    end
  end

  describe "steps_since" do
    test "late-joining client gets full doc + steps_since(0)" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      step_json = make_insert_step_json(schema, " world", 6)
      {:ok, 1} = Server.receive_steps(server, "clientA", 0, [step_json])

      # Late joiner can get full step history
      {:ok, steps_json, client_ids} = Server.steps_since(server, 0)
      assert length(steps_json) == 1
      assert client_ids == ["clientA"]

      # Can also get the current doc
      {doc_json, version} = Server.get_doc(server)
      assert version == 1
      assert doc_json["type"] == "doc"
    end

    test "returns error for invalid version" do
      schema = make_schema()
      server = start_server(schema: schema)

      assert {:error, :invalid_version} = Server.steps_since(server, 5)
      assert {:error, :invalid_version} = Server.steps_since(server, -1)
    end
  end

  describe "multi-step batch" do
    test "insert + add mark in one batch" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      # Step 1: Insert " world" at position 6
      text_node = Schema.text(schema, " world")
      insert_slice = Slice.new(Fragment.from(text_node), 0, 0)
      insert_step = ReplaceStep.new(6, 6, insert_slice)

      # Step 2: Add em mark to "world" (positions 7-12 after insert)
      em_mark = MarkType.create(schema.marks["em"])
      mark_step = AddMarkStep.new(7, 12, em_mark)

      steps_json = [
        ReplaceStep.to_json(insert_step),
        AddMarkStep.to_json(mark_step)
      ]

      assert {:ok, 2} = Server.receive_steps(server, "clientA", 0, steps_json)

      {_doc_json, version} = Server.get_doc(server)
      assert version == 2
    end
  end

  describe "JSON round-trip" do
    test "steps sent as JSON, doc retrieved as JSON, verified correct" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      # Send step as JSON
      step_json = make_insert_step_json(schema, " world", 6)
      {:ok, 1} = Server.receive_steps(server, "clientA", 0, [step_json])

      # Get doc as JSON
      {doc_json, _version} = Server.get_doc(server)

      # Reconstruct doc from JSON
      reconstructed = Node.from_json(schema, doc_json)
      paragraph = Node.child(reconstructed, 0)
      assert Node.text_content(paragraph) == "hello world"

      # Get steps as JSON and verify round-trip
      {:ok, steps_json, _client_ids} = Server.steps_since(server, 0)
      assert length(steps_json) == 1
      step = Step.from_json(schema, hd(steps_json))
      assert step.__struct__ == ReplaceStep
    end
  end

  describe "3-client collaboration simulation" do
    test "three clients insert text concurrently, all converge" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      # Client A inserts " A" at position 6 (end of "hello") -- accepted (version 1)
      step_a = ReplaceStep.new(6, 6, Slice.new(Fragment.from(Schema.text(schema, " A")), 0, 0))
      step_a_json = ReplaceStep.to_json(step_a)
      assert {:ok, 1} = Server.receive_steps(server, "clientA", 0, [step_a_json])

      # Client B wants to insert " B" at position 6 at stale version 0 -- rejected
      step_b = ReplaceStep.new(6, 6, Slice.new(Fragment.from(Schema.text(schema, " B")), 0, 0))
      step_b_json = ReplaceStep.to_json(step_b)

      assert {:error, :version_mismatch} =
               Server.receive_steps(server, "clientB", 0, [step_b_json])

      # Client C also wants to insert " C" at position 6 at stale version 0 -- rejected
      step_c = ReplaceStep.new(6, 6, Slice.new(Fragment.from(Schema.text(schema, " C")), 0, 0))
      step_c_json = ReplaceStep.to_json(step_c)

      assert {:error, :version_mismatch} =
               Server.receive_steps(server, "clientC", 0, [step_c_json])

      # Client B rebases and retries at version 1 -- accepted (version 2)
      {:ok, missed_b_json, _} = Server.steps_since(server, 0)
      missed_b_steps = Enum.map(missed_b_json, &Step.from_json(schema, &1))

      mapping_b =
        Enum.reduce(missed_b_steps, Mapping.new(), fn step, mapping ->
          Mapping.append_map(mapping, step.__struct__.step_map(step))
        end)

      rebased_b =
        [step_b]
        |> Enum.map(fn s -> s.__struct__.map(s, mapping_b) end)
        |> Enum.reject(&is_nil/1)

      rebased_b_json = Enum.map(rebased_b, fn s -> s.__struct__.to_json(s) end)
      assert {:ok, 2} = Server.receive_steps(server, "clientB", 1, rebased_b_json)

      # Client C rebases and retries at version 2 -- accepted (version 3)
      {:ok, missed_c_json, _} = Server.steps_since(server, 0)
      missed_c_steps = Enum.map(missed_c_json, &Step.from_json(schema, &1))

      mapping_c =
        Enum.reduce(missed_c_steps, Mapping.new(), fn step, mapping ->
          Mapping.append_map(mapping, step.__struct__.step_map(step))
        end)

      rebased_c =
        [step_c]
        |> Enum.map(fn s -> s.__struct__.map(s, mapping_c) end)
        |> Enum.reject(&is_nil/1)

      rebased_c_json = Enum.map(rebased_c, fn s -> s.__struct__.to_json(s) end)
      assert {:ok, 3} = Server.receive_steps(server, "clientC", 2, rebased_c_json)

      # Verify final document contains all three clients' text
      {doc_json, version} = Server.get_doc(server)
      assert version == 3

      reconstructed = Node.from_json(schema, doc_json)
      paragraph = Node.child(reconstructed, 0)
      text = Node.text_content(paragraph)

      assert String.contains?(text, "hello")
      assert String.contains?(text, " A")
      assert String.contains?(text, " B")
      assert String.contains?(text, " C")
    end

    test "step history is complete and ordered" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      # Send three batches
      step1_json = make_insert_step_json(schema, " world", 6)
      {:ok, 1} = Server.receive_steps(server, "c1", 0, [step1_json])

      step2_json = make_insert_step_json(schema, "!", 12)
      {:ok, 2} = Server.receive_steps(server, "c2", 1, [step2_json])

      step3_json = make_insert_step_json(schema, " hi", 13)
      {:ok, 3} = Server.receive_steps(server, "c3", 2, [step3_json])

      # Full history
      {:ok, all_steps, all_ids} = Server.steps_since(server, 0)
      assert length(all_steps) == 3
      assert all_ids == ["c1", "c2", "c3"]

      # Any client can reconstruct the current doc from initial doc + all steps
      steps = Enum.map(all_steps, &Step.from_json(schema, &1))

      reconstructed =
        Enum.reduce(steps, doc_node, fn step, current_doc ->
          result = step.__struct__.apply(step, current_doc)
          assert result.doc != nil, "Step should apply successfully"
          result.doc
        end)

      {final_json, _} = Server.get_doc(server)
      final_doc = Node.from_json(schema, final_json)
      assert Node.eq(reconstructed, final_doc)
    end
  end

  describe "error handling" do
    test "invalid step JSON returns error" do
      schema = make_schema()
      server = start_server(schema: schema)

      assert {:error, {:invalid_step, _msg}} =
               Server.receive_steps(server, "client1", 0, [%{"invalid" => true}])
    end

    test "validates version and batch size before deserializing step JSON" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node, max_history: 1)

      # Even with invalid step JSON, stale version returns :version_mismatch first
      step_json = make_insert_step_json(schema, "!", 6)
      {:ok, 1} = Server.receive_steps(server, "c1", 0, [step_json])

      assert {:error, :version_mismatch} =
               Server.receive_steps(server, "c2", 0, [%{"invalid" => true}])

      # Non-integer version returns :invalid_version before deserialization
      assert {:error, :invalid_version} =
               Server.receive_steps(server, "c2", 1.0, [%{"invalid" => true}])

      # Non-list steps returns :invalid_step before deserialization
      assert {:error, {:invalid_step, _}} =
               Server.receive_steps(server, "c2", 1, "not_a_list")

      # Improper list steps returns :invalid_step cleanly without crashing GenServer
      improper = [%{"stepType" => "replace", "from" => 1, "to" => 1} | :bad_tail]

      assert {:error, {:invalid_step, "steps must be a list"}} =
               Server.receive_steps(server, "c2", 1, improper)

      assert Process.alive?(server)
      assert Server.get_version(server) == 1

      # Batch exceeding max_history returns :batch_too_large before deserialization
      assert {:error, :batch_too_large} =
               Server.receive_steps(server, "c2", 1, [%{"invalid" => true}, %{"invalid" => true}])
    end

    test "returns :step_failed when valid step JSON fails to apply" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      bad_step_json = ReplaceStep.to_json(ReplaceStep.new(100, 200, Slice.empty()))

      assert {:error, {:step_failed, _msg}} =
               Server.receive_steps(server, "c1", 0, [bad_step_json])
    end

    test "rejects improper list in receive_steps without max_history without crashing" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      improper = [make_insert_step_json(schema, "!", 6) | :bad_tail]

      assert {:error, {:invalid_step, "steps must be a list"}} =
               Server.receive_steps(server, "c1", 0, improper)

      assert Process.alive?(server)
      assert Server.get_version(server) == 0
    end
  end

  describe "get_version" do
    test "returns the current version" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      assert Server.get_version(server) == 0

      step_json = make_insert_step_json(schema, " world", 6)
      {:ok, 1} = Server.receive_steps(server, "clientA", 0, [step_json])
      assert Server.get_version(server) == 1
    end
  end

  describe "subscribe" do
    test "notifies subscribers when steps are accepted" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      assert :ok = Server.subscribe(server)

      step_json = make_insert_step_json(schema, " world", 6)
      assert {:ok, 1} = Server.receive_steps(server, "clientA", 0, [step_json])

      assert_receive {:authority_update, %{version: 1, steps: [step], client_ids: ["clientA"]}}

      assert step["stepType"] == "replace"
    end

    test "does not notify after unsubscribe" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      :ok = Server.subscribe(server)
      :ok = Server.unsubscribe(server)

      step_json = make_insert_step_json(schema, " world", 6)
      assert {:ok, 1} = Server.receive_steps(server, "clientA", 0, [step_json])

      refute_receive {:authority_update, _}, 50
    end

    test "does not notify on version mismatch" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      :ok = Server.subscribe(server)

      step_json = make_insert_step_json(schema, " world", 6)
      {:ok, 1} = Server.receive_steps(server, "clientA", 0, [step_json])
      assert_receive {:authority_update, %{version: 1}}

      assert {:error, :version_mismatch} =
               Server.receive_steps(server, "clientB", 0, [step_json])

      refute_receive {:authority_update, _}, 50
    end

    test "re-subscribe is idempotent and does not leak monitors" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      assert :ok = Server.subscribe(server)
      assert :ok = Server.subscribe(server)
      assert :ok = Server.subscribe(server)

      assert {:monitors, [{:process, self_pid}]} = Process.info(server, :monitors)
      assert self_pid == self()

      step_json = make_insert_step_json(schema, " world", 6)
      assert {:ok, 1} = Server.receive_steps(server, "clientA", 0, [step_json])

      assert_receive {:authority_update, %{version: 1}}
      refute_receive {:authority_update, _}, 50
    end

    test "returns {:error, :invalid_subscriber} for non-pid without crashing server" do
      schema = make_schema()
      server = start_server(schema: schema)

      assert {:error, :invalid_subscriber} = Server.subscribe(server, nil)
      assert {:error, :invalid_subscriber} = Server.subscribe(server, :not_a_pid)
      assert Process.alive?(server)
      assert Server.get_version(server) == 0
    end

    test "cleans up subscriber when subscriber process exits (:DOWN)" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      parent = self()

      sub =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      assert :ok = Server.subscribe(server, sub)
      assert :ok = Server.subscribe(server, parent)

      ref = Process.monitor(sub)
      send(sub, :stop)
      assert_receive {:DOWN, ^ref, :process, ^sub, _}

      # Give server a moment to process :DOWN, then send steps
      step_json = make_insert_step_json(schema, "!", 6)
      assert {:ok, 1} = Server.receive_steps(server, "c1", 0, [step_json])
      assert_receive {:authority_update, %{version: 1}}
      assert Process.alive?(server)
    end
  end

  describe "max_history" do
    test "returns history_unavailable when version was trimmed and tracks first_version" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node, max_history: 1)

      assert Server.first_version(server) == 0

      step1 = make_insert_step_json(schema, " a", 6)
      {:ok, 1} = Server.receive_steps(server, "c1", 0, [step1])
      assert Server.first_version(server) == 0

      step2 = make_insert_step_json(schema, " b", 8)
      {:ok, 2} = Server.receive_steps(server, "c2", 1, [step2])
      assert Server.first_version(server) == 1

      assert {:error, :history_unavailable} = Server.steps_since(server, 0)
      assert {:ok, steps, ["c2"]} = Server.steps_since(server, 1)
      assert length(steps) == 1
    end
  end

  describe "unexpected messages (R2.5)" do
    test "handles unexpected handle_info messages without crashing and continues operating" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      assert :ok = Server.subscribe(server)

      send(server, :unexpected_atom)
      send(server, {:arbitrary, 123, "payload"})
      send(server, "raw_string_message")

      # Synchronize mailbox via GenServer.call
      assert Server.get_version(server) == 0
      assert Process.alive?(server)

      step_json = make_insert_step_json(schema, "!", 6)
      assert {:ok, 1} = Server.receive_steps(server, "clientA", 0, [step_json])
      assert_receive {:authority_update, %{version: 1, steps: [_], client_ids: ["clientA"]}}
    end

    test "ignores spoofed :DOWN with wrong monitor ref while genuine exit still unsubscribes" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      sub =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      assert :ok = Server.subscribe(server, self())
      assert :ok = Server.subscribe(server, sub)

      {:monitors, monitors_before} = Process.info(server, :monitors)
      assert {:process, self()} in monitors_before
      assert {:process, sub} in monitors_before

      # Spoofed :DOWN messages with wrong monitor refs must not unsubscribe live subscribers
      send(server, {:DOWN, make_ref(), :process, self(), :spoofed})
      send(server, {:DOWN, make_ref(), :process, sub, :spoofed})

      assert Server.get_version(server) == 0
      {:monitors, monitors_after_spoof} = Process.info(server, :monitors)
      assert {:process, self()} in monitors_after_spoof
      assert {:process, sub} in monitors_after_spoof

      step1 = make_insert_step_json(schema, "!", 6)
      assert {:ok, 1} = Server.receive_steps(server, "clientA", 0, [step1])
      assert_receive {:authority_update, %{version: 1}}

      # Genuine exit of `sub` still unsubscribes `sub` without affecting `self()`
      sub_ref = Process.monitor(sub)
      send(sub, :stop)
      assert_receive {:DOWN, ^sub_ref, :process, ^sub, _}

      # Synchronize mailbox and verify `sub` monitor was cleaned up while `self()` stays active
      assert Server.get_version(server) == 1
      {:monitors, monitors_after_exit} = Process.info(server, :monitors)
      assert {:process, self()} in monitors_after_exit
      refute {:process, sub} in monitors_after_exit

      step2 = make_insert_step_json(schema, "?", 7)
      assert {:ok, 2} = Server.receive_steps(server, "clientB", 1, [step2])
      assert_receive {:authority_update, %{version: 2}}
    end
  end

  describe "untrusted slice/mark validation at receive_steps boundary (R2.6)" do
    defp conflict_mark_schema do
      Schema.new(%{
        "nodes" => [
          {"doc", %{"content" => "block+"}},
          {"paragraph", %{"content" => "inline*", "group" => "block"}},
          {"blockquote", %{"content" => "block+", "group" => "block"}},
          {"text", %{"group" => "inline"}}
        ],
        "marks" => [
          {"em", %{}},
          {"code", %{"excludes" => "_"}}
        ]
      })
    end

    defp conflict_doc(schema) do
      p_node = Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hello")])
      Schema.node(schema, "doc", nil, [p_node])
    end

    test "rejects ReplaceStep and ReplaceAroundStep with invalid closed subtrees" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      # ReplaceStep inserting closed empty blockquote (requires block+)
      bad_replace = %{
        "stepType" => "replace",
        "from" => 0,
        "to" => 0,
        "slice" => %{"content" => [%{"type" => "blockquote"}]}
      }

      assert {:error, {:invalid_step, _msg}} =
               Server.receive_steps(server, "c1", 0, [bad_replace])

      # ReplaceAroundStep with an invalid closed blockquote sibling alongside open wrapper
      bad_replace_around = %{
        "stepType" => "replaceAround",
        "from" => 0,
        "to" => 7,
        "gapFrom" => 0,
        "gapTo" => 7,
        "insert" => 1,
        "structure" => true,
        "slice" => %{
          "content" => [
            %{"type" => "blockquote"},
            %{"type" => "blockquote"}
          ]
        }
      }

      assert {:error, {:invalid_step, _msg}} =
               Server.receive_steps(server, "c1", 0, [bad_replace_around])

      assert Server.get_version(server) == 0
      assert Server.get_doc(server) == {Node.to_json(doc_node), 0}
    end

    test "rejects ReplaceStep and ReplaceAroundStep with invalid open depths and out-of-bounds insert" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      # openStart too deep for 1-level paragraph -> text leaf
      bad_leaf_open = %{
        "stepType" => "replace",
        "from" => 1,
        "to" => 1,
        "slice" => %{
          "content" => [
            %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => "x"}]}
          ],
          "openStart" => 2,
          "openEnd" => 0
        }
      }

      assert {:error, {:invalid_step, _msg}} =
               Server.receive_steps(server, "c1", 0, [bad_leaf_open])

      # openStart too deep for empty paragraph
      bad_empty_open = %{
        "stepType" => "replace",
        "from" => 1,
        "to" => 1,
        "slice" => %{
          "content" => [%{"type" => "paragraph"}],
          "openStart" => 2,
          "openEnd" => 0
        }
      }

      assert {:error, {:invalid_step, _msg}} =
               Server.receive_steps(server, "c1", 0, [bad_empty_open])

      # ReplaceAroundStep with invalid openStart depth
      bad_around_open = %{
        "stepType" => "replaceAround",
        "from" => 0,
        "to" => 7,
        "gapFrom" => 0,
        "gapTo" => 7,
        "insert" => 1,
        "slice" => %{
          "content" => [%{"type" => "blockquote"}],
          "openStart" => 2,
          "openEnd" => 0
        }
      }

      assert {:error, {:invalid_step, _msg}} =
               Server.receive_steps(server, "c1", 0, [bad_around_open])

      # ReplaceAroundStep with out-of-bounds insert
      bad_around_insert = %{
        "stepType" => "replaceAround",
        "from" => 0,
        "to" => 7,
        "gapFrom" => 0,
        "gapTo" => 7,
        "insert" => 99,
        "slice" => %{"content" => [%{"type" => "blockquote"}]}
      }

      assert {:error, {:invalid_step, _msg}} =
               Server.receive_steps(server, "c1", 0, [bad_around_insert])

      assert Server.get_version(server) == 0
      assert Server.get_doc(server) == {Node.to_json(doc_node), 0}
    end

    test "rejects ReplaceStep and ReplaceAroundStep with duplicate marks" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      dup_marks = [%{"type" => "em"}, %{"type" => "em"}]

      dup_replace = %{
        "stepType" => "replace",
        "from" => 1,
        "to" => 1,
        "slice" => %{
          "content" => [%{"type" => "text", "text" => "x", "marks" => dup_marks}]
        }
      }

      assert {:error, {:invalid_step, _msg}} =
               Server.receive_steps(server, "c1", 0, [dup_replace])

      dup_replace_around = %{
        "stepType" => "replaceAround",
        "from" => 0,
        "to" => 7,
        "gapFrom" => 0,
        "gapTo" => 7,
        "insert" => 1,
        "slice" => %{
          "content" => [
            %{"type" => "blockquote"},
            %{
              "type" => "paragraph",
              "content" => [%{"type" => "text", "text" => "x", "marks" => dup_marks}]
            }
          ]
        }
      }

      assert {:error, {:invalid_step, _msg}} =
               Server.receive_steps(server, "c1", 0, [dup_replace_around])

      assert Server.get_version(server) == 0
      assert Server.get_doc(server) == {Node.to_json(doc_node), 0}
    end

    test "rejects ReplaceStep and ReplaceAroundStep with conflicting/excluded marks" do
      schema = conflict_mark_schema()
      doc_node = conflict_doc(schema)
      server = start_server(schema: schema, doc: doc_node)

      conflict_marks = [%{"type" => "code"}, %{"type" => "em"}]

      conflict_replace = %{
        "stepType" => "replace",
        "from" => 1,
        "to" => 1,
        "slice" => %{
          "content" => [%{"type" => "text", "text" => "x", "marks" => conflict_marks}]
        }
      }

      assert {:error, {:invalid_step, _msg}} =
               Server.receive_steps(server, "c1", 0, [conflict_replace])

      conflict_replace_around = %{
        "stepType" => "replaceAround",
        "from" => 0,
        "to" => 7,
        "gapFrom" => 0,
        "gapTo" => 7,
        "insert" => 1,
        "slice" => %{
          "content" => [
            %{"type" => "blockquote"},
            %{
              "type" => "paragraph",
              "content" => [%{"type" => "text", "text" => "x", "marks" => conflict_marks}]
            }
          ]
        }
      }

      assert {:error, {:invalid_step, _msg}} =
               Server.receive_steps(server, "c1", 0, [conflict_replace_around])

      assert Server.get_version(server) == 0
      assert Server.get_doc(server) == {Node.to_json(doc_node), 0}
    end

    test "multi-step batch [valid_step, bad_step] is atomic and does not notify subscribers" do
      schema = conflict_mark_schema()
      doc_node = conflict_doc(schema)
      server = start_server(schema: schema, doc: doc_node)

      assert :ok = Server.subscribe(server)

      valid_step = make_insert_step_json(schema, "!", 6)

      bad_step = %{
        "stepType" => "replace",
        "from" => 1,
        "to" => 1,
        "slice" => %{
          "content" => [
            %{
              "type" => "text",
              "text" => "bad",
              "marks" => [%{"type" => "code"}, %{"type" => "em"}]
            }
          ]
        }
      }

      assert {:error, {:invalid_step, _msg}} =
               Server.receive_steps(server, "c1", 0, [valid_step, bad_step])

      assert Server.get_version(server) == 0
      assert Server.get_doc(server) == {Node.to_json(doc_node), 0}
      refute_receive {:authority_update, _}, 50
    end
  end

  describe "catch_up_on_mismatch (R3.6)" do
    test "returns missed steps atomically when enabled and handles trimmed/invalid bounds" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])

      server =
        start_server(schema: schema, doc: doc_node, max_history: 2, catch_up_on_mismatch: true)

      s1 = make_insert_step_json(schema, " a", 6)
      s2 = make_insert_step_json(schema, " b", 8)
      s3 = make_insert_step_json(schema, " c", 10)

      assert {:ok, 2} = Server.receive_steps(server, "c1", 0, [s1, s2])

      stale = make_insert_step_json(schema, "!", 1)

      assert {:error,
              {:version_mismatch, %{version: 2, steps: [^s1, ^s2], client_ids: ["c1", "c1"]}}} =
               Server.receive_steps(server, "c2", 0, [stale])

      assert {:ok, 3} = Server.receive_steps(server, "c3", 2, [s3])
      assert Server.first_version(server) == 1

      assert {:error, :history_unavailable} = Server.receive_steps(server, "c2", 0, [stale])
      assert {:error, :invalid_version} = Server.receive_steps(server, "c2", -1, [stale])
      assert {:error, :invalid_version} = Server.receive_steps(server, "c2", 99, [stale])
      assert {:error, :invalid_version} = Server.receive_steps(server, "c2", "0", [stale])
    end
  end

  describe "lifecycle: transient, idle_timeout, hibernate_after (R3.8)" do
    test "child_spec uses restart: :transient and idle_timeout resets on activity" do
      schema = make_schema()
      {doc_node, _} = doc([p(["idle"])])

      spec = Server.child_spec(schema: schema, id: :idle_srv)
      assert spec.restart == :transient

      {:ok, sup} =
        Supervisor.start_link(
          [{Server, schema: schema, doc: doc_node, idle_timeout: 200, id: :idle_srv}],
          strategy: :one_for_one
        )

      Process.unlink(sup)
      on_exit(fn -> if Process.alive?(sup), do: Supervisor.stop(sup) end)

      [{:idle_srv, pid1, :worker, [Server]}] = Supervisor.which_children(sup)

      # Client activity keeps server alive past initial 200ms timeout (6 * 45ms = 270ms > 200ms)
      for idx <- 1..6 do
        Process.sleep(45)
        assert Process.alive?(pid1)

        assert {:ok, ^idx} =
                 Server.receive_steps(pid1, "c1", idx - 1, [
                   make_insert_step_json(schema, ".", idx + 4)
                 ])
      end

      # Unexpected handle_info does NOT keep process alive forever
      send(pid1, :noise)
      ref = Process.monitor(pid1)
      assert_receive {:DOWN, ^ref, :process, ^pid1, :normal}, 1_000
    end

    test "hibernate_after hibernates and wakes cleanly alongside idle_timeout" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hib"])])

      server =
        start_server(schema: schema, doc: doc_node, hibernate_after: 20, idle_timeout: 2_000)

      assert wait_until(
               fn ->
                 Process.info(server, :current_function) in [
                   {:current_function, {:erlang, :hibernate, 3}},
                   {:current_function, {:gen_server, :loop_hibernate, 4}}
                 ]
               end,
               500
             )

      assert Process.alive?(server)
      assert {_doc, 0} = Server.get_doc(server)
    end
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

  describe "before_receive and DoS guardrails (R3.9)" do
    defmodule AuthGate do
      def check(ctx, allowed_id) do
        if ctx.client_id == allowed_id, do: :ok, else: {:error, :denied_by_mfa}
      end
    end

    test "supports 1-arity, 2-arity, MFA hooks and resiliently handles raises/unexpected returns" do
      schema = make_schema()
      {doc_node, _} = doc([p(["auth"])])
      step_json = make_insert_step_json(schema, "!", 5)
      malformed = %{"stepType" => "unknown_type"}

      srv1 =
        start_server(
          schema: schema,
          doc: doc_node,
          id: :h1,
          before_receive: fn ctx ->
            case ctx.client_id do
              "ok" -> :ok
              "raise" -> raise "boom"
              "weird" -> :unexpected
              _ -> {:error, {:unauthorized, "blocked"}}
            end
          end
        )

      assert {:error, {:unauthorized, "blocked"}} =
               Server.receive_steps(srv1, "bad", 0, [malformed])

      assert {:error, {:before_receive_failed, "boom"}} =
               Server.receive_steps(srv1, "raise", 0, [step_json])

      assert {:error, {:invalid_before_receive_return, :unexpected}} =
               Server.receive_steps(srv1, "weird", 0, [step_json])

      assert {:ok, 1} = Server.receive_steps(srv1, "ok", 0, [step_json])

      srv2 =
        start_server(
          schema: schema,
          doc: doc_node,
          id: :h2,
          before_receive: fn cid, _ctx -> if cid == "ed", do: :ok, else: {:error, :forbidden} end
        )

      assert {:error, :forbidden} = Server.receive_steps(srv2, "viewer", 0, [step_json])
      assert {:ok, 1} = Server.receive_steps(srv2, "ed", 0, [step_json])

      srv3 =
        start_server(
          schema: schema,
          doc: doc_node,
          id: :h3,
          before_receive: {AuthGate, :check, ["mfa"]}
        )

      assert {:error, :denied_by_mfa} = Server.receive_steps(srv3, "other", 0, [step_json])
      assert {:ok, 1} = Server.receive_steps(srv3, "mfa", 0, [step_json])
    end

    test "enforces max_steps_per_batch and max_step_bytes before Step.decode" do
      schema = make_schema()
      {doc_node, _} = doc([p(["dos"])])
      malformed = %{"stepType" => "nonexistent"}
      oversized = %{"stepType" => "nonexistent", "pad" => String.duplicate("x", 300)}

      server =
        start_server(
          schema: schema,
          doc: doc_node,
          max_steps_per_batch: 1,
          max_step_bytes: 128
        )

      assert {:error, :batch_too_large} =
               Server.receive_steps(server, "c1", 0, [malformed, malformed])

      assert {:error, :step_too_large} = Server.receive_steps(server, "c1", 0, [oversized])
      assert Server.get_version(server) == 0
    end

    test "runs guardrails before before_receive hook and enforces :max_id_bytes cap" do
      schema = make_schema()
      {doc_node, _} = doc([p(["guard"])])
      step_json = make_insert_step_json(schema, "!", 6)
      hook_calls = :counters.new(1, [])

      # Invalid :max_id_bytes start options are rejected
      for bad <- [0, -1, "64"] do
        assert {:error, {:invalid_option, :max_id_bytes}} =
                 Server.start(schema: schema, doc: doc_node, max_id_bytes: bad)
      end

      server =
        start_server(
          schema: schema,
          doc: doc_node,
          id: :guard_order,
          max_steps_per_batch: 1,
          max_step_bytes: 128,
          max_id_bytes: 16,
          before_receive: fn _ctx ->
            :counters.add(hook_calls, 1, 1)
            {:error, :should_not_run}
          end
        )

      # Non-list steps, non-integer version, oversized batch, oversized step, and oversized IDs
      # must all be rejected by guardrails BEFORE before_receive ever runs.
      assert {:error, {:invalid_step, "steps must be a list"}} =
               Server.receive_steps(server, "c1", 0, "not_a_list")

      assert {:error, :invalid_version} = Server.receive_steps(server, "c1", "0", [step_json])

      assert {:error, :batch_too_large} =
               Server.receive_steps(server, "c1", 0, [step_json, step_json])

      oversized = %{"stepType" => "replace", "pad" => String.duplicate("x", 300)}
      assert {:error, :step_too_large} = Server.receive_steps(server, "c1", 0, [oversized])

      assert {:error, :invalid_client_id} =
               Server.receive_steps(server, String.duplicate("a", 17), 0, [step_json])

      assert {:error, :invalid_idempotency_key} =
               Server.receive_steps(server, "c1", 0, [step_json],
                 idempotency_key: String.duplicate("k", 17)
               )

      assert :counters.get(hook_calls, 1) == 0

      # Valid boundary-sized IDs (16 bytes) pass guardrails and reach before_receive
      assert {:error, :should_not_run} =
               Server.receive_steps(server, String.duplicate("a", 16), 0, [step_json],
                 idempotency_key: String.duplicate("k", 16)
               )

      assert :counters.get(hook_calls, 1) == 1

      # Default 256-byte cap and transform/4 enforcement
      default_srv = start_server(schema: schema, doc: doc_node, id: :default_id_cap)

      assert {:error, :invalid_client_id} =
               Server.receive_steps(default_srv, String.duplicate("c", 257), 0, [step_json])

      assert {:error, :invalid_idempotency_key} =
               Server.receive_steps(default_srv, "c1", 0, [step_json],
                 idempotency_key: String.duplicate("k", 257)
               )

      assert {:error, :invalid_client_id} =
               Server.transform(default_srv, String.duplicate("c", 257), fn d ->
                 Transform.new(d)
               end)

      assert {:error, :invalid_idempotency_key} =
               Server.transform(default_srv, "srv", fn d -> Transform.new(d) end,
                 idempotency_key: String.duplicate("k", 257)
               )

      # Exact 256-byte binary IDs and non-binary IDs (integers/tuples) are accepted
      assert {:ok, 1} =
               Server.receive_steps(default_srv, String.duplicate("c", 256), 0, [step_json],
                 idempotency_key: String.duplicate("k", 256)
               )

      assert {:ok, 2} =
               Server.receive_steps(default_srv, 42, 1, [make_insert_step_json(schema, "?", 7)],
                 idempotency_key: {:req, 42}
               )

      # H4: Oversized non-binary client_id / idempotency_key (maps, lists, tuples, atoms)
      # cannot bypass :max_id_bytes
      huge_map = %{"blob" => String.duplicate("x", 300)}
      huge_list = List.duplicate("x", 100)
      huge_tuple = {:payload, String.duplicate("y", 300)}
      long_atom = :aaaaaaaaaaaaaaaaaaaa

      for bad_id <- [huge_map, huge_list, huge_tuple] do
        assert {:error, :invalid_client_id} =
                 Server.receive_steps(default_srv, bad_id, 2, [step_json])

        assert {:error, :invalid_idempotency_key} =
                 Server.receive_steps(default_srv, "c1", 2, [step_json], idempotency_key: bad_id)

        assert {:error, :invalid_client_id} =
                 Server.transform(default_srv, bad_id, fn d -> Transform.new(d) end)

        assert {:error, :invalid_idempotency_key} =
                 Server.transform(default_srv, "c1", fn d -> Transform.new(d) end,
                   idempotency_key: bad_id
                 )
      end

      # Atom exceeding small max_id_bytes (16) is rejected, while short atom and integer pass
      assert {:error, :invalid_client_id} =
               Server.receive_steps(server, long_atom, 0, [step_json])

      assert {:error, :invalid_idempotency_key} =
               Server.receive_steps(server, "c1", 0, [step_json], idempotency_key: long_atom)

      assert {:ok, 3} =
               Server.receive_steps(
                 default_srv,
                 :short_atom,
                 2,
                 [
                   make_insert_step_json(schema, "!", 8)
                 ],
                 idempotency_key: :ok_key
               )
    end
  end

  describe "Server.transform/3,4 (R3.10)" do
    test "applies multi-step transforms chronologically, supports empty no-ops, and rolls back failures" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)
      assert :ok = Server.subscribe(server)

      # Empty transform is a no-op with no broadcast
      assert {:ok, 0} = Server.transform(server, "srv", fn d -> Transform.new(d) end)
      refute_receive {:authority_update, _}, 50

      # Multi-step transform applies in chronological order
      assert {:ok, 2} =
               Server.transform(server, "srv", fn d ->
                 {:ok,
                  Transform.new(d)
                  |> Transform.insert(6, Schema.text(schema, " world"))
                  |> Transform.insert(12, Schema.text(schema, "!"))}
               end)

      assert_receive {:authority_update, %{version: 2, steps: [_, _], client_ids: ["srv", "srv"]}}
      {doc_json, 2} = Server.get_doc(server)
      assert Node.text_content(Node.from_json(schema, doc_json)) == "hello world!"

      # Error tuple, invalid return, non-Step structs, improper list, and raise roll back cleanly
      assert {:error, :nope} = Server.transform(server, "srv", fn _ -> {:error, :nope} end)
      assert {:error, :invalid_transform} = Server.transform(server, "srv", fn _ -> :bad end)

      assert {:error, :invalid_transform} =
               Server.transform(server, "srv", fn d -> %{doc: d, steps: [d]} end)

      assert {:error, :invalid_transform} =
               Server.transform(server, "srv", fn d -> %{doc: d, steps: [d | :improper]} end)

      assert {:error, {:transform_failed, "boom"}} =
               Server.transform(server, "srv", fn _ -> raise "boom" end)

      assert Server.get_version(server) == 2
      refute_receive {:authority_update, _}, 50
    end
  end

  describe "retry idempotency (R5.5)" do
    defmodule CountingStore do
      @behaviour ProsemirrorEx.Authority.Store

      @impl true
      def init(opts), do: {:ok, opts}

      @impl true
      def load(_opts), do: {:ok, nil}

      @impl true
      def append_steps(opts, new_version, steps_json, client_ids, doc_json) do
        agent = Keyword.fetch!(opts, :agent)

        Agent.get_and_update(agent, fn state ->
          if state.fail_next do
            {{:error, :transient_db_error}, %{state | fail_next: false}}
          else
            entry = %{
              version: new_version,
              steps: steps_json,
              client_ids: client_ids,
              doc_json: doc_json
            }

            {:ok, %{state | calls: state.calls + 1, entries: state.entries ++ [entry]}}
          end
        end)
      end
    end

    defmodule CountingBroadcaster do
      @behaviour ProsemirrorEx.Authority.Broadcaster

      @impl true
      def init(opts), do: {:ok, opts}

      @impl true
      def broadcast(opts, payload) do
        agent = Keyword.fetch!(opts, :agent)
        Agent.update(agent, fn state -> %{state | broadcasts: state.broadcasts ++ [payload]} end)
        :ok
      end
    end

    test "returns original accepted version on replay without duplicating steps, persistence, or broadcasts" do
      {:ok, agent} =
        Agent.start_link(fn -> %{calls: 0, entries: [], broadcasts: [], fail_next: false} end)

      on_exit(fn -> if Process.alive?(agent), do: Agent.stop(agent) end)

      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])

      server =
        start_server(
          schema: schema,
          doc: doc_node,
          store: {CountingStore, agent: agent},
          broadcaster: {CountingBroadcaster, agent: agent}
        )

      assert :ok = Server.subscribe(server)

      s1 = make_insert_step_json(schema, " world", 6)
      s2 = make_insert_step_json(schema, "!", 12)
      s3 = make_insert_step_json(schema, "?", 13)

      # Multi-step batch accepted at version 2
      assert {:ok, 2} =
               Server.receive_steps(server, "c1", 0, [s1, s2], idempotency_key: "batch-1")

      assert_receive {:authority_update,
                      %{version: 2, steps: [^s1, ^s2], client_ids: ["c1", "c1"]}}

      # Next client advances server to version 3
      assert {:ok, 3} =
               Server.receive_steps(server, "c2", 2, [s3], idempotency_key: "batch-2")

      assert_receive {:authority_update, %{version: 3, steps: [^s3], client_ids: ["c2"]}}

      assert %{calls: 2, broadcasts: [_, _]} = Agent.get(agent, & &1)

      # Identical retry of batch-1 at stale version 0 returns original accepted version 2
      assert {:ok, 2} =
               Server.receive_steps(server, "c1", 0, [s1, s2], idempotency_key: "batch-1")

      assert Server.get_version(server) == 3
      assert {:ok, [^s1, ^s2, ^s3], ["c1", "c1", "c2"]} = Server.steps_since(server, 0)
      assert %{calls: 2, broadcasts: [_, _]} = Agent.get(agent, & &1)
      refute_receive {:authority_update, _}, 50

      # Semantically equivalent non-canonical JSON (explicit default fields) also matches replay
      non_canonical_s1 =
        s1
        |> Map.put("structure", false)
        |> update_in(["slice"], &Map.merge(%{"openStart" => 0, "openEnd" => 0}, &1))

      assert {:ok, 2} =
               Server.receive_steps(server, "c1", 0, [non_canonical_s1, s2],
                 idempotency_key: "batch-1"
               )

      assert %{calls: 2, broadcasts: [_, _]} = Agent.get(agent, & &1)
      refute_receive {:authority_update, _}, 50
    end

    test "rejects conflicting retries (wrong client, base_version, payload, or malformed JSON)" do
      schema = make_schema()
      {doc_node, _} = doc([p(["idemp"])])
      server = start_server(schema: schema, doc: doc_node)
      assert :ok = Server.subscribe(server)

      s1 = make_insert_step_json(schema, "!", 6)
      s_diff = make_insert_step_json(schema, "?", 6)

      assert {:ok, 1} = Server.receive_steps(server, "c1", 0, [s1], idempotency_key: "k1")
      assert_receive {:authority_update, %{version: 1}}

      # Wrong client_id
      assert {:error, :idempotency_conflict} =
               Server.receive_steps(server, "c2", 0, [s1], idempotency_key: "k1")

      # Wrong base_version (even matching current version 1)
      assert {:error, :idempotency_conflict} =
               Server.receive_steps(server, "c1", 1, [s1], idempotency_key: "k1")

      # Different valid step payload
      assert {:error, :idempotency_conflict} =
               Server.receive_steps(server, "c1", 0, [s_diff], idempotency_key: "k1")

      # Malformed JSON under existing key
      assert {:error, :idempotency_conflict} =
               Server.receive_steps(server, "c1", 0, [%{"stepType" => "bogus"}],
                 idempotency_key: "k1"
               )

      assert Server.get_version(server) == 1
      refute_receive {:authority_update, _}, 50
    end

    test "interacts cleanly with catch_up_on_mismatch: true and bounded :max_idempotency_keys" do
      schema = make_schema()
      {doc_node, _} = doc([p(["a"])])

      server =
        start_server(
          schema: schema,
          doc: doc_node,
          catch_up_on_mismatch: true,
          max_idempotency_keys: 2
        )

      s1 = make_insert_step_json(schema, "1", 2)
      s2 = make_insert_step_json(schema, "2", 3)
      s3 = make_insert_step_json(schema, "3", 4)

      assert {:ok, 1} = Server.receive_steps(server, "c1", 0, [s1], idempotency_key: "k1")
      assert {:ok, 2} = Server.receive_steps(server, "c2", 1, [s2], idempotency_key: "k2")

      # Replay of retained k1 succeeds even with catch_up_on_mismatch: true
      assert {:ok, 1} = Server.receive_steps(server, "c1", 0, [s1], idempotency_key: "k1")

      # Conflict on retained k1 returns :idempotency_conflict (not catch-up)
      assert {:error, :idempotency_conflict} =
               Server.receive_steps(server, "c2", 0, [s1], idempotency_key: "k1")

      # Fresh key at stale v0 returns atomic catch-up tuple
      assert {:error,
              {:version_mismatch, %{version: 2, steps: [^s1, ^s2], client_ids: ["c1", "c2"]}}} =
               Server.receive_steps(server, "c3", 0, [s1], idempotency_key: "fresh-stale")

      # Accepting k3 evicts k1 (FIFO, max_idempotency_keys: 2)
      assert {:ok, 3} = Server.receive_steps(server, "c3", 2, [s3], idempotency_key: "k3")

      # Evicted k1 at stale v0 now falls through to catch-up mismatch
      assert {:error,
              {:version_mismatch,
               %{version: 3, steps: [^s1, ^s2, ^s3], client_ids: ["c1", "c2", "c3"]}}} =
               Server.receive_steps(server, "c1", 0, [s1], idempotency_key: "k1")

      # Retained k2 and k3 still replay cleanly
      assert {:ok, 2} = Server.receive_steps(server, "c2", 1, [s2], idempotency_key: "k2")
      assert {:ok, 3} = Server.receive_steps(server, "c3", 2, [s3], idempotency_key: "k3")
    end

    test "rolls back key on store failure, supports empty batch, enforces before_receive, and validates options" do
      {:ok, agent} =
        Agent.start_link(fn -> %{calls: 0, entries: [], broadcasts: [], fail_next: true} end)

      on_exit(fn -> if Process.alive?(agent), do: Agent.stop(agent) end)

      schema = make_schema()
      {doc_node, _} = doc([p(["ok"])])

      # Option validation for :max_idempotency_keys (no exit signal on OTP 25+)
      for bad <- [0, -5, "10", 2.5] do
        assert {:error, {:invalid_option, :max_idempotency_keys}} =
                 Server.start_link(schema: schema, doc: doc_node, max_idempotency_keys: bad)

        assert {:error, {:invalid_option, :max_idempotency_keys}} =
                 Server.start(schema: schema, doc: doc_node, max_idempotency_keys: bad)
      end

      # Unlinked start/1 works cleanly without trapping exits
      assert {:ok, unlinked} = Server.start(schema: schema, doc: doc_node)
      assert Server.get_version(unlinked) == 0
      assert :ok = GenServer.stop(unlinked)

      server =
        start_server(
          schema: schema,
          doc: doc_node,
          store: {CountingStore, agent: agent},
          before_receive: fn ctx ->
            if ctx.client_id == "blocked", do: {:error, :unauthorized}, else: :ok
          end
        )

      # Empty batch with idempotency key does not touch store and replays cleanly
      assert {:ok, 0} = Server.receive_steps(server, "c1", 0, [], idempotency_key: "empty-k")
      assert %{calls: 0} = Agent.get(agent, & &1)

      # Store failure on fresh key does NOT record the key
      s1 = make_insert_step_json(schema, "!", 3)

      assert {:error, {:store_failed, :transient_db_error}} =
               Server.receive_steps(server, "c1", 0, [s1], idempotency_key: "retry-after-store")

      assert Server.get_version(server) == 0

      # Retry after store recovers succeeds with the same idempotency_key
      assert {:ok, 1} =
               Server.receive_steps(server, "c1", 0, [s1], idempotency_key: "retry-after-store")

      assert %{calls: 1} = Agent.get(agent, & &1)

      # Replay empty batch after version advanced to 1
      assert {:ok, 0} = Server.receive_steps(server, "c1", 0, [], idempotency_key: "empty-k")

      # before_receive runs before idempotency replay check
      assert {:error, :unauthorized} =
               Server.receive_steps(server, "blocked", 0, [s1],
                 idempotency_key: "retry-after-store"
               )

      # Backwards-compatible 4-tuple GenServer call still works
      s2 = make_insert_step_json(schema, "?", 4)
      assert {:ok, 2} = GenServer.call(server, {:receive_steps, "c2", 1, [s2]})
    end
  end

  describe "OTP hardening: idle_timeout, lazy doc_json cache, transform idempotency, and call timeouts" do
    test "idle_timeout reschedules while subscribers exist and stops after unsubscribe or subscriber exit" do
      schema = make_schema()
      {doc_node, _} = doc([p(["sub"])])

      {:ok, srv} = Server.start(schema: schema, doc: doc_node, idle_timeout: 80)
      ref = Process.monitor(srv)

      sub =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      assert :ok = Server.subscribe(srv, sub)

      # Stays alive well past idle_timeout while subscriber is active
      Process.sleep(180)
      assert Process.alive?(srv)
      refute_receive {:DOWN, ^ref, :process, ^srv, _}, 0

      # Once subscriber dies, server stops :normal after idle_timeout
      send(sub, :stop)
      assert_receive {:DOWN, ^ref, :process, ^srv, :normal}, 600
    end

    test "idle_with_subscribers: true allows idle_timeout to stop even with live subscribers" do
      schema = make_schema()
      {doc_node, _} = doc([p(["sub"])])

      {:ok, srv} =
        Server.start(schema: schema, doc: doc_node, idle_timeout: 60, idle_with_subscribers: true)

      ref = Process.monitor(srv)
      assert :ok = Server.subscribe(srv)

      assert_receive {:DOWN, ^ref, :process, ^srv, :normal}, 600
    end

    test "idle_timeout does not drop queued calls when message arrives right behind timeout" do
      schema = make_schema()
      {doc_node, _} = doc([p(["queue"])])

      {:ok, srv} = Server.start(schema: schema, doc: doc_node, idle_timeout: 5_000)
      %{idle_token: token} = :sys.get_state(srv)

      # Suspend the GenServer so both {:idle_timeout, token} and a GenServer.call sit in mailbox
      :sys.suspend(srv)
      send(srv, {:idle_timeout, token})
      caller = Task.async(fn -> Server.get_version(srv) end)
      # Wait briefly for the call message to enter srv's mailbox
      assert wait_until(fn -> elem(Process.info(srv, :message_queue_len), 1) >= 2 end, 200)
      :sys.resume(srv)

      # Queued call succeeds instead of crashing with :normal
      assert Task.await(caller, 1_000) == 0
      assert Process.alive?(srv)
      assert :ok = GenServer.stop(srv, :normal)
    end

    test "lazily caches doc_json per version and invalidates on accepted steps" do
      schema = make_schema()
      {doc_node, _} = doc([p(["cache"])])
      srv = start_server(schema: schema, doc: doc_node)

      # Starts uncached (lazy)
      assert :sys.get_state(srv).doc_json_cache == nil

      # First get_doc populates cache
      {doc_json_0, 0} = Server.get_doc(srv)
      assert {0, ^doc_json_0} = :sys.get_state(srv).doc_json_cache

      # Second get_doc hits cache at same version
      assert {^doc_json_0, 0} = Server.get_doc(srv)
      assert {0, ^doc_json_0} = :sys.get_state(srv).doc_json_cache

      # Accepted step invalidates cache (no store -> stays lazy nil)
      step = make_insert_step_json(schema, "!", 6)
      assert {:ok, 1} = Server.receive_steps(srv, "c1", 0, [step])
      assert :sys.get_state(srv).doc_json_cache == nil

      # Next get_doc recomputes and caches version 1
      {doc_json_1, 1} = Server.get_doc(srv)
      assert {1, ^doc_json_1} = :sys.get_state(srv).doc_json_cache
      assert Node.text_content(Node.from_json(schema, doc_json_1)) == "cache!"
    end

    test "transform/4 forwards :idempotency_key for replay, conflict detection, empty no-op, and rollback" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      srv = start_server(schema: schema, doc: doc_node)
      assert :ok = Server.subscribe(srv)

      calls = :counters.new(1, [])

      # First transform executes fun and records key
      assert {:ok, 1} =
               Server.transform(
                 srv,
                 "ai-1",
                 fn d ->
                   :counters.add(calls, 1, 1)
                   Transform.new(d) |> Transform.insert(6, Schema.text(schema, "!"))
                 end,
                 idempotency_key: "tr-key-1"
               )

      assert :counters.get(calls, 1) == 1
      assert_receive {:authority_update, %{version: 1}}

      # Advance version with another edit
      assert {:ok, 2} =
               Server.receive_steps(srv, "c1", 1, [make_insert_step_json(schema, "?", 7)],
                 idempotency_key: "step-key-1"
               )

      assert_receive {:authority_update, %{version: 2}}

      # Replay with same client_id & key returns original accepted version 1 WITHOUT re-running fun or broadcasting
      assert {:ok, 1} =
               Server.transform(
                 srv,
                 "ai-1",
                 fn d ->
                   :counters.add(calls, 1, 1)
                   Transform.new(d) |> Transform.insert(1, Schema.text(schema, "DUP"))
                 end,
                 idempotency_key: "tr-key-1"
               )

      assert :counters.get(calls, 1) == 1
      assert Server.get_version(srv) == 2
      refute_receive {:authority_update, _}, 50

      # Different client_id reusing transform key -> conflict
      assert {:error, :idempotency_conflict} =
               Server.transform(
                 srv,
                 "ai-2",
                 fn d -> Transform.new(d) end,
                 idempotency_key: "tr-key-1"
               )

      # Reusing a receive_steps key in transform -> conflict
      assert {:error, :idempotency_conflict} =
               Server.transform(
                 srv,
                 "c1",
                 fn d -> Transform.new(d) end,
                 idempotency_key: "step-key-1"
               )

      # Reusing a transform key in receive_steps -> conflict
      assert {:error, :idempotency_conflict} =
               Server.receive_steps(srv, "ai-1", 0, [make_insert_step_json(schema, "!", 6)],
                 idempotency_key: "tr-key-1"
               )

      # Empty transform records key and replays cleanly
      assert {:ok, 2} =
               Server.transform(srv, "ai-1", fn d -> Transform.new(d) end,
                 idempotency_key: "tr-empty"
               )

      assert {:ok, 2} =
               Server.transform(srv, "ai-1", fn _ -> raise "must not run" end,
                 idempotency_key: "tr-empty"
               )

      # Failing transform does NOT record key
      assert {:error, :abort} =
               Server.transform(srv, "ai-1", fn _ -> {:error, :abort} end,
                 idempotency_key: "tr-retry-after-err"
               )

      assert {:ok, 3} =
               Server.transform(
                 srv,
                 "ai-1",
                 fn d -> Transform.new(d) |> Transform.insert(8, Schema.text(schema, ".")) end,
                 idempotency_key: "tr-retry-after-err"
               )
    end

    test "supports configurable :timeout option across GenServer.call APIs and validates new options" do
      schema = make_schema()
      {doc_node, _} = doc([p(["time"])])

      # Option validation for new start options
      assert {:error, {:invalid_option, :hydrate}} =
               Server.start(schema: schema, hydrate: :invalid)

      assert {:error, {:invalid_option, :snapshot_every}} =
               Server.start(schema: schema, snapshot_every: 0)

      assert {:error, {:invalid_option, :crash_on_store_error}} =
               Server.start(schema: schema, crash_on_store_error: :yes)

      assert {:error, {:invalid_option, :idle_with_subscribers}} =
               Server.start(schema: schema, idle_with_subscribers: :yes)

      srv = start_server(schema: schema, doc: doc_node)

      # Normal calls accept custom :timeout
      assert {_doc, 0} = Server.get_doc(srv, timeout: 1_000)
      assert 0 = Server.get_version(srv, timeout: 1_000)
      assert 0 = Server.first_version(srv, timeout: 1_000)
      assert {:ok, [], []} = Server.steps_since(srv, 0, timeout: 1_000)

      assert {:ok, 1} =
               Server.receive_steps(srv, "c1", 0, [make_insert_step_json(schema, "!", 5)],
                 timeout: 1_000
               )

      assert {:ok, 2} =
               Server.transform(
                 srv,
                 "srv",
                 fn d -> Transform.new(d) |> Transform.insert(6, Schema.text(schema, "?")) end,
                 timeout: 1_000
               )

      # Short :timeout exits with :timeout when server is blocked in a slow transform
      parent = self()

      blocker =
        Task.async(fn ->
          Server.transform(
            srv,
            "slow",
            fn d ->
              send(parent, :in_slow_transform)
              Process.sleep(150)
              Transform.new(d)
            end,
            timeout: 2_000
          )
        end)

      assert_receive :in_slow_transform, 500

      assert {:timeout, _} = catch_exit(Server.get_doc(srv, timeout: 15))
      assert {:timeout, _} = catch_exit(Server.steps_since(srv, 0, timeout: 15))

      assert {:ok, 2} = Task.await(blocker, 2_000)
    end

    test "idle_timeout pauses while live subscribers exist so hibernate_after hibernates uninterrupted" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hib"])])

      {:ok, srv} =
        Server.start(schema: schema, doc: doc_node, idle_timeout: 50, hibernate_after: 80)

      ref = Process.monitor(srv)

      sub1 =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      sub2 =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      on_exit(fn ->
        send(sub1, :stop)
        send(sub2, :stop)
      end)

      assert :ok = Server.subscribe(srv, sub1)
      assert :sys.get_state(srv).idle_timer == nil

      # Wait for GenServer to enter hibernation via :hibernate_after
      assert wait_until(fn -> hibernated?(srv) end, 500)

      # Stays hibernated well past idle_timeout (50ms) because no idle timer is armed
      Process.sleep(130)
      assert Process.alive?(srv)
      assert hibernated?(srv)
      refute_receive {:DOWN, ^ref, :process, ^srv, _}, 0

      # With 2 subscribers, unsubscribing 1 keeps idle_timer paused
      assert :ok = Server.subscribe(srv, sub2)
      assert :ok = Server.unsubscribe(srv, sub1)
      assert :sys.get_state(srv).idle_timer == nil

      Process.sleep(100)
      assert Process.alive?(srv)

      # Once the final subscriber disconnects, idle_timeout re-arms and stops :normal
      assert :ok = Server.unsubscribe(srv, sub2)
      assert_receive {:DOWN, ^ref, :process, ^srv, :normal}, 600
    end

    test "format_status/1 redacts doc, schema, and cache in :sys.get_status and crash logs" do
      schema = make_schema()
      secret = "TOP_SECRET_PII_TOKEN_#{System.unique_integer([:positive])}"
      {doc_node, _} = doc([p([secret])])

      srv = start_server(schema: schema, doc: doc_node, max_history: 25)
      assert :ok = Server.subscribe(srv)
      assert {_doc_json, 0} = Server.get_doc(srv)

      assert {:ok, 1} =
               Server.receive_steps(srv, "c1", 0, [make_insert_step_json(schema, "!", 1)])

      status_str = inspect(:sys.get_status(srv), limit: :infinity)
      refute status_str =~ secret
      refute status_str =~ "ProsemirrorEx.Model.Schema"
      refute status_str =~ "doc_json_cache"
      assert status_str =~ "version: 1"
      assert status_str =~ "first_version: 0"
      assert status_str =~ "subscriber_count: 1"

      # Also handles unhydrated / pending_hydration state cleanly
      redacted =
        Server.format_status(%{
          state: %{
            auth: nil,
            pending_hydration: {schema, [doc: doc_node], %{}},
            subscribers: %{},
            store: {SomeStore, %{secret: secret}, true},
            broadcaster: {SomeBroadcaster, %{token: secret}},
            snapshot_every: 5,
            steps_since_snapshot: 0
          }
        })

      assert redacted.state == %{
               version: nil,
               first_version: nil,
               steps_count: 0,
               max_history: nil,
               subscriber_count: 0,
               store: SomeStore,
               broadcaster: SomeBroadcaster,
               hydrating: true,
               snapshot_every: 5,
               steps_since_snapshot: 0
             }

      # Abnormal stop error log must not leak document contents or full schema
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, crash_srv} = Server.start(schema: schema, doc: doc_node)
          ref = Process.monitor(crash_srv)
          assert {_doc_json, 0} = Server.get_doc(crash_srv)
          GenServer.stop(crash_srv, {:stale_authority, 0})
          assert_receive {:DOWN, ^ref, :process, ^crash_srv, {:stale_authority, 0}}, 500
        end)

      refute log =~ secret
      refute log =~ "ProsemirrorEx.Model.Schema"
    end

    test "strict option validation rejects unknown options without raising on start_link/start/init and calls" do
      schema = make_schema()
      {doc_node, _} = doc([p(["opts"])])
      step_json = make_insert_step_json(schema, "!", 5)

      # start_link/1, start/1, and init/1 return {:error, {:unknown_options, ...}} / {:stop, ...}
      assert {:error, {:unknown_options, [:bogus_opt]}} =
               Server.start_link(schema: schema, doc: doc_node, bogus_opt: true)

      assert {:error, {:unknown_options, [:typo_opt]}} =
               Server.start(schema: schema, doc: doc_node, typo_opt: 123)

      assert {:stop, {:unknown_options, [:direct_bad]}} =
               Server.init(schema: schema, doc: doc_node, direct_bad: :nope)

      # Non-keyword opts never raise either
      assert {:error, {:invalid_option, :opts}} = Server.start(:not_a_keyword)

      # All valid GenServer start options are allowed
      uniq_name = :"authority_gen_opts_#{System.unique_integer([:positive])}"

      assert {:ok, gen_srv} =
               Server.start(
                 schema: schema,
                 doc: doc_node,
                 name: uniq_name,
                 timeout: 5_000,
                 debug: [],
                 spawn_opt: [],
                 hibernate_after: 5_000
               )

      assert Process.whereis(uniq_name) == gen_srv
      GenServer.stop(gen_srv)

      # All 6 call APIs reject unknown options cleanly
      srv = start_server(schema: schema, doc: doc_node)

      assert {:error, {:unknown_options, [:extra]}} =
               Server.receive_steps(srv, "c1", 0, [step_json], extra: true)

      assert {:error, {:unknown_options, [:extra]}} =
               Server.transform(srv, "srv", fn d -> Transform.new(d) end, extra: true)

      assert {:error, {:unknown_options, [:extra]}} = Server.get_doc(srv, extra: true)
      assert {:error, {:unknown_options, [:extra]}} = Server.get_version(srv, extra: true)
      assert {:error, {:unknown_options, [:extra]}} = Server.first_version(srv, extra: true)
      assert {:error, {:unknown_options, [:extra]}} = Server.steps_since(srv, 0, extra: true)
    end

    test "enforces configurable :max_depth on initial doc_json and received steps (H2)" do
      schema = make_schema()
      {doc_node, _} = doc([p(["ok"])])

      leaf = %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => "deep"}]}

      build_nested = fn levels ->
        Enum.reduce(1..levels, leaf, fn _, inner ->
          %{"type" => "blockquote", "content" => [inner]}
        end)
      end

      # Invalid :max_depth option is rejected
      for bad <- [0, -5, "10"] do
        assert {:error, {:invalid_option, :max_depth}} =
                 Server.start(schema: schema, doc: doc_node, max_depth: bad)
      end

      # Deep doc_json (> default 128) rejected cleanly at start
      deep_doc_json = %{"type" => "doc", "content" => [build_nested.(200)]}

      assert {:error, msg} = Server.start(schema: schema, doc_json: deep_doc_json)
      assert msg =~ "Maximum nesting depth (128) exceeded"

      # Server with custom max_depth: 3 rejects deeper step slices and accepts shallow ones
      srv = start_server(schema: schema, doc: doc_node, max_depth: 3)

      too_deep_step = %{
        "stepType" => "replace",
        "from" => 0,
        "to" => 0,
        "slice" => %{"content" => [build_nested.(3)]}
      }

      assert {:error, {:invalid_step, step_msg}} =
               Server.receive_steps(srv, "c1", 0, [too_deep_step])

      assert step_msg =~ "Maximum nesting depth (3) exceeded"
      assert Server.get_version(srv) == 0

      ok_step = %{
        "stepType" => "replace",
        "from" => 0,
        "to" => 0,
        "slice" => %{"content" => [build_nested.(1)]}
      }

      assert {:ok, 1} = Server.receive_steps(srv, "c1", 0, [ok_step])
    end
  end

  describe "context transforms (2-arity) and 3-tuple result metadata" do
    test "2-arity transform receives atomic version, schema, and mapping_since context" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node, max_history: 2)
      assert :ok = Server.subscribe(server)

      # Advance server by 2 steps so version is 2 and pos 6 shifts by +2
      assert {:ok, 1} =
               Server.receive_steps(server, "human", 0, [make_insert_step_json(schema, ">>", 1)])

      assert {:ok, 2} =
               Server.receive_steps(server, "human", 1, [make_insert_step_json(schema, "!", 8)])

      # 2-arity transform inspects ctx atomically and returns {:ok, tr, result_meta}
      assert {:ok, 3, %{mapped_pos: 8, prev_version: 2}} =
               Server.transform(server, "ai", fn cur_doc, ctx ->
                 assert ctx.version == 2
                 assert ctx.schema == schema
                 assert {:ok, %Mapping{} = mapping} = ctx.mapping_since.(0)
                 assert {:error, :invalid_version} = ctx.mapping_since.(-1)
                 assert {:error, :invalid_version} = ctx.mapping_since.(99)

                 mapped_pos = Mapping.map(mapping, 6, -1)
                 assert Mapping.map(mapping, 6, 1) == 9

                 tr =
                   Transform.new(cur_doc)
                   |> Transform.insert(mapped_pos, Schema.text(ctx.schema, " world"))

                 {:ok, tr, %{mapped_pos: mapped_pos, prev_version: ctx.version}}
               end)

      assert_receive {:authority_update, %{version: 3, steps: [_], client_ids: ["ai"]}}
      {final_doc, 3} = Server.get_doc_node(server)
      assert Node.text_content(final_doc) == ">>hello world!"

      # Trimmed version inside ctx.mapping_since returns :history_unavailable
      assert {:error, :history_unavailable} =
               Server.transform(server, "ai", fn _cur_doc, ctx ->
                 ctx.mapping_since.(0)
               end)

      assert Server.get_version(server) == 3
    end

    test "supports 3-tuple {:ok, tr, meta} for 1-arity, 2-arity, empty transforms, and nil meta" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)
      assert :ok = Server.subscribe(server)

      # 1-arity with 3-tuple metadata
      assert {:ok, 1, :custom_meta} =
               Server.transform(server, "srv", fn cur_doc ->
                 tr = Transform.new(cur_doc) |> Transform.insert(6, Schema.text(schema, "!"))
                 {:ok, tr, :custom_meta}
               end)

      assert_receive {:authority_update, %{version: 1}}

      # Empty transform with nil metadata preserves 3-tuple shape without bumping version or broadcasting
      assert {:ok, 1, nil} =
               Server.transform(server, "srv", fn cur_doc, _ctx ->
                 {:ok, Transform.new(cur_doc), nil}
               end)

      refute_receive {:authority_update, _}, 50

      # Invalid transform inside 3-tuple and 3-arity fun rejected cleanly
      assert {:error, :invalid_transform} =
               Server.transform(server, "srv", fn _doc, _ctx -> {:ok, :not_a_tr, :meta} end)

      assert {:error, :invalid_transform_fun} =
               Server.transform(server, "srv", fn _doc, _ctx, _extra -> :bad end)

      assert Server.get_version(server) == 1
    end

    test "preserves 3-tuple metadata on idempotent replay and handles eviction and telemetry" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node, max_idempotency_keys: 2)
      assert :ok = Server.subscribe(server)

      unique_client = "ai-meta-#{System.unique_integer([:positive])}"
      handler_id = "server-meta-telemetry-#{System.unique_integer([:positive])}"
      parent = self()

      :telemetry.attach_many(
        handler_id,
        [
          [:prosemirror_ex, :authority_server, :transform, :start],
          [:prosemirror_ex, :authority_server, :transform, :stop]
        ],
        &__MODULE__.handle_test_telemetry/4,
        {parent, unique_client}
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      calls = :counters.new(1, [])

      assert {:ok, 1, %{cursor_pos: 7}} =
               Server.transform(
                 server,
                 unique_client,
                 fn cur_doc, _ctx ->
                   :counters.add(calls, 1, 1)
                   tr = Transform.new(cur_doc) |> Transform.insert(6, Schema.text(schema, "!"))
                   {:ok, tr, %{cursor_pos: 7}}
                 end,
                 idempotency_key: "k-meta-1"
               )

      assert :counters.get(calls, 1) == 1
      assert_receive {:authority_update, %{version: 1}}

      assert_receive {:tr_telemetry, [:prosemirror_ex, :authority_server, :transform, :stop], _,
                      %{client_id: ^unique_client, status: :ok, version: 1, step_count: 1}}

      # Replay returns identical 3-tuple without re-running fun or broadcasting
      assert {:ok, 1, %{cursor_pos: 7}} =
               Server.transform(
                 server,
                 unique_client,
                 fn _cur_doc, _ctx ->
                   :counters.add(calls, 1, 1)
                   raise "must not re-run"
                 end,
                 idempotency_key: "k-meta-1"
               )

      assert :counters.get(calls, 1) == 1
      refute_receive {:authority_update, _}, 50

      assert_receive {:tr_telemetry, [:prosemirror_ex, :authority_server, :transform, :stop], _,
                      %{
                        client_id: ^unique_client,
                        status: :ok,
                        version: 1,
                        step_count: 0,
                        idempotent_replay: true
                      }}

      # Different client reusing the key gets conflict
      assert {:error, :idempotency_conflict} =
               Server.transform(
                 server,
                 "other-client",
                 fn d, _ctx -> Transform.new(d) end,
                 idempotency_key: "k-meta-1"
               )

      # Evict k-meta-1 (max_idempotency_keys: 2) with two new keyed transforms
      assert {:ok, 1, :m2} =
               Server.transform(
                 server,
                 unique_client,
                 fn d, _ctx -> {:ok, Transform.new(d), :m2} end,
                 idempotency_key: "k-meta-2"
               )

      assert {:ok, 1, :m3} =
               Server.transform(
                 server,
                 unique_client,
                 fn d, _ctx -> {:ok, Transform.new(d), :m3} end,
                 idempotency_key: "k-meta-3"
               )

      # Now k-meta-1 is evicted; reusing it without meta returns a 2-tuple and replays as 2-tuple
      assert {:ok, 1} =
               Server.transform(
                 server,
                 unique_client,
                 fn d -> Transform.new(d) end,
                 idempotency_key: "k-meta-1"
               )

      assert {:ok, 1} =
               Server.transform(
                 server,
                 unique_client,
                 fn _d -> raise "must not re-run" end,
                 idempotency_key: "k-meta-1"
               )
    end
  end

  describe "direct inspection helpers: get_doc_node, mapping_since, rebase_steps, schema_fingerprint" do
    defmodule DelayedHydrationStore do
      @behaviour ProsemirrorEx.Authority.Store

      @impl true
      def init(opts), do: {:ok, opts}

      @impl true
      def load(opts) do
        parent = Keyword.fetch!(opts, :parent)
        send(parent, {:hydrate_started, self()})

        receive do
          {:release_hydrate, result} -> result
        after
          2_000 -> {:error, :timeout}
        end
      end

      @impl true
      def append_steps(_opts, _v, _steps, _cids), do: :ok
    end

    test "get_doc_node/1-2 returns canonical %Node{} and version without populating doc_json_cache" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node)

      assert :sys.get_state(server).doc_json_cache == nil
      assert {%Node{} = returned_doc, 0} = Server.get_doc_node(server)
      assert Node.eq(returned_doc, doc_node)
      assert :sys.get_state(server).doc_json_cache == nil

      assert {:ok, 1} =
               Server.receive_steps(server, "c1", 0, [make_insert_step_json(schema, "!", 6)])

      assert {%Node{} = updated_doc, 1} = Server.get_doc_node(server, timeout: 1_000)
      assert Node.text_content(updated_doc) == "hello!"
      assert :sys.get_state(server).doc_json_cache == nil

      assert {:error, {:unknown_options, [:extra]}} = Server.get_doc_node(server, extra: true)
    end

    test "mapping_since/2-3 builds mappings and enforces version, history, and option bounds" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_server(schema: schema, doc: doc_node, max_history: 2)

      assert {:ok, %Mapping{} = id_map} = Server.mapping_since(server, 0)
      assert Mapping.map(id_map, 6) == 6

      assert {:ok, 1} =
               Server.receive_steps(server, "c1", 0, [make_insert_step_json(schema, "XX", 1)])

      assert {:ok, %Mapping{} = map1} = Server.mapping_since(server, 0, timeout: 1_000)
      assert Mapping.map(map1, 6) == 8

      assert {:ok, 3} =
               Server.receive_steps(server, "c2", 1, [
                 make_insert_step_json(schema, "!", 8),
                 make_insert_step_json(schema, "?", 9)
               ])

      assert {:error, :history_unavailable} = Server.mapping_since(server, 0)
      assert {:error, :invalid_version} = Server.mapping_since(server, -1)
      assert {:error, :invalid_version} = Server.mapping_since(server, 99)
      assert {:error, :invalid_version} = Server.mapping_since(server, "1")

      assert {:error, {:unknown_options, [:extra]}} =
               Server.mapping_since(server, 1, extra: true)
    end

    test "rebase_steps/3-4 accepts Step structs, JSON maps, and mixed lists with max_depth enforcement" do
      schema = make_schema()
      {doc_node, _} = doc([p(["abcdef"])])
      server = start_server(schema: schema, doc: doc_node, max_history: 4, max_depth: 3)

      # Server deletes "bcd" (2..5)
      s_del = ReplaceStep.new(2, 5, Slice.empty())
      assert {:ok, 1} = Server.receive_steps(server, "srv", 0, [Step.to_json(s_del)])

      # Client had 2 steps at version 0:
      # 1. Replace "c" (3..4) with "XYZ" -> dropped because "bcd" was deleted
      # 2. Insert "!" at original end (7 -> shifted to 9 after step 1's +2 net shift)
      dropped_struct =
        ReplaceStep.new(3, 4, Slice.new(Fragment.from(Schema.text(schema, "XYZ")), 0, 0))

      surviving_struct =
        ReplaceStep.new(9, 9, Slice.new(Fragment.from(Schema.text(schema, "!")), 0, 0))

      # Struct input
      assert {:ok, [rebased_from_struct]} =
               Server.rebase_steps(server, 0, [dropped_struct, surviving_struct], timeout: 1_000)

      # JSON map input produces identical rebased step
      assert {:ok, [rebased_from_json]} =
               Server.rebase_steps(server, 0, [
                 Step.to_json(dropped_struct),
                 Step.to_json(surviving_struct)
               ])

      assert Step.to_json(rebased_from_json) == Step.to_json(rebased_from_struct)

      # Mixed [struct, json_map] input also works
      assert {:ok, [rebased_from_mixed]} =
               Server.rebase_steps(server, 0, [dropped_struct, Step.to_json(surviving_struct)])

      assert Step.to_json(rebased_from_mixed) == Step.to_json(rebased_from_struct)

      # Applying the rebased step converges cleanly
      assert {:ok, 2} =
               Server.receive_steps(server, "cli", 1, [Step.to_json(rebased_from_json)])

      {final_doc, 2} = Server.get_doc_node(server)
      assert Node.text_content(final_doc) == "aef!"

      # Empty list succeeds while still validating version bounds
      assert {:ok, []} = Server.rebase_steps(server, 2, [])
      assert {:error, :invalid_version} = Server.rebase_steps(server, -1, [])
      assert {:error, :invalid_version} = Server.rebase_steps(server, 99, [])

      # Enforces server :max_depth (3) when decoding JSON step slices
      leaf = %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => "deep"}]}

      deep_slice_node =
        Enum.reduce(1..3, leaf, fn _, inner ->
          %{"type" => "blockquote", "content" => [inner]}
        end)

      too_deep_step = %{
        "stepType" => "replace",
        "from" => 0,
        "to" => 0,
        "slice" => %{"content" => [deep_slice_node]}
      }

      assert {:error, {:invalid_step, msg}} = Server.rebase_steps(server, 2, [too_deep_step])
      assert msg =~ "Maximum nesting depth (3) exceeded"

      # Rejects malformed inputs without crashing GenServer
      assert {:error, {:invalid_step, "steps must be a list"}} =
               Server.rebase_steps(server, 2, :not_a_list)

      assert {:error, {:invalid_step, "steps must be a list"}} =
               Server.rebase_steps(server, 2, [surviving_struct | :bad_tail])

      assert {:error, {:invalid_step, _}} = Server.rebase_steps(server, 2, [%{"bad" => true}])
      assert {:error, {:invalid_step, _}} = Server.rebase_steps(server, 2, [doc_node])
      assert {:error, {:invalid_step, _}} = Server.rebase_steps(server, 2, [123])
      assert {:error, {:unknown_options, [:extra]}} = Server.rebase_steps(server, 2, [], extra: 1)
      assert Process.alive?(server)

      # Trimmed history returns :history_unavailable
      for i <- 3..6 do
        assert {:ok, ^i} =
                 Server.receive_steps(server, "c", i - 1, [make_insert_step_json(schema, ".", 1)])
      end

      assert {:error, :history_unavailable} = Server.rebase_steps(server, 0, [])
    end

    test "schema_fingerprint/1-2 delegates to Schema.fingerprint/1 and rejects unknown opts" do
      schema1 = make_schema()

      schema2 =
        Schema.new(%{
          "nodes" => [
            {"doc", %{"content" => "paragraph+"}},
            {"paragraph", %{"content" => "text*"}},
            {"text", %{}}
          ],
          "marks" => []
        })

      srv1a = start_server(schema: schema1, id: :fp_1a)
      srv1b = start_server(schema: schema1, id: :fp_1b)
      srv2 = start_server(schema: schema2, id: :fp_2)

      fp1 = Server.schema_fingerprint(srv1a)
      assert is_binary(fp1) and byte_size(fp1) > 0
      assert fp1 == Schema.fingerprint(schema1)
      assert Server.schema_fingerprint(srv1b, timeout: 1_000) == fp1
      assert Server.schema_fingerprint(srv2) == Schema.fingerprint(schema2)
      assert Server.schema_fingerprint(srv2) != fp1

      assert {:error, {:unknown_options, [:extra]}} =
               Server.schema_fingerprint(srv1a, extra: true)
    end

    test "inspection helpers queue cleanly during hydrate: :async and resolve once hydrated" do
      schema = make_schema()
      {doc_node, _} = doc([p(["async"])])
      saved = %{doc_json: Node.to_json(doc_node), version: 4, steps: [], step_client_ids: []}

      {:ok, srv} =
        Server.start_link(
          schema: schema,
          hydrate: :async,
          store: {DelayedHydrationStore, parent: self()}
        )

      assert_receive {:hydrate_started, ^srv}, 500

      t_node = Task.async(fn -> Server.get_doc_node(srv) end)
      t_map = Task.async(fn -> Server.mapping_since(srv, 4) end)
      t_rebase = Task.async(fn -> Server.rebase_steps(srv, 4, []) end)
      t_fp = Task.async(fn -> Server.schema_fingerprint(srv) end)

      send(srv, {:release_hydrate, {:ok, saved}})

      assert {hydrated_doc, 4} = Task.await(t_node, 1_000)
      assert Node.eq(hydrated_doc, doc_node)
      assert {:ok, %Mapping{}} = Task.await(t_map, 1_000)
      assert {:ok, []} = Task.await(t_rebase, 1_000)
      assert Task.await(t_fp, 1_000) == Schema.fingerprint(schema)

      assert :ok = GenServer.stop(srv, :normal)
    end
  end

  def handle_test_telemetry(event, measurements, meta, {target, client_id}) do
    if meta[:client_id] == client_id do
      send(target, {:tr_telemetry, event, measurements, meta})
    end
  end

  defp hibernated?(pid) do
    case Process.info(pid, :current_function) do
      {:current_function, {:erlang, :hibernate, 3}} -> true
      {:current_function, {:proc_lib, :hibernate, 3}} -> true
      {:current_function, {:gen_server, :loop_hibernate, _}} -> true
      _ -> false
    end
  end
end
