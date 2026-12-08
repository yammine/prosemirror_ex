defmodule ProsemirrorEx.Transform.DiffTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ProsemirrorEx.Model.{Node, Schema}
  alias ProsemirrorEx.Schema.Basic
  alias ProsemirrorEx.Schema.List, as: SchemaList
  alias ProsemirrorEx.Tables
  alias ProsemirrorEx.Transform

  alias ProsemirrorEx.Transform.{
    AddNodeMarkStep,
    AttrStep,
    Diff,
    DocAttrStep,
    RemoveNodeMarkStep,
    Step
  }

  defp list_schema do
    Schema.new(%{
      "nodes" => Basic.nodes() |> SchemaList.add_list_nodes("paragraph block*", "block"),
      "marks" => Basic.marks()
    })
  end

  defp doc_attr_schema do
    nodes =
      Basic.nodes()
      |> Enum.map(fn
        {"doc", spec} -> {"doc", Map.put(spec, "attrs", %{"title" => %{"default" => ""}})}
        other -> other
      end)

    Schema.new(%{"nodes" => nodes, "marks" => Basic.marks()})
  end

  defp assert_valid_invertible_diff!(schema, doc_a, doc_b, tr) do
    assert Node.check(tr.doc) == :ok
    assert Node.eq(tr.doc, doc_b)

    # Sequential JSON roundtrip replay reproduces doc_b
    replayed =
      Enum.reduce(Transform.steps(tr), doc_a, fn step, cur ->
        rt_step = Step.from_json(schema, Step.to_json(step))
        res = Step.apply(rt_step, cur)
        assert res.doc != nil, "Step failed on replay: #{inspect(res.failed)}"
        res.doc
      end)

    assert Node.eq(replayed, doc_b)

    # Reverse inversion recovers doc_a
    reverted =
      Transform.steps(tr)
      |> Enum.zip(Transform.docs(tr))
      |> Enum.reverse()
      |> Enum.reduce(tr.doc, fn {step, pre_doc}, cur ->
        inv = Step.invert(step, pre_doc)
        res = Step.apply(inv, cur)
        assert res.doc != nil, "Inverted step failed: #{inspect(res.failed)}"
        res.doc
      end)

    assert Node.eq(reverted, doc_a)
  end

  describe "validation and identical documents" do
    test "exported on Transform and Transform.Diff with {:ok, tr} and bang variants" do
      s = Basic.schema()
      doc = Schema.node(s, "doc", nil, [Schema.node(s, "paragraph", nil, [Schema.text(s, "hi")])])

      assert {:ok, tr1} = Transform.diff(doc, doc)
      assert {:ok, tr2} = Diff.diff(doc, doc)
      tr3 = Transform.diff!(doc, doc)
      tr4 = Diff.diff!(doc, doc)

      for tr <- [tr1, tr2, tr3, tr4] do
        assert Transform.steps(tr) == []
        assert Transform.doc_changed?(tr) == false
      end
    end

    test "rejects non-Node inputs, nil schemas, mismatched root types, and incompatible schemas" do
      basic = Basic.schema()
      lists = list_schema()

      doc_basic = Schema.node(basic, "doc", nil, [Schema.node(basic, "paragraph", nil, [])])
      doc_lists = Schema.node(lists, "doc", nil, [Schema.node(lists, "paragraph", nil, [])])
      p_basic = Schema.node(basic, "paragraph", nil, [])

      assert_raise ArgumentError, fn -> Transform.diff!(doc_basic, "not_a_node") end
      assert_raise ArgumentError, fn -> Transform.diff!("not_a_node", doc_basic) end
      assert_raise ArgumentError, fn -> Transform.diff!(doc_basic, doc_lists) end
      assert_raise ArgumentError, fn -> Transform.diff!(doc_basic, p_basic) end
      assert_raise ArgumentError, fn -> Transform.diff!(doc_basic, doc_basic, unknown: true) end

      nil_schema_node = %{doc_basic | type: %{doc_basic.type | schema: nil}}
      assert_raise ArgumentError, fn -> Transform.diff!(nil_schema_node, doc_basic) end

      assert {:error, _} = Transform.diff(doc_basic, "not_a_node")
      assert {:error, _} = Transform.diff("not_a_node", doc_basic)
      assert {:error, _} = Transform.diff(doc_basic, doc_lists)
      assert {:error, _} = Transform.diff(doc_basic, p_basic)
      assert {:error, _} = Transform.diff(doc_basic, doc_basic, unknown: true)
      assert {:error, _} = Transform.diff(nil_schema_node, doc_basic)
      assert {:error, _} = Diff.diff(doc_basic, doc_lists)
    end

    test "rejects schemas differing in content, group, marks, excludes, validate, or topNode while accepting equivalent DOM schemas" do
      base_nodes = Basic.nodes()
      base_marks = Basic.marks()
      s_base = Basic.schema()

      # 1. Differing content expression
      s_content =
        Schema.new(%{
          "nodes" => replace_spec(base_nodes, "doc", &Map.put(&1, "content", "paragraph+")),
          "marks" => base_marks
        })

      # 2. Differing group membership (heading removed from "block")
      s_group =
        Schema.new(%{
          "nodes" => replace_spec(base_nodes, "heading", &Map.delete(&1, "group")),
          "marks" => base_marks
        })

      # 3. Differing allowed marks on paragraph
      s_marks =
        Schema.new(%{
          "nodes" => replace_spec(base_nodes, "paragraph", &Map.put(&1, "marks", "")),
          "marks" => base_marks
        })

      # 4. Differing mark excludes
      s_excludes =
        Schema.new(%{
          "nodes" => base_nodes,
          "marks" => replace_spec(base_marks, "em", &Map.put(&1, "excludes", "_"))
        })

      # 5. Differing attr validate string
      s_validate =
        Schema.new(%{
          "nodes" =>
            replace_spec(base_nodes, "heading", fn spec ->
              put_in(spec, ["attrs", "level", "validate"], "string")
            end),
          "marks" => base_marks
        })

      # 6. Differing topNode name with identical node/mark keys
      top_nodes = base_nodes ++ [{"alt_doc", %{"content" => "block+"}}]

      s_top_a = Schema.new(%{"nodes" => top_nodes, "marks" => base_marks, "topNode" => "doc"})
      s_top_b = Schema.new(%{"nodes" => top_nodes, "marks" => base_marks, "topNode" => "alt_doc"})

      doc_base_p =
        Schema.node(s_base, "doc", nil, [
          Schema.node(s_base, "paragraph", nil, [Schema.text(s_base, "hi")])
        ])

      doc_base_h =
        Schema.node(s_base, "doc", nil, [
          Schema.node(s_base, "heading", %{"level" => 1}, [Schema.text(s_base, "H")])
        ])

      doc_base_em =
        Schema.node(s_base, "doc", nil, [
          Schema.node(s_base, "paragraph", nil, [
            Schema.text(s_base, "hi", [Schema.mark(s_base, "em")])
          ])
        ])

      for {other_schema, target_doc} <- [
            {s_content, doc_base_h},
            {s_group, doc_base_h},
            {s_marks, doc_base_em},
            {s_excludes, doc_base_p},
            {s_validate, doc_base_p}
          ] do
        doc_other =
          Schema.node(other_schema, "doc", nil, [Schema.node(other_schema, "paragraph", nil, [])])

        assert_raise ArgumentError, fn -> Transform.diff!(doc_other, target_doc) end
        assert {:error, _} = Diff.diff(doc_other, target_doc)
      end

      doc_top_a = Schema.node(s_top_a, "doc", nil, [Schema.node(s_top_a, "paragraph", nil, [])])
      doc_top_b = Schema.node(s_top_b, "doc", nil, [Schema.node(s_top_b, "paragraph", nil, [])])
      assert_raise ArgumentError, fn -> Transform.diff!(doc_top_a, doc_top_b) end
      assert {:error, _} = Diff.diff(doc_top_a, doc_top_b)

      # Equivalent Basic.schema() vs Basic.schema(dom: true) succeeds and rebinds to schema_a
      s_dom = Basic.schema(dom: true)

      doc_dom =
        Schema.node(s_dom, "doc", nil, [
          Schema.node(s_dom, "heading", %{"level" => 2}, [Schema.text(s_dom, "Title")]),
          Schema.node(s_dom, "paragraph", nil, [
            Schema.text(s_dom, "hello ", [Schema.mark(s_dom, "em")])
          ])
        ])

      assert {:ok, tr} = Transform.diff(doc_base_p, doc_dom)
      expected_in_base = Node.from_json(s_base, Node.to_json(doc_dom))
      assert_valid_invertible_diff!(s_base, doc_base_p, expected_in_base, tr)
      assert Node.child(tr.doc, 0).type.schema == doc_base_p.type.schema
    end
  end

  describe "attribute, mark, UTF-16, and structural diffs" do
    test "emits DocAttrStep and AttrStep for attribute-only changes" do
      s = doc_attr_schema()

      doc_a =
        Schema.node(s, "doc", %{"title" => "v1"}, [
          Schema.node(s, "heading", %{"level" => 1}, [Schema.text(s, "Title")])
        ])

      doc_b =
        Schema.node(s, "doc", %{"title" => "v2"}, [
          Schema.node(s, "heading", %{"level" => 3}, [Schema.text(s, "Title")])
        ])

      tr = Transform.diff!(doc_a, doc_b)
      steps = Transform.steps(tr)

      assert Enum.any?(steps, &match?(%DocAttrStep{attr: "title", value: "v2"}, &1))
      assert Enum.any?(steps, &match?(%AttrStep{attr: "level", value: 3}, &1))
      assert_valid_invertible_diff!(s, doc_a, doc_b, tr)
    end

    test "reconciles mark-only changes and link attr replacements invertibly" do
      s = Basic.schema()
      em = Schema.mark(s, "em")
      strong = Schema.mark(s, "strong")
      link_a = Schema.mark(s, "link", %{"href" => "https://a.example", "title" => nil})
      link_b = Schema.mark(s, "link", %{"href" => "https://b.example", "title" => nil})

      doc_a =
        Schema.node(s, "doc", nil, [
          Schema.node(s, "paragraph", nil, [
            Schema.text(s, "visit ", []),
            Schema.text(s, "site", [link_a, em])
          ])
        ])

      doc_b =
        Schema.node(s, "doc", nil, [
          Schema.node(s, "paragraph", nil, [
            Schema.text(s, "visit ", [strong]),
            Schema.text(s, "site", [link_b])
          ])
        ])

      tr = Transform.diff!(doc_a, doc_b)
      assert_valid_invertible_diff!(s, doc_a, doc_b, tr)
    end

    test "handles UTF-16 emoji sequences and inline atom nodes without splitting surrogates" do
      mention_spec = %{
        "inline" => true,
        "group" => "inline",
        "atom" => true,
        "attrs" => %{"id" => %{"default" => ""}}
      }

      s =
        Schema.new(%{
          "nodes" => Basic.nodes() ++ [{"mention", mention_spec}],
          "marks" => Basic.marks()
        })

      em = Schema.mark(s, "em")

      doc_a =
        Schema.node(s, "doc", nil, [
          Schema.node(s, "paragraph", nil, [
            Schema.text(s, "Hi 👋🏻 "),
            Schema.node(s, "mention", %{"id" => "u1"}),
            Schema.text(s, " world")
          ])
        ])

      doc_b =
        Schema.node(s, "doc", nil, [
          Schema.node(s, "paragraph", nil, [
            Schema.text(s, "Hi 🚀 "),
            Schema.node(s, "mention", %{"id" => "u1"}, nil, [em]),
            Schema.text(s, " Elixir!")
          ])
        ])

      tr = Transform.diff!(doc_a, doc_b)
      assert_valid_invertible_diff!(s, doc_a, doc_b, tr)
    end

    test "handles deep nested list/blockquote structural transformations in both directions" do
      s = list_schema()

      doc_simple =
        Schema.node(s, "doc", nil, [
          Schema.node(s, "paragraph", nil, [Schema.text(s, "hello")])
        ])

      doc_nested =
        Schema.node(s, "doc", nil, [
          Schema.node(s, "heading", %{"level" => 1}, [Schema.text(s, "Intro")]),
          Schema.node(s, "blockquote", nil, [
            Schema.node(s, "bullet_list", nil, [
              Schema.node(s, "list_item", nil, [
                Schema.node(s, "paragraph", nil, [Schema.text(s, "item 1")])
              ]),
              Schema.node(s, "list_item", nil, [
                Schema.node(s, "paragraph", nil, [Schema.text(s, "item 2")])
              ])
            ])
          ]),
          Schema.node(s, "paragraph", nil, [Schema.text(s, "outro")])
        ])

      tr_fwd = Transform.diff!(doc_simple, doc_nested)
      assert_valid_invertible_diff!(s, doc_simple, doc_nested, tr_fwd)

      tr_bwd = Transform.diff!(doc_nested, doc_simple)
      assert_valid_invertible_diff!(s, doc_nested, doc_simple, tr_bwd)
    end

    test "emits AddNodeMarkStep and RemoveNodeMarkStep for block node mark diffs" do
      nodes =
        Basic.nodes()
        |> Enum.map(fn
          {"doc", spec} -> {"doc", Map.put(spec, "marks", "_")}
          other -> other
        end)

      s = Schema.new(%{"nodes" => nodes, "marks" => Basic.marks()})
      em = Schema.mark(s, "em")
      strong = Schema.mark(s, "strong")

      doc_a =
        Schema.node(s, "doc", nil, [
          Schema.node(s, "paragraph", nil, [Schema.text(s, "keep")], [em])
        ])

      doc_b =
        Schema.node(s, "doc", nil, [
          Schema.node(s, "paragraph", nil, [Schema.text(s, "keep")], [strong])
        ])

      tr = Transform.diff!(doc_a, doc_b)
      steps = Transform.steps(tr)

      assert Enum.any?(steps, &match?(%RemoveNodeMarkStep{}, &1))
      assert Enum.any?(steps, &match?(%AddNodeMarkStep{}, &1))
      assert_valid_invertible_diff!(s, doc_a, doc_b, tr)
    end

    test "diffs Tables documents across row/cell additions and cell content edits" do
      s =
        Schema.new(%{
          "nodes" => Basic.nodes() |> Tables.add_table_nodes(table_group: "block"),
          "marks" => Basic.marks()
        })

      t_a = Tables.create_table(s, 2, 2)
      doc_a = Schema.node(s, "doc", nil, [t_a])

      {:ok, tr_row} = Tables.add_row_after(Transform.new(doc_a), 5)
      doc_b = Transform.insert(tr_row, 4, Schema.text(s, "Updated")) |> Map.fetch!(:doc)

      tr = Transform.diff!(doc_a, doc_b)
      assert_valid_invertible_diff!(s, doc_a, doc_b, tr)
    end

    test "handles overlapping prefix/suffix and asymmetric empty paragraphs invertibly" do
      s = Basic.schema()

      make_doc = fn paras ->
        children =
          Enum.map(paras, fn
            "" -> Schema.node(s, "paragraph", nil, [])
            txt -> Schema.node(s, "paragraph", nil, [Schema.text(s, txt)])
          end)

        Schema.node(s, "doc", nil, children)
      end

      pairs = [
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

      for {pa, pb} <- pairs do
        doc_a = make_doc.(pa)
        doc_b = make_doc.(pb)
        tr = Transform.diff!(doc_a, doc_b)
        assert_valid_invertible_diff!(s, doc_a, doc_b, tr)
      end
    end
  end

  describe "StreamData properties" do
    property "any two valid documents in Basic+List produce a valid invertible JSON-roundtrippable Transform" do
      s = list_schema()
      block_gen = gen_blocks(s)

      check all(
              blocks_a <- StreamData.list_of(block_gen, min_length: 1, max_length: 4),
              blocks_b <- StreamData.list_of(block_gen, min_length: 1, max_length: 4)
            ) do
        doc_a = Schema.node(s, "doc", nil, blocks_a)
        doc_b = Schema.node(s, "doc", nil, blocks_b)

        assert {:ok, tr} = Transform.diff(doc_a, doc_b)
        assert_valid_invertible_diff!(s, doc_a, doc_b, tr)
      end
    end
  end

  defp gen_blocks(s) do
    em = Schema.mark(s, "em")
    strong = Schema.mark(s, "strong")

    text_seg =
      StreamData.bind(
        StreamData.tuple({
          StreamData.member_of(["alpha ", "beta", " 🚀 ", "👋🏻", "world", "!"]),
          StreamData.member_of([[], [em], [strong], [em, strong]])
        }),
        fn {txt, marks} -> StreamData.constant(Schema.text(s, txt, marks)) end
      )

    para_gen =
      StreamData.map(StreamData.list_of(text_seg, min_length: 0, max_length: 3), fn inline ->
        Schema.node(s, "paragraph", nil, inline)
      end)

    heading_gen =
      StreamData.bind(
        StreamData.tuple({
          StreamData.member_of([1, 2, 3]),
          StreamData.list_of(text_seg, min_length: 0, max_length: 2)
        }),
        fn {lvl, inline} ->
          Schema.node(s, "heading", %{"level" => lvl}, inline) |> StreamData.constant()
        end
      )

    list_gen =
      StreamData.map(StreamData.list_of(para_gen, min_length: 1, max_length: 2), fn paras ->
        items = Enum.map(paras, &Schema.node(s, "list_item", nil, [&1]))
        Schema.node(s, "bullet_list", nil, items)
      end)

    StreamData.one_of([para_gen, heading_gen, list_gen])
  end

  defp replace_spec(specs, name, fun) do
    Enum.map(specs, fn
      {^name, spec} -> {name, fun.(spec)}
      other -> other
    end)
  end
end
