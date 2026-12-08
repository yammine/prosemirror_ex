defmodule CollabDemoWeb.DocChannelTest do
  use ExUnit.Case, async: true

  import Phoenix.ChannelTest

  @endpoint CollabDemoWeb.Endpoint

  alias CollabDemo.DocServer
  alias CollabDemoWeb.{DocChannel, UserSocket}
  alias ProsemirrorEx.Model.{Node, Schema}
  alias ProsemirrorEx.Transform
  alias ProsemirrorEx.Transform.{Mapping, Step}

  defp setup_isolated_collab(opts \\ []) do
    id = System.unique_integer([:positive])
    topic = "collab:test:#{id}"

    server =
      start_supervised!(
        {DocServer, Keyword.merge([name: nil, id: {:chan_srv, id}, topic: topic], opts)}
      )

    %{server: server, topic: topic}
  end

  defp join_client(server, topic) do
    {:ok, socket} = connect(UserSocket, %{})
    socket = Phoenix.Socket.assign(socket, doc_server: server, topic: topic)
    subscribe_and_join(socket, DocChannel, "doc:main")
  end

  defp insert_text_step(schema, doc, pos, text) do
    tr = Transform.new(doc) |> Transform.insert(pos, Schema.text(schema, text))
    [step] = Transform.steps(tr)
    {step, Step.to_json(step), tr.doc}
  end

  describe "join/3" do
    test "joins doc:main with initial document and version 0" do
      %{server: server, topic: topic} = setup_isolated_collab()
      schema = DocServer.build_schema()
      expected_doc_json = Node.to_json(DocServer.initial_doc(schema))

      assert {:ok, %{"doc" => ^expected_doc_json, "version" => 0}, _socket} =
               join_client(server, topic)
    end

    test "joins default CollabDemo.DocServer on doc:main" do
      {:ok, socket} = connect(UserSocket, %{})

      assert {:ok, %{"doc" => doc_json, "version" => version}, _socket} =
               subscribe_and_join(socket, DocChannel, "doc:main")

      assert is_map(doc_json)
      assert is_integer(version)
    end

    test "rejects unknown doc topics with not_found" do
      {:ok, socket} = connect(UserSocket, %{})

      assert {:error, %{"reason" => "not_found"}} =
               subscribe_and_join(socket, DocChannel, "doc:other")
    end
  end

  describe "two-client collaboration and atomic version_mismatch rebase" do
    test "broadcasts accepted steps to both clients with version, steps, and clientIDs" do
      %{server: server, topic: topic} = setup_isolated_collab()
      schema = DocServer.build_schema()
      doc0 = DocServer.initial_doc(schema)

      {:ok, _, socket_a} = join_client(server, topic)
      {:ok, _, _socket_b} = join_client(server, topic)

      {_step_a, step_a_json, _doc1} = insert_text_step(schema, doc0, 27, "!")

      ref =
        push(socket_a, "steps", %{
          "version" => 0,
          "steps" => [step_a_json],
          "clientID" => "client-a"
        })

      assert_reply ref, :ok, %{"version" => 1}

      assert_push "steps", %{
        "version" => 1,
        "steps" => [^step_a_json],
        "clientIDs" => ["client-a"]
      }

      assert_push "steps", %{
        "version" => 1,
        "steps" => [^step_a_json],
        "clientIDs" => ["client-a"]
      }
    end

    test "returns atomic version_mismatch catch-up and allows client B to rebase and converge" do
      %{server: server, topic: topic} = setup_isolated_collab()
      schema = DocServer.build_schema()
      doc0 = DocServer.initial_doc(schema)

      {:ok, _, socket_a} = join_client(server, topic)
      {:ok, _, socket_b} = join_client(server, topic)

      # Both clients prepare concurrent edits at version 0
      {_step_a, step_a_json, doc_a1} = insert_text_step(schema, doc0, 27, " [A]")
      {step_b, step_b_json, _doc_b1} = insert_text_step(schema, doc0, 29, "[B] ")

      # Client A submits first and succeeds
      ref_a =
        push(socket_a, "steps", %{
          "version" => 0,
          "steps" => [step_a_json],
          "clientID" => "client-a"
        })

      assert_reply ref_a, :ok, %{"version" => 1}

      # Drain the version 1 broadcast pushes to both channels
      assert_push "steps", %{
        "version" => 1,
        "steps" => [^step_a_json],
        "clientIDs" => ["client-a"]
      }

      assert_push "steps", %{
        "version" => 1,
        "steps" => [^step_a_json],
        "clientIDs" => ["client-a"]
      }

      # Client B submits stale version 0 step -> atomic version_mismatch catch-up
      ref_b =
        push(socket_b, "steps", %{
          "version" => 0,
          "steps" => [step_b_json],
          "clientID" => "client-b"
        })

      assert_reply ref_b, :error, %{
        "reason" => "version_mismatch",
        "version" => 1,
        "steps" => [^step_a_json],
        "clientIDs" => ["client-a"]
      }

      # Client B rebases its local step through Client A's missed step and resubmits at version 1
      missed_step = Step.from_json(schema, step_a_json)
      mapping = Mapping.new([Step.step_map(missed_step)])
      rebased_step_b = Step.map(step_b, mapping)
      assert rebased_step_b != nil
      rebased_step_b_json = Step.to_json(rebased_step_b)

      ref_b_retry =
        push(socket_b, "steps", %{
          "version" => 1,
          "steps" => [rebased_step_b_json],
          "clientID" => "client-b"
        })

      assert_reply ref_b_retry, :ok, %{"version" => 2}

      assert_push "steps", %{
        "version" => 2,
        "steps" => [^rebased_step_b_json],
        "clientIDs" => ["client-b"]
      }

      assert_push "steps", %{
        "version" => 2,
        "steps" => [^rebased_step_b_json],
        "clientIDs" => ["client-b"]
      }

      # Verify canonical document has both edits applied cleanly
      {final_doc_json, 2} = DocServer.get_doc(server)
      expected_final = Step.apply(rebased_step_b, doc_a1).doc
      assert final_doc_json == Node.to_json(expected_final)
      final_text = Node.text_content(expected_final)
      assert final_text =~ "[A]"
      assert final_text =~ "[B]"
    end
  end

  describe "error handling and join-window deduplication" do
    test "handles invalid_step, malformed payload, history_unavailable, and tuple errors safely" do
      %{server: server, topic: topic} = setup_isolated_collab(max_history: 1)
      schema = DocServer.build_schema()
      doc0 = DocServer.initial_doc(schema)

      {:ok, _, socket} = join_client(server, topic)

      # Malformed payload
      ref_malformed = push(socket, "steps", %{"bad" => "payload"})
      assert_reply ref_malformed, :error, %{"reason" => "invalid_payload"}

      # Invalid step JSON
      ref_invalid_step =
        push(socket, "steps", %{
          "version" => 0,
          "steps" => [%{"stepType" => "unknown"}],
          "clientID" => "c1"
        })

      assert_reply ref_invalid_step, :error, %{"reason" => "invalid_step", "message" => _}

      # Advance twice so version 0 is trimmed from max_history: 1
      {_s1, s1_json, doc1} = insert_text_step(schema, doc0, 27, "1")
      {_s2, s2_json, _doc2} = insert_text_step(schema, doc1, 28, "2")
      assert {:ok, 1} = DocServer.receive_steps(server, "c1", 0, [s1_json])
      assert {:ok, 2} = DocServer.receive_steps(server, "c1", 1, [s2_json])

      ref_trimmed =
        push(socket, "steps", %{
          "version" => 0,
          "steps" => [s1_json],
          "clientID" => "c2"
        })

      {expected_doc, 2} = DocServer.get_doc(server)

      assert_reply ref_trimmed, :error, %{
        "reason" => "history_unavailable",
        "doc" => ^expected_doc,
        "version" => 2
      }

      # Tuple error from before_receive hook does not crash Atom.to_string
      %{server: guarded_server, topic: guarded_topic} =
        setup_isolated_collab(
          before_receive: fn _client_id -> {:error, {:unauthorized, :read_only}} end
        )

      {:ok, _, guarded_socket} = join_client(guarded_server, guarded_topic)

      ref_guarded =
        push(guarded_socket, "steps", %{
          "version" => 0,
          "steps" => [s1_json],
          "clientID" => "c3"
        })

      assert_reply ref_guarded, :error, %{"reason" => "unauthorized"}
    end

    test "deduplicates broadcasts already included in join snapshot" do
      %{server: server, topic: topic} = setup_isolated_collab()
      schema = DocServer.build_schema()
      doc0 = DocServer.initial_doc(schema)
      {_s1, s1_json, doc1} = insert_text_step(schema, doc0, 27, "1")
      {_s2, s2_json, _doc2} = insert_text_step(schema, doc1, 28, "2")

      assert {:ok, 1} = DocServer.receive_steps(server, "c1", 0, [s1_json])

      {:ok, %{"version" => 1}, socket} = join_client(server, topic)

      # Simulate stale broadcasts arriving in channel mailbox from join-window race
      send(
        socket.channel_pid,
        {:authority_update, %{version: 1, steps: [s1_json], client_ids: ["c1"]}}
      )

      send(socket.channel_pid, {:new_steps, %{version: 1, steps: [s1_json], client_ids: ["c1"]}})
      refute_push "steps", _

      # Newer version > last_version IS pushed
      send(
        socket.channel_pid,
        {:authority_update, %{version: 2, steps: [s2_json], client_ids: ["c2"]}}
      )

      assert_push "steps", %{"version" => 2, "steps" => [^s2_json], "clientIDs" => ["c2"]}
    end

    test "fetches missing steps via DocServer.steps_since/2 when a PubSub version gap is detected" do
      %{server: server, topic: topic} = setup_isolated_collab()
      schema = DocServer.build_schema()
      doc0 = DocServer.initial_doc(schema)

      # Client 1 joins subscribed to live PubSub topic
      {:ok, %{"version" => 0}, _live_socket} = join_client(server, topic)

      # Client 2 joins at version 0 on a separate topic so we can simulate dropped broadcasts
      id = System.unique_integer([:positive])
      {:ok, gap_socket} = connect(UserSocket, %{})

      gap_socket =
        Phoenix.Socket.assign(gap_socket,
          doc_server: server,
          topic: "unused:topic:#{id}"
        )

      {:ok, %{"version" => 0}, gap_socket} =
        subscribe_and_join(gap_socket, DocChannel, "doc:main")

      # Advance `server` by 3 steps (live_socket gets them; gap_socket misses v1 & v2)
      {_s1, s1_json, doc1} = insert_text_step(schema, doc0, 27, "A")
      {_s2, s2_json, doc2} = insert_text_step(schema, doc1, 28, "B")
      {_s3, s3_json, _doc3} = insert_text_step(schema, doc2, 29, "C")

      assert {:ok, 1} = DocServer.receive_steps(server, "c1", 0, [s1_json])
      assert {:ok, 2} = DocServer.receive_steps(server, "c2", 1, [s2_json])
      assert {:ok, 3} = DocServer.receive_steps(server, "c3", 2, [s3_json])

      # Drain live_socket pushes so test mailbox is clean
      assert_push "steps", %{"version" => 1}
      assert_push "steps", %{"version" => 2}
      assert_push "steps", %{"version" => 3}

      # Deliver ONLY version 3 broadcast to `gap_socket` (which is still at version 0!)
      send(
        gap_socket.channel_pid,
        {:authority_update, %{version: 3, steps: [s3_json], client_ids: ["c3"]}}
      )

      # Channel detects gap (3 > 0 + 1) and fetches all 3 contiguous steps via steps_since(0)
      assert_push "steps", %{
        "version" => 3,
        "steps" => [^s1_json, ^s2_json, ^s3_json],
        "clientIDs" => ["c1", "c2", "c3"]
      }

      # Subsequent duplicate broadcast for version 3 is ignored
      send(
        gap_socket.channel_pid,
        {:authority_update, %{version: 3, steps: [s3_json], client_ids: ["c3"]}}
      )

      refute_push "steps", _
    end

    test "handles partial overlap and trimmed history gap cleanly" do
      id = System.unique_integer([:positive])
      %{server: server} = setup_isolated_collab(max_history: 1)
      schema = DocServer.build_schema()
      doc0 = DocServer.initial_doc(schema)
      {_s1, s1_json, doc1} = insert_text_step(schema, doc0, 27, "1")
      {_s2, s2_json, _doc2} = insert_text_step(schema, doc1, 28, "2")

      # Join on an unsubscribed topic so broadcasts are controlled manually
      {:ok, socket} = connect(UserSocket, %{})

      socket =
        Phoenix.Socket.assign(socket,
          doc_server: server,
          topic: "manual:topic:#{id}"
        )

      {:ok, %{"version" => 0}, socket} = subscribe_and_join(socket, DocChannel, "doc:main")

      # Advance to version 1 normally
      send(
        socket.channel_pid,
        {:authority_update, %{version: 1, steps: [s1_json], client_ids: ["c1"]}}
      )

      assert_push "steps", %{"version" => 1, "steps" => [^s1_json], "clientIDs" => ["c1"]}

      # Partial overlap: broadcast contains [s1, s2] ending at version 2 while last_version is 1
      send(
        socket.channel_pid,
        {:authority_update, %{version: 2, steps: [s1_json, s2_json], client_ids: ["c1", "c2"]}}
      )

      assert_push "steps", %{"version" => 2, "steps" => [^s2_json], "clientIDs" => ["c2"]}

      # Trimmed history gap: advance server to version 4 (max_history: 1 trims version 2)
      assert {:ok, 1} = DocServer.receive_steps(server, "c1", 0, [s1_json])
      assert {:ok, 2} = DocServer.receive_steps(server, "c2", 1, [s2_json])
      {cur_doc_json, 2} = DocServer.get_doc(server)
      cur_doc = Node.from_json(schema, cur_doc_json)
      {_s3, s3_json, doc3} = insert_text_step(schema, cur_doc, 29, "3")
      {_s4, s4_json, _doc4} = insert_text_step(schema, doc3, 30, "4")
      assert {:ok, 3} = DocServer.receive_steps(server, "c3", 2, [s3_json])
      assert {:ok, 4} = DocServer.receive_steps(server, "c4", 3, [s4_json])

      # Deliver only v4 broadcast to channel still at v2 -> steps_since(2) is :history_unavailable -> doc_reset
      send(
        socket.channel_pid,
        {:authority_update, %{version: 4, steps: [s4_json], client_ids: ["c4"]}}
      )

      {expected_doc, 4} = DocServer.get_doc(server)
      assert_push "doc_reset", %{"doc" => ^expected_doc, "version" => 4}
    end

    test "ignores unexpected stray info messages without crashing the channel" do
      %{server: server, topic: topic} = setup_isolated_collab()
      {:ok, %{"version" => 0}, socket} = join_client(server, topic)

      send(socket.channel_pid, :unexpected_stray_message)
      send(socket.channel_pid, {:other_event, %{foo: :bar}})
      refute_push "steps", _

      assert Process.alive?(socket.channel_pid)

      ref = push(socket, "steps", %{"bad" => "payload"})
      assert_reply ref, :error, %{"reason" => "invalid_payload"}
    end
  end

  describe "idempotencyKey, steps_since catch-up, and history_unavailable recovery" do
    test "forwards idempotencyKey and idempotency_key on steps pushes for safe retries" do
      %{server: server, topic: topic} = setup_isolated_collab()
      schema = DocServer.build_schema()
      doc0 = DocServer.initial_doc(schema)

      {:ok, _, socket_a} = join_client(server, topic)
      {:ok, _, socket_b} = join_client(server, topic)

      {_s1, s1_json, doc1} = insert_text_step(schema, doc0, 27, " A")
      {_s2, s2_json, _doc2} = insert_text_step(schema, doc1, 29, " B")

      ref1 =
        push(socket_a, "steps", %{
          "version" => 0,
          "steps" => [s1_json],
          "clientID" => "client-a",
          "idempotencyKey" => "batch-key-1"
        })

      assert_reply ref1, :ok, %{"version" => 1}
      assert_push "steps", %{"version" => 1, "steps" => [^s1_json], "clientIDs" => ["client-a"]}
      assert_push "steps", %{"version" => 1, "steps" => [^s1_json], "clientIDs" => ["client-a"]}

      # Client B advances version to 2 using snake_case idempotency_key
      ref2 =
        push(socket_b, "steps", %{
          "version" => 1,
          "steps" => [s2_json],
          "clientID" => "client-b",
          "idempotency_key" => "batch-key-2"
        })

      assert_reply ref2, :ok, %{"version" => 2}
      assert_push "steps", %{"version" => 2, "steps" => [^s2_json], "clientIDs" => ["client-b"]}
      assert_push "steps", %{"version" => 2, "steps" => [^s2_json], "clientIDs" => ["client-b"]}

      # Client A retries the same batch after a simulated push timeout
      ref1_retry =
        push(socket_a, "steps", %{
          "version" => 0,
          "steps" => [s1_json],
          "clientID" => "client-a",
          "idempotencyKey" => "batch-key-1"
        })

      assert_reply ref1_retry, :ok, %{"version" => 1}
      refute_push "steps", _
      assert DocServer.get_version(server) == 2

      # Conflicting reuse of an existing key returns idempotency_conflict
      ref_conflict =
        push(socket_b, "steps", %{
          "version" => 0,
          "steps" => [s1_json],
          "clientID" => "client-b",
          "idempotencyKey" => "batch-key-1"
        })

      assert_reply ref_conflict, :error, %{"reason" => "idempotency_conflict"}
    end

    test "handles steps_since catch-up for reconnecting clients and history_unavailable fallback" do
      %{server: server, topic: topic} = setup_isolated_collab(max_history: 2)
      schema = DocServer.build_schema()
      doc0 = DocServer.initial_doc(schema)

      {_s1, s1_json, doc1} = insert_text_step(schema, doc0, 27, "1")
      {_s2, s2_json, doc2} = insert_text_step(schema, doc1, 28, "2")
      {_s3, s3_json, _doc3} = insert_text_step(schema, doc2, 29, "3")

      assert {:ok, 1} = DocServer.receive_steps(server, "c1", 0, [s1_json])
      assert {:ok, 2} = DocServer.receive_steps(server, "c2", 1, [s2_json])

      {:ok, %{"version" => 2}, socket} = join_client(server, topic)

      # Reconnecting client at version 0 catches up via steps_since
      ref_catchup = push(socket, "steps_since", %{"version" => 0})

      assert_reply ref_catchup, :ok, %{
        "version" => 2,
        "steps" => [^s1_json, ^s2_json],
        "clientIDs" => ["c1", "c2"]
      }

      # Already at HEAD returns empty list
      ref_head = push(socket, "steps_since", %{"version" => 2})
      assert_reply ref_head, :ok, %{"version" => 2, "steps" => [], "clientIDs" => []}

      # Invalid payloads / out-of-range versions return clean errors
      ref_future = push(socket, "steps_since", %{"version" => 99})
      assert_reply ref_future, :error, %{"reason" => "invalid_version"}

      ref_malformed = push(socket, "steps_since", %{})
      assert_reply ref_malformed, :error, %{"reason" => "invalid_payload"}

      # Advance one more step so version 0 is trimmed (max_history: 2 keeps versions 1..3)
      assert {:ok, 3} = DocServer.receive_steps(server, "c3", 2, [s3_json])
      assert_push "steps", %{"version" => 3}

      ref_trimmed = push(socket, "steps_since", %{"version" => 0})
      {expected_doc, 3} = DocServer.get_doc(server)

      assert_reply ref_trimmed, :error, %{
        "reason" => "history_unavailable",
        "doc" => ^expected_doc,
        "version" => 3
      }
    end

    test "history_unavailable reply on steps push includes snapshot and advances socket last_version" do
      id = System.unique_integer([:positive])
      %{server: server} = setup_isolated_collab(max_history: 1)
      schema = DocServer.build_schema()
      doc0 = DocServer.initial_doc(schema)

      {_s1, s1_json, doc1} = insert_text_step(schema, doc0, 27, "1")
      {_s2, s2_json, doc2} = insert_text_step(schema, doc1, 28, "2")
      {_s3, s3_json, _doc3} = insert_text_step(schema, doc2, 29, "3")

      # Join on an unsubscribed topic so we can verify last_version tracking directly
      {:ok, socket} = connect(UserSocket, %{})

      socket =
        Phoenix.Socket.assign(socket,
          doc_server: server,
          topic: "manual:history:#{id}"
        )

      {:ok, %{"version" => 0}, socket} = subscribe_and_join(socket, DocChannel, "doc:main")

      # Advance server to version 2 so version 0 is trimmed
      assert {:ok, 1} = DocServer.receive_steps(server, "c1", 0, [s1_json])
      assert {:ok, 2} = DocServer.receive_steps(server, "c2", 1, [s2_json])

      ref =
        push(socket, "steps", %{
          "version" => 0,
          "steps" => [s1_json],
          "clientID" => "idle-tab"
        })

      {expected_doc, 2} = DocServer.get_doc(server)

      assert_reply ref, :error, %{
        "reason" => "history_unavailable",
        "doc" => ^expected_doc,
        "version" => 2
      }

      # Because last_version advanced to 2, a stale v2 broadcast is ignored while v3 is pushed
      send(
        socket.channel_pid,
        {:authority_update, %{version: 2, steps: [s2_json], client_ids: ["c2"]}}
      )

      refute_push "steps", _

      send(
        socket.channel_pid,
        {:authority_update, %{version: 3, steps: [s3_json], client_ids: ["c3"]}}
      )

      assert_push "steps", %{"version" => 3, "steps" => [^s3_json], "clientIDs" => ["c3"]}
    end
  end
end
