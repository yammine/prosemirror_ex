defmodule ProsemirrorEx.Model.UnboundedSchemaTest do
  use ExUnit.Case, async: true

  alias ProsemirrorEx.Authority
  alias ProsemirrorEx.Model.{ContentMatch, Fragment, Node, NodeType, Schema}
  alias ProsemirrorEx.Schema.{Basic, List, Tiptap}
  alias ProsemirrorEx.Transform.Transform

  defp list_schema do
    Schema.new(%{
      "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
      "marks" => Basic.marks()
    })
  end

  defp four_level_schema do
    Schema.new(%{
      "nodes" => [
        {"doc", %{"content" => "outer+"}},
        {"outer", %{"content" => "mid+"}},
        {"mid", %{"content" => "inner+"}},
        {"inner", %{"content" => "leaf_para+"}},
        {"leaf_para", %{"content" => "text*"}},
        {"text", %{"group" => "inline"}}
      ],
      "marks" => []
    })
  end

  describe "R2.1 unbounded-depth create_and_fill & Authority.new" do
    test "2-hop NodeType.create_and_fill on Basic+List bullet_list passes Node.check/1" do
      schema = list_schema()
      bl = NodeType.create_and_fill(schema.nodes["bullet_list"])

      assert bl != nil
      assert :ok == Node.check(bl)
      assert Node.first_child(bl).type.name == "list_item"
      assert Node.first_child(Node.first_child(bl)).type.name == "paragraph"
      assert Node.first_child(Node.first_child(bl)).type.content_match != nil
    end

    test "4-level nested schema create_and_fill and Authority.new pass Node.check/1" do
      schema = four_level_schema()

      doc = NodeType.create_and_fill(schema.nodes["doc"])
      assert doc != nil
      assert :ok == Node.check(doc)

      auth = Authority.new(schema)
      assert :ok == Node.check(Authority.doc(auth))
    end
  end

  describe "R2.2 linebreak_replacement schema preservation" do
    test "schema.linebreak_replacement and edge-hydrated linebreak_replacement have non-nil schema" do
      schema = Basic.schema()
      assert schema.linebreak_replacement.name == "hard_break"
      assert schema.linebreak_replacement.schema != nil
      assert schema.linebreak_replacement.schema.linebreak_replacement.schema != nil

      {p_type, _} = ContentMatch.edge(schema.nodes["doc"].content_match, 0)
      assert p_type.schema != nil
      assert p_type.schema.linebreak_replacement != nil
      assert p_type.schema.linebreak_replacement.schema != nil
    end

    test "code_block -> paragraph -> code_block with hard_break preserves valid doc" do
      schema = Basic.schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "code_block", nil, [Schema.text(schema, "line1\nline2")])
        ])

      tr1 =
        Transform.new(doc)
        |> Transform.set_block_type(1, 1, schema.nodes["paragraph"])

      assert :ok == Node.check(tr1.doc)

      tr2 =
        Transform.new(tr1.doc)
        |> Transform.set_block_type(1, 1, schema.nodes["code_block"])

      assert :ok == Node.check(tr2.doc)
      assert Node.text_between(tr2.doc, 0, tr2.doc.content.size) == "line1\nline2"
    end
  end

  describe "R2.3 ContentMatch.find_wrapping at 1-hop, 2-hop, and 3-hop" do
    test "1-hop edge_node content_match wraps text in paragraph" do
      schema = Basic.schema()
      {bq_type, _} = ContentMatch.edge(schema.nodes["doc"].content_match, 1)
      assert bq_type.name == "blockquote"

      wrappers = ContentMatch.find_wrapping(bq_type.content_match, schema.nodes["text"])
      assert Enum.map(wrappers, & &1.name) == ["paragraph"]
      assert hd(wrappers).schema != nil
      assert hd(wrappers).content_match != nil
    end

    test "2-hop edge_node content_match wraps text in list_item -> paragraph" do
      schema = list_schema()
      bl_type = schema.nodes["bullet_list"]

      wrappers = ContentMatch.find_wrapping(bl_type.content_match, schema.nodes["text"])
      assert Enum.map(wrappers, & &1.name) == ["list_item", "paragraph"]

      Enum.each(wrappers, fn wt ->
        assert wt.schema != nil
        assert wt.content_match != nil
      end)
    end

    test "3-hop wrapping on 4-level schema returns hydrated wrappers" do
      schema = four_level_schema()
      {outer_type, _} = ContentMatch.edge(schema.nodes["doc"].content_match, 0)

      wrappers = ContentMatch.find_wrapping(outer_type.content_match, schema.nodes["text"])
      assert Enum.map(wrappers, & &1.name) == ["mid", "inner", "leaf_para"]

      Enum.each(wrappers, fn wt ->
        assert wt.schema != nil
        assert wt.content_match != nil
      end)
    end
  end

  describe "R2.4 ETF external_size limits" do
    test "Basic, Basic+List, Tiptap, and DOM schemas stay comfortably under 250 KB (including OTP 25 minor_version: 1)" do
      basic = Basic.schema()
      list = list_schema()
      tiptap = Tiptap.schema()
      basic_dom = Basic.schema(dom: true)
      tiptap_dom = Tiptap.schema(dom: true)

      for schema <- [basic, list, tiptap, basic_dom, tiptap_dom] do
        assert {:ok, ^schema} = Schema.validate(schema)
        assert :erlang.external_size(schema) < 250_000
        assert :erlang.external_size(schema, minor_version: 1) < 250_000
        assert byte_size(:erlang.term_to_binary(schema)) < 250_000
        assert byte_size(:erlang.term_to_binary(schema, minor_version: 1)) < 250_000
      end

      # Tight headroom guard for default schemas so OTP 25 encoding never regresses near 250 KB
      assert :erlang.external_size(basic) < 120_000
      assert :erlang.external_size(list) < 150_000
      assert :erlang.external_size(list, minor_version: 1) < 160_000
      assert :erlang.external_size(tiptap) < 150_000
      assert :erlang.external_size(tiptap, minor_version: 1) < 160_000

      assert basic.nodes["hard_break"] == basic.linebreak_replacement
      assert Map.has_key?(list.top_node_type.schema.nodes, "doc")
      assert Map.has_key?(list.top_node_type.schema.nodes, "list_item")
      assert list.top_node_type.schema.nodes["heading"].default_attrs == %{"level" => 1}
      assert Map.has_key?(list.nodes["paragraph"].schema.nodes, "text")

      # No {:packed, _} binary blobs anywhere in compiled schemas
      for schema <- [basic, list, tiptap, basic_dom, tiptap_dom],
          {_name, nt} <- schema.nodes do
        refute match?({:packed, _}, nt.content_match.schema_meta)
      end
    end

    test "2-char Basic, Basic+List, and Tiptap documents stay well under 150 KB" do
      basic = Basic.schema()
      list = list_schema()
      tiptap = Tiptap.schema()

      basic_doc =
        Schema.node(basic, "doc", nil, [
          Schema.node(basic, "paragraph", nil, [Schema.text(basic, "hi")])
        ])

      list_doc =
        Schema.node(list, "doc", nil, [
          Schema.node(list, "paragraph", nil, [Schema.text(list, "hi")])
        ])

      tiptap_doc =
        Schema.node(tiptap, "doc", nil, [
          Schema.node(tiptap, "paragraph", nil, [Schema.text(tiptap, "hi")])
        ])

      for doc <- [basic_doc, list_doc, tiptap_doc] do
        assert :erlang.external_size(doc) < 40_000
        assert :erlang.external_size(doc, minor_version: 1) < 45_000
      end

      auth_doc = Authority.doc(Authority.new(list_doc.type.schema))
      assert :erlang.external_size(auth_doc) < 150_000
    end
  end

  describe "doc.type.schema (core_schema) & hydrated_node.type.schema semantics" do
    test "Authority.new(doc.type.schema) produces valid doc and schema on Basic and Basic+List" do
      for schema <- [Basic.schema(), list_schema()] do
        doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hi")])
          ])

        core = doc.type.schema
        assert {:ok, ^core} = Schema.validate(core)

        auth = Authority.new(core)
        auth_doc = Authority.doc(auth)
        assert :ok == Node.check(auth_doc)
        assert {:ok, _} = Schema.validate(auth_doc.type.schema)
      end
    end

    test "NodeType.create_and_fill works on doc.type.schema.nodes for 1-hop and 2-hop containers" do
      schema = list_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hi")])
        ])

      core = doc.type.schema

      bq = NodeType.create_and_fill(core.nodes["blockquote"])
      assert :ok == Node.check(bq)
      assert Schema.valid_node_type_fields?("blockquote", bq.type)

      assert %Schema{top_node_type: nil, nodes: %{"text" => %NodeType{name: "text"}}} =
               bq.type.schema

      bl = NodeType.create_and_fill(core.nodes["bullet_list"])
      assert :ok == Node.check(bl)
      assert Schema.valid_node_type_fields?("bullet_list", bl.type)

      assert %Schema{top_node_type: nil, nodes: %{"text" => %NodeType{name: "text"}}} =
               bl.type.schema

      assert Node.first_child(bl).type.name == "list_item"
      assert Node.first_child(Node.first_child(bl)).type.name == "paragraph"
    end

    test "ContentMatch APIs work on doc.type.schema.nodes and hydrated non-top nodes carry compact node_schema" do
      schema = list_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hi")])
        ])

      core = doc.type.schema

      assert %NodeType{name: "paragraph"} =
               ContentMatch.default_type(core.nodes["blockquote"].content_match)

      {edge_nt, _next} = ContentMatch.edge(core.nodes["blockquote"].content_match, 0)
      assert Schema.valid_node_type_fields?(edge_nt.name, edge_nt)
      assert %Schema{top_node_type: nil} = edge_nt.schema
      assert Map.keys(edge_nt.schema.nodes) == ["text"]

      assert ContentMatch.inline_content(core.nodes["paragraph"].content_match) == true

      bq_wrappers =
        ContentMatch.find_wrapping(
          core.nodes["blockquote"].content_match,
          core.nodes["text"]
        )

      assert Enum.map(bq_wrappers, & &1.name) == ["paragraph"]
      assert Schema.valid_node_type_fields?("paragraph", hd(bq_wrappers))
      assert %Schema{top_node_type: nil} = hd(bq_wrappers).schema

      bl_wrappers =
        ContentMatch.find_wrapping(
          core.nodes["bullet_list"].content_match,
          core.nodes["text"]
        )

      assert Enum.map(bl_wrappers, & &1.name) == ["list_item", "paragraph"]

      Enum.each(bl_wrappers, fn wt ->
        assert Schema.valid_node_type_fields?(wt.name, wt)
        assert %Schema{top_node_type: nil} = wt.schema
        assert Map.keys(wt.schema.nodes) == ["text"]
      end)

      filled =
        ContentMatch.fill_before(
          core.nodes["blockquote"].content_match,
          Fragment.empty(),
          true
        )

      assert %Fragment{} = filled
      assert Fragment.first_child(filled).type.name == "paragraph"
      assert %Schema{top_node_type: nil} = Fragment.first_child(filled).type.schema
      assert Map.keys(Fragment.first_child(filled).type.schema.nodes) == ["text"]

      {bq_edge, _} = ContentMatch.edge(doc.type.content_match, 1)
      assert Schema.valid_node_type_fields?(bq_edge.name, bq_edge)
      assert %Schema{top_node_type: nil} = bq_edge.schema
      assert Map.keys(bq_edge.schema.nodes) == ["text"]
    end

    test "leaf-only :schema_data pruning preserves marks declared on leaf nodes" do
      schema =
        Schema.new(%{
          "nodes" => [
            {"doc", %{"content" => "paragraph+"}},
            {"paragraph", %{"content" => "(text | badge)*", "group" => "block"}},
            {"blockquote", %{"content" => "paragraph+", "group" => "block"}},
            {"text", %{"group" => "inline"}},
            {"badge", %{"inline" => true, "marks" => "em"}}
          ],
          "marks" => [
            {"em", %{}},
            {"strong", %{}}
          ]
        })

      assert {:ok, ^schema} = Schema.validate(schema)

      assert %NodeType{name: "badge"} =
               badge_nt = ContentMatch.default_type(schema.nodes["paragraph"].content_match)

      assert NodeType.allows_mark_type(badge_nt, schema.marks["em"])
      refute NodeType.allows_mark_type(badge_nt, schema.marks["strong"])
      assert %Schema{top_node_type: nil} = badge_nt.schema
      assert Map.keys(badge_nt.schema.nodes) == ["text"]
    end
  end

  describe "ContentMatch.precompute_wrappings/1" do
    test "works on top-level schema, doc.type.schema, standalone ContentMatch.parse/3, and empty" do
      schema = list_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hi")])
        ])

      core = doc.type.schema

      cm_top = ContentMatch.precompute_wrappings(schema.nodes["doc"].content_match)
      assert %ContentMatch{} = cm_top

      bl_pw = ContentMatch.precompute_wrappings(schema.nodes["bullet_list"].content_match)
      wrappers = ContentMatch.find_wrapping(bl_pw, schema.nodes["text"])
      assert Enum.map(wrappers, & &1.name) == ["list_item", "paragraph"]
      assert Enum.all?(wrappers, &(&1.schema != nil))

      core_pw = ContentMatch.precompute_wrappings(core.nodes["bullet_list"].content_match)
      core_wrappers = ContentMatch.find_wrapping(core_pw, core.nodes["text"])
      assert Enum.map(core_wrappers, & &1.name) == ["list_item", "paragraph"]
      assert Enum.all?(core_wrappers, &(&1.schema != nil))

      assert ContentMatch.empty() == ContentMatch.precompute_wrappings(ContentMatch.empty())

      standalone_nodes = %{
        "box" => %NodeType{
          name: "box",
          is_block: true,
          is_inline: false,
          is_leaf: false,
          is_text: false,
          groups: [],
          attrs: %{}
        },
        "text" => %NodeType{
          name: "text",
          is_block: false,
          is_inline: true,
          is_leaf: true,
          is_text: true,
          groups: [],
          attrs: %{}
        }
      }

      standalone_cm =
        ContentMatch.parse("text*", standalone_nodes)
        |> ContentMatch.precompute_wrappings()

      assert [] == ContentMatch.find_wrapping(standalone_cm, standalone_nodes["text"])

      # Regression: standalone ContentMatch.parse/3 given Schema.new/1 NodeTypes keeps
      # NodeType structs (not binary names) in wrap_cache across packed inner children
      cm_parse_p =
        ContentMatch.parse("paragraph+", schema.nodes) |> ContentMatch.precompute_wrappings()

      assert ContentMatch.resolvable?(cm_parse_p)
      assert [wrapped_p] = ContentMatch.find_wrapping(cm_parse_p, schema.nodes["text"])
      assert wrapped_p.name == "paragraph"
      assert wrapped_p.schema != nil

      # 3-hop standalone ContentMatch.parse/3 with Schema.new/1 NodeTypes
      cm_parse_bl =
        ContentMatch.parse("bullet_list+", schema.nodes) |> ContentMatch.precompute_wrappings()

      assert ContentMatch.resolvable?(cm_parse_bl)
      wrappers_bl = ContentMatch.find_wrapping(cm_parse_bl, schema.nodes["text"])
      assert Enum.map(wrappers_bl, & &1.name) == ["bullet_list", "list_item", "paragraph"]
      assert Enum.all?(wrappers_bl, &(&1.schema != nil))

      # Packed schema ContentMatch keeps binary names in wrap_cache for compact ETF size
      assert ["paragraph"] == cm_top.wrap_cache["text"]
    end
  end

  describe "custom 1-arity validate functions across packed bundle hydration" do
    test "1-arity attr validate function is enforced on Schema.node, Node.check, Node.decode, Node.validate, and hydrated edges" do
      custom_schema =
        Schema.new(%{
          "nodes" => [
            {"doc", %{"content" => "heading+"}},
            {"heading",
             %{
               "content" => "text*",
               "attrs" => %{
                 "level" => %{
                   "default" => 1,
                   "validate" => fn v ->
                     unless is_integer(v) and v in 1..6 do
                       raise "Invalid heading level: #{inspect(v)}"
                     end
                   end
                 }
               }
             }},
            {"text", %{}}
          ],
          "marks" => []
        })

      doc =
        Schema.node(custom_schema, "doc", nil, [
          Schema.node(custom_schema, "heading", %{"level" => 2}, [
            Schema.text(custom_schema, "ok")
          ])
        ])

      assert :ok == Node.check(doc)

      bad_heading =
        Schema.node(custom_schema, "heading", %{"level" => 9}, [
          Schema.text(custom_schema, "bad")
        ])

      assert_raise RuntimeError, ~r/Invalid heading level/, fn ->
        Node.check(bad_heading)
      end

      assert {:error, _} =
               Node.decode(custom_schema, %{
                 "type" => "heading",
                 "attrs" => %{"level" => 9}
               })

      {hydrated_h, _} = ContentMatch.edge(doc.type.content_match, 0)
      bad_node = NodeType.create(hydrated_h, %{"level" => 99}, [])
      assert {:error, _} = Node.validate(bad_node)

      core_filled = NodeType.create_and_fill(doc.type.schema.nodes["heading"], %{"level" => 3})
      assert :ok == Node.check(core_filled)

      assert_raise RuntimeError, ~r/Invalid heading level/, fn ->
        NodeType.check_attrs(doc.type.schema.nodes["heading"], %{"level" => 0})
      end
    end
  end

  describe "ContentMatch.update_node_types/2 on packed ContentMatch" do
    test "updates edge/2, default_type/1, fill_before/4, and find_wrapping/2 on schema.nodes and doc.type.schema.nodes" do
      schema = list_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hi")])
        ])

      for %Schema{} = target_schema <- [schema, doc.type.schema] do
        %NodeType{} = base_p = target_schema.nodes["paragraph"]

        custom_p = %NodeType{
          base_p
          | attrs:
              Map.put(base_p.attrs, "custom", %{has_default: true, default: true, validate: nil}),
            default_attrs: %{"custom" => true}
        }

        cm2 =
          ContentMatch.update_node_types(
            target_schema.nodes["doc"].content_match,
            %{"paragraph" => custom_p}
          )

        %NodeType{} = doc_nt = target_schema.nodes["doc"]
        %NodeType{} = top_nt = target_schema.top_node_type

        assert {:ok, _} =
                 Schema.validate(%Schema{
                   target_schema
                   | nodes:
                       Map.put(
                         target_schema.nodes,
                         "doc",
                         %NodeType{doc_nt | content_match: cm2}
                       ),
                     top_node_type: %NodeType{top_nt | content_match: cm2}
                 })

        {edge_p, next_cm} = ContentMatch.edge(cm2, 0)
        assert edge_p.name == "paragraph"
        assert edge_p.default_attrs == %{"custom" => true}
        assert ContentMatch.default_type(next_cm).default_attrs == %{"custom" => true}

        dt = ContentMatch.default_type(cm2)
        assert dt.name == "paragraph"
        assert dt.default_attrs == %{"custom" => true}

        filled = ContentMatch.fill_before(cm2, Fragment.empty(), true)
        assert %Fragment{} = filled
        filled_child = Fragment.first_child(filled)
        assert filled_child.type.name == "paragraph"
        assert filled_child.attrs == %{"custom" => true}

        if base_p.schema != nil do
          assert filled_child.type.default_attrs == %{"custom" => true}
          assert Node.check(filled_child) == :ok
        end

        wrappers = ContentMatch.find_wrapping(cm2, target_schema.nodes["text"])
        assert [wrapped_p] = wrappers
        assert wrapped_p.name == "paragraph"
        assert wrapped_p.default_attrs == %{"custom" => true}

        # Precomputed wrap_cache preserves binary-name lookup against updated node_types
        pre_cm2 =
          target_schema.nodes["doc"].content_match
          |> ContentMatch.precompute_wrappings()
          |> ContentMatch.update_node_types(%{"paragraph" => custom_p})

        assert [pre_wrapped_p] =
                 ContentMatch.find_wrapping(pre_cm2, target_schema.nodes["text"])

        assert pre_wrapped_p.default_attrs == %{"custom" => true}
      end
    end
  end
end
