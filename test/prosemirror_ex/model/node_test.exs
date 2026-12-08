defmodule ProsemirrorEx.Model.NodeTest do
  use ExUnit.Case, async: true

  alias ProsemirrorEx.Model.Fragment
  alias ProsemirrorEx.Model.Mark
  alias ProsemirrorEx.Model.Node, as: PmNode

  # ── Type helpers ──────────────────────────────────────────────────────

  defp text_type,
    do: %{
      name: "text",
      is_leaf: true,
      is_text: true,
      is_block: false,
      is_inline: true,
      inline_content: false,
      spec: %{}
    }

  defp para_type,
    do: %{
      name: "paragraph",
      is_leaf: false,
      is_text: false,
      is_block: true,
      is_inline: false,
      inline_content: true,
      is_textblock: true,
      spec: %{}
    }

  defp doc_type,
    do: %{
      name: "doc",
      is_leaf: false,
      is_text: false,
      is_block: true,
      is_inline: false,
      inline_content: false,
      spec: %{}
    }

  defp blockquote_type,
    do: %{
      name: "blockquote",
      is_leaf: false,
      is_text: false,
      is_block: true,
      is_inline: false,
      inline_content: false,
      spec: %{}
    }

  defp heading_type(level),
    do: %{
      name: "heading",
      is_leaf: false,
      is_text: false,
      is_block: true,
      is_inline: false,
      inline_content: true,
      is_textblock: true,
      spec: %{},
      attrs: %{"level" => level}
    }

  defp hr_type,
    do: %{
      name: "horizontal_rule",
      is_leaf: true,
      is_text: false,
      is_block: true,
      is_inline: false,
      inline_content: false,
      spec: %{}
    }

  defp br_type,
    do: %{
      name: "hard_break",
      is_leaf: true,
      is_text: false,
      is_block: false,
      is_inline: true,
      inline_content: false,
      spec: %{}
    }

  defp img_type,
    do: %{
      name: "image",
      is_leaf: true,
      is_text: false,
      is_block: false,
      is_inline: true,
      inline_content: false,
      spec: %{}
    }

  defp ul_type,
    do: %{
      name: "bullet_list",
      is_leaf: false,
      is_text: false,
      is_block: true,
      is_inline: false,
      inline_content: false,
      spec: %{}
    }

  defp li_type,
    do: %{
      name: "list_item",
      is_leaf: false,
      is_text: false,
      is_block: true,
      is_inline: false,
      inline_content: false,
      spec: %{}
    }

  # ── Node builder helpers ──────────────────────────────────────────────

  defp txt(text, marks \\ []) do
    %PmNode{type: text_type(), text: text, marks: marks, attrs: nil, content: nil}
  end

  defp para(children, marks \\ []) do
    content = Fragment.from(children)
    %PmNode{type: para_type(), content: content, marks: marks, attrs: nil, text: nil}
  end

  defp doc(children) do
    content = Fragment.from(children)
    %PmNode{type: doc_type(), content: content, marks: [], attrs: nil, text: nil}
  end

  defp blockquote_node(children) do
    content = Fragment.from(children)

    %PmNode{
      type: blockquote_type(),
      content: content,
      marks: [],
      attrs: nil,
      text: nil
    }
  end

  defp heading(level, children) do
    content = Fragment.from(children)

    %PmNode{
      type: heading_type(level),
      content: content,
      marks: [],
      attrs: %{"level" => level},
      text: nil
    }
  end

  defp hr_node do
    %PmNode{
      type: hr_type(),
      content: Fragment.empty(),
      marks: [],
      attrs: nil,
      text: nil
    }
  end

  defp br_node(marks \\ []) do
    %PmNode{
      type: br_type(),
      content: Fragment.empty(),
      marks: marks,
      attrs: nil,
      text: nil
    }
  end

  defp img_node(marks \\ []) do
    %PmNode{
      type: img_type(),
      content: Fragment.empty(),
      marks: marks,
      attrs: %{"src" => "img.png"},
      text: nil
    }
  end

  defp ul_node(children) do
    content = Fragment.from(children)
    %PmNode{type: ul_type(), content: content, marks: [], attrs: nil, text: nil}
  end

  defp li_node(children) do
    content = Fragment.from(children)
    %PmNode{type: li_type(), content: content, marks: [], attrs: nil, text: nil}
  end

  defp em_mark do
    %Mark{type: %{name: "em", rank: 1}, attrs: %{}}
  end

  defp strong_mark do
    %Mark{type: %{name: "strong", rank: 2}, attrs: %{}}
  end

  # ── with_text ──────────────────────────────────────────────────────────

  describe "with_text" do
    test "returns same node when text unchanged" do
      node = txt("hello")
      result = PmNode.with_text(node, "hello")
      assert result == node
    end

    test "returns new node with different text" do
      node = txt("hello")
      result = PmNode.with_text(node, "world")
      assert result.text == "world"
      refute result == node
    end

    test "preserves marks and type" do
      marks = [em_mark(), strong_mark()]
      node = txt("hello", marks)
      result = PmNode.with_text(node, "bye")
      assert result.text == "bye"
      assert result.marks == marks
      assert result.type == node.type
    end
  end

  # ── same_markup ────────────────────────────────────────────────────────

  describe "same_markup" do
    test "same type, attrs, marks returns true" do
      a = para([txt("a")])
      b = para([txt("b")])
      assert PmNode.same_markup(a, b)
    end

    test "different type returns false" do
      a = para([txt("a")])
      b = doc([para([txt("a")])])
      refute PmNode.same_markup(a, b)
    end

    test "different attrs returns false" do
      a = heading(1, [txt("a")])
      b = heading(2, [txt("a")])
      refute PmNode.same_markup(a, b)
    end

    test "different marks returns false" do
      a = para([txt("a")], [em_mark()])
      b = para([txt("a")], [strong_mark()])
      refute PmNode.same_markup(a, b)
    end

    test "both text nodes with same markup" do
      a = txt("hello", [em_mark()])
      b = txt("world", [em_mark()])
      assert PmNode.same_markup(a, b)
    end
  end

  # ── is_atom_node ───────────────────────────────────────────────────────

  describe "is_atom_node" do
    test "leaf nodes are atoms (hr, br, img)" do
      assert PmNode.is_atom_node(hr_node())
      assert PmNode.is_atom_node(br_node())
      assert PmNode.is_atom_node(img_node())
    end

    test "text nodes are atoms (leaf)" do
      assert PmNode.is_atom_node(txt("hi"))
    end

    test "non-leaf nodes are not atoms" do
      refute PmNode.is_atom_node(para([txt("hi")]))
      refute PmNode.is_atom_node(doc([para([txt("hi")])]))
    end
  end

  # ── inline_content ─────────────────────────────────────────────────────

  describe "inline_content" do
    test "paragraph has inline content" do
      assert PmNode.inline_content(para([txt("hi")]))
    end

    test "doc does not have inline content" do
      refute PmNode.inline_content(doc([para([txt("hi")])]))
    end
  end

  # ── debug_string ──────────────────────────────────────────────────────

  describe "debug_string" do
    test "nesting" do
      node = doc([blockquote_node([para([txt("hello")]), para([txt("bye")])])])

      assert PmNode.debug_string(node) ==
               ~s|doc(blockquote(paragraph("hello"), paragraph("bye")))|
    end

    test "shows inline children" do
      node = para([txt("foo"), img_node(), txt("bar"), br_node()])

      assert PmNode.debug_string(node) ==
               ~s|paragraph("foo", image, "bar", hard_break)|
    end

    test "marks wrap nodes" do
      node = para([txt("foo", [em_mark(), strong_mark()]), txt("bar")])

      assert PmNode.debug_string(node) ==
               ~s|paragraph(em(strong("foo")), "bar")|
    end
  end

  # ── cut ───────────────────────────────────────────────────────────────

  describe "cut" do
    test "extracts a full block" do
      node = doc([para([txt("foo")]), para([txt("bar")])])
      # First para starts at 0, ends at 5 (content "foo" = 3 chars + 2 for open/close)
      result = PmNode.cut(node, 0, 5)
      expected = doc([para([txt("foo")])])
      assert PmNode.eq(result, expected)
    end

    test "can cut text" do
      node = para([txt("foobar")])
      result = PmNode.cut(node, 1, 4)
      expected = para([txt("oob")])
      assert PmNode.eq(result, expected)
    end

    test "cuts deeply" do
      node =
        doc([
          blockquote_node([
            ul_node([
              li_node([para([txt("a")])]),
              li_node([para([txt("b")])])
            ])
          ]),
          para([txt("c")])
        ])

      # Cut from the inside - just para("c") at the end
      # The blockquote node size: 2 + content
      # li("a") = li(para("a")) = 2 + (2 + 1) = 5
      # li("b") = 5
      # ul = 2 + 10 = 12
      # blockquote = 2 + 12 = 14
      # para("c") = 2 + 1 = 3
      # total doc content = 17
      # para("c") goes from position 14 to 17
      result = PmNode.cut(node, 14, 17)
      expected = doc([para([txt("c")])])
      assert PmNode.eq(result, expected)
    end

    test "can cut text nodes" do
      node = txt("foobar")
      result = PmNode.cut(node, 2, 5)
      assert result.text == "oba"
    end

    test "preserves marks on cut text" do
      marks = [em_mark()]
      node = txt("foobar", marks)
      result = PmNode.cut(node, 1, 4)
      assert result.text == "oob"
      assert result.marks == marks
    end
  end

  # ── nodes_between ─────────────────────────────────────────────────────

  describe "nodes_between" do
    test "iterates over text" do
      node = doc([para([txt("foo")])])
      results = collect_nodes_between(node, 0, node.content.size)

      # We expect: para at pos 0, text "foo" at pos 1
      assert length(results) == 2
      [{n1, p1, _, _}, {n2, p2, _, _}] = results
      assert n1.type.name == "paragraph"
      assert p1 == 0
      assert n2.type.name == "text"
      assert n2.text == "foo"
      assert p2 == 1
    end

    test "descends multiple levels" do
      node = doc([blockquote_node([para([txt("hello")])])])
      results = collect_nodes_between(node, 0, node.content.size)

      assert length(results) == 3
      [{n1, p1, _, _}, {n2, p2, _, _}, {n3, p3, _, _}] = results
      assert n1.type.name == "blockquote"
      assert p1 == 0
      assert n2.type.name == "paragraph"
      assert p2 == 1
      assert n3.type.name == "text"
      assert n3.text == "hello"
      assert p3 == 2
    end

    test "finds inline nodes" do
      node = doc([para([txt("foo"), img_node(), txt("bar")])])
      results = collect_nodes_between(node, 0, node.content.size)

      # para at 0, text "foo" at 1, img at 4, text "bar" at 5
      assert length(results) == 4
      names = Enum.map(results, fn {n, _, _, _} -> n.type.name end)
      assert names == ["paragraph", "text", "image", "text"]
    end

    test "passes correct parent" do
      node = doc([para([txt("hello")])])
      results = collect_nodes_between(node, 0, node.content.size)

      [{_para, _, parent1, _}, {_text, _, parent2, _}] = results
      # para's parent is the doc
      assert parent1.type.name == "doc"
      # text's parent is the para
      assert parent2.type.name == "paragraph"
    end
  end

  # ── text_between ──────────────────────────────────────────────────────

  describe "text_between" do
    test "gets text from a text node" do
      node = txt("hello world")
      assert PmNode.text_between(node, 2, 7) == "llo w"
    end

    test "gets text across nodes with block separator" do
      node = doc([para([txt("foo")]), para([txt("bar")])])

      # Positions: doc open not counted, para1 at 0..5 (text at 1..4), para2 at 5..10 (text at 6..9)
      assert PmNode.text_between(node, 0, node.content.size, "\n") == "foo\nbar"
    end

    test "gets text without separator" do
      node = doc([para([txt("foo")]), para([txt("bar")])])
      assert PmNode.text_between(node, 0, node.content.size, "") == "foobar"
    end

    test "supports custom leaf text function" do
      node = doc([para([txt("a"), img_node(), txt("b")])])
      result = PmNode.text_between(node, 0, node.content.size, "", fn _n -> "[img]" end)
      assert result == "a[img]b"
    end

    test "supports leaf text string" do
      node = doc([para([txt("a"), img_node(), txt("b")])])
      result = PmNode.text_between(node, 0, node.content.size, "", "*")
      assert result == "a*b"
    end

    test "block separator on empty paragraphs" do
      node = doc([para([]), para([])])
      result = PmNode.text_between(node, 0, node.content.size, "\n")
      assert result == "\n"
    end
  end

  # ── text_content ──────────────────────────────────────────────────────

  describe "text_content" do
    test "returns text of a text node" do
      node = txt("hello")
      assert PmNode.text_content(node) == "hello"
    end

    test "extracts text from a whole doc" do
      node = doc([para([txt("foo")]), para([txt("bar")])])
      assert PmNode.text_content(node) == "foobar"
    end

    test "extracts text from nested elements" do
      node = doc([blockquote_node([para([txt("hello")])])])
      assert PmNode.text_content(node) == "hello"
    end
  end

  # ── Fragment.from ─────────────────────────────────────────────────────

  describe "Fragment.from" do
    test "wraps a single node in a fragment" do
      node = txt("hi")
      frag = Fragment.from(node)
      assert Fragment.child_count(frag) == 1
      assert Fragment.child(frag, 0) == node
    end

    test "wraps an array of nodes" do
      nodes = [txt("a", [em_mark()]), txt("b")]
      frag = Fragment.from(nodes)
      assert Fragment.child_count(frag) == 2
    end

    test "preserves a fragment" do
      frag = Fragment.from([txt("a")])
      assert Fragment.from(frag) == frag
    end

    test "accepts nil" do
      assert Fragment.from(nil) == Fragment.empty()
    end

    test "joins adjacent text with same markup" do
      frag = Fragment.from([txt("a"), txt("b")])
      assert Fragment.child_count(frag) == 1
      assert Fragment.child(frag, 0).text == "ab"
    end
  end

  # ── property accessors ───────────────────────────────────────────────

  describe "property accessors" do
    test "is_block" do
      assert PmNode.is_block(para([]))
      refute PmNode.is_block(txt("hi"))
    end

    test "is_textblock" do
      assert PmNode.is_textblock(para([]))
      refute PmNode.is_textblock(doc([]))
    end

    test "is_inline" do
      assert PmNode.is_inline(txt("hi"))
      refute PmNode.is_inline(para([]))
    end

    test "is_leaf" do
      assert PmNode.is_leaf(txt("hi"))
      assert PmNode.is_leaf(hr_node())
      refute PmNode.is_leaf(para([]))
    end

    test "child_count" do
      node = para([txt("a"), img_node(), txt("b")])
      assert PmNode.child_count(node) == 3
    end

    test "child_count on empty" do
      node = para([])
      assert PmNode.child_count(node) == 0
    end
  end

  # ── child access ─────────────────────────────────────────────────────

  describe "child access" do
    test "child returns the child at index" do
      node = para([txt("a"), img_node(), txt("b")])
      assert PmNode.child(node, 0).text == "a"
      assert PmNode.child(node, 1).type.name == "image"
      assert PmNode.child(node, 2).text == "b"
    end

    test "maybe_child returns nil for out-of-range" do
      node = para([txt("a")])
      assert PmNode.maybe_child(node, 5) == nil
    end

    test "first_child" do
      node = para([txt("first", [em_mark()]), txt("second")])
      assert PmNode.first_child(node).text == "first"
    end

    test "first_child on empty" do
      assert PmNode.first_child(para([])) == nil
    end

    test "last_child" do
      node = para([txt("first", [em_mark()]), txt("second")])
      assert PmNode.last_child(node).text == "second"
    end
  end

  # ── mark/2 ───────────────────────────────────────────────────────────

  describe "mark/2" do
    test "returns same node when marks unchanged" do
      node = txt("hi", [em_mark()])
      result = PmNode.mark(node, [em_mark()])
      assert result == node
    end

    test "returns new node with different marks" do
      node = txt("hi", [])
      result = PmNode.mark(node, [em_mark()])
      assert result.marks == [em_mark()]
      assert result.text == "hi"
    end
  end

  # ── for_each ──────────────────────────────────────────────────────────

  describe "for_each" do
    test "calls function for each child" do
      node = para([txt("a"), img_node(), txt("b")])
      me = self()

      PmNode.for_each(node, fn child, offset, index ->
        send(me, {:child, child.type.name, offset, index})
      end)

      assert_received {:child, "text", 0, 0}
      assert_received {:child, "image", 1, 1}
      assert_received {:child, "text", 2, 2}
    end
  end

  # ── descendants ──────────────────────────────────────────────────────

  describe "descendants" do
    test "visits all descendants" do
      node = doc([para([txt("foo")]), blockquote_node([para([txt("bar")])])])
      results = collect_descendants(node)

      names = Enum.map(results, fn {n, _, _, _} -> n.type.name end)
      assert "paragraph" in names
      assert "blockquote" in names
      assert "text" in names
      assert length(results) == 5
    end
  end

  # ── fold_descendants ─────────────────────────────────────────────────

  describe "fold_descendants" do
    test "flat document collects all node names" do
      node = doc([para([txt("foo")]), para([txt("bar")])])

      names =
        PmNode.fold_descendants(node, [], fn child, _pos, _parent, _index, acc ->
          [child.type.name | acc]
        end)

      assert Enum.reverse(names) == ["paragraph", "text", "paragraph", "text"]
    end

    test "provides correct positions" do
      node = doc([para([txt("foo")]), para([txt("bar")])])

      positions =
        PmNode.fold_descendants(node, [], fn child, pos, _parent, _index, acc ->
          [{child.type.name, pos} | acc]
        end)

      # para at 0, text "foo" at 1, para at 5, text "bar" at 6
      assert Enum.reverse(positions) == [
               {"paragraph", 0},
               {"text", 1},
               {"paragraph", 5},
               {"text", 6}
             ]
    end

    test "nested structure — list items inside list" do
      node = doc([ul_node([li_node([para([txt("a")])]), li_node([para([txt("b")])])])])

      names =
        PmNode.fold_descendants(node, [], fn child, _pos, _parent, _index, acc ->
          [child.type.name | acc]
        end)

      assert Enum.reverse(names) == [
               "bullet_list",
               "list_item",
               "paragraph",
               "text",
               "list_item",
               "paragraph",
               "text"
             ]
    end

    test "accumulates mark data from nodes" do
      node =
        doc([
          para([txt("plain"), txt("bold", [strong_mark()]), txt("italic", [em_mark()])])
        ])

      marks =
        PmNode.fold_descendants(node, [], fn child, _pos, _parent, _index, acc ->
          case child.marks do
            [_ | _] = m -> acc ++ Enum.map(m, & &1.type.name)
            _ -> acc
          end
        end)

      assert marks == ["strong", "em"]
    end

    test "{:skip, acc} skips subtree children" do
      node = doc([para([txt("yes")]), blockquote_node([para([txt("no")])])])

      names =
        PmNode.fold_descendants(node, [], fn child, _pos, _parent, _index, acc ->
          if child.type.name == "blockquote" do
            {:skip, ["blockquote(skipped)" | acc]}
          else
            [child.type.name | acc]
          end
        end)

      assert Enum.reverse(names) == ["paragraph", "text", "blockquote(skipped)"]
    end

    test "empty document returns initial accumulator" do
      node = doc([])

      result =
        PmNode.fold_descendants(node, :untouched, fn _child, _pos, _parent, _index, acc ->
          acc
        end)

      assert result == :untouched
    end
  end

  # ── fold_nodes_between ───────────────────────────────────────────────

  describe "fold_nodes_between" do
    test "threads accumulator before callback and supports :skip, :halt, and start_pos" do
      node = doc([para([txt("foo")]), para([txt("bar")])])

      collected =
        PmNode.fold_nodes_between(node, 0, node.content.size, [], fn child, pos, _p, _i, acc ->
          [{child.type.name, pos} | acc]
        end)

      assert Enum.reverse(collected) == [
               {"paragraph", 0},
               {"text", 1},
               {"paragraph", 5},
               {"text", 6}
             ]

      shifted =
        PmNode.fold_nodes_between(
          node,
          0,
          5,
          [],
          fn child, pos, _p, _i, acc ->
            {:skip, [{child.type.name, pos} | acc]}
          end,
          10
        )

      assert Enum.reverse(shifted) == [{"paragraph", 10}]
    end
  end

  # ── node_at ──────────────────────────────────────────────────────────

  describe "node_at" do
    test "finds text node at offset" do
      node = doc([para([txt("hello")])])
      # Position 1 is inside the paragraph, at the text node
      result = PmNode.node_at(node, 1)
      assert result.type.name == "text"
      assert result.text == "hello"
    end

    test "finds block node" do
      node = doc([para([txt("hello")])])
      result = PmNode.node_at(node, 0)
      assert result.type.name == "paragraph"
    end

    test "returns nil for invalid position" do
      node = doc([para([txt("hello")])])
      result = PmNode.node_at(node, 100)
      assert result == nil
    end

    test "deeply nested node" do
      node = doc([blockquote_node([para([txt("deep")])])])
      # Position 2 is inside blockquote > paragraph, at the text node
      result = PmNode.node_at(node, 2)
      assert result.type.name == "text"
      assert result.text == "deep"
    end

    test "leaf node position" do
      node = doc([para([txt("a"), img_node(), txt("b")])])
      # Position 0 = paragraph, position 1 = text "a" (offset 0)
      # "a" has size 1, so img is at position 2
      result = PmNode.node_at(node, 2)
      assert result.type.name == "image"
    end

    test "position 0 returns first child" do
      node = doc([para([txt("first")]), para([txt("second")])])
      result = PmNode.node_at(node, 0)
      assert result.type.name == "paragraph"
    end
  end

  # ── child_after / child_before ────────────────────────────────────────

  describe "child_after" do
    test "returns child after position" do
      node = doc([para([txt("a")]), para([txt("b")])])
      # Position 0: first child starts there
      {child, index, offset} = PmNode.child_after(node, 0)
      assert child.type.name == "paragraph"
      assert index == 0
      assert offset == 0
    end

    test "returns child after middle position" do
      node = doc([para([txt("a")]), para([txt("b")])])
      # Position 3 = after first para (size 3)
      {child, index, offset} = PmNode.child_after(node, 3)
      assert child.type.name == "paragraph"
      assert index == 1
      assert offset == 3
    end

    test "at end of content returns nil child" do
      node = doc([para([txt("a")])])
      # Position 3 = end of content (para size = 2 + 1 = 3)
      {child, index, offset} = PmNode.child_after(node, 3)
      assert child == nil
      assert index == 1
      assert offset == 3
    end

    test "inside a text node" do
      node = para([txt("hello")])
      # Position 2 is inside the text node "hello"
      {child, index, offset} = PmNode.child_after(node, 2)
      assert child.type.name == "text"
      assert child.text == "hello"
      assert index == 0
      assert offset == 0
    end
  end

  describe "child_before" do
    test "returns nil for position 0" do
      node = doc([para([txt("a")])])
      {child, index, offset} = PmNode.child_before(node, 0)
      assert child == nil
      assert index == 0
      assert offset == 0
    end

    test "returns child before position" do
      node = doc([para([txt("a")]), para([txt("b")])])
      # Position 3 = end of first para
      {child, index, offset} = PmNode.child_before(node, 3)
      assert child.type.name == "paragraph"
      assert index == 0
      assert offset == 0
    end

    test "at end of content" do
      node = doc([para([txt("a")]), para([txt("b")])])
      # Total content size = 3 + 3 = 6
      {child, index, offset} = PmNode.child_before(node, 6)
      assert child.type.name == "paragraph"
      assert index == 1
      assert offset == 3
    end

    test "between two block nodes" do
      node = doc([para([txt("a")]), para([txt("b")]), para([txt("c")])])
      # Position 3 = boundary between first and second para
      {child, index, offset} = PmNode.child_before(node, 3)
      assert child.type.name == "paragraph"
      assert index == 0
      assert offset == 0
    end
  end

  # ── range_has_mark ───────────────────────────────────────────────────

  describe "range_has_mark" do
    test "finds mark in range" do
      node = doc([para([txt("plain"), txt("bold", [strong_mark()])])])
      mark = strong_mark()
      assert PmNode.range_has_mark(node, 0, node.content.size, mark)
    end

    test "does not find missing mark" do
      node = doc([para([txt("plain")])])
      mark = em_mark()
      refute PmNode.range_has_mark(node, 0, node.content.size, mark)
    end

    test "returns false for empty range" do
      node = doc([para([txt("bold", [strong_mark()])])])
      mark = strong_mark()
      refute PmNode.range_has_mark(node, 0, 0, mark)
    end

    test "search by mark type (not mark instance)" do
      node = doc([para([txt("bold", [strong_mark()])])])
      assert PmNode.range_has_mark(node, 0, node.content.size, %{name: "strong"})
    end

    test "partial range that doesn't include the mark" do
      # "plain" (5 chars) then "bold" (4 chars) with strong
      # In the paragraph: plain occupies positions 1..6, bold occupies 6..10
      # Doc positions: para open at 0, text starts at 1
      node = doc([para([txt("plain"), txt("bold", [strong_mark()])])])
      # Only search within the "plain" text range (positions 0..6)
      refute PmNode.range_has_mark(node, 0, 6, strong_mark())
    end

    test "nested content with marks" do
      node =
        doc([
          blockquote_node([
            para([txt("emphasized", [em_mark()])])
          ])
        ])

      assert PmNode.range_has_mark(node, 0, node.content.size, em_mark())
    end
  end

  # ── has_markup ───────────────────────────────────────────────────────

  describe "has_markup" do
    test "matches type" do
      node = para([txt("hi")])
      assert PmNode.has_markup(node, para_type())
    end

    test "does not match different type" do
      node = para([txt("hi")])
      refute PmNode.has_markup(node, doc_type())
    end

    test "checks attributes" do
      node = heading(2, [txt("hi")])
      assert PmNode.has_markup(node, heading_type(2), %{"level" => 2})
      refute PmNode.has_markup(node, heading_type(1), %{"level" => 1})
    end

    test "checks marks" do
      marks = [em_mark()]
      node = para([txt("hi")], marks)
      assert PmNode.has_markup(node, para_type(), nil, marks)
      refute PmNode.has_markup(node, para_type(), nil, [strong_mark()])
    end
  end

  # ── resolve, slice, and from_json ────────────────────────────────────

  describe "resolve, slice, and from_json" do
    test "resolve works" do
      node = doc([para([txt("hello")])])
      resolved = PmNode.resolve(node, 0)
      assert resolved.pos == 0
      assert resolved.depth == 0
    end

    test "slice is implemented" do
      node = doc([para([txt("hello")])])

      slice = PmNode.slice(node, 0, 0)
      assert slice.content.size == 0
      assert slice.open_start == 0
      assert slice.open_end == 0
    end

    test "slice returns content for non-empty range" do
      node = doc([para([txt("hello")])])

      slice = PmNode.slice(node, 1, 6)
      assert slice.content.size == 5
    end

    test "from_json raises on nil input" do
      assert_raise RuntimeError, ~r/Invalid input/, fn ->
        PmNode.from_json(%{nodes: %{}, marks: %{}}, nil)
      end
    end
  end

  describe "nil content, spec keys, boundary, and escaping edge cases" do
    test "Schema.text node and text node with content: nil work across all Node accessors" do
      schema = ProsemirrorEx.TestHelpers.test_schema()
      schema_t = ProsemirrorEx.Model.Schema.text(schema, "hello")
      assert schema_t.content == Fragment.empty()
      t = %{schema_t | content: nil}

      assert PmNode.node_size(t) == 5
      assert PmNode.child_count(t) == 0
      assert PmNode.children(t) == []
      assert PmNode.maybe_child(t, 0) == nil
      assert PmNode.first_child(t) == nil
      assert PmNode.last_child(t) == nil
      assert PmNode.for_each(t, fn _, _, _ -> flunk("should not iterate") end) == :ok

      assert PmNode.nodes_between(t, 0, 5, fn _, _, _, _ -> flunk("should not iterate") end) ==
               :ok

      assert PmNode.descendants(t, fn _, _, _, _ -> flunk("should not iterate") end) == :ok
      assert PmNode.fold_nodes_between(t, 0, 5, :ok, fn _, _, _, _, acc -> acc end) == :ok
      assert PmNode.fold_descendants(t, :ok, fn _, _, _, _, acc -> acc end) == :ok
      assert PmNode.text_between(t, 1, 4) == "ell"
      assert PmNode.child_after(t, 0) == {nil, 0, 0}
      assert PmNode.child_before(t, 0) == {nil, 0, 0}
      assert PmNode.copy(t) == t
      assert PmNode.copy(t, nil) == t
    end

    test "supports string and atom spec keys for leafText and toDebugString and nil spec" do
      str_leaf_type = %{
        name: "str_leaf",
        is_leaf: true,
        is_text: false,
        is_block: true,
        is_inline: false,
        spec: %{
          "leafText" => fn _n -> "[str-leaf]" end,
          "toDebugString" => fn _n -> "<str-leaf>" end
        }
      }

      bin_leaf_type = %{str_leaf_type | spec: %{"leafText" => "[bin-leaf]"}}
      nil_spec_type = %{str_leaf_type | spec: nil}

      n1 = %PmNode{type: str_leaf_type, attrs: %{}, marks: []}
      n2 = %PmNode{type: bin_leaf_type, attrs: %{}, marks: []}
      n3 = %PmNode{type: nil_spec_type, attrs: %{}, marks: []}

      assert PmNode.text_content(n1) == "[str-leaf]"
      assert PmNode.debug_string(n1) == "<str-leaf>"
      assert PmNode.text_content(n2) == "[bin-leaf]"
      assert PmNode.text_content(n3) == ""
      assert PmNode.debug_string(n3) == "str_leaf"
    end

    test "cut, text_between, slice, mark(nil), replace(nil), can_replace with start/end_val, and escape_string" do
      t = txt("hello")
      assert PmNode.cut(t, 4, 2).text == ""
      assert PmNode.text_between(t, 4, 2) == ""

      p_node = para([t])
      assert PmNode.cut(p_node, 4, 2).content.size == 0
      assert PmNode.text_between(p_node, 4, 2) == ""

      d = doc([p_node])
      empty_slice = PmNode.slice(d, 5, 2)
      assert ProsemirrorEx.Model.Slice.eq(empty_slice, ProsemirrorEx.Model.Slice.empty())

      marked = txt("hi", [em_mark()])
      unmarked = PmNode.mark(marked, nil)
      assert unmarked.marks == []

      {d2, _} = ProsemirrorEx.TestHelpers.doc([ProsemirrorEx.TestHelpers.p(["abc"])])
      replaced = PmNode.replace(d2, 2, nil, ProsemirrorEx.Model.Node.slice(d2, 1, 2))
      assert PmNode.text_content(replaced) == "aabc"

      schema = ProsemirrorEx.TestHelpers.test_schema()
      {d3, _} = ProsemirrorEx.TestHelpers.doc([ProsemirrorEx.TestHelpers.p(["ok"])])
      p_new = ProsemirrorEx.Model.Schema.node(schema, "paragraph")
      bad_text = ProsemirrorEx.Model.Schema.text(schema, "bad")
      frag = Fragment.from_array([bad_text, p_new])
      refute PmNode.can_replace(d3, 0, 1, frag, 0, 1)
      assert PmNode.can_replace(d3, 0, 1, frag, 1, 2)

      ctrl = txt("a\b\f\x01z")
      assert PmNode.debug_string(ctrl) == "\"a\\b\\f\\u0001z\""
    end
  end

  describe "check/1 and validate/1 structural text and leaf invariants" do
    test "rejects non-text node with :text, text node with nil/invalid UTF-8/bad text_size/content, and leaf node with content" do
      schema = ProsemirrorEx.Schema.Basic.schema()

      non_text_with_text = %PmNode{
        type: schema.nodes["paragraph"],
        attrs: %{},
        marks: [],
        text: "hello"
      }

      assert {:error, msg} = PmNode.validate(non_text_with_text)
      assert msg =~ "cannot have text"
      assert_raise RuntimeError, ~r/cannot have text/, fn -> PmNode.check(non_text_with_text) end

      nil_text = %PmNode{
        type: schema.nodes["text"],
        attrs: %{},
        marks: [],
        text: nil
      }

      assert {:error, msg} = PmNode.validate(nil_text)
      assert msg =~ "binary text"
      assert_raise RuntimeError, ~r/binary text/, fn -> PmNode.check(nil_text) end

      invalid_utf8 = %PmNode{
        type: schema.nodes["text"],
        attrs: %{},
        marks: [],
        text: <<0xFF, 0xFE>>
      }

      assert {:error, msg} = PmNode.validate(invalid_utf8)
      assert msg =~ "invalid UTF-8"
      assert_raise RuntimeError, ~r/invalid UTF-8/, fn -> PmNode.check(invalid_utf8) end

      bad_text_size = %PmNode{
        type: schema.nodes["text"],
        attrs: %{},
        marks: [],
        text: "😀",
        text_size: 1
      }

      assert {:error, msg} = PmNode.validate(bad_text_size)
      assert msg =~ "text_size"
      assert_raise RuntimeError, ~r/text_size/, fn -> PmNode.check(bad_text_size) end

      text_with_content = %PmNode{
        type: schema.nodes["text"],
        attrs: %{},
        marks: [],
        text: "hello",
        text_size: 5,
        content: Fragment.from(ProsemirrorEx.Model.Schema.text(schema, "nested"))
      }

      assert {:error, msg} = PmNode.validate(text_with_content)
      assert msg =~ "cannot have content"

      assert_raise RuntimeError, ~r/cannot have content/, fn ->
        PmNode.check(text_with_content)
      end

      leaf_with_nonzero_size = %PmNode{
        type: schema.nodes["horizontal_rule"],
        attrs: %{},
        marks: [],
        content: %Fragment{content: [], size: 1}
      }

      assert {:error, msg} = PmNode.validate(leaf_with_nonzero_size)
      assert msg =~ "cannot have content"

      assert_raise RuntimeError, ~r/cannot have content/, fn ->
        PmNode.check(leaf_with_nonzero_size)
      end

      # Valid text node with matching UTF-16 text_size passes
      valid_emoji = ProsemirrorEx.Model.Schema.text(schema, "😀")
      assert {:ok, ^valid_emoji} = PmNode.validate(valid_emoji)
      assert :ok == PmNode.check(valid_emoji)
    end
  end

  # ── Helpers ──────────────────────────────────────────────────────────

  describe "C1 UTF-16 surrogate cut guard & @enforce_keys" do
    test "Node.cut/3 raises ReplaceError instead of creating empty text node at mid-surrogate offsets" do
      emoji = txt("😀")

      assert_raise ProsemirrorEx.Model.ReplaceError, ~r/surrogate pair/, fn ->
        PmNode.cut(emoji, 0, 1)
      end

      assert_raise ProsemirrorEx.Model.ReplaceError, ~r/surrogate pair/, fn ->
        PmNode.cut(emoji, 1, 2)
      end

      mixed = txt("a😀b")

      assert_raise ProsemirrorEx.Model.ReplaceError, ~r/surrogate pair/, fn ->
        PmNode.cut(mixed, 0, 2)
      end

      assert_raise ProsemirrorEx.Model.ReplaceError, ~r/surrogate pair/, fn ->
        PmNode.cut(mixed, 2, 4)
      end

      # Valid boundaries around emoji succeed
      assert PmNode.cut(mixed, 1, 3).text == "😀"
      assert PmNode.cut(mixed, 1, 3).text_size == 2
      assert PmNode.cut(emoji, 0, 2) == emoji
    end

    test "Model structs enforce required keys" do
      assert_raise ArgumentError, fn -> struct!(PmNode, []) end
      assert_raise ArgumentError, fn -> struct!(Mark, []) end
      assert_raise ArgumentError, fn -> struct!(ProsemirrorEx.Model.Slice, []) end
      assert_raise ArgumentError, fn -> struct!(ProsemirrorEx.Model.NodeRange, []) end
    end
  end

  defp collect_nodes_between(node, from, to) do
    ref = make_ref()
    me = self()

    PmNode.nodes_between(node, from, to, fn child, pos, parent, index ->
      send(me, {ref, {child, pos, parent, index}})
      true
    end)

    collect_messages(ref)
  end

  defp collect_descendants(node) do
    ref = make_ref()
    me = self()

    PmNode.descendants(node, fn child, pos, parent, index ->
      send(me, {ref, {child, pos, parent, index}})
      true
    end)

    collect_messages(ref)
  end

  defp collect_messages(ref) do
    receive do
      {^ref, msg} -> [msg | collect_messages(ref)]
    after
      0 -> []
    end
  end
end
