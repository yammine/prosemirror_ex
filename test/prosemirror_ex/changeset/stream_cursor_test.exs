defmodule ProsemirrorEx.Changeset.StreamCursorTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ProsemirrorEx.Authority
  alias ProsemirrorEx.Authority.Server
  alias ProsemirrorEx.Changeset.{Change, Span, StreamCursor}
  alias ProsemirrorEx.Markdown
  alias ProsemirrorEx.Model.{Node, ResolvedPos, Schema, Slice, Utf16}
  alias ProsemirrorEx.Schema.Basic
  alias ProsemirrorEx.Schema.List, as: SchemaList
  alias ProsemirrorEx.Transform
  alias ProsemirrorEx.Transform.{Mapping, ReplaceStep, Step, StepMap}

  defp schema do
    Schema.new(%{"nodes" => Basic.nodes(), "marks" => Basic.marks()})
  end

  defp doc_with(s, paragraphs) do
    children =
      Enum.map(paragraphs, fn
        "" -> Schema.node(s, "paragraph", nil, [])
        text -> Schema.node(s, "paragraph", nil, [Schema.text(s, text)])
      end)

    Schema.node(s, "doc", nil, children)
  end

  describe "initialization and validation" do
    test "new/2-3 validates positions and surrogate boundaries" do
      s = schema()
      doc = doc_with(s, ["Hi 🚀!"])

      c = StreamCursor.new(doc, 4)
      assert c.pos == 4
      assert c.anchor == 4
      assert c.deleted == false
      assert c.status == :active

      # Position 5 splits the 2-unit UTF-16 surrogate pair for 🚀 (at 4..6)
      assert_raise ArgumentError, ~r/surrogate/, fn ->
        StreamCursor.new(doc, 5)
      end

      assert_raise ArgumentError, ~r/out of range/, fn ->
        StreamCursor.new(doc, -1)
      end

      assert_raise ArgumentError, ~r/out of range/, fn ->
        StreamCursor.new(doc, doc.content.size + 1)
      end

      doc_two = doc_with(s, ["Keep", "Next"])

      for bad_pos <- [0, 6, doc_two.content.size] do
        assert_raise ArgumentError, ~r/inline-content/, fn ->
          StreamCursor.new(doc_two, bad_pos)
        end
      end
    end

    test "inherits marks at cursor position unless explicitly overridden" do
      s = schema()
      em = Schema.mark(s, "em")
      strong = Schema.mark(s, "strong")

      doc =
        Schema.node(s, "doc", nil, [
          Schema.node(s, "paragraph", nil, [
            Schema.text(s, "hello ", []),
            Schema.text(s, "bold", [strong])
          ])
        ])

      cursor_inside_bold = StreamCursor.new(doc, 9)
      assert cursor_inside_bold.marks == [strong]

      {:ok, tr, _next} = StreamCursor.insert(cursor_inside_bold, doc, "ly")
      assert Node.text_content(tr.doc) == "hello bolyld"
      assert Node.range_has_mark(tr.doc, 7, 13, strong.type)

      cursor_override = StreamCursor.new(doc, 9, marks: [em])
      {:ok, tr2, _next2} = StreamCursor.insert(cursor_override, doc, "X")
      assert Node.range_has_mark(tr2.doc, 9, 10, em.type)
      refute Node.range_has_mark(tr2.doc, 9, 10, strong.type)
    end
  end

  describe "insert/3, UTF-16, and error handling" do
    test "handles empty chunks, UTF-16 emoji chunks, invalid UTF-8, and Authority integration" do
      s = schema()
      doc0 = doc_with(s, ["Start  End"])
      c0 = StreamCursor.new(doc0, 7)

      # Empty chunk -> 0 steps, unchanged cursor
      {:ok, tr_empty, c1} = StreamCursor.insert(c0, doc0, "")
      assert Transform.steps(tr_empty) == []
      assert c1 == c0

      # Emoji chunk advances UTF-16 pos by 4
      {:ok, tr1, c2} = StreamCursor.insert(c1, tr_empty.doc, "🎉🚀")
      assert c2.pos == 7 + Utf16.length("🎉🚀")
      assert c2.pos == 11
      assert StreamCursor.range(c2) == {7, 11}

      {:ok, tr2, c3} = StreamCursor.insert(c2, tr1.doc, " AI")
      assert Node.text_content(tr2.doc) == "Start 🎉🚀 AI End"
      assert StreamCursor.range(c3) == {7, 14}

      # Invalid UTF-8 rejected cleanly
      assert {:error, :invalid_utf8} = StreamCursor.insert(c3, tr2.doc, <<0xFF, 0xFE>>)
      assert {:error, :invalid_utf8} = StreamCursor.insert(c3, tr2.doc, 123)

      # Steps apply to Authority cleanly
      auth0 = Authority.new(s, doc0)
      all_steps = Transform.steps(tr1) ++ Transform.steps(tr2)
      {:ok, auth1} = Authority.receive_steps(auth0, "ai-bot", 0, all_steps)
      assert Node.eq(auth1.doc, tr2.doc)
    end
  end

  describe "map/2 across concurrent edits and deletions" do
    test "maps through Transform, Mapping, and StepMap with right bias" do
      s = schema()
      doc0 = doc_with(s, ["Hello  world"])
      c0 = StreamCursor.new(doc0, 7)

      # Edit before cursor shifts it right
      tr_before = Transform.new(doc0) |> Transform.insert(1, Schema.text(s, ">> "))
      c_after_tr = StreamCursor.map(c0, tr_before)
      assert c_after_tr.pos == 10
      assert c_after_tr.deleted == false

      # Direct StepMap works too
      sm = StepMap.new([7, 0, 2])
      c_at_cursor = StreamCursor.map(c0, sm)
      assert c_at_cursor.pos == 9
      # Empty cursor (nothing streamed yet) must not swallow concurrent insert at cursor
      assert StreamCursor.range(c_at_cursor) == {9, 9}

      # Non-empty streamed range must not swallow concurrent insert right before anchor
      {:ok, ai_tr0, c_streamed} = StreamCursor.insert(c0, doc0, "AI")
      assert StreamCursor.range(c_streamed) == {7, 9}

      human_before_anchor =
        Transform.new(ai_tr0.doc) |> Transform.insert(7, Schema.text(s, "HUMAN "))

      c_mapped_streamed = StreamCursor.map(c_streamed, human_before_anchor)
      assert StreamCursor.range(c_mapped_streamed) == {13, 15}
      {:ok, cancel_tr, _} = StreamCursor.cancel(c_mapped_streamed, human_before_anchor.doc)
      assert Node.text_content(cancel_tr.doc) == "Hello HUMAN  world"

      # Edit after cursor leaves pos unchanged (end of ">> Hello  world" is pos 16)
      tr_after = Transform.new(tr_before.doc) |> Transform.insert(16, Schema.text(s, "!!"))
      c_final = StreamCursor.map(c_after_tr, tr_after.mapping)
      assert c_final.pos == 10

      {:ok, ai_tr, _} = StreamCursor.insert(c_final, tr_after.doc, "AI")
      assert Node.text_content(ai_tr.doc) == ">> Hello AI world!!"
    end

    test "marks cursor deleted when enclosing paragraph or spanning range is deleted" do
      s = schema()
      doc0 = doc_with(s, ["Keep", "Target paragraph"])
      c0 = StreamCursor.new(doc0, 10)

      # Delete entire second paragraph (6..24)
      del_tr = Transform.new(doc0) |> Transform.delete(6, doc0.content.size)
      c_del = StreamCursor.map(c0, del_tr.mapping)

      assert c_del.deleted == true
      assert c_del.status == :deleted
      assert {:error, :cursor_deleted} = StreamCursor.insert(c_del, del_tr.doc, "more")
      assert {:error, :cursor_deleted} = StreamCursor.replace(c_del, del_tr.doc, "x")
      assert {:error, :cursor_deleted} = StreamCursor.cancel(c_del, del_tr.doc)

      # Mapping an already-deleted cursor preserves deleted state
      assert StreamCursor.map(c_del, Mapping.new()) == c_del
    end
  end

  describe "lifecycle helpers: replace/3, cancel/2, finalize/1" do
    test "supports streaming, replacing streamed span, cancelling, and finalizing" do
      s = schema()
      doc0 = doc_with(s, ["Prompt: "])
      c0 = StreamCursor.new(doc0, 9)

      {:ok, tr1, c1} = StreamCursor.insert(c0, doc0, "draft ")
      {:ok, tr2, c2} = StreamCursor.insert(c1, tr1.doc, "output")
      assert StreamCursor.range(c2) == {9, 21}

      # Replace entire streamed range
      {:ok, tr_rep, c3} = StreamCursor.replace(c2, tr2.doc, "final answer")
      assert Node.text_content(tr_rep.doc) == "Prompt: final answer"
      assert StreamCursor.range(c3) == {9, 21}

      # Finalize prevents further inserts
      c_fin = StreamCursor.finalize(c3)
      assert c_fin.status == :finalized
      assert {:error, :cursor_finalized} = StreamCursor.insert(c_fin, tr_rep.doc, "!")

      # Cancel deletes streamed span cleanly
      {:ok, tr_cancel, c_can} = StreamCursor.cancel(c3, tr_rep.doc)
      assert Node.eq(tr_cancel.doc, doc0)
      assert c_can.status == :cancelled
      assert {:error, :cursor_cancelled} = StreamCursor.insert(c_can, tr_cancel.doc, "x")
    end

    test "enforces lifecycle, content, doc, and non-inline position guards across operations" do
      s = schema()
      doc0 = doc_with(s, ["Prompt: "])
      c0 = StreamCursor.new(doc0, 9)
      {:ok, tr1, c1} = StreamCursor.insert(c0, doc0, "abc")

      # Finalized cursor rejects replace and cancel
      c_fin = StreamCursor.finalize(c1)
      assert {:error, :cursor_finalized} = StreamCursor.replace(c_fin, tr1.doc, "xyz")
      assert {:error, :cursor_finalized} = StreamCursor.cancel(c_fin, tr1.doc)

      # Cancelled cursor rejects replace and cancel, and finalize/1 preserves :cancelled
      {:ok, tr_can, c_can} = StreamCursor.cancel(c1, tr1.doc)
      assert {:error, :cursor_cancelled} = StreamCursor.replace(c_can, tr_can.doc, "xyz")
      assert {:error, :cursor_cancelled} = StreamCursor.cancel(c_can, tr_can.doc)
      assert StreamCursor.finalize(c_can).status == :cancelled

      # Invalid replace content and invalid docs return tagged errors
      assert {:error, :invalid_content} = StreamCursor.replace(c1, tr1.doc, 123)
      assert {:error, :invalid_content} = StreamCursor.replace(c1, tr1.doc, nil)
      assert {:error, :invalid_content} = StreamCursor.replace(c1, tr1.doc, [123])
      assert {:error, :invalid_doc} = StreamCursor.replace(c1, :not_a_node, "ok")
      assert {:error, :invalid_doc} = StreamCursor.cancel(c1, :not_a_node)

      # insert/3 returns {:error, :invalid_position} when mapped onto depth-0 / non-inline pos
      bad_cursor = %{c1 | pos: 0}
      assert {:error, :invalid_position} = StreamCursor.insert(bad_cursor, tr1.doc, "x")

      # new/3 fails fast on unknown keyword options
      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        StreamCursor.new(doc0, 9, mark: [])
      end
    end

    test "H7: insert/3 filters disallowed marks after concurrent conversion to code_block" do
      s = schema()
      strong = Schema.mark(s, "strong")

      doc0 =
        Schema.node(s, "doc", nil, [
          Schema.node(s, "paragraph", nil, [Schema.text(s, "hello ", [strong])])
        ])

      c0 = StreamCursor.new(doc0, 7)
      assert c0.marks == [strong]

      # Concurrent user converts the paragraph to a code_block (marks: "")
      cb_type = Schema.node_type(s, "code_block")
      tr_cb = Transform.new(doc0) |> Transform.set_block_type(1, 7, cb_type)
      c1 = StreamCursor.map(c0, tr_cb.mapping)

      assert {:ok, tr_ai, c2} = StreamCursor.insert(c1, tr_cb.doc, "code()")
      assert :ok == Node.check(tr_ai.doc)
      assert Node.child(tr_ai.doc, 0).type.name == "code_block"
      assert Node.text_content(tr_ai.doc) == "hello code()"
      assert c2.pos == c1.pos + 6
    end

    test "H7: replace/3 promotes streamed text to multi-block parsed Markdown (heading + list + paragraph)" do
      rich_schema =
        Schema.new(%{
          "nodes" => Basic.nodes() |> SchemaList.add_list_nodes("paragraph block*", "block"),
          "marks" => Basic.marks()
        })

      doc0 = doc_with(rich_schema, ["Intro paragraph", ""])

      # Cursor inside second empty paragraph (0..17 is first p, 17..19 is second empty p, pos 18 inside it)
      c0 = StreamCursor.new(doc0, 18)

      {:ok, tr1, c1} = StreamCursor.insert(c0, doc0, "# Summary\n\n- first\n- second\n\nDone.")
      assert Node.check(tr1.doc) == :ok

      {:ok, md_doc} = Markdown.parse(rich_schema, "# Summary\n\n- first\n- second\n\nDone.")
      assert {:ok, tr_rep, c2} = StreamCursor.replace(c1, tr1.doc, md_doc)
      assert :ok == Node.check(tr_rep.doc)

      child_types =
        Enum.map(0..(Node.child_count(tr_rep.doc) - 1), fn i ->
          Node.child(tr_rep.doc, i).type.name
        end)

      assert child_types == ["paragraph", "heading", "bullet_list", "paragraph"]
      assert Node.text_content(Node.child(tr_rep.doc, 0)) == "Intro paragraph"
      assert Node.text_content(Node.child(tr_rep.doc, 1)) == "Summary"
      assert Node.text_content(Node.child(tr_rep.doc, 3)) == "Done."
      {rep_from, rep_to} = StreamCursor.range(c2)
      assert rep_from < rep_to
      assert rep_to == tr_rep.doc.content.size
    end

    test "H7: replace/3 and cancel/2 succeed cleanly when concurrent edits put anchor and pos at divergent depths" do
      s = schema()
      doc0 = doc_with(s, ["Hello "])
      c0 = StreamCursor.new(doc0, 7)

      {:ok, tr1, c1} = StreamCursor.insert(c0, doc0, "part one part two")

      # Split inside streamed range and wrap second paragraph in blockquote so anchor (depth 1) != pos (depth 2)
      split_pos = 16
      tr_split = Transform.new(tr1.doc) |> Transform.split(split_pos, 1)
      second_p_range = ResolvedPos.block_range(Node.resolve(tr_split.doc, split_pos + 2))
      bq_type = Schema.node_type(s, "blockquote")
      tr_wrap = Transform.wrap(tr_split, second_p_range, [%{type: bq_type, attrs: nil}])

      c_div = StreamCursor.map(c1, tr_wrap.mapping)
      {div_from, div_to} = StreamCursor.range(c_div)
      assert Node.resolve(tr_wrap.doc, div_from).depth != Node.resolve(tr_wrap.doc, div_to).depth

      # replace/3 succeeds cleanly across divergent depths
      assert {:ok, tr_rep, _c_rep} = StreamCursor.replace(c_div, tr_wrap.doc, "unified")
      assert :ok == Node.check(tr_rep.doc)
      assert Node.text_content(tr_rep.doc) == "Hello unified"

      # cancel/2 succeeds cleanly across divergent depths
      assert {:ok, tr_can, c_can} = StreamCursor.cancel(c_div, tr_wrap.doc)
      assert :ok == Node.check(tr_can.doc)
      assert c_can.status == :cancelled
      assert Node.text_content(tr_can.doc) == "Hello "
    end

    test "H7: map/2 preserves terminal :finalized and :cancelled states across spanning deletions" do
      s = schema()
      doc0 = doc_with(s, ["Keep", "Streamed content"])
      c0 = StreamCursor.new(doc0, 10)
      {:ok, tr1, c1} = StreamCursor.insert(c0, doc0, " AI")

      del_tr = Transform.new(tr1.doc) |> Transform.delete(6, tr1.doc.content.size)

      c_fin = StreamCursor.finalize(c1)
      c_fin_mapped = StreamCursor.map(c_fin, del_tr.mapping)
      assert c_fin_mapped == c_fin
      assert c_fin_mapped.status == :finalized
      assert c_fin_mapped.deleted == false

      {:ok, _tr_can, c_can} = StreamCursor.cancel(c1, tr1.doc)
      c_can_mapped = StreamCursor.map(c_can, del_tr.mapping)
      assert c_can_mapped == c_can
      assert c_can_mapped.status == :cancelled
      assert c_can_mapped.deleted == false
    end

    test "H7: Changeset.Change and Changeset.Span enforce required struct keys" do
      assert_raise ArgumentError, fn ->
        struct!(Change, from_a: 0, to_a: 1)
      end

      assert_raise ArgumentError, fn ->
        struct!(Span, length: 5)
      end
    end
  end

  describe "Authority.Server multi-process concurrency" do
    test "concurrent human edits and AI streaming converge cleanly with catch_up_on_mismatch" do
      s = schema()
      doc0 = doc_with(s, ["Keep ", "AI target:  end"])
      {:ok, server} = Server.start_link(schema: s, doc: doc0, catch_up_on_mismatch: true)

      ai_cursor0 = StreamCursor.new(doc0, 19)
      ai_chunks = ["he", "llo", " ", "wo", "rld", " 🚀", "!"]
      human_inserts = ["1", "2", "3", "4", "5", "6", "7"]

      human_task =
        Task.async(fn ->
          run_human_inserts(server, s, doc0, 0, human_inserts)
        end)

      ai_task =
        Task.async(fn ->
          run_ai_stream(server, s, doc0, 0, ai_cursor0, ai_chunks)
        end)

      {human_v, human_doc} = Task.await(human_task, 5_000)
      {:ok, ai_v, ai_doc, ai_cursor} = Task.await(ai_task, 5_000)

      {:ok, human_tail_json, _} = Server.steps_since(server, human_v)
      {human_converged, _} = replay_steps_with_mapping(s, human_doc, human_tail_json)

      {:ok, ai_tail_json, _} = Server.steps_since(server, ai_v)
      {ai_converged, ai_tail_map} = replay_steps_with_mapping(s, ai_doc, ai_tail_json)
      ai_cursor_final = StreamCursor.map(ai_cursor, ai_tail_map)

      {server_json, server_version} = Server.get_doc(server)
      server_doc = Node.from_json(s, server_json)

      assert server_version == length(ai_chunks) + length(human_inserts)
      assert Node.check(server_doc) == :ok
      assert Node.eq(server_doc, ai_converged)
      assert Node.eq(server_doc, human_converged)
      assert ai_cursor_final.deleted == false

      text = Node.text_content(server_doc)
      assert String.contains?(text, "7654321Keep ")
      assert String.contains?(text, "AI target: hello world 🚀! end")

      GenServer.stop(server)
    end

    test "concurrent human paragraph deletion terminates AI stream with :cursor_deleted" do
      s = schema()
      doc0 = doc_with(s, ["Keep", "Target paragraph"])
      {:ok, server} = Server.start_link(schema: s, doc: doc0, catch_up_on_mismatch: true)
      parent = self()

      ai_cursor0 = StreamCursor.new(doc0, 10)

      ai_task =
        Task.async(fn ->
          {:ok, v1, doc1, c1} = send_ai_chunk(server, s, doc0, 0, ai_cursor0, "ONE")
          send(parent, :ai_chunk1_committed)

          receive do
            :human_deleted -> :ok
          after
            2_000 -> flunk("timed out waiting for human deletion")
          end

          send_ai_chunk(server, s, doc1, v1, c1, "TWO")
        end)

      receive do
        :ai_chunk1_committed -> :ok
      after
        2_000 -> flunk("timed out waiting for AI chunk 1")
      end

      # Human deletes the entire second paragraph at its known current server state
      {doc_json, cur_v} = Server.get_doc(server)
      cur_doc = Node.from_json(s, doc_json)
      del_tr = Transform.new(cur_doc) |> Transform.delete(6, cur_doc.content.size)
      del_steps = Enum.map(Transform.steps(del_tr), &Step.to_json/1)
      assert {:ok, _v_after_del} = Server.receive_steps(server, "human", cur_v, del_steps)
      send(ai_task.pid, :human_deleted)

      assert {:error, :cursor_deleted} = Task.await(ai_task, 5_000)
      assert Process.alive?(server)

      {final_json, _} = Server.get_doc(server)
      final_doc = Node.from_json(s, final_json)
      assert Node.check(final_doc) == :ok
      assert Node.text_content(final_doc) == "Keep"

      GenServer.stop(server)
    end
  end

  describe "StreamData properties" do
    property "concurrent user edits + AI streaming always yield valid docs or :cursor_deleted" do
      s = schema()

      check all(
              events <-
                StreamData.list_of(
                  StreamData.one_of([
                    StreamData.tuple({
                      StreamData.constant(:ai),
                      StreamData.member_of(["hi", " ", "🚀", "world", ""])
                    }),
                    StreamData.tuple({
                      StreamData.constant(:user_insert),
                      StreamData.integer(0..50),
                      StreamData.string(:ascii, min_length: 1, max_length: 4)
                    }),
                    StreamData.tuple({
                      StreamData.constant(:user_delete),
                      StreamData.integer(0..50),
                      StreamData.integer(1..5)
                    })
                  ]),
                  min_length: 1,
                  max_length: 15
                )
            ) do
        doc0 = doc_with(s, ["Keep", "Middle  text"])
        c0 = StreamCursor.new(doc0, 14)

        {final_doc, _final_cursor} =
          Enum.reduce(events, {doc0, c0}, fn event, {cur_doc, cur_cursor} ->
            case event do
              {:ai, chunk} ->
                case StreamCursor.insert(cur_cursor, cur_doc, chunk) do
                  {:ok, %Transform{} = tr, next_c} ->
                    assert Node.check(tr.doc) == :ok
                    {tr.doc, next_c}

                  {:error, :cursor_deleted} ->
                    {cur_doc, cur_cursor}
                end

              {:user_insert, pos_seed, text} ->
                p1 = Node.child(cur_doc, 0)
                p1_size = p1.content.size
                raw_pos = 1 + rem(pos_seed, p1_size + 1)
                pos = snap_surrogate(cur_doc, raw_pos, -1)
                tr = Transform.new(cur_doc) |> Transform.insert(pos, Schema.text(s, text))
                {tr.doc, StreamCursor.map(cur_cursor, tr.mapping)}

              {:user_delete, pos_seed, len} ->
                size = cur_doc.content.size

                if size > 4 do
                  from = snap_surrogate(cur_doc, 1 + rem(pos_seed, size - 2), -1)
                  to = snap_surrogate(cur_doc, min(from + len, size), 1)

                  if to > from do
                    {tr, res} =
                      Transform.maybe_step(
                        Transform.new(cur_doc),
                        ReplaceStep.new(from, to, Slice.empty())
                      )

                    if res.failed == nil do
                      {tr.doc, StreamCursor.map(cur_cursor, tr.mapping)}
                    else
                      {cur_doc, cur_cursor}
                    end
                  else
                    {cur_doc, cur_cursor}
                  end
                else
                  {cur_doc, cur_cursor}
                end
            end
          end)

        assert Node.check(final_doc) == :ok
        _ = Step
      end
    end
  end

  defp mid_surrogate?(doc, pos) do
    rpos = Node.resolve(doc, pos)
    d_off = ResolvedPos.text_offset(rpos)

    if d_off > 0 do
      parent = ResolvedPos.parent(rpos)
      idx = ResolvedPos.index(rpos, rpos.depth)
      child = Node.child(parent, idx)
      Utf16.length(Utf16.slice(child.text, 0, d_off)) != d_off
    else
      false
    end
  end

  defp snap_surrogate(doc, pos, delta) do
    if mid_surrogate?(doc, pos), do: pos + delta, else: pos
  end

  defp run_human_inserts(_server, _schema, doc, version, []), do: {version, doc}

  defp run_human_inserts(server, schema, doc, version, [txt | rest]) do
    tr = Transform.new(doc) |> Transform.insert(1, Schema.text(schema, txt))
    steps_json = Enum.map(Transform.steps(tr), &Step.to_json/1)

    case Server.receive_steps(server, "human", version, steps_json) do
      {:ok, next_v} ->
        run_human_inserts(server, schema, tr.doc, next_v, rest)

      {:error, {:version_mismatch, %{version: server_v, steps: missed_json}}} ->
        {caught_up_doc, _mapping} = replay_steps_with_mapping(schema, doc, missed_json)
        run_human_inserts(server, schema, caught_up_doc, server_v, [txt | rest])
    end
  end

  defp run_ai_stream(_server, _schema, doc, version, cursor, []),
    do: {:ok, version, doc, cursor}

  defp run_ai_stream(server, schema, doc, version, cursor, [chunk | rest]) do
    case send_ai_chunk(server, schema, doc, version, cursor, chunk) do
      {:ok, next_v, next_doc, next_cursor} ->
        run_ai_stream(server, schema, next_doc, next_v, next_cursor, rest)

      {:error, _} = err ->
        err
    end
  end

  defp send_ai_chunk(server, schema, doc, version, cursor, chunk) do
    case StreamCursor.insert(cursor, doc, chunk) do
      {:ok, %Transform{} = tr, next_cursor} ->
        steps_json = Enum.map(Transform.steps(tr), &Step.to_json/1)

        case Server.receive_steps(server, "ai", version, steps_json) do
          {:ok, next_v} ->
            {:ok, next_v, tr.doc, next_cursor}

          {:error, {:version_mismatch, %{version: server_v, steps: missed_json}}} ->
            {caught_up_doc, mapping} = replay_steps_with_mapping(schema, doc, missed_json)
            mapped_cursor = StreamCursor.map(cursor, mapping)
            send_ai_chunk(server, schema, caught_up_doc, server_v, mapped_cursor, chunk)
        end

      {:error, _} = err ->
        err
    end
  end

  defp replay_steps_with_mapping(schema, doc, missed_json) do
    Enum.reduce(missed_json, {doc, Mapping.new()}, fn step_json, {cur_doc, mapping} ->
      step = Step.from_json(schema, step_json)
      res = Step.apply(step, cur_doc)
      {res.doc, Mapping.append_map(mapping, Step.step_map(step))}
    end)
  end
end
