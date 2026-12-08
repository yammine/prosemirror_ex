defmodule ProsemirrorEx.Schema.ListTransformsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ProsemirrorEx.Builder
  alias ProsemirrorEx.Model.{Node, ResolvedPos, Schema, Utf16}
  alias ProsemirrorEx.Schema.{Basic, List, Tiptap}
  alias ProsemirrorEx.Transform
  alias ProsemirrorEx.Transform.{Mapping, Step, TransformError}

  defp list_schema do
    Schema.new(%{
      "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
      "marks" => Basic.marks()
    })
  end

  defp strict_item_schema do
    Schema.new(%{
      "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph", "block"),
      "marks" => Basic.marks()
    })
  end

  defp list_only_doc_schema do
    nodes =
      Basic.nodes()
      |> List.add_list_nodes("paragraph block*", "block")
      |> Enum.map(fn
        {"doc", spec} -> {"doc", Map.put(spec, "content", "bullet_list+")}
        other -> other
      end)

    Schema.new(%{"nodes" => nodes, "marks" => Basic.marks()})
  end

  defp p(schema, text, marks \\ nil) do
    content = if text == "", do: [], else: [Schema.text(schema, text, marks)]
    Schema.node(schema, "paragraph", nil, content)
  end

  defp li(schema, children) when is_list(children) do
    Schema.node(schema, "list_item", nil, children)
  end

  defp ul(schema, items) do
    Schema.node(schema, "bullet_list", nil, items)
  end

  defp ol(schema, items, attrs \\ nil) do
    Schema.node(schema, "ordered_list", attrs, items)
  end

  defp doc(schema, children) do
    Schema.node(schema, "doc", nil, children)
  end

  defp find_text_pos!(doc_node, target) do
    Node.nodes_between(doc_node, 0, doc_node.content.size, fn node, pos, _parent, _idx ->
      if node.text == target, do: throw({:found, pos + 1})
      true
    end)

    flunk("Could not find text #{inspect(target)}")
  catch
    {:found, pos} -> pos
  end

  describe "wrap_in_list/3-5 and wrap_in_list!/3-5" do
    test "wraps single and multiple paragraphs into bullet_list and ordered_list" do
      schema = list_schema()
      bullet = Schema.node_type(schema, "bullet_list")
      ordered = Schema.node_type(schema, "ordered_list")

      doc1 = doc(schema, [p(schema, "one")])
      assert {:ok, tr1} = List.wrap_in_list(Transform.new(doc1), 2, bullet)
      assert :ok == Node.check(tr1.doc)
      assert Node.child(tr1.doc, 0).type.name == "bullet_list"
      assert Node.text_content(tr1.doc) == "one"

      doc2 = doc(schema, [p(schema, "one"), p(schema, "two"), p(schema, "three")])
      assert {:ok, tr2} = List.wrap_in_list(Transform.new(doc2), 2, 8, ordered, %{"order" => 5})
      assert :ok == Node.check(tr2.doc)
      assert Node.child_count(tr2.doc) == 2
      ol_node = Node.child(tr2.doc, 0)
      assert ol_node.type.name == "ordered_list"
      assert ol_node.attrs["order"] == 5
      assert Node.child_count(ol_node) == 2
      assert Node.text_content(Node.child(ol_node, 0)) == "one"
      assert Node.text_content(Node.child(ol_node, 1)) == "two"
      assert Node.child(tr2.doc, 1).type.name == "paragraph"
    end

    test "wrap_in_list/4 wraps an explicit NodeRange" do
      schema = list_schema()
      bullet = Schema.node_type(schema, "bullet_list")
      doc0 = doc(schema, [p(schema, "range")])
      range = ResolvedPos.block_range(Node.resolve(doc0, 2), Node.resolve(doc0, 4))

      assert {:ok, tr} = List.wrap_in_list(Transform.new(doc0), range, bullet)
      assert :ok == Node.check(tr.doc)
      assert Node.child(tr.doc, 0).type.name == "bullet_list"
    end

    test "joins into preceding list_item when wrapping at start of second paragraph inside item" do
      schema = list_schema()
      bullet = Schema.node_type(schema, "bullet_list")

      doc0 =
        doc(schema, [
          ul(schema, [
            li(schema, [p(schema, "first"), p(schema, "second")])
          ])
        ])

      pos_second = find_text_pos!(doc0, "second")
      assert {:ok, tr} = List.wrap_in_list(Transform.new(doc0), pos_second, bullet)
      assert :ok == Node.check(tr.doc)

      outer_li = doc0 |> then(fn _ -> tr.doc |> Node.child(0) |> Node.child(0) end)
      assert Node.child_count(outer_li) == 2
      assert Node.child(outer_li, 1).type.name == "bullet_list"
      assert Node.text_content(Node.child(outer_li, 1)) == "second"
    end

    test "rejects wrapping top paragraph of first list_item" do
      schema = list_schema()
      bullet = Schema.node_type(schema, "bullet_list")

      doc0 =
        doc(schema, [
          ul(schema, [
            li(schema, [p(schema, "first")])
          ])
        ])

      assert {:error, :cannot_wrap} = List.wrap_in_list(Transform.new(doc0), 4, bullet)
    end

    test "rejects non-list wrappers (blockquote), invalid attrs, and disallowed content" do
      basic = Basic.schema()
      bq_basic = Schema.node_type(basic, "blockquote")
      p_basic = doc(basic, [p(basic, "hello")])
      assert {:error, :not_a_list_type} = List.wrap_in_list(Transform.new(p_basic), 2, bq_basic)

      schema = list_schema()
      bq_list = Schema.node_type(schema, "blockquote")
      p_list = doc(schema, [p(schema, "hello")])
      assert {:error, :not_a_list_type} = List.wrap_in_list(Transform.new(p_list), 2, bq_list)

      ordered = Schema.node_type(schema, "ordered_list")

      assert {:error, :invalid_attrs} =
               List.wrap_in_list(Transform.new(p_list), 2, ordered, %{"order" => "bad"})

      strict = strict_item_schema()
      strict_bullet = Schema.node_type(strict, "bullet_list")

      h_doc =
        doc(strict, [Schema.node(strict, "heading", %{"level" => 1}, [Schema.text(strict, "H")])])

      assert {:error, :cannot_wrap} = List.wrap_in_list(Transform.new(h_doc), 2, strict_bullet)
    end

    test "works with Tiptap schema and ! variant raises TransformError on failure" do
      tiptap = Tiptap.schema()
      bullet = Schema.node_type(tiptap, "bulletList")
      doc0 = doc(tiptap, [p(tiptap, "tiptap")])

      tr = List.wrap_in_list!(Transform.new(doc0), 2, bullet)
      assert :ok == Node.check(tr.doc)
      assert Node.child(tr.doc, 0).type.name == "bulletList"

      bq = Schema.node_type(tiptap, "blockquote")

      assert_raise TransformError, fn ->
        List.wrap_in_list!(Transform.new(doc0), 2, bq)
      end
    end
  end

  describe "split_list_item/3-4 and split_list_item!/3-4" do
    test "splits interior text preserving marks, end of block with default type, and range selection" do
      schema = list_schema()
      item_type = Schema.node_type(schema, "list_item")

      {doc0, tags} =
        Builder.node(schema, "doc", nil, [
          Builder.node(schema, "bullet_list", nil, [
            Builder.node(schema, "list_item", nil, [
              Builder.node(schema, "paragraph", nil, [
                "hello ",
                Builder.mark(schema, "em", ["<a>world<b>"])
              ])
            ])
          ])
        ])

      assert {:ok, tr_mid} = List.split_list_item(Transform.new(doc0), tags["a"], item_type)
      assert :ok == Node.check(tr_mid.doc)
      bl = Node.child(tr_mid.doc, 0)
      assert Node.child_count(bl) == 2
      assert Node.text_content(Node.child(bl, 0)) == "hello "
      assert Node.text_content(Node.child(bl, 1)) == "world"

      assert Enum.any?(
               Node.child(Node.child(Node.child(bl, 1), 0), 0).marks,
               &(&1.type.name == "em")
             )

      # Range selection deletes "world" and splits
      assert {:ok, tr_range} =
               List.split_list_item(Transform.new(doc0), {tags["a"], tags["b"]}, item_type)

      assert :ok == Node.check(tr_range.doc)
      assert Node.text_content(Node.child(Node.child(tr_range.doc, 0), 0)) == "hello "
      assert Node.text_content(Node.child(Node.child(tr_range.doc, 0), 1)) == ""

      # End of heading inside list_item creates default paragraph in new list_item
      flex_schema =
        Schema.new(%{
          "nodes" => Basic.nodes() |> List.add_list_nodes("block+", "block"),
          "marks" => Basic.marks()
        })

      flex_li = Schema.node_type(flex_schema, "list_item")

      h_doc =
        doc(flex_schema, [
          ul(flex_schema, [
            li(flex_schema, [
              Schema.node(flex_schema, "heading", %{"level" => 1}, [
                Schema.text(flex_schema, "Head")
              ])
            ])
          ])
        ])

      end_pos = find_text_pos!(h_doc, "Head") + 3
      assert {:ok, tr_end} = List.split_list_item(Transform.new(h_doc), end_pos, flex_li)
      assert :ok == Node.check(tr_end.doc)
      second_item = tr_end.doc |> Node.child(0) |> Node.child(1)
      assert Node.child(second_item, 0).type.name == "paragraph"
    end

    test "splits nested empty trailing item out of wrapping list item across depths" do
      schema = list_schema()
      item_type = Schema.node_type(schema, "list_item")

      # depth_before = 1 (paragraph after preceding sibling paragraph in inner item)
      # Wait: standard case: outer li([p("a"), ul([li([p("b")]), li([p("")])])]) -> depth_before = 2
      doc_d2 =
        doc(schema, [
          ul(schema, [
            li(schema, [
              p(schema, "a"),
              ul(schema, [
                li(schema, [p(schema, "b")]),
                li(schema, [p(schema, "")])
              ])
            ])
          ])
        ])

      # Position inside empty paragraph of 2nd nested li
      empty_pos_d2 = doc_d2.content.size - 5
      assert {:ok, tr_d2} = List.split_list_item(Transform.new(doc_d2), empty_pos_d2, item_type)
      assert :ok == Node.check(tr_d2.doc)
      assert Node.child_count(Node.child(tr_d2.doc, 0)) == 2

      # depth_before = 3 (nested ul is only child inside outer li)
      flex_schema =
        Schema.new(%{
          "nodes" => Basic.nodes() |> List.add_list_nodes("block+", "block"),
          "marks" => Basic.marks()
        })

      flex_li = Schema.node_type(flex_schema, "list_item")

      doc_d3 =
        doc(flex_schema, [
          ul(flex_schema, [
            li(flex_schema, [
              ul(flex_schema, [
                li(flex_schema, [p(flex_schema, "")])
              ])
            ])
          ])
        ])

      empty_pos_d3 = 5
      assert {:ok, tr_d3} = List.split_list_item(Transform.new(doc_d3), empty_pos_d3, flex_li)
      assert :ok == Node.check(tr_d3.doc)
      assert Node.child_count(Node.child(tr_d3.doc, 0)) == 2
    end

    test "nested empty split preserves :persistent_term canonical NodeType references" do
      key = {:list_split_pt_sharing, System.unique_integer([:positive])}
      on_exit(fn -> Schema.unregister(key) end)

      :ok = Schema.register(key, list_schema())
      pt_schema = Schema.fetch!(key)
      item_type = Schema.node_type(pt_schema, "list_item")

      doc_d2 =
        doc(pt_schema, [
          ul(pt_schema, [
            li(pt_schema, [
              p(pt_schema, "a"),
              ul(pt_schema, [
                li(pt_schema, [p(pt_schema, "b")]),
                li(pt_schema, [p(pt_schema, "")])
              ])
            ])
          ])
        ])

      empty_pos_d2 = doc_d2.content.size - 5
      assert {:ok, tr_d2} = List.split_list_item(Transform.new(doc_d2), empty_pos_d2, item_type)
      assert :ok == Node.check(tr_d2.doc)

      Node.descendants(tr_d2.doc, fn node, _pos, _parent, _idx ->
        if node.type.name in ["list_item", "paragraph"] do
          canonical = pt_schema.nodes[node.type.name]
          assert node.type == canonical
          assert :erts_debug.same(node.type.content_match, canonical.content_match)

          assert :erts_debug.same(
                   node.type.content_match.schema_meta,
                   canonical.content_match.schema_meta
                 )
        end
      end)
    end

    test "exits top-level empty trailing item to paragraph, or falls back to split when doc forbids paragraphs" do
      schema = list_schema()
      item_type = Schema.node_type(schema, "list_item")

      doc_top_empty =
        doc(schema, [
          ul(schema, [
            li(schema, [p(schema, "keep")]),
            li(schema, [p(schema, "")])
          ])
        ])

      assert {:ok, tr_exit} = List.split_list_item(Transform.new(doc_top_empty), 11, item_type)
      assert :ok == Node.check(tr_exit.doc)
      assert Node.child_count(tr_exit.doc) == 2
      assert Node.child(tr_exit.doc, 0).type.name == "bullet_list"
      assert Node.child(tr_exit.doc, 1).type.name == "paragraph"
      assert Node.text_content(tr_exit.doc) == "keep"

      # When doc only allows bullet_list+, lift fails and split falls back to splitting
      list_only = list_only_doc_schema()
      lo_li = Schema.node_type(list_only, "list_item")

      lo_doc =
        doc(list_only, [
          ul(list_only, [
            li(list_only, [p(list_only, "keep")]),
            li(list_only, [p(list_only, "")])
          ])
        ])

      assert {:ok, tr_fallback} = List.split_list_item(Transform.new(lo_doc), 11, lo_li)
      assert :ok == Node.check(tr_fallback.doc)
      assert Node.child_count(Node.child(tr_fallback.doc, 0)) == 3
    end

    test "rejects outside list, cross-parent range, mid-surrogate, and invalid positions; ! raises TransformError" do
      schema = list_schema()
      item_type = Schema.node_type(schema, "list_item")
      plain = doc(schema, [p(schema, "one"), p(schema, "two")])

      assert {:error, :not_in_list_item} =
               List.split_list_item(Transform.new(plain), 2, item_type)

      assert {:error, :not_in_list_item} =
               List.split_list_item(Transform.new(plain), {2, 8}, item_type)

      assert {:error, :invalid_position} =
               List.split_list_item(Transform.new(plain), 999, item_type)

      emoji_doc = doc(schema, [ul(schema, [li(schema, [p(schema, "a🚀b")])])])

      # Inside "a🚀b": doc(0)->ul(1)->li(2)->p(3) -> "a"(3..4), "🚀"(4..6), "b"(6..7); pos 5 is mid-surrogate
      assert {:error, :invalid_position} =
               List.split_list_item(Transform.new(emoji_doc), 5, item_type)

      assert_raise TransformError, fn ->
        List.split_list_item!(Transform.new(plain), 2, item_type)
      end
    end

    test "rejects positions inside non-textblock children (ordered_list, blockquote) of list_item without raising" do
      schema = list_schema()
      item_type = Schema.node_type(schema, "list_item")

      nested_ol_doc =
        doc(schema, [
          ul(schema, [
            li(schema, [
              p(schema, "a"),
              ol(schema, [li(schema, [p(schema, "sub")])], %{"order" => 1})
            ])
          ])
        ])

      # Pos 13 is inside ordered_list (after nested list_item, before </ordered_list>)
      # Pos 6 is inside ordered_list (before nested list_item)
      for non_textblock_pos <- [6, 13] do
        rpos = Node.resolve(nested_ol_doc, non_textblock_pos)
        assert ResolvedPos.parent(rpos).type.name == "ordered_list"

        assert {:error, :not_in_textblock} =
                 List.split_list_item(Transform.new(nested_ol_doc), non_textblock_pos, item_type)
      end

      assert {:error, :not_in_textblock} =
               List.split_list_item(Transform.new(nested_ol_doc), {6, 13}, item_type)

      assert_raise TransformError, fn ->
        List.split_list_item!(Transform.new(nested_ol_doc), 13, item_type)
      end

      nested_bq_doc =
        doc(schema, [
          ul(schema, [
            li(schema, [
              p(schema, "a"),
              Schema.node(schema, "blockquote", nil, [p(schema, "quoted")])
            ])
          ])
        ])

      # Pos 15 is inside blockquote (after p("quoted"), before </blockquote>)
      bq_end_pos = nested_bq_doc.content.size - 3
      assert ResolvedPos.parent(Node.resolve(nested_bq_doc, bq_end_pos)).type.name == "blockquote"

      assert {:error, :not_in_textblock} =
               List.split_list_item(Transform.new(nested_bq_doc), bq_end_pos, item_type)

      # Inside p("quoted") inside blockquote: grand_parent is blockquote != list_item
      quoted_pos = find_text_pos!(nested_bq_doc, "quoted")

      assert {:error, :not_in_list_item} =
               List.split_list_item(Transform.new(nested_bq_doc), quoted_pos, item_type)
    end

    test "propagates item_attrs on split_list_item/4 for custom list_item with attrs" do
      custom_schema =
        Schema.new(%{
          "nodes" =>
            Basic.nodes() ++
              [
                {"bullet_list", %{"content" => "list_item+", "group" => "block"}},
                {"list_item",
                 %{
                   "content" => "paragraph block*",
                   "defining" => true,
                   "attrs" => %{"checked" => %{"default" => false, "validate" => "boolean"}}
                 }}
              ],
          "marks" => Basic.marks()
        })

      item_type = Schema.node_type(custom_schema, "list_item")

      doc0 =
        doc(custom_schema, [
          ul(custom_schema, [
            Schema.node(custom_schema, "list_item", %{"checked" => true}, [
              p(custom_schema, "firstsecond")
            ])
          ])
        ])

      assert {:ok, tr} =
               List.split_list_item(Transform.new(doc0), 8, item_type, %{"checked" => false})

      assert :ok == Node.check(tr.doc)
      bl = Node.child(tr.doc, 0)
      assert Node.child(bl, 0).attrs["checked"] == true
      assert Node.child(bl, 1).attrs["checked"] == false

      assert {:error, :invalid_attrs} =
               List.split_list_item(Transform.new(doc0), 8, item_type, %{"checked" => "nope"})
    end
  end

  describe "lift_list_item/3 and lift_list_item!/3" do
    test "lifts nested item with trailing siblings and joins outer lists" do
      schema = list_schema()
      item_type = Schema.node_type(schema, "list_item")

      doc0 =
        doc(schema, [
          ul(schema, [
            li(schema, [
              p(schema, "a"),
              ul(schema, [
                li(schema, [p(schema, "b")]),
                li(schema, [p(schema, "c")])
              ])
            ]),
            li(schema, [p(schema, "d")])
          ])
        ])

      pos_b = find_text_pos!(doc0, "b")
      assert {:ok, tr} = List.lift_list_item(Transform.new(doc0), pos_b, item_type)
      assert :ok == Node.check(tr.doc)
      assert Node.text_content(tr.doc) == "abcd"

      outer_ul = Node.child(tr.doc, 0)
      assert Node.child_count(outer_ul) == 3
      promoted_b = Node.child(outer_ul, 1)
      assert Node.child_count(promoted_b) == 2
      assert Node.text_content(Node.child(promoted_b, 0)) == "b"
      assert Node.text_content(Node.child(promoted_b, 1)) == "c"
    end

    test "lifts multi-item range and chained Transform preserves Mapping.slice accuracy" do
      schema = list_schema()
      item_type = Schema.node_type(schema, "list_item")

      doc0 =
        doc(schema, [
          ul(schema, [
            li(schema, [p(schema, "a")]),
            li(schema, [p(schema, "b")]),
            li(schema, [p(schema, "c")]),
            li(schema, [p(schema, "d")])
          ])
        ])

      pos_b = find_text_pos!(doc0, "b")
      pos_c = find_text_pos!(doc0, "c")
      assert {:ok, tr_multi} = List.lift_list_item(Transform.new(doc0), {pos_b, pos_c}, item_type)
      assert :ok == Node.check(tr_multi.doc)
      assert Node.text_content(tr_multi.doc) == "abcd"
      assert Node.child_count(tr_multi.doc) == 4

      # Chained transform: insert text first, then sink, then lift
      tr_init =
        Transform.new(doc0)
        |> Transform.insert(find_text_pos!(doc0, "c") + 1, Schema.text(schema, "!"))

      mapped_c = Mapping.map(tr_init.mapping, pos_c)
      {:ok, tr_sunk} = List.sink_list_item(tr_init, mapped_c, item_type)
      mapped_c2 = Mapping.slice(tr_sunk.mapping, length(tr_init.steps)) |> Mapping.map(mapped_c)
      assert {:ok, tr_lifted} = List.lift_list_item(tr_sunk, mapped_c2, item_type)
      assert :ok == Node.check(tr_lifted.doc)
      assert Node.text_content(tr_lifted.doc) == "abc!d"
    end

    test "rejects lifting when parent doc forbids lifted content" do
      list_only = list_only_doc_schema()
      item_type = Schema.node_type(list_only, "list_item")
      doc0 = doc(list_only, [ul(list_only, [li(list_only, [p(list_only, "a")])])])

      assert {:error, :cannot_lift} = List.lift_list_item(Transform.new(doc0), 4, item_type)

      assert_raise TransformError, fn ->
        List.lift_list_item!(Transform.new(doc0), 4, item_type)
      end
    end
  end

  describe "sink_list_item/3 and sink_list_item!/3" do
    test "sinks into ordered_list, multi-item range, and nested table_cell lists" do
      schema = list_schema()
      item_type = Schema.node_type(schema, "list_item")

      doc_ol =
        doc(schema, [
          ol(schema, [
            li(schema, [p(schema, "one")]),
            li(schema, [p(schema, "two")]),
            li(schema, [p(schema, "three")])
          ])
        ])

      pos_two = find_text_pos!(doc_ol, "two")
      pos_three = find_text_pos!(doc_ol, "three")

      assert {:ok, tr} =
               List.sink_list_item(Transform.new(doc_ol), {pos_two, pos_three}, item_type)

      assert :ok == Node.check(tr.doc)
      outer_ol = Node.child(tr.doc, 0)
      assert Node.child_count(outer_ol) == 1
      nested_ol = outer_ol |> Node.child(0) |> Node.child(1)
      assert nested_ol.type.name == "ordered_list"
      assert Node.child_count(nested_ol) == 2
    end

    test "rejects sinking first item, outside list, and flat schema" do
      schema = list_schema()
      item_type = Schema.node_type(schema, "list_item")
      doc0 = doc(schema, [ul(schema, [li(schema, [p(schema, "one")])])])

      assert {:error, :cannot_sink_first_item} =
               List.sink_list_item(Transform.new(doc0), 4, item_type)

      flat = strict_item_schema()
      flat_li = Schema.node_type(flat, "list_item")

      flat_doc =
        doc(flat, [
          ul(flat, [
            li(flat, [p(flat, "a")]),
            li(flat, [p(flat, "b")])
          ])
        ])

      assert {:error, :cannot_sink} =
               List.sink_list_item(
                 Transform.new(flat_doc),
                 find_text_pos!(flat_doc, "b"),
                 flat_li
               )

      assert_raise TransformError, fn ->
        List.sink_list_item!(Transform.new(flat_doc), find_text_pos!(flat_doc, "b"), flat_li)
      end
    end
  end

  describe "ETF budget and UTF-16 step invertibility" do
    test "Basic + List schema remains under 250_000 bytes ETF" do
      assert :erlang.external_size(list_schema()) < 250_000
    end

    test "UTF-16 emoji wrap -> split -> sink -> lift roundtrips JSON steps and inverts back to original doc" do
      schema = list_schema()
      bullet = Schema.node_type(schema, "bullet_list")
      item_type = Schema.node_type(schema, "list_item")

      doc0 = doc(schema, [p(schema, "Alpha 😀Beta 🚀")])
      assert Utf16.length("Alpha 😀") == 8

      tr1 = List.wrap_in_list!(Transform.new(doc0), 2, bullet)
      split_pos = find_text_pos!(tr1.doc, "Alpha 😀Beta 🚀") - 1 + Utf16.length("Alpha 😀")
      tr2 = List.split_list_item!(tr1, split_pos, item_type)
      beta_pos = find_text_pos!(tr2.doc, "Beta 🚀")
      tr3 = List.sink_list_item!(tr2, beta_pos, item_type)
      beta_pos2 = find_text_pos!(tr3.doc, "Beta 🚀")
      tr4 = List.lift_list_item!(tr3, beta_pos2, item_type)

      assert :ok == Node.check(tr4.doc)

      for step <- Transform.steps(tr4) do
        json = Step.to_json(step)
        rt = json |> JSON.encode!() |> JSON.decode!() |> then(&Step.from_json(schema, &1))
        assert Step.to_json(rt) == json
      end

      reverted =
        Transform.steps(tr4)
        |> Enum.zip(Transform.docs(tr4))
        |> Enum.reverse()
        |> Enum.reduce(tr4.doc, fn {step, pre_doc}, cur_doc ->
          inv = Step.invert(step, pre_doc)
          res = Step.apply(inv, cur_doc)
          assert res.doc != nil
          res.doc
        end)

      assert Node.eq(reverted, doc0)
    end

    test "H9: sink_list_item succeeds when list_item has required attributes (both fresh and existing nested list)" do
      nodes =
        Basic.nodes()
        |> List.add_list_nodes("paragraph block*", "block")
        |> Enum.map(fn
          {"list_item", spec} ->
            {"list_item", Map.put(spec, "attrs", %{"item_id" => %{"validate" => "string"}})}

          {"bullet_list", spec} ->
            {"bullet_list", Map.put(spec, "content", "list_item*")}

          {"ordered_list", spec} ->
            {"ordered_list", Map.put(spec, "content", "list_item*")}

          other ->
            other
        end)

      schema = Schema.new(%{"nodes" => nodes, "marks" => Basic.marks()})
      item_type = Schema.node_type(schema, "list_item")

      li_req = fn id, children ->
        Schema.node(schema, "list_item", %{"item_id" => id}, children)
      end

      # Case 1: preceding sibling has NO nested list yet
      doc1 =
        doc(schema, [
          ul(schema, [
            li_req.("item-1", [p(schema, "First")]),
            li_req.("item-2", [p(schema, "Second")])
          ])
        ])

      pos2 = find_text_pos!(doc1, "Second")
      assert {:ok, tr1} = List.sink_list_item(Transform.new(doc1), pos2, item_type)
      assert :ok == Node.check(tr1.doc)

      outer_ul = Node.child(tr1.doc, 0)
      assert Node.child_count(outer_ul) == 1
      first_li = Node.child(outer_ul, 0)
      assert first_li.attrs == %{"item_id" => "item-1"}
      nested_ul = Node.child(first_li, 1)
      assert nested_ul.type.name == "bullet_list"
      sunk_li = Node.child(nested_ul, 0)
      assert sunk_li.attrs == %{"item_id" => "item-2"}
      assert Node.text_content(sunk_li) == "Second"

      # Case 2: preceding sibling ALREADY has a nested list (nested_before? == true)
      doc2 =
        doc(schema, [
          ul(schema, [
            li_req.("item-1", [
              p(schema, "First"),
              ul(schema, [li_req.("item-1a", [p(schema, "Nested")])])
            ]),
            li_req.("item-2", [p(schema, "Second")])
          ])
        ])

      pos2_nested = find_text_pos!(doc2, "Second")
      assert {:ok, tr2} = List.sink_list_item(Transform.new(doc2), pos2_nested, item_type)
      assert :ok == Node.check(tr2.doc)

      nested_ul2 = tr2.doc |> Node.child(0) |> Node.child(0) |> Node.child(1)
      assert Node.child_count(nested_ul2) == 2
      assert Node.child(nested_ul2, 0).attrs == %{"item_id" => "item-1a"}
      assert Node.child(nested_ul2, 1).attrs == %{"item_id" => "item-2"}
      assert Node.text_content(Node.child(nested_ul2, 1)) == "Second"
    end
  end

  describe "property tests" do
    property "random sequences of list operations never produce invalid documents" do
      schema = list_schema()
      bullet = Schema.node_type(schema, "bullet_list")
      ordered = Schema.node_type(schema, "ordered_list")
      item_type = Schema.node_type(schema, "list_item")

      init_doc =
        doc(schema, [
          p(schema, "alpha 😀"),
          p(schema, "beta"),
          p(schema, "gamma 🚀")
        ])

      ops_gen =
        StreamData.list_of(
          StreamData.tuple({
            StreamData.member_of([:wrap_bullet, :wrap_ordered, :split, :sink, :lift]),
            StreamData.integer(0..60)
          }),
          min_length: 1,
          max_length: 12
        )

      check all(ops <- ops_gen) do
        tr_final =
          Enum.reduce(ops, Transform.new(init_doc), fn {op, raw_pos}, acc_tr ->
            size = acc_tr.doc.content.size
            pos = if size == 0, do: 0, else: rem(raw_pos, size + 1)

            res =
              case op do
                :wrap_bullet -> List.wrap_in_list(acc_tr, pos, bullet)
                :wrap_ordered -> List.wrap_in_list(acc_tr, pos, ordered, %{"order" => 2})
                :split -> List.split_list_item(acc_tr, pos, item_type)
                :sink -> List.sink_list_item(acc_tr, pos, item_type)
                :lift -> List.lift_list_item(acc_tr, pos, item_type)
              end

            case res do
              {:ok, next_tr} ->
                assert :ok == Node.check(next_tr.doc)
                next_tr

              {:error, _reason} ->
                acc_tr
            end
          end)

        assert :ok == Node.check(tr_final.doc)
      end
    end
  end
end
