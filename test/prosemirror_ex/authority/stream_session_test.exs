defmodule ProsemirrorEx.Authority.StreamSessionTest do
  use ExUnit.Case, async: true

  import ProsemirrorEx.TestHelpers

  alias ProsemirrorEx.Authority.{Server, StreamSession}
  alias ProsemirrorEx.Changeset.StreamCursor
  alias ProsemirrorEx.Model.{Node, ResolvedPos, Schema}
  alias ProsemirrorEx.Transform
  alias ProsemirrorEx.Transform.Step

  defp doc_with(schema, paragraphs) do
    children =
      Enum.map(paragraphs, fn
        "" -> Schema.node(schema, "paragraph", nil, [])
        text -> Schema.node(schema, "paragraph", nil, [Schema.text(schema, text)])
      end)

    Schema.node(schema, "doc", nil, children)
  end

  defp start_server(opts) do
    start_supervised!({Server, opts})
  end

  defp insert_via_receive_steps(server, schema, client_id, pos, text) do
    {cur_doc, cur_v} = Server.get_doc_node(server)
    tr = Transform.new(cur_doc) |> Transform.insert(pos, Schema.text(schema, text))
    steps_json = Enum.map(Transform.steps(tr), &Step.to_json/1)
    assert {:ok, next_v} = Server.receive_steps(server, client_id, cur_v, steps_json)
    next_v
  end

  defp child_types(doc_node) do
    Enum.map(0..(Node.child_count(doc_node) - 1), fn i ->
      Node.child(doc_node, i).type.name
    end)
  end

  describe "start/4, validation, Inspect, and lifecycle guards" do
    test "initializes cleanly, supports compact Inspect, and returns errors on bad positions" do
      schema = test_schema()
      doc0 = doc_with(schema, ["Hi 🚀!", "Second"])
      server = start_server(schema: schema, doc: doc0)

      # Valid start at pos 4 (right before 🚀)
      assert {:ok, %StreamSession{} = session} = StreamSession.start(server, "ai-1", 4)
      assert session.server == server
      assert session.client_id == "ai-1"
      assert session.version == 0
      assert session.status == :active
      assert session.buffer == []
      assert StreamSession.accumulated_text(session) == ""
      assert StreamCursor.range(session.cursor) == {4, 4}

      # Compact Inspect hides raw buffered text and reports summary fields
      {:ok, session} = StreamSession.push(session, "TOP_SECRET_TEXT")
      inspected = inspect(session)
      assert inspected =~ "#ProsemirrorEx.Authority.StreamSession<"
      assert inspected =~ ~s(client_id: "ai-1")
      assert inspected =~ "status: :active"
      assert inspected =~ "version: 1"
      assert inspected =~ "bytes: 15"
      refute inspected =~ "TOP_SECRET_TEXT"

      # Out-of-range, non-inline, mid-surrogate, and non-integer positions return errors without raising
      assert {:error, {:invalid_position, msg}} = StreamSession.start(server, "ai-2", -1)
      assert msg =~ "out of range"

      {cur_doc, _} = Server.get_doc_node(server)

      assert {:error, {:invalid_position, msg}} =
               StreamSession.start(server, "ai-2", cur_doc.content.size + 1)

      assert msg =~ "out of range"

      assert {:error, {:invalid_position, msg}} = StreamSession.start(server, "ai-2", 0)
      assert msg =~ "inline-content"

      # 🚀 was at 4..6 originally, shifted by 15 bytes of ASCII to 19..21 -> pos 20 splits surrogate pair
      assert {:error, {:invalid_position, msg}} = StreamSession.start(server, "ai-2", 20)
      assert msg =~ "surrogate"

      assert {:error, :invalid_position} = StreamSession.start(server, "ai-2", "not_an_int")
    end

    test "validates keyword options strictly on start/4, finish/2, and stream/5" do
      schema = test_schema()
      doc0 = doc_with(schema, ["hello"])
      server = start_server(schema: schema, doc: doc0)

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        StreamSession.start(server, "ai", 1, bogus: true)
      end

      assert_raise ArgumentError, ~r/timeout/, fn ->
        StreamSession.start(server, "ai", 1, timeout: -5)
      end

      assert_raise ArgumentError, ~r/assoc/, fn ->
        StreamSession.start(server, "ai", 1, assoc: :right)
      end

      {:ok, session} = StreamSession.start(server, "ai", 1)

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        StreamSession.finish(session, extra: 1)
      end

      assert_raise ArgumentError, ~r/format/, fn ->
        StreamSession.finish(session, format: :html)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        StreamSession.stream(server, "ai", 1, [], bogus: true)
      end

      assert_raise ArgumentError, ~r/on_error/, fn ->
        StreamSession.stream(server, "ai", 1, [], on_error: :retry)
      end

      assert_raise ArgumentError, ~r/on_chunk/, fn ->
        StreamSession.stream(server, "ai", 1, [], on_chunk: :not_a_fun)
      end
    end

    test "inherits or overrides marks, validates UTF-8, handles empty chunks, and guards terminal states" do
      schema = test_schema()
      strong = Schema.mark(schema, "strong")
      em = Schema.mark(schema, "em")

      doc0 =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "hello ", []),
            Schema.text(schema, "bold", [strong])
          ])
        ])

      server = start_server(schema: schema, doc: doc0)

      # Inherits strong mark at pos 9
      {:ok, s_inherit} = StreamSession.start(server, "ai-inherit", 9)
      assert s_inherit.cursor.marks == [strong]

      # Rejects invalid UTF-8 and non-binary chunks without bumping version
      assert {:error, :invalid_utf8} = StreamSession.push(s_inherit, <<0xFF, 0xFE>>)
      assert {:error, :invalid_utf8} = StreamSession.push(s_inherit, 123)
      assert Server.get_version(server) == 0

      # Empty chunk is a no-op with zero version bump
      assert {:ok, s_empty} = StreamSession.push(s_inherit, "")
      assert s_empty.version == 0
      assert StreamSession.accumulated_text(s_empty) == ""

      {:ok, s_pushed} = StreamSession.push(s_empty, "ly")
      {doc1, 1} = Server.get_doc_node(server)
      assert Node.text_content(doc1) == "hello bolyld"
      assert Node.range_has_mark(doc1, 7, 13, strong.type)

      # Explicit marks override
      {:ok, s_override} = StreamSession.start(server, "ai-override", 1, marks: [em])
      {:ok, s_override} = StreamSession.push(s_override, "X")
      {doc2, 2} = Server.get_doc_node(server)
      assert Node.range_has_mark(doc2, 1, 2, em.type)
      refute Node.range_has_mark(doc2, 1, 2, strong.type)

      # Finalized session rejects push, finish, cancel
      {:ok, s_fin} = StreamSession.finish(s_override)
      assert s_fin.status == :finalized
      assert {:error, :cursor_finalized} = StreamSession.push(s_fin, "more")
      assert {:error, :cursor_finalized} = StreamSession.finish(s_fin)
      assert {:error, :cursor_finalized} = StreamSession.cancel(s_fin)
      assert {:error, :cursor_finalized} = StreamSession.push(s_fin, 123)

      # Cancelled session rejects push, finish, cancel
      {:ok, s_can} = StreamSession.cancel(s_pushed)
      assert s_can.status == :cancelled
      assert {:error, :cursor_cancelled} = StreamSession.push(s_can, "more")
      assert {:error, :cursor_cancelled} = StreamSession.finish(s_can)
      assert {:error, :cursor_cancelled} = StreamSession.cancel(s_can)
    end

    test "returns {:error, :history_unavailable} when max_history trims past session version" do
      schema = test_schema()
      doc0 = doc_with(schema, ["Hello  world"])
      server = start_server(schema: schema, doc: doc0, max_history: 2)

      {:ok, session} = StreamSession.start(server, "ai-trimmed", 7)

      # 3 concurrent human edits push first_version to 1 (> session.version 0)
      insert_via_receive_steps(server, schema, "h", 1, "1")
      insert_via_receive_steps(server, schema, "h", 1, "2")
      insert_via_receive_steps(server, schema, "h", 1, "3")

      assert {:error, :history_unavailable} = StreamSession.push(session, "chunk")
      assert {:error, :history_unavailable} = StreamSession.cancel(session)
    end
  end

  describe "interleaved concurrent edits & deletion handling" do
    test "token-by-token streaming with human edits BEFORE and AFTER cursor between every chunk converges exactly" do
      schema = test_schema()
      # Child 0: p("Before: ") 0..10 (text 1..9)
      # Child 1: p("AI:  end") 10..20 (text 11..19; pos 15 is between "AI: " and " end")
      # Child 2: p("After: ") 20..29 (text 21..28)
      doc0 = doc_with(schema, ["Before: ", "AI:  end", "After: "])
      server = start_server(schema: schema, doc: doc0)

      {:ok, session0} = StreamSession.start(server, "ai-bot", 15)
      chunks = ["The", " ", "quick", " 🚀", " fox"]

      final_session =
        chunks
        |> Enum.with_index(1)
        |> Enum.reduce(session0, fn {chunk, idx}, acc_session ->
          # Human edit BEFORE cursor (start of paragraph 0)
          insert_via_receive_steps(server, schema, "human-before", 1, "B#{idx}")

          # Human edit AFTER cursor (end of paragraph 2)
          {cur_doc, _} = Server.get_doc_node(server)

          insert_via_receive_steps(
            server,
            schema,
            "human-after",
            cur_doc.content.size - 1,
            "A#{idx}"
          )

          # AI pushes next token atomically
          {:ok, next_session} = StreamSession.push(acc_session, chunk)
          next_session
        end)

      assert {:ok, finalized} = StreamSession.finish(final_session)
      assert finalized.status == :finalized
      assert StreamSession.accumulated_text(finalized) == "The quick 🚀 fox"

      {final_doc, final_version} = Server.get_doc_node(server)
      assert final_version == length(chunks) * 3
      assert Node.check(final_doc) == :ok
      assert Node.text_content(Node.child(final_doc, 0)) == "B5B4B3B2B1Before: "
      assert Node.text_content(Node.child(final_doc, 1)) == "AI: The quick 🚀 fox end"
      assert Node.text_content(Node.child(final_doc, 2)) == "After: A1A2A3A4A5"
    end

    test "human deleting the streaming paragraph mid-stream returns {:error, :cursor_deleted}" do
      schema = test_schema()
      # Child 0: p("Keep") 0..6, Child 1: p("Target paragraph") 6..24
      doc0 = doc_with(schema, ["Keep", "Target paragraph"])
      server = start_server(schema: schema, doc: doc0)

      {:ok, s0} = StreamSession.start(server, "ai-bot", 13)
      assert {:ok, s1} = StreamSession.push(s0, " ONE")
      assert s1.version == 1

      # Human deletes the entire second paragraph
      {cur_doc, 1} = Server.get_doc_node(server)
      del_tr = Transform.new(cur_doc) |> Transform.delete(6, cur_doc.content.size)
      del_steps = Enum.map(Transform.steps(del_tr), &Step.to_json/1)
      assert {:ok, 2} = Server.receive_steps(server, "human", 1, del_steps)

      assert {:error, :cursor_deleted} = StreamSession.push(s1, " TWO")
      assert {:error, :cursor_deleted} = StreamSession.finish(s1, format: :markdown)
      assert {:error, :cursor_deleted} = StreamSession.cancel(s1)

      {final_doc, 2} = Server.get_doc_node(server)
      assert Node.check(final_doc) == :ok
      assert Node.text_content(final_doc) == "Keep"
    end
  end

  describe "Markdown finalization and atomic cancellation" do
    test "finish(format: :markdown) promotes Markdown into rich blocks while preserving human edits" do
      schema = test_schema()
      # Child 0: p("Above") 0..7 (text 1..6)
      # Child 1: p("") 7..9 (inside empty paragraph: pos 8)
      # Child 2: p("Below") 9..16 (text 10..15)
      doc0 = doc_with(schema, ["Above", "", "Below"])
      server = start_server(schema: schema, doc: doc0)

      {:ok, s} = StreamSession.start(server, "ai-md", 8)
      {:ok, s} = StreamSession.push(s, "# Summary\n\n")
      {:ok, s} = StreamSession.push(s, "Hello **bold** ")

      # Concurrent human edit ABOVE streamed paragraph
      insert_via_receive_steps(server, schema, "human-top", 6, " (edited)")

      {:ok, s} = StreamSession.push(s, "world\n\n")
      {:ok, s} = StreamSession.push(s, "- first\n")
      {:ok, s} = StreamSession.push(s, "- second\n\n")
      {:ok, s} = StreamSession.push(s, "Closing note.")

      # Concurrent human edit BELOW streamed paragraph right before finish
      {cur_doc, _} = Server.get_doc_node(server)
      insert_via_receive_steps(server, schema, "human-bot", cur_doc.content.size - 1, " (edited)")

      assert {:ok, finalized} = StreamSession.finish(s, format: :markdown)
      assert finalized.status == :finalized
      assert finalized.cursor.status == :finalized

      assert StreamSession.accumulated_text(finalized) ==
               "# Summary\n\nHello **bold** world\n\n- first\n- second\n\nClosing note."

      {final_doc, _v} = Server.get_doc_node(server)
      assert Node.check(final_doc) == :ok

      assert child_types(final_doc) == [
               "paragraph",
               "heading",
               "paragraph",
               "bullet_list",
               "paragraph",
               "paragraph"
             ]

      assert Node.text_content(Node.child(final_doc, 0)) == "Above (edited)"
      assert Node.child(final_doc, 1).attrs == %{"level" => 1}
      assert Node.text_content(Node.child(final_doc, 1)) == "Summary"
      assert Node.text_content(Node.child(final_doc, 2)) == "Hello bold world"

      # Verify **bold** became a real strong mark
      bold_p = Node.child(final_doc, 2)
      bold_text_node = Node.child(bold_p, 1)
      assert bold_text_node.text == "bold"
      assert Enum.any?(bold_text_node.marks, &(&1.type.name == "strong"))

      # Verify bullet list items
      list_node = Node.child(final_doc, 3)
      assert Node.child_count(list_node) == 2
      assert Node.text_content(Node.child(list_node, 0)) == "first"
      assert Node.text_content(Node.child(list_node, 1)) == "second"

      assert Node.text_content(Node.child(final_doc, 4)) == "Closing note."
      assert Node.text_content(Node.child(final_doc, 5)) == "Below (edited)"
    end

    test "finish(format: :markdown) with empty buffer finalizes locally without mutating server" do
      schema = test_schema()
      doc0 = doc_with(schema, ["Unchanged"])
      server = start_server(schema: schema, doc: doc0)
      assert :ok = Server.subscribe(server)

      {:ok, s0} = StreamSession.start(server, "ai-empty", 10)
      assert {:ok, fin} = StreamSession.finish(s0, format: :markdown)
      assert fin.status == :finalized
      assert fin.version == 0
      assert Server.get_version(server) == 0
      refute_receive {:authority_update, _}, 50
    end

    test "cancel/1 removes streamed content in 1 invertible step even after concurrent human splits and wraps" do
      schema = test_schema()
      doc0 = doc_with(schema, ["Prefix: "])
      server = start_server(schema: schema, doc: doc0)

      {:ok, s} = StreamSession.start(server, "ai-cancel", 9)
      {:ok, s} = StreamSession.push(s, "part one ")
      {:ok, s} = StreamSession.push(s, "part two")

      # Human edits before streamed range AND splits + wraps the second half in a blockquote
      insert_via_receive_steps(server, schema, "human", 1, ">> ")

      {:ok, v_before_cancel} =
        Server.transform(server, "human", fn cur_doc ->
          # cur_doc is p(">> Prefix: part one part two"); split between "part one " and "part two" (pos 21)
          tr_split = Transform.new(cur_doc) |> Transform.split(21, 1)
          second_p_range = ResolvedPos.block_range(Node.resolve(tr_split.doc, 23))
          bq_type = Schema.node_type(schema, "blockquote")
          Transform.wrap(tr_split, second_p_range, [%{type: bq_type, attrs: nil}])
        end)

      {doc_before_cancel, ^v_before_cancel} = Server.get_doc_node(server)

      # Cancel removes all streamed content atomically in a single invertible step
      assert {:ok, cancelled} = StreamSession.cancel(s)
      assert cancelled.status == :cancelled
      assert cancelled.version == v_before_cancel + 1

      {doc_after_cancel, v_after_cancel} = Server.get_doc_node(server)
      assert v_after_cancel == v_before_cancel + 1
      assert Node.check(doc_after_cancel) == :ok
      assert Node.text_content(doc_after_cancel) == ">> Prefix: "

      # Confirm the single cancel step is cleanly invertible
      assert {:ok, [cancel_step_json], ["ai-cancel"]} =
               Server.steps_since(server, v_before_cancel)

      cancel_step = Step.from_json(schema, cancel_step_json)
      inv_step = Step.invert(cancel_step, doc_before_cancel)
      restored = Step.apply(inv_step, doc_after_cancel).doc
      assert Node.eq(restored, doc_before_cancel)

      # Cancelling a session with 0 streamed tokens does not bump version
      {:ok, s_noop} = StreamSession.start(server, "ai-noop", 1)
      assert {:ok, c_noop} = StreamSession.cancel(s_noop)
      assert c_noop.status == :cancelled
      assert Server.get_version(server) == v_after_cancel
    end
  end

  describe "stream/5 end-to-end driver" do
    test "drives a lazy Elixir Stream with format: :markdown and on_chunk callback" do
      schema = test_schema()
      doc0 = doc_with(schema, ["Intro", ""])
      server = start_server(schema: schema, doc: doc0)

      parent = self()
      raw_chunks = ["# Title\n\n", "Body **text**\n\n", "- one\n", "- two"]

      lazy_stream =
        Stream.map(raw_chunks, fn chunk ->
          send(parent, {:pulled, chunk})
          chunk
        end)

      # Intro is 0..7, empty p is 7..9 -> pos 8
      assert {:ok, %StreamSession{} = session} =
               StreamSession.stream(server, "ai-stream", 8, lazy_stream,
                 format: :markdown,
                 on_chunk: fn sess, chunk ->
                   send(parent, {:chunk_committed, sess.version, chunk})
                 end
               )

      assert session.status == :finalized
      assert StreamSession.accumulated_text(session) == Enum.join(raw_chunks)

      for {chunk, idx} <- Enum.with_index(raw_chunks, 1) do
        assert_received {:pulled, ^chunk}
        assert_received {:chunk_committed, ^idx, ^chunk}
      end

      {final_doc, _v} = Server.get_doc_node(server)
      assert Node.check(final_doc) == :ok
      assert child_types(final_doc) == ["paragraph", "heading", "paragraph", "bullet_list"]
      assert Node.text_content(Node.child(final_doc, 0)) == "Intro"
      assert Node.text_content(Node.child(final_doc, 1)) == "Title"
      assert Node.text_content(Node.child(final_doc, 2)) == "Body text"
    end

    test "supports on_error: :cancel and on_error: :keep on push and finish failures" do
      schema = test_schema()
      doc0 = doc_with(schema, ["Base: "])
      parent = self()

      # 1. Push failure with on_error: :cancel rolls back partial output and halts lazy stream
      srv_cancel = start_server(schema: schema, doc: doc0, id: :stream_cancel)

      failing_stream =
        Stream.map(["draft ", "partial ", <<0xFF, 0xFE>>, "NEVER_PULLED"], fn chunk ->
          send(parent, {:pulled_cancel, chunk})
          chunk
        end)

      assert {:error, :invalid_utf8} =
               StreamSession.stream(srv_cancel, "ai", 7, failing_stream, on_error: :cancel)

      assert_received {:pulled_cancel, "draft "}
      assert_received {:pulled_cancel, "partial "}
      assert_received {:pulled_cancel, <<0xFF, 0xFE>>}
      refute_received {:pulled_cancel, "NEVER_PULLED"}

      {doc_cancelled, _} = Server.get_doc_node(srv_cancel)
      assert Node.text_content(doc_cancelled) == "Base: "

      # 2. Push failure with default on_error: :keep preserves partial output
      srv_keep = start_server(schema: schema, doc: doc0, id: :stream_keep)

      assert {:error, :invalid_utf8} =
               StreamSession.stream(srv_keep, "ai", 7, ["kept ", <<0xFF>>])

      {doc_kept, _} = Server.get_doc_node(srv_keep)
      assert Node.text_content(doc_kept) == "Base: kept "

      # 3. Finish failure (invalid markdown_opts inside Markdown.parse) with on_error: :cancel rolls back
      srv_fin_err = start_server(schema: schema, doc: doc0, id: :stream_fin_err)

      assert {:error, {:transform_failed, _}} =
               StreamSession.stream(srv_fin_err, "ai", 7, ["temp ", "md"],
                 format: :markdown,
                 markdown_opts: [unknown_md_opt: true],
                 on_error: :cancel
               )

      {doc_fin_rolled_back, _} = Server.get_doc_node(srv_fin_err)
      assert Node.text_content(doc_fin_rolled_back) == "Base: "

      # 4. Invalid start position returns error without enumerating stream
      assert {:error, {:invalid_position, _}} =
               StreamSession.stream(
                 srv_cancel,
                 "ai",
                 999,
                 Stream.map(["x"], fn _ -> flunk("stream must not be pulled") end)
               )
    end
  end

  describe "real multi-process concurrency" do
    test "Task.async human typers racing StreamSession.stream/5 converge with zero lost edits and valid schema" do
      schema = test_schema()
      # Child 0: p("Human top: ") 0..13 (text 1..12)
      # Child 1: p("AI section:  [tail]") 13..34 (pos 26 is between "AI section: " and " [tail]")
      # Child 2: p("Human bottom: ") 34..50 (text 35..49)
      doc0 = doc_with(schema, ["Human top: ", "AI section:  [tail]", "Human bottom: "])
      server = start_server(schema: schema, doc: doc0, catch_up_on_mismatch: true)

      top_chars = Enum.map(1..25, fn i -> <<?a + rem(i - 1, 26)>> end)
      bottom_chars = Enum.map(1..25, fn i -> Integer.to_string(rem(i, 10)) end)

      ai_chunks =
        for i <- 1..25 do
          if rem(i, 5) == 0, do: "🚀#{i} ", else: "tok#{i} "
        end

      parent = self()
      start_signal = make_ref()

      ai_stream =
        ai_chunks
        |> Stream.with_index()
        |> Stream.map(fn {chunk, idx} ->
          if idx == 0, do: send(parent, start_signal)
          chunk
        end)

      ai_task =
        Task.async(fn ->
          StreamSession.stream(server, "ai-concurrent", 26, ai_stream)
        end)

      # Wait until StreamSession.start/4 anchors cursor at pos 26, then race every chunk concurrently
      assert_receive ^start_signal, 2_000

      human_top =
        Task.async(fn ->
          run_human_typer(server, schema, "human-top", :first, doc0, 0, top_chars)
        end)

      human_bottom =
        Task.async(fn ->
          run_human_typer(server, schema, "human-bottom", :last, doc0, 0, bottom_chars)
        end)

      {_top_v, _top_doc} = Task.await(human_top, 10_000)
      {_bot_v, _bot_doc} = Task.await(human_bottom, 10_000)
      assert {:ok, %StreamSession{status: :finalized} = ai_session} = Task.await(ai_task, 10_000)

      {final_doc, final_version} = Server.get_doc_node(server)
      assert final_version == length(top_chars) + length(bottom_chars) + length(ai_chunks)
      assert Node.check(final_doc) == :ok
      assert StreamSession.accumulated_text(ai_session) == Enum.join(ai_chunks)

      assert Node.text_content(Node.child(final_doc, 0)) ==
               "Human top: " <> Enum.join(top_chars)

      assert Node.text_content(Node.child(final_doc, 1)) ==
               "AI section: " <> Enum.join(ai_chunks) <> " [tail]"

      assert Node.text_content(Node.child(final_doc, 2)) ==
               "Human bottom: " <> Enum.join(bottom_chars)
    end

    test "Task.async human typers racing StreamSession.stream/5 with format: :markdown preserve all edits" do
      schema = test_schema()
      # Child 0: p("Top: ") 0..7, Child 1: p("") 7..9 (pos 8), Child 2: p("Bottom: ") 9..19
      doc0 = doc_with(schema, ["Top: ", "", "Bottom: "])
      server = start_server(schema: schema, doc: doc0, catch_up_on_mismatch: true)

      top_chars = Enum.map(1..15, &"T#{&1}")
      bottom_chars = Enum.map(1..15, &"B#{&1}")

      md_chunks = [
        "# Heading\n\n",
        "Streamed **rich** ",
        "paragraph.\n\n",
        "- alpha\n",
        "- beta"
      ]

      parent = self()
      start_signal = make_ref()

      md_stream =
        md_chunks
        |> Stream.with_index()
        |> Stream.map(fn {chunk, idx} ->
          if idx == 0, do: send(parent, start_signal)
          chunk
        end)

      ai_task =
        Task.async(fn ->
          StreamSession.stream(server, "ai-md-race", 8, md_stream, format: :markdown)
        end)

      # Wait until StreamSession.start/4 anchors cursor at pos 8, then race all chunks + markdown finish
      assert_receive ^start_signal, 2_000

      human_top =
        Task.async(fn ->
          run_human_typer(server, schema, "human-top", :first, doc0, 0, top_chars)
        end)

      human_bottom =
        Task.async(fn ->
          run_human_typer(server, schema, "human-bottom", :last, doc0, 0, bottom_chars)
        end)

      Task.await(human_top, 10_000)
      Task.await(human_bottom, 10_000)
      assert {:ok, %StreamSession{status: :finalized}} = Task.await(ai_task, 10_000)

      {final_doc, _v} = Server.get_doc_node(server)
      assert Node.check(final_doc) == :ok

      assert child_types(final_doc) == [
               "paragraph",
               "heading",
               "paragraph",
               "bullet_list",
               "paragraph"
             ]

      assert Node.text_content(Node.child(final_doc, 0)) == "Top: " <> Enum.join(top_chars)
      assert Node.text_content(Node.child(final_doc, 1)) == "Heading"
      assert Node.text_content(Node.child(final_doc, 2)) == "Streamed rich paragraph."
      assert Node.text_content(Node.child(final_doc, 4)) == "Bottom: " <> Enum.join(bottom_chars)
    end
  end

  defp run_human_typer(_server, _schema, _cid, _which, doc, version, []), do: {version, doc}

  defp run_human_typer(server, schema, cid, which, doc, version, [txt | rest]) do
    pos = target_paragraph_end(doc, which)
    tr = Transform.new(doc) |> Transform.insert(pos, Schema.text(schema, txt))
    steps_json = Enum.map(Transform.steps(tr), &Step.to_json/1)

    case Server.receive_steps(server, cid, version, steps_json) do
      {:ok, next_v} ->
        run_human_typer(server, schema, cid, which, tr.doc, next_v, rest)

      {:error, {:version_mismatch, %{version: server_v, steps: missed_json}}} ->
        caught_up_doc = replay_steps(schema, doc, missed_json)
        run_human_typer(server, schema, cid, which, caught_up_doc, server_v, [txt | rest])
    end
  end

  defp target_paragraph_end(doc, :first) do
    1 + Node.child(doc, 0).content.size
  end

  defp target_paragraph_end(doc, :last) do
    doc.content.size - 1
  end

  defp replay_steps(schema, doc, steps_json) do
    Enum.reduce(steps_json, doc, fn step_json, cur_doc ->
      step = Step.from_json(schema, step_json)
      Step.apply(step, cur_doc).doc
    end)
  end
end
