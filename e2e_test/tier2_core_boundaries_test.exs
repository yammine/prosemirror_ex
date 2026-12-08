defmodule ProsemirrorEx.E2E.Tier2CoreBoundariesTest do
  use ExUnit.Case, async: true

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.Authority
  alias ProsemirrorEx.Authority.Server
  alias ProsemirrorEx.E2EHelper

  alias ProsemirrorEx.Model.{
    CompareDeep,
    ContentMatch,
    Fragment,
    Mark,
    MarkType,
    Node,
    NodeType,
    RangeError,
    Replace,
    ReplaceError,
    Schema,
    Slice,
    Utf16
  }

  alias ProsemirrorEx.Schema.{Basic, List}

  alias ProsemirrorEx.Transform

  alias ProsemirrorEx.Transform.{
    AttrStep,
    DocAttrStep,
    Mapping,
    ReplaceAroundStep,
    ReplaceStep,
    Step,
    StepMap,
    StepResult,
    TransformError
  }

  @moduletag :e2e
  @moduletag :tier2
  @moduletag :m1_base

  describe "F1, F2, F4-Basic/List: Model, Transform & Schema boundaries" do
    test "F1: Node.resolve/2 and Fragment.find_index/2 reject out-of-bounds positions" do
      schema = E2EHelper.basic_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "abc")])
        ])

      assert_raise ArgumentError, fn -> Node.resolve(doc, -1) end
      assert_raise ArgumentError, fn -> Node.resolve(doc, doc.content.size + 1) end
      assert_raise ArgumentError, fn -> Node.resolve(doc, "1") end
      assert_raise RangeError, fn -> Fragment.find_index(doc.content, -1) end
      assert_raise RangeError, fn -> Fragment.find_index(doc.content, doc.content.size + 1) end
    end

    test "F1: Schema.new/1 and Schema.text/3 reject invalid schema specs and empty text" do
      valid_nodes = Basic.nodes()
      valid_marks = Basic.marks()

      # Missing top node "doc"
      nodes_no_doc = Enum.reject(valid_nodes, fn {name, _} -> name == "doc" end)

      assert_raise RuntimeError, fn ->
        Schema.new(%{"nodes" => nodes_no_doc, "marks" => valid_marks})
      end

      # Missing "text" node
      nodes_no_text = Enum.reject(valid_nodes, fn {name, _} -> name == "text" end)

      assert_raise RuntimeError, fn ->
        Schema.new(%{"nodes" => nodes_no_text, "marks" => valid_marks})
      end

      # Text node with attributes
      nodes_text_attrs =
        Enum.map(valid_nodes, fn
          {"text", spec} -> {"text", Map.put(spec, "attrs", %{"bad" => %{"default" => 1}})}
          other -> other
        end)

      assert_raise RuntimeError, fn ->
        Schema.new(%{"nodes" => nodes_text_attrs, "marks" => valid_marks})
      end

      # Name collision between node and mark
      assert_raise RuntimeError, fn ->
        Schema.new(%{"nodes" => valid_nodes, "marks" => [{"paragraph", %{}} | valid_marks]})
      end

      # Empty text node rejected
      schema = E2EHelper.basic_schema()
      assert_raise RuntimeError, fn -> Schema.text(schema, "") end
    end

    test "F1: Utf16.slice/3 and Node.cut/3 handle emoji surrogate boundaries and inverted/past-end offsets" do
      schema = E2EHelper.basic_schema()
      text = "a👋b"

      assert Utf16.slice(text, 0, 0) == ""
      assert Utf16.slice(text, 3, 1) == ""
      assert Utf16.slice(text, 10, 12) == ""
      assert Utf16.slice(text, 1, 2) == ""
      assert Utf16.slice(text, 1, 3) == "👋"

      t_node = Schema.text(schema, text)
      assert Node.cut(t_node, 0, 1).text == "a"
      assert Node.cut(t_node, 1, 3).text == "👋"
      assert Node.cut(t_node, 3, 4).text == "b"

      p = Schema.node(schema, "paragraph", nil, [t_node])
      empty_cut = Node.cut(p, 4, 2)
      assert empty_cut.content.size == 0
    end

    test "F2: Transform.step/2 vs Transform.maybe_step/2 on invalid ReplaceStep and ReplaceAroundStep" do
      schema = E2EHelper.basic_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hello")])
        ])

      # Out-of-bounds ReplaceStep
      oob_step = ReplaceStep.new(0, 99, Slice.empty())
      {unchanged_tr, fail_res} = Transform.maybe_step(Transform.new(doc), oob_step)
      assert fail_res.doc == nil
      assert is_binary(fail_res.failed)
      assert Node.eq(unchanged_tr.doc, doc)
      refute Transform.doc_changed?(unchanged_tr)
      assert_raise TransformError, fn -> Transform.step(Transform.new(doc), oob_step) end

      # structure: true overwriting non-empty text fails
      struct_step = ReplaceStep.new(1, 6, Slice.empty(), true)
      {_tr, struct_fail} = Transform.maybe_step(Transform.new(doc), struct_step)
      assert struct_fail.doc == nil
      assert is_binary(struct_fail.failed)

      # ReplaceAroundStep with non-flat gap fails
      bad_around =
        ReplaceAroundStep.new(
          0,
          7,
          1,
          7,
          Slice.new(Fragment.from(NodeType.create(schema.nodes["blockquote"])), 0, 0),
          1,
          true
        )

      {_tr2, around_fail} = Transform.maybe_step(Transform.new(doc), bad_around)
      assert around_fail.doc == nil
      assert is_binary(around_fail.failed)
    end

    test "F4-Basic/List: List.add_list_nodes/3 deduplicates overridden specs and code_block disallows marks" do
      custom_nodes =
        Basic.nodes()
        |> List.add_list_nodes("paragraph+", "block")
        |> List.add_list_nodes("paragraph block*", "block")

      assert Enum.count(custom_nodes, fn {name, _} -> name == "bullet_list" end) == 1
      assert Enum.count(custom_nodes, fn {name, _} -> name == "ordered_list" end) == 1
      assert Enum.count(custom_nodes, fn {name, _} -> name == "list_item" end) == 1

      {_, li_spec} = Enum.find(custom_nodes, fn {name, _} -> name == "list_item" end)
      assert li_spec["content"] == "paragraph block*"

      schema = E2EHelper.basic_schema()
      em = Schema.mark(schema, "em")

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "code_block", nil, [Schema.text(schema, "x = 1")])
        ])

      tr = Transform.new(doc) |> Transform.add_mark(1, 6, em)
      E2EHelper.assert_valid_doc!(tr.doc)
      refute Node.range_has_mark(tr.doc, 1, 6, em)
    end

    @tag :m1_fix
    test "R2.1 (F1/F4): 2-hop NodeType.create_and_fill and Authority.new produce valid nodes with hydrated content_match" do
      list_schema = E2EHelper.list_schema()
      bl_node = NodeType.create_and_fill(list_schema.nodes["bullet_list"])
      assert bl_node != nil

      li_node = Node.first_child(bl_node)
      assert li_node.type.name == "list_item"
      p_node = Node.first_child(li_node)
      assert p_node.type.name == "paragraph"
      assert p_node.type.content_match != nil
      assert Node.check(bl_node) == :ok

      # 2-level auto-fill schema where doc -> bullet_list -> list_item -> paragraph
      two_level_schema =
        Schema.new(%{
          "nodes" => [
            {"doc", %{"content" => "bullet_list+"}},
            {"bullet_list", %{"content" => "list_item+"}},
            {"list_item", %{"content" => "paragraph+"}},
            {"paragraph", %{"content" => "inline*"}},
            {"text", %{"group" => "inline"}}
          ],
          "marks" => []
        })

      auth = Authority.new(two_level_schema)
      E2EHelper.assert_valid_doc!(Authority.doc(auth))
    end

    @tag :m1_fix
    test "R2.2 (F2): Structure.set_block_type converts code_block -> paragraph -> code_block with linebreak_replacement without crashing" do
      schema =
        Schema.new(%{
          "nodes" => [
            {"doc", %{"content" => "block+"}},
            {"code_block",
             %{"content" => "text*", "marks" => "", "group" => "block", "code" => true}},
            {"paragraph", %{"content" => "inline*", "group" => "block"}},
            {"text", %{"group" => "inline"}},
            {"hard_break",
             %{"inline" => true, "group" => "inline", "linebreakReplacement" => true}}
          ],
          "marks" => []
        })

      doc = NodeType.create_and_fill(schema.top_node_type)
      assert doc != nil
      assert Node.first_child(doc).type.name == "code_block"

      tr =
        Transform.new(doc)
        |> Transform.insert(1, Schema.text(schema, "a\nb"))
        |> Transform.set_block_type(0, 5, schema.nodes["paragraph"])
        |> Transform.set_block_type(0, 5, schema.nodes["code_block"])

      E2EHelper.assert_valid_doc!(tr.doc)
      assert Node.first_child(tr.doc).type.name == "code_block"
      assert Node.text_content(tr.doc) == "a\nb"
    end

    @tag :m1_fix
    test "R2.3 (F1): ContentMatch.find_wrapping/2 succeeds on 1-hop edge_nodes" do
      schema = E2EHelper.basic_schema()
      doc_match = schema.nodes["doc"].content_match

      {bq_type, _next} =
        Enum.find_value(0..(ContentMatch.edge_count(doc_match) - 1), fn idx ->
          {edge_type, next_match} = ContentMatch.edge(doc_match, idx)
          if edge_type.name == "blockquote", do: {edge_type, next_match}
        end)

      assert bq_type.content_match != nil
      wrapping = ContentMatch.find_wrapping(bq_type.content_match, schema.nodes["text"])
      assert wrapping != nil
      assert Enum.map(wrapping, & &1.name) == ["paragraph"]
    end

    @tag :m1_fix
    test "R2.4 (F1): schemas and documents have bounded :erlang.external_size/1 and support 4-level deep nesting" do
      basic = E2EHelper.basic_schema()
      list = E2EHelper.list_schema()

      basic_doc =
        Schema.node(basic, "doc", nil, [
          Schema.node(basic, "paragraph", nil, [Schema.text(basic, "hi")])
        ])

      list_doc =
        Schema.node(list, "doc", nil, [
          Schema.node(list, "paragraph", nil, [Schema.text(list, "hi")])
        ])

      assert :erlang.external_size(basic) < 250_000
      assert :erlang.external_size(list) < 250_000
      assert :erlang.external_size(basic_doc) < 150_000
      assert :erlang.external_size(list_doc) < 150_000

      # 4+ level deep nesting: doc > blockquote > bullet_list > list_item > blockquote > paragraph
      deep_doc =
        Schema.node(list, "doc", nil, [
          Schema.node(list, "blockquote", nil, [
            Schema.node(list, "bullet_list", nil, [
              Schema.node(list, "list_item", nil, [
                Schema.node(list, "paragraph", nil, [Schema.text(list, "item")]),
                Schema.node(list, "blockquote", nil, [
                  Schema.node(list, "paragraph", nil, [Schema.text(list, "deep")])
                ])
              ])
            ])
          ])
        ])

      E2EHelper.assert_valid_doc!(deep_doc)
    end

    @tag :m1_fix
    test "R2.7 (F2): AttrStep and DocAttrStep enforce NodeType.check_attrs/2 in Step.apply/2 and Authority.receive_steps/4" do
      schema = E2EHelper.basic_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Title")])
        ])

      bad_steps = [
        AttrStep.new(0, "unknown_attr", "bad"),
        AttrStep.new(0, "level", "not_an_integer"),
        DocAttrStep.new("unknown_doc_attr", 123)
      ]

      auth = Authority.new(schema, doc)

      for step <- bad_steps do
        outcome =
          try do
            Step.apply(step, doc)
          rescue
            e in [RuntimeError, ArgumentError] -> {:raised, e}
          end

        assert match?(%StepResult{doc: nil, failed: msg} when is_binary(msg), outcome) or
                 match?({:raised, _}, outcome)

        assert {:error, {:step_failed, msg}} = Authority.receive_steps(auth, "c1", 0, [step])
        assert is_binary(msg)
        assert Authority.version(auth) == 0
        assert Node.eq(Authority.doc(auth), doc)
      end

      # Also test schema-defined doc attr with "validate" => "string"
      doc_attr_schema =
        Schema.new(%{
          "nodes" => [
            {"doc",
             %{
               "content" => "block+",
               "attrs" => %{"title" => %{"default" => "Untitled", "validate" => "string"}}
             }},
            {"paragraph", %{"content" => "inline*", "group" => "block"}},
            {"text", %{"group" => "inline"}}
          ],
          "marks" => []
        })

      doc_with_title =
        Schema.node(doc_attr_schema, "doc", %{"title" => "Untitled"}, [
          Schema.node(doc_attr_schema, "paragraph", nil, [Schema.text(doc_attr_schema, "hi")])
        ])

      bad_doc_type_step = DocAttrStep.new("title", 123)

      bad_outcome =
        try do
          Step.apply(bad_doc_type_step, doc_with_title)
        rescue
          e in [RuntimeError, ArgumentError] -> {:raised, e}
        end

      assert match?(%StepResult{doc: nil, failed: msg} when is_binary(msg), bad_outcome) or
               match?({:raised, _}, bad_outcome)

      doc_attr_auth = Authority.new(doc_attr_schema, doc_with_title)

      assert {:error, {:step_failed, doc_err_msg}} =
               Authority.receive_steps(doc_attr_auth, "c1", 0, [bad_doc_type_step])

      assert is_binary(doc_err_msg)
      assert Authority.version(doc_attr_auth) == 0
      assert Node.eq(Authority.doc(doc_attr_auth), doc_with_title)

      valid_doc_step = DocAttrStep.new("title", "Updated")

      assert {:ok, doc_attr_auth2} =
               Authority.receive_steps(doc_attr_auth, "c1", 0, [valid_doc_step])

      assert Authority.doc(doc_attr_auth2).attrs == %{"title" => "Updated"}
    end

    @tag :m1_fix
    test "R2.8 (F1): Model.Replace.replace/3 and Node.replace/4 reject inverted range from > to" do
      schema = E2EHelper.basic_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hello")])
        ])

      assert_raise ReplaceError, fn ->
        Node.replace(doc, 4, 2, Slice.empty())
      end

      r4 = Node.resolve(doc, 4)
      r2 = Node.resolve(doc, 2)

      assert_raise ReplaceError, fn ->
        Replace.replace(r4, r2, Slice.empty())
      end
    end

    @tag :m1_fix
    test "R2.9 (F1/F2): Node, Mark, and CompareDeep treat integer 1 and float 1.0 (including nested maps/lists) as equal" do
      schema = E2EHelper.basic_schema()
      h_int = Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "A")])
      h_float = Schema.node(schema, "heading", %{"level" => 1.0}, [Schema.text(schema, "A")])

      assert Node.same_markup(h_int, h_float)
      assert Node.eq(h_int, h_float)
      assert Node.has_markup(h_int, schema.nodes["heading"], %{"level" => 1.0})

      nested_schema =
        Schema.new(%{
          "nodes" => [
            {"doc", %{"content" => "block+"}},
            {"paragraph", %{"content" => "inline*", "group" => "block"}},
            {"custom_block",
             %{
               "content" => "inline*",
               "group" => "block",
               "attrs" => %{"meta" => %{"default" => %{}}}
             }},
            {"text", %{"group" => "inline"}}
          ],
          "marks" => [
            {"weight",
             %{"attrs" => %{"value" => %{"default" => 1}, "meta" => %{"default" => %{}}}}}
          ]
        })

      m_int =
        Schema.mark(nested_schema, "weight", %{"value" => 1, "meta" => %{"scores" => [1, 2]}})

      m_float =
        Schema.mark(nested_schema, "weight", %{
          "value" => 1.0,
          "meta" => %{"scores" => [1.0, 2.0]}
        })

      assert Mark.eq(m_int, m_float)

      n_int =
        Schema.node(nested_schema, "custom_block", %{"meta" => %{"scores" => [1, 2]}}, [
          Schema.text(nested_schema, "A", [m_int])
        ])

      n_float =
        Schema.node(nested_schema, "custom_block", %{"meta" => %{"scores" => [1.0, 2.0]}}, [
          Schema.text(nested_schema, "A", [m_float])
        ])

      assert Node.same_markup(n_int, n_float)
      assert Node.eq(n_int, n_float)

      assert Node.has_markup(n_int, nested_schema.nodes["custom_block"], %{
               "meta" => %{"scores" => [1.0, 2.0]}
             })

      assert CompareDeep.compare(%{"meta" => %{"scores" => [1, 2]}}, %{
               "meta" => %{"scores" => [1.0, 2.0]}
             })

      refute CompareDeep.compare(%{"meta" => %{"scores" => [1, 2]}}, %{
               "meta" => %{"scores" => [1.0, 3.0]}
             })
    end

    @tag :m1_fix
    test "R2.11 (F2): Transform, Mapping (with mirrors), and Authority append scale sub-quadratically with exact results" do
      schema = E2EHelper.basic_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "abcde")])
        ])

      x_node = Schema.text(schema, "x")
      del_map = StepMap.new([1, 2, 0])
      ins_map = StepMap.new([1, 0, 2])
      attr_step_2 = AttrStep.new(0, "level", 2)
      attr_step_1 = AttrStep.new(0, "level", 1)

      run_transform = fn n ->
        Enum.reduce(1..n, Transform.new(doc), fn _idx, acc ->
          Transform.replace_with(acc, 1, 2, x_node)
        end)
      end

      run_mapping = fn n ->
        pairs = div(n, 2)

        Enum.reduce(0..(pairs - 1), Mapping.new(), fn k, acc ->
          idx = k * 2

          acc
          |> Mapping.append_map(del_map)
          |> Mapping.append_map(ins_map, idx)
        end)
      end

      run_authority = fn n ->
        Enum.reduce(0..(n - 1), Authority.new(schema, doc), fn ver, acc ->
          step = if rem(ver, 2) == 0, do: attr_step_2, else: attr_step_1
          {:ok, next_auth} = Authority.receive_steps(acc, "c1", ver, [step])
          next_auth
        end)
      end

      warmup = 500
      n_small = 2_500
      n_large = 20_000
      # 8x input scale -> ~8x for O(N) vs ~64x for O(N^2).
      # Median-of-3 with a 28x ceiling absorbs shared CI CPU/GC jitter while still catching O(N^2).
      max_ratio = 28.0

      median_tc = fn fun ->
        samples =
          for _ <- 1..3 do
            :erlang.garbage_collect()
            :timer.tc(fun)
          end

        {_us, result} = hd(samples)
        median_us = samples |> Enum.map(&elem(&1, 0)) |> Enum.sort() |> Enum.at(1)
        {median_us, result}
      end

      _ = run_transform.(warmup)
      _ = run_mapping.(warmup)
      _ = run_authority.(warmup)

      {tr_small_us, _} = median_tc.(fn -> run_transform.(n_small) end)
      {tr_large_us, tr_large} = median_tc.(fn -> run_transform.(n_large) end)

      assert tr_large_us / max(tr_small_us, 5_000) < max_ratio
      assert Node.eq(Transform.before(tr_large), doc)
      assert Node.text_content(tr_large.doc) == "xbcde"
      assert tr_large.mapping.to == n_large
      assert Mapping.map(tr_large.mapping, 4, 1) == 4
      assert Mapping.map(tr_large.mapping, 1, -1) == 1

      {map_small_us, _} = median_tc.(fn -> run_mapping.(n_small) end)
      {map_large_us, map_large} = median_tc.(fn -> run_mapping.(n_large) end)

      assert map_large_us / max(map_small_us, 5_000) < max_ratio
      assert map_large.to == n_large
      assert Mapping.get_mirror(map_large, 0) == 1
      assert Mapping.get_mirror(map_large, n_large - 1) == n_large - 2
      assert Mapping.map(map_large, 2, 1) == 2
      assert Mapping.map(map_large, 2, -1) == 2
      assert Mapping.map(map_large, 5, 1) == 5

      {auth_small_us, _} = median_tc.(fn -> run_authority.(n_small) end)
      {auth_large_us, auth_large} = median_tc.(fn -> run_authority.(n_large) end)

      assert auth_large_us / max(auth_small_us, 5_000) < max_ratio
      assert Authority.version(auth_large) == n_large
      assert {:ok, steps, ids} = Authority.steps_since(auth_large, 0)
      assert length(steps) == n_large
      assert length(ids) == n_large
      assert hd(steps) == attr_step_2
      assert Elixir.List.last(steps) == attr_step_1

      assert {:ok, [^attr_step_2, ^attr_step_1], ["c1", "c1"]} =
               Authority.steps_since(auth_large, n_large - 2)

      assert Node.child(Authority.doc(auth_large), 0).attrs == %{"level" => 1}
    end

    @tag :m1_fix
    test "R3.4 (F4-Basic/List): Basic and List attr validate rules accept valid types and reject invalid types" do
      list_schema = E2EHelper.list_schema()

      # Valid cases (including nil for nullable attrs)
      assert :ok = NodeType.check_attrs(list_schema.nodes["heading"], %{"level" => 3})

      assert :ok =
               NodeType.check_attrs(list_schema.nodes["image"], %{
                 "src" => "https://img.example/a.png",
                 "alt" => nil,
                 "title" => "pic"
               })

      assert :ok =
               MarkType.check_attrs(list_schema.marks["link"], %{
                 "href" => "https://example.com",
                 "title" => nil
               })

      assert :ok = NodeType.check_attrs(list_schema.nodes["ordered_list"], %{"order" => 5})

      # Invalid types rejected
      assert_raise RuntimeError, fn ->
        NodeType.check_attrs(list_schema.nodes["heading"], %{"level" => "1"})
      end

      assert_raise RuntimeError, fn ->
        NodeType.check_attrs(list_schema.nodes["image"], %{
          "src" => 123,
          "alt" => nil,
          "title" => nil
        })
      end

      assert_raise RuntimeError, fn ->
        NodeType.check_attrs(list_schema.nodes["image"], %{
          "src" => "a.png",
          "alt" => 99,
          "title" => nil
        })
      end

      assert_raise RuntimeError, fn ->
        MarkType.check_attrs(list_schema.marks["link"], %{"href" => 42, "title" => nil})
      end

      assert_raise RuntimeError, fn ->
        NodeType.check_attrs(list_schema.nodes["ordered_list"], %{"order" => "first"})
      end
    end
  end

  describe "F3: Wire Format & Safe Decode/Validate boundaries" do
    test "F3: Node.from_json, Slice.from_json, and Step.from_json reject malformed structural inputs" do
      schema = E2EHelper.basic_schema()

      # Malformed Node.from_json inputs
      for bad_node <- [
            nil,
            "doc",
            123,
            %{},
            %{"type" => 42},
            %{"type" => "nonexistent_node"},
            %{"type" => "text", "text" => ""},
            %{"type" => "text", "text" => "ok", "attrs" => %{"k" => "v"}},
            %{"type" => "text", "text" => "ok", "content" => []},
            %{"type" => "paragraph", "attrs" => %{"unexpected" => 1}},
            %{"type" => "paragraph", "marks" => "not_a_list"}
          ] do
        assert_raise RuntimeError, fn -> Node.from_json(schema, bad_node) end
      end

      # Malformed Slice.from_json inputs
      for bad_slice <- [
            "bad",
            123,
            %{"openStart" => -1, "content" => []},
            %{"openEnd" => 1.5, "content" => []},
            %{"openStart" => "1", "content" => []},
            %{"openStart" => 2, "openEnd" => 2, "content" => [%{"type" => "text", "text" => "a"}]}
          ] do
        assert_raise ArgumentError, fn -> Slice.from_json(schema, bad_slice) end
      end

      # Malformed Step.from_json inputs
      for bad_step <- [
            nil,
            "step",
            %{},
            %{"stepType" => 123},
            %{"stepType" => "unknownStep"},
            %{"stepType" => "replace", "from" => 5, "to" => 2},
            %{"stepType" => "replace", "from" => 0, "to" => 1, "structure" => "yes"},
            %{
              "stepType" => "replaceAround",
              "from" => 0,
              "to" => 5,
              "gapFrom" => 4,
              "gapTo" => 2,
              "insert" => 0
            },
            %{
              "stepType" => "replaceAround",
              "from" => 0,
              "to" => 5,
              "gapFrom" => 1,
              "gapTo" => 4,
              "insert" => 99
            }
          ] do
        assert_raise ArgumentError, fn -> Step.from_json(schema, bad_step) end
      end
    end

    test "F3: UTF-16 supplementary-plane emoji wire offsets round-trip across Step and Node JSON" do
      schema = E2EHelper.basic_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "a😀b")])
        ])

      # <0><p><1> a(1..2) 😀(2..4) b(4..5) </5></6>
      step = ReplaceStep.new(4, 4, Slice.new(Fragment.from(Schema.text(schema, "!")), 0, 0))

      step_rt =
        step
        |> Step.to_json()
        |> JSON.encode!()
        |> JSON.decode!()
        |> then(&Step.from_json(schema, &1))

      res = Step.apply(step_rt, doc)
      assert res.doc != nil

      rt_doc = E2EHelper.assert_json_roundtrip!(schema, res.doc)
      assert Node.text_content(rt_doc) == "a😀!b"
    end

    @tag :m1_fix
    test "R2.6 (F3): Node.from_json and Slice.from_json reject duplicate and conflicting marks" do
      excl_schema =
        Schema.new(%{
          "nodes" => [
            {"doc", %{"content" => "block+"}},
            {"paragraph", %{"content" => "inline*", "group" => "block"}},
            {"code_block", %{"content" => "text*", "marks" => "", "group" => "block"}},
            {"text", %{"group" => "inline"}}
          ],
          "marks" => [
            {"link", %{"attrs" => %{"href" => %{}}, "inclusive" => false}},
            {"em", %{}},
            {"code", %{"excludes" => "_"}}
          ]
        })

      dup_marks_node = %{
        "type" => "doc",
        "content" => [
          %{
            "type" => "paragraph",
            "content" => [
              %{
                "type" => "text",
                "text" => "dup",
                "marks" => [%{"type" => "em"}, %{"type" => "em"}]
              }
            ]
          }
        ]
      }

      assert_raise RuntimeError, fn -> Node.from_json(excl_schema, dup_marks_node) end

      dup_marks_slice = %{
        "content" => [
          %{"type" => "text", "text" => "dup", "marks" => [%{"type" => "em"}, %{"type" => "em"}]}
        ]
      }

      assert_raise RuntimeError, fn -> Slice.from_json(excl_schema, dup_marks_slice) end

      conflicting_marks_slice = %{
        "content" => [
          %{
            "type" => "text",
            "text" => "bad",
            "marks" => [%{"type" => "code"}, %{"type" => "em"}]
          }
        ]
      }

      assert_raise RuntimeError, fn -> Slice.from_json(excl_schema, conflicting_marks_slice) end

      two_links_slice = %{
        "content" => [
          %{
            "type" => "text",
            "text" => "links",
            "marks" => [
              %{"type" => "link", "attrs" => %{"href" => "https://a.example"}},
              %{"type" => "link", "attrs" => %{"href" => "https://b.example"}}
            ]
          }
        ]
      }

      assert_raise RuntimeError, fn -> Slice.from_json(excl_schema, two_links_slice) end

      disallowed_in_code_block = %{
        "content" => [
          %{
            "type" => "code_block",
            "content" => [%{"type" => "text", "text" => "x", "marks" => [%{"type" => "em"}]}]
          }
        ]
      }

      assert_raise RuntimeError, fn -> Slice.from_json(excl_schema, disallowed_in_code_block) end
    end

    @tag :m1_fix
    test "R2.6 (F3): Slice.from_json rejects invalid closed and open subtrees" do
      schema = E2EHelper.list_schema()

      invalid_closed_slices = [
        # blockquote cannot directly contain text
        %{
          "content" => [
            %{"type" => "blockquote", "content" => [%{"type" => "text", "text" => "bad"}]}
          ]
        },
        # horizontal_rule is a leaf node and cannot contain paragraph
        %{
          "content" => [
            %{"type" => "horizontal_rule", "content" => [%{"type" => "paragraph"}]}
          ]
        },
        # paragraph cannot contain paragraph
        %{"content" => [%{"type" => "paragraph", "content" => [%{"type" => "paragraph"}]}]},
        # bullet_list cannot directly contain paragraph (requires list_item)
        %{"content" => [%{"type" => "bullet_list", "content" => [%{"type" => "paragraph"}]}]}
      ]

      for bad_slice <- invalid_closed_slices do
        assert_raise RuntimeError, fn -> Slice.from_json(schema, bad_slice) end
      end

      invalid_open_slices = [
        # openStart: 1, openEnd: 1 wrapping an invalid interior paragraph -> paragraph
        %{
          "openStart" => 1,
          "openEnd" => 1,
          "content" => [
            %{
              "type" => "blockquote",
              "content" => [
                %{"type" => "paragraph", "content" => [%{"type" => "paragraph"}]}
              ]
            }
          ]
        },
        # openStart: 1, openEnd: 1 wrapping an invalid interior horizontal_rule -> paragraph
        %{
          "openStart" => 1,
          "openEnd" => 1,
          "content" => [
            %{
              "type" => "blockquote",
              "content" => [
                %{"type" => "horizontal_rule", "content" => [%{"type" => "paragraph"}]}
              ]
            }
          ]
        },
        # openStart: 1, openEnd: 1 where open paragraph directly contains paragraph
        %{
          "openStart" => 1,
          "openEnd" => 1,
          "content" => [
            %{"type" => "paragraph", "content" => [%{"type" => "paragraph"}]}
          ]
        }
      ]

      for bad_open_slice <- invalid_open_slices do
        outcome =
          try do
            Slice.from_json(schema, bad_open_slice)
          rescue
            e in [RuntimeError, ArgumentError] -> {:raised, e}
          end

        assert match?({:raised, _}, outcome)
      end
    end

    @tag :m1_fix
    test "R3.3 (F3): safe decode/2 and validate/1 return {:error, _} without raising on malformed inputs" do
      schema = E2EHelper.list_schema()

      for bad_input <- [nil, 123, "bad", %{}, %{"type" => "unknown"}] do
        assert {:error, _} = E2EHelper.call_or_fail!(Node, :decode, [schema, bad_input])
        assert {:error, _} = E2EHelper.call_or_fail!(Mark, :decode, [schema, bad_input])
        assert {:error, _} = E2EHelper.call_or_fail!(Step, :decode, [schema, bad_input])
      end

      for bad_col <- [123, "bad", [%{"type" => "unknown"}]] do
        assert {:error, _} = E2EHelper.call_or_fail!(Fragment, :decode, [schema, bad_col])
      end

      for bad_slice <- [
            123,
            "bad",
            %{"openStart" => -1},
            %{"content" => [%{"type" => "paragraph", "content" => [%{"type" => "paragraph"}]}]}
          ] do
        assert {:error, _} = E2EHelper.call_or_fail!(Slice, :decode, [schema, bad_slice])
      end

      # Node.validate/1 on manually constructed invalid %Node{} structs
      empty_text = %Node{
        type: schema.nodes["text"],
        text: "",
        text_size: 0,
        attrs: %{},
        marks: []
      }

      assert {:error, _} = E2EHelper.call_or_fail!(Node, :validate, [empty_text])

      em = Schema.mark(schema, "em")

      dup_mark_text = %Node{
        type: schema.nodes["text"],
        text: "hi",
        text_size: 2,
        attrs: %{},
        marks: [em, em]
      }

      assert {:error, _} = E2EHelper.call_or_fail!(Node, :validate, [dup_mark_text])

      bad_doc = %Node{
        type: schema.nodes["doc"],
        attrs: %{},
        content:
          Fragment.from_array([
            Schema.node(schema, "list_item", nil, [Schema.node(schema, "paragraph")])
          ])
      }

      assert {:error, _} = E2EHelper.call_or_fail!(Node, :validate, [bad_doc])
    end

    @tag :m1_fix
    test "R2.10 & R3.2 (F3): JSON.Encoder handles empty Fragment/Slice, omitted ReplaceStep slice, and AttrStep nil/UTF-8 maps" do
      schema = E2EHelper.basic_schema()

      assert JSON.encode!(Fragment.empty()) == "null"
      assert JSON.encode!(Slice.empty()) == "null"

      del_step = ReplaceStep.new(1, 2, Slice.empty())
      del_decoded = del_step |> JSON.encode!() |> JSON.decode!()
      assert del_decoded == %{"stepType" => "replace", "from" => 1, "to" => 2}
      refute Map.has_key?(del_decoded, "slice")
      refute Map.has_key?(del_decoded, "structure")

      attr_step = AttrStep.new(0, "meta", %{"k" => nil, "u" => "😀"})
      attr_decoded = attr_step |> JSON.encode!() |> JSON.decode!()
      assert attr_decoded == Step.to_json(attr_step)
      assert Step.from_json(schema, attr_decoded) == attr_step
    end
  end

  describe "F5-base: Authority & Server boundaries" do
    @tag :m1_fix
    test "R2.5 (F5-base): Authority.Server survives unexpected handle_info messages without crashing" do
      schema = E2EHelper.basic_schema()
      pid = start_supervised!({Server, schema: schema})
      ref = Process.monitor(pid)

      send(pid, :unexpected_ping)
      send(pid, {:arbitrary_tuple, 42, "payload"})
      send(pid, "unexpected_binary_message")

      refute_receive {:DOWN, ^ref, :process, ^pid, _reason}, 50
      assert Process.alive?(pid)
      assert Server.get_version(pid) == 0
    end

    @tag :m1_fix
    test "R2.6 (F5-base): Authority.Server.receive_steps/4 rejects untrusted malicious Slice payloads and preserves canonical doc validity" do
      schema = E2EHelper.basic_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "safe")])
        ])

      server = start_supervised!({Server, schema: schema, doc: doc})
      assert :ok = Server.subscribe(server)

      malicious_steps = [
        # Closed invalid blockquote -> text
        %{
          "stepType" => "replace",
          "from" => 0,
          "to" => 0,
          "slice" => %{
            "content" => [
              %{"type" => "blockquote", "content" => [%{"type" => "text", "text" => "x"}]}
            ]
          }
        },
        # Closed invalid paragraph -> paragraph
        %{
          "stepType" => "replace",
          "from" => 0,
          "to" => 0,
          "slice" => %{
            "content" => [%{"type" => "paragraph", "content" => [%{"type" => "paragraph"}]}]
          }
        },
        # Duplicate marks [em, em]
        %{
          "stepType" => "replace",
          "from" => 1,
          "to" => 1,
          "slice" => %{
            "content" => [
              %{
                "type" => "text",
                "text" => "bad",
                "marks" => [%{"type" => "em"}, %{"type" => "em"}]
              }
            ]
          }
        }
      ]

      for bad_step_json <- malicious_steps do
        assert {:error, {reason, _msg}} =
                 Server.receive_steps(server, "attacker", 0, [bad_step_json])

        assert reason in [:invalid_step, :step_failed]
      end

      assert Server.get_version(server) == 0
      refute_receive {:authority_update, _}, 50

      {canonical_json, 0} = Server.get_doc(server)
      E2EHelper.assert_valid_doc!(E2EHelper.doc_from_json!(schema, canonical_json))

      # Also verify Authority.Server.receive_steps/4 rejects conflicting marks (code + em)
      excl_schema =
        Schema.new(%{
          "nodes" => [
            {"doc", %{"content" => "block+"}},
            {"paragraph", %{"content" => "inline*", "group" => "block"}},
            {"text", %{"group" => "inline"}}
          ],
          "marks" => [
            {"em", %{}},
            {"code", %{"excludes" => "_"}}
          ]
        })

      excl_doc =
        Schema.node(excl_schema, "doc", nil, [
          Schema.node(excl_schema, "paragraph", nil, [Schema.text(excl_schema, "safe")])
        ])

      excl_server =
        start_supervised!({Server, schema: excl_schema, doc: excl_doc, id: :r2_6_excl_server})

      assert :ok = Server.subscribe(excl_server)

      conflicting_mark_step = %{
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

      assert {:error, {reason, _msg}} =
               Server.receive_steps(excl_server, "attacker", 0, [conflicting_mark_step])

      assert reason in [:invalid_step, :step_failed]
      assert Server.get_version(excl_server) == 0
      refute_receive {:authority_update, _}, 50

      {excl_canonical_json, 0} = Server.get_doc(excl_server)
      E2EHelper.assert_valid_doc!(E2EHelper.doc_from_json!(excl_schema, excl_canonical_json))
    end

    test "F5-base: Authority and Server option and argument validation boundaries" do
      schema = E2EHelper.basic_schema()

      assert_raise ArgumentError, fn -> Authority.new(schema, nil, version: -1) end
      assert_raise ArgumentError, fn -> Authority.new(schema, nil, version: 1.5) end
      assert_raise ArgumentError, fn -> Authority.new(schema, nil, max_history: 0) end
      assert_raise ArgumentError, fn -> apply(Authority, :new, [schema, "not_a_node"]) end

      doc = NodeType.create_and_fill(schema.top_node_type)

      parent = self()

      {_pid, ref} =
        spawn_monitor(fn ->
          Process.flag(:trap_exit, true)
          result = Server.start_link(schema: schema, doc: doc, doc_json: Node.to_json(doc))
          send(parent, {:start_link_result, result})
        end)

      assert_receive {:start_link_result, {:error, err_reason}}, 5_000
      assert_receive {:DOWN, ^ref, :process, _, :normal}, 5_000

      assert match?({:invalid_option, _}, err_reason) or match?({%ArgumentError{}, _}, err_reason)

      server = start_supervised!({Server, schema: schema, doc: doc, max_history: 1})

      # Invalid version types
      assert {:error, :invalid_version} = Server.receive_steps(server, "c1", "0", [])
      assert {:error, :invalid_version} = Server.receive_steps(server, "c1", 0.0, [])

      # Non-list steps_json
      assert {:error, {:invalid_step, _}} =
               Server.receive_steps(server, "c1", 0, %{"bad" => true})

      # Batch exceeding max_history is rejected before step deserialization
      assert {:error, :batch_too_large} =
               Server.receive_steps(server, "c1", 0, [%{"not" => "even_deserialized"}, %{}])

      # Valid out-of-range step fails cleanly
      oob_step = Step.to_json(ReplaceStep.new(500, 500, Slice.empty()))
      assert {:error, {:step_failed, _}} = Server.receive_steps(server, "c1", 0, [oob_step])

      # steps_since invalid bounds
      assert {:error, :invalid_version} = Server.steps_since(server, -1)
      assert {:error, :invalid_version} = Server.steps_since(server, 0.0)
      assert {:error, :invalid_version} = Server.steps_since(server, "0")
      assert {:error, :invalid_version} = Server.steps_since(server, 1)
    end

    test "F5-base: Server supervision child_spec, subscriber validation, idempotency, and empty batch" do
      schema = E2EHelper.basic_schema()
      s1_name = :"e2e_auth_s1_#{System.unique_integer([:positive])}"
      s2_name = :"e2e_auth_s2_#{System.unique_integer([:positive])}"

      s1 = start_supervised!({Server, schema: schema, name: s1_name})
      s2 = start_supervised!({Server, schema: schema, name: s2_name})
      assert s1 != s2

      assert {:error, :invalid_subscriber} = Server.subscribe(s1, nil)
      assert {:error, :invalid_subscriber} = Server.subscribe(s1, :not_a_pid)

      assert :ok = Server.subscribe(s1)
      assert :ok = Server.subscribe(s1)
      assert {:ok, 0} = Server.receive_steps(s1, "c1", 0, [])
      refute_receive {:authority_update, _}, 50

      assert :ok = Server.unsubscribe(s1)
      assert :ok = Server.unsubscribe(s1)
    end

    test "F5-base: Authority snapshot hydration and batch_len == max_history exact retention boundary" do
      schema = E2EHelper.basic_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "x")])
        ])

      auth = Authority.new(schema, doc, version: 100, max_history: 2)
      assert Authority.version(auth) == 100
      assert Authority.first_version(auth) == 100
      assert {:error, :history_unavailable} = Authority.steps_since(auth, 99)
      assert {:ok, [], []} = Authority.steps_since(auth, 100)

      s1 = ReplaceStep.new(2, 2, Slice.new(Fragment.from(Schema.text(schema, "y")), 0, 0))
      s2 = ReplaceStep.new(3, 3, Slice.new(Fragment.from(Schema.text(schema, "z")), 0, 0))
      s3 = ReplaceStep.new(4, 4, Slice.new(Fragment.from(Schema.text(schema, "w")), 0, 0))

      # Batch of size == max_history keeps pre-batch version 100 available
      assert {:ok, auth2} = Authority.receive_steps(auth, "c1", 100, [s1, s2])
      assert Authority.version(auth2) == 102
      assert Authority.first_version(auth2) == 100
      assert {:ok, [^s1, ^s2], ["c1", "c1"]} = Authority.steps_since(auth2, 100)

      # One more step trims version 100
      assert {:ok, auth3} = Authority.receive_steps(auth2, "c2", 102, [s3])
      assert Authority.version(auth3) == 103
      assert Authority.first_version(auth3) == 101
      assert {:error, :history_unavailable} = Authority.steps_since(auth3, 100)
      assert {:ok, [^s2, ^s3], ["c1", "c2"]} = Authority.steps_since(auth3, 101)
    end
  end
end
