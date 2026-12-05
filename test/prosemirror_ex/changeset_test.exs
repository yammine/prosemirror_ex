defmodule ProsemirrorEx.ChangesetTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ProsemirrorEx.Changeset
  alias ProsemirrorEx.Changeset.{Change, Span}
  alias ProsemirrorEx.Model.{Node, Schema}
  alias ProsemirrorEx.Schema.Basic
  alias ProsemirrorEx.Transform.{ReplaceStep, Step, Transform}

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

  defp assert_changeset_invariants!(%Changeset{} = cs) do
    pairs = Enum.chunk_every(cs.changes, 2, 1, :discard)

    for %Change{} = c <- cs.changes do
      assert is_integer(c.from_a) and is_integer(c.to_a) and c.from_a >= 0 and c.from_a <= c.to_a
      assert is_integer(c.from_b) and is_integer(c.to_b) and c.from_b >= 0 and c.from_b <= c.to_b
      assert Span.len(c.deleted) == c.to_a - c.from_a
      assert Span.len(c.inserted) == c.to_b - c.from_b
    end

    for [a, b] <- pairs do
      assert a.to_a <= b.from_a
      assert a.to_b <= b.from_b
    end
  end

  describe "Span" do
    test "len/1, slice/3, and join/3 handle boundaries and custom combine functions" do
      s1 = Span.new(3, "alice")
      s2 = Span.new(4, "alice")
      s3 = Span.new(2, "bob")

      assert Span.len([s1, s2, s3]) == 9
      assert Span.join([s1], [s2, s3]) == [Span.new(7, "alice"), s3]

      # Slice across span boundary
      assert Span.slice([s1, s3], 1, 4) == [Span.new(2, "alice"), Span.new(1, "bob")]
      assert Span.slice([s1, s3], 3, 3) == []

      # nil + nil combines under default nil combine and custom combine unless false returned
      assert Span.join([Span.new(2, nil)], [Span.new(3, nil)]) == [Span.new(5, nil)]

      no_nil_merge = fn _a, _b -> false end

      assert Span.join([Span.new(2, nil)], [Span.new(3, nil)], no_nil_merge) == [
               Span.new(2, nil),
               Span.new(3, nil)
             ]

      custom = fn a, b -> if a.team == b.team, do: %{team: a.team}, else: nil end
      a1 = Span.new(2, %{team: :eng, user: "a"})
      a2 = Span.new(3, %{team: :eng, user: "b"})
      assert Span.join([a1], [a2], custom) == [Span.new(5, %{team: :eng})]
    end
  end

  describe "Changeset create, add_steps, simplify_changes, compute_diff" do
    test "create/1-2 and new/1-2 initialize changesets cleanly" do
      s = schema()
      doc = doc_with(s, ["hello"])

      cs0 = Changeset.create(doc)
      assert Node.eq(cs0.doc, doc)
      assert cs0.changes == []

      combine = fn a, b -> if a == b, do: a, else: nil end
      cs1 = Changeset.create(doc, combine)
      assert cs1.combine == combine

      cs2 = Changeset.new(doc, combine: combine, data: "default-author")
      assert cs2.combine == combine
      assert cs2.default_data == "default-author"
    end

    test "add_steps/3 and add_steps/4 handle no-op steps, StepMap.empty, and author metadata" do
      s = schema()
      doc0 = doc_with(s, ["hello world"])
      em = Schema.mark(s, "em")

      # Empty transform
      tr_empty = Transform.new(doc0)
      cs0 = Changeset.create(doc0) |> Changeset.add_steps(tr_empty, "alice")
      assert cs0.changes == []

      # Mark-only step produces StepMap.empty() -> no positional change spans, doc updated
      tr_mark = Transform.new(doc0) |> Transform.add_mark(1, 6, em)
      cs_mark = Changeset.add_steps(cs0, tr_mark, "alice")
      assert Node.eq(cs_mark.doc, tr_mark.doc)
      assert cs_mark.changes == []

      # Replacement via add_steps/4
      tr_rep =
        Transform.new(tr_mark.doc)
        |> Transform.delete(7, 12)
        |> Transform.insert(7, Schema.text(s, "Elixir"))

      maps = ProsemirrorEx.Transform.Mapping.maps(tr_rep.mapping)
      cs_rep = Changeset.add_steps(cs_mark, tr_rep.doc, maps, ["alice", "alice"])
      assert Node.eq(cs_rep.doc, tr_rep.doc)
      assert [%Change{from_a: 7, to_a: 12, from_b: 7, to_b: 13} = ch] = cs_rep.changes
      assert ch.deleted == [Span.new(5, "alice")]
      assert ch.inserted == [Span.new(6, "alice")]
      assert_changeset_invariants!(cs_rep)
    end

    test "insert-then-delete cancels completely and overlapping multi-author edits split spans accurately" do
      s = schema()
      doc0 = doc_with(s, ["abcdef"])

      # Alice inserts "TEMP" at 3
      tr1 = Transform.new(doc0) |> Transform.insert(3, Schema.text(s, "TEMP"))
      # Alice deletes "TEMP" at 3..7 -> cancels completely
      tr2 = Transform.new(tr1.doc) |> Transform.delete(3, 7)

      cs =
        Changeset.create(doc0)
        |> Changeset.add_steps(tr1, "alice")
        |> Changeset.add_steps(tr2, "alice")

      assert Node.eq(cs.doc, doc0)
      assert cs.changes == []

      # Now Alice inserts "XXXX" at 3 ("abXXXXcdef") and Bob replaces middle "XX" (4..6) with "YY"
      tr_a = Transform.new(doc0) |> Transform.insert(3, Schema.text(s, "XXXX"))
      tr_b = Transform.new(tr_a.doc) |> Transform.replace_with(4, 6, Schema.text(s, "YY"))

      cs_multi =
        Changeset.create(doc0)
        |> Changeset.add_steps(tr_a, "alice")
        |> Changeset.add_steps(tr_b, "bob")

      assert [%Change{from_a: 3, to_a: 3, from_b: 3, to_b: 7, deleted: [], inserted: ins}] =
               cs_multi.changes

      assert ins == [Span.new(1, "alice"), Span.new(2, "bob"), Span.new(1, "alice")]
      assert_changeset_invariants!(cs_multi)
    end

    test "simplify_changes merges small inline same-author gaps and preserves distinct-author & block boundaries" do
      s = schema()
      doc0 = doc_with(s, ["abcdef", "ghijkl"])

      # Alice edits at pos 2 ("X") and pos 5 ("Y") separated by 2 unchanged chars ("cd")
      tr1 = Transform.new(doc0) |> Transform.replace_with(2, 3, Schema.text(s, "X"))
      tr2 = Transform.new(tr1.doc) |> Transform.replace_with(5, 6, Schema.text(s, "Y"))

      cs_same =
        Changeset.create(doc0)
        |> Changeset.add_steps(tr1, "alice")
        |> Changeset.add_steps(tr2, "alice")

      assert length(cs_same.changes) == 2
      simplified = Changeset.simplify_changes(cs_same)
      assert [%Change{from_a: 2, to_a: 6, from_b: 2, to_b: 6}] = simplified.changes
      assert_changeset_invariants!(simplified)

      # Distinct authors with small gap stay separate
      cs_diff =
        Changeset.create(doc0)
        |> Changeset.add_steps(tr1, "alice")
        |> Changeset.add_steps(tr2, "bob")

      assert length(Changeset.simplify_changes(cs_diff.changes, cs_diff.doc)) == 2

      # Same author across paragraph boundary stays separate
      p2_pos = 9

      tr_p2 =
        Transform.new(tr1.doc) |> Transform.replace_with(p2_pos, p2_pos + 1, Schema.text(s, "Z"))

      cs_cross_block =
        Changeset.create(doc0)
        |> Changeset.add_steps(tr1, "alice")
        |> Changeset.add_steps(tr_p2, "alice")

      assert length(Changeset.simplify_changes(cs_cross_block.changes, cs_cross_block.doc)) == 2
    end

    test "compute_diff/3 handles identical docs, text diffs, and UTF-16 emojis" do
      s = schema()
      doc_a = doc_with(s, ["Hi 👋🏻 world"])
      doc_b = doc_with(s, ["Hi 🚀 world"])

      assert Changeset.compute_diff(doc_a, doc_a) == []

      changes = Changeset.compute_diff(doc_a, doc_b, "llm")
      assert [%Change{from_a: 4, to_a: 8, from_b: 4, to_b: 6} = ch] = changes
      assert ch.deleted == [Span.new(4, "llm")]
      assert ch.inserted == [Span.new(2, "llm")]
    end

    test "partial deletion across prior insertion cancels overlap and keeps remaining spans" do
      s = schema()
      doc0 = doc_with(s, ["0123456789"])
      # Alice inserts "ABCD" at 3 -> "01ABCD23456789"
      tr1 = Transform.new(doc0) |> Transform.insert(3, Schema.text(s, "ABCD"))
      # Bob deletes "1ABC" (2..6) in M -> "0D23456789"
      tr2 = Transform.new(tr1.doc) |> Transform.delete(2, 6)

      cs =
        Changeset.create(doc0)
        |> Changeset.add_steps(tr1, "alice")
        |> Changeset.add_steps(tr2, "bob")

      assert_changeset_invariants!(cs)
      assert [%Change{from_a: 2, to_a: 3, from_b: 2, to_b: 3} = ch] = cs.changes
      assert ch.deleted == [Span.new(1, "bob")]
      assert ch.inserted == [Span.new(1, "alice")]
    end

    test "compute_diff/3 handles overlapping prefix/suffix, empty paragraphs, and numeric mark attr equality" do
      s = schema()

      cases = [
        {["a"], ["aa"]},
        {["aaa"], ["aaaaaa"]},
        {["ab"], ["abab"]},
        {["aaaaaa"], ["aaa"]},
        {["x", "x"], ["x", "x", "x"]},
        {["👋👋"], ["👋👋👋"]},
        {["a"], ["a", ""]},
        {["a", ""], ["a"]},
        {["", "x"], ["x"]},
        {["a"], ["", "a"]}
      ]

      for {paras_a, paras_b} <- cases do
        doc_a = doc_with(s, paras_a)
        doc_b = doc_with(s, paras_b)
        changes = Changeset.compute_diff(doc_a, doc_b, "author")

        assert changes != [],
               "expected non-empty diff for #{inspect(paras_a)} -> #{inspect(paras_b)}"

        cs = Changeset.create(doc_b, changes: changes)
        assert_changeset_invariants!(cs)

        if length(changes) == 1 do
          [ch] = changes
          slice = Node.slice(doc_b, ch.from_b, ch.to_b)
          step = ReplaceStep.new(ch.from_a, ch.to_a, slice)
          res = Step.apply(step, doc_a)
          assert res.failed == nil
          assert Node.eq(res.doc, doc_b)
        end
      end

      # Mark.same_set numeric equality (1 vs 1.0) in tokens_equal?/2
      mark_schema =
        Schema.new(%{
          "nodes" => Basic.nodes(),
          "marks" => [{"sized", %{"attrs" => %{"size" => %{"default" => 1}}}}]
        })

      m_int = Schema.mark(mark_schema, "sized", %{"size" => 1})
      m_float = Schema.mark(mark_schema, "sized", %{"size" => 1.0})

      doc_int =
        Schema.node(mark_schema, "doc", nil, [
          Schema.node(mark_schema, "paragraph", nil, [Schema.text(mark_schema, "hi", [m_int])])
        ])

      doc_float =
        Schema.node(mark_schema, "doc", nil, [
          Schema.node(mark_schema, "paragraph", nil, [Schema.text(mark_schema, "hi", [m_float])])
        ])

      assert Changeset.compute_diff(doc_int, doc_float) == []
    end

    test "simplify_changes does not merge across surviving blocks inside non-inline containers" do
      s = schema()
      hr = Schema.node(s, "horizontal_rule", nil, [])

      for middle <- [
            Schema.node(s, "paragraph", nil, [Schema.text(s, "x")]),
            hr,
            Schema.node(s, "paragraph", nil, [])
          ] do
        doc0 = Schema.node(s, "doc", nil, [Schema.node(s, "blockquote", nil, [hr, middle, hr])])
        mid_size = Node.node_size(middle)

        tr1 = Transform.new(doc0) |> Transform.delete(1, 2)
        tr2 = Transform.new(tr1.doc) |> Transform.delete(1 + mid_size, 2 + mid_size)

        cs =
          Changeset.create(doc0)
          |> Changeset.add_steps(tr1, "alice")
          |> Changeset.add_steps(tr2, "alice")
          |> Changeset.simplify_changes()

        assert length(cs.changes) == 2
        assert_changeset_invariants!(cs)
      end

      # Small inline gap inside a paragraph nested inside a blockquote still merges
      doc_bq_p =
        Schema.node(s, "doc", nil, [
          Schema.node(s, "blockquote", nil, [
            Schema.node(s, "paragraph", nil, [Schema.text(s, "abcdef")])
          ])
        ])

      tr_a = Transform.new(doc_bq_p) |> Transform.replace_with(3, 4, Schema.text(s, "X"))
      tr_b = Transform.new(tr_a.doc) |> Transform.replace_with(6, 7, Schema.text(s, "Y"))

      cs_bq_p =
        Changeset.create(doc_bq_p)
        |> Changeset.add_steps(tr_a, "alice")
        |> Changeset.add_steps(tr_b, "alice")
        |> Changeset.simplify_changes()

      assert [%Change{from_a: 3, to_a: 7, from_b: 3, to_b: 7}] = cs_bq_p.changes
      assert_changeset_invariants!(cs_bq_p)
    end

    test "Change.merge_changes/3 absorbs multi-hop alternating overlapping clusters cleanly" do
      old_changes = [
        Change.new(1, 1, 1, 4, [], [Span.new(3, "a")]),
        Change.new(2, 2, 5, 8, [], [Span.new(3, "a")])
      ]

      new_changes = [
        Change.new(1, 2, 1, 1, [Span.new(1, "b")], []),
        Change.new(3, 6, 2, 2, [Span.new(3, "b")], []),
        Change.new(7, 9, 3, 3, [Span.new(2, "b")], [])
      ]

      merged = Change.merge_changes(old_changes, new_changes)
      assert [%Change{from_a: 1, to_a: 3, from_b: 1, to_b: 3} = ch] = merged
      assert ch.deleted == [Span.new(2, "b")]
      assert ch.inserted == [Span.new(2, "a")]

      doc = doc_with(schema(), ["abcdef"])
      assert_changeset_invariants!(Changeset.create(doc, changes: merged))
    end

    test "Span.try_combine/3 and simplify_changes preserve custom combine return values" do
      custom_nil = fn nil, nil -> %{merged: true} end

      assert Span.join([Span.new(2, nil)], [Span.new(3, nil)], custom_nil) == [
               Span.new(5, %{merged: true})
             ]

      s = schema()
      doc0 = doc_with(s, ["abcdef"])
      team_combine = fn a, b -> if a.team == b.team, do: %{team: a.team}, else: nil end

      tr1 = Transform.new(doc0) |> Transform.insert(2, Schema.text(s, "X"))
      tr2 = Transform.new(tr1.doc) |> Transform.insert(5, Schema.text(s, "Y"))

      cs =
        Changeset.create(doc0, team_combine)
        |> Changeset.add_steps(tr1, %{team: :eng, user: "alice"})
        |> Changeset.add_steps(tr2, %{team: :eng, user: "bob"})
        |> Changeset.simplify_changes()

      assert [%Change{} = ch] = cs.changes
      assert ch.deleted == [Span.new(2, %{team: :eng})]
      assert ch.inserted == [Span.new(4, %{team: :eng})]

      assert_changeset_invariants!(cs)
    end
  end

  describe "StreamData properties" do
    property "random multi-author edits maintain all Changeset length and ordering invariants" do
      s = schema()

      check all(
              ops <-
                StreamData.list_of(
                  StreamData.tuple({
                    StreamData.member_of(["alice", "bob", "carol"]),
                    StreamData.member_of([:insert, :delete, :replace]),
                    StreamData.string(:ascii, min_length: 1, max_length: 6),
                    StreamData.integer(0..100),
                    StreamData.integer(0..5)
                  }),
                  min_length: 1,
                  max_length: 15
                )
            ) do
        doc0 = doc_with(s, ["initial paragraph text"])

        cs_final =
          Enum.reduce(ops, Changeset.create(doc0), fn {author, kind, text, pos_seed, len}, cs ->
            cur_doc = cs.doc
            p_len = Node.child(cur_doc, 0).content.size
            from = if p_len == 0, do: 1, else: 1 + rem(pos_seed, p_len + 1)
            max_del = max(0, 1 + p_len - from)
            to = from + min(len, max_del)

            tr =
              case kind do
                :insert ->
                  Transform.new(cur_doc) |> Transform.insert(from, Schema.text(s, text))

                :delete when to > from ->
                  Transform.new(cur_doc) |> Transform.delete(from, to)

                :replace ->
                  Transform.new(cur_doc) |> Transform.replace_with(from, to, Schema.text(s, text))

                _ ->
                  Transform.new(cur_doc)
              end

            Changeset.add_steps(cs, tr, author)
          end)

        assert_changeset_invariants!(cs_final)
        simplified = Changeset.simplify_changes(cs_final)
        assert_changeset_invariants!(simplified)
      end
    end
  end
end
