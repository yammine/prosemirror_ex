defmodule ProsemirrorEx.Transform.AttrStepTest do
  use ExUnit.Case, async: true

  import ProsemirrorEx.TestHelpers

  alias ProsemirrorEx.Authority.Server
  alias ProsemirrorEx.Model.{Fragment, Node, Schema}
  alias ProsemirrorEx.Schema.{Basic, List}

  alias ProsemirrorEx.Transform

  alias ProsemirrorEx.Transform.{
    AddNodeMarkStep,
    AttrStep,
    DocAttrStep,
    RemoveNodeMarkStep,
    Step,
    StepMap,
    TransformError
  }

  # Helper to test step JSON round-trip
  defp test_step_json(doc_node, step_module, step) do
    schema = test_schema()

    # Apply the step
    result = step_module.apply(step, doc_node)
    assert result.failed == nil, "Step should apply successfully: #{inspect(result.failed)}"

    # Serialize to JSON
    json = step_module.to_json(step)

    # Deserialize
    recovered = Step.from_json(schema, json)

    # Apply the recovered step
    result2 = step_module.apply(recovered, doc_node)
    assert result2.failed == nil, "Recovered step should apply successfully"

    # Results should be equal
    assert Node.eq(result.doc, result2.doc),
           "JSON round-trip should produce same result"
  end

  describe "AttrStep" do
    test "sets an attribute on a node" do
      {doc_node, _} = doc([h1(["hello"])])

      step = AttrStep.new(0, "level", 2)
      result = AttrStep.apply(step, doc_node)
      assert result.failed == nil

      {expected, _} = doc([h2(["hello"])])
      assert Node.eq(result.doc, expected)
    end

    test "fails when no node at position" do
      {doc_node, _} = doc([p(["hello"])])

      step = AttrStep.new(100, "level", 2)
      result = AttrStep.apply(step, doc_node)
      assert result.failed != nil
    end

    test "fails gracefully when applied to a text node" do
      {doc_node, _} = doc([p(["hello"])])

      step = AttrStep.new(2, "level", 2)
      result = AttrStep.apply(step, doc_node)
      assert result.failed != nil
      assert result.doc == nil
    end

    test "invert does not crash when no node at position" do
      {doc_node, _} = doc([p(["hello"])])

      step = AttrStep.new(100, "level", 2)
      inv = AttrStep.invert(step, doc_node)
      assert inv == AttrStep.new(100, "level", nil)
    end

    test "AttrStep, AddNodeMarkStep, and RemoveNodeMarkStep map matches JS prosemirror-transform@1.11.0 on pure insertions" do
      schema = test_schema()
      em_mark = Schema.mark(schema, "em")
      ins_at_0 = StepMap.new([0, 0, 5])
      ins_at_5 = StepMap.new([5, 0, 3])

      # Pure insertion exactly at step.pos sets DEL_AFTER -> map returns nil (matching JS)
      assert AttrStep.map(AttrStep.new(0, "level", 2), ins_at_0) == nil
      assert AddNodeMarkStep.map(AddNodeMarkStep.new(0, em_mark), ins_at_0) == nil
      assert RemoveNodeMarkStep.map(RemoveNodeMarkStep.new(0, em_mark), ins_at_0) == nil

      # Pure insertion strictly before step.pos shifts pos forward cleanly
      assert AttrStep.map(AttrStep.new(1, "level", 2), ins_at_0) == AttrStep.new(6, "level", 2)

      assert AddNodeMarkStep.map(AddNodeMarkStep.new(1, em_mark), ins_at_0) ==
               AddNodeMarkStep.new(6, em_mark)

      assert RemoveNodeMarkStep.map(RemoveNodeMarkStep.new(1, em_mark), ins_at_0) ==
               RemoveNodeMarkStep.new(6, em_mark)

      # Pure insertion strictly after step.pos leaves pos unchanged
      assert AttrStep.map(AttrStep.new(2, "level", 2), ins_at_5) == AttrStep.new(2, "level", 2)

      assert AddNodeMarkStep.map(AddNodeMarkStep.new(2, em_mark), ins_at_5) ==
               AddNodeMarkStep.new(2, em_mark)

      assert RemoveNodeMarkStep.map(RemoveNodeMarkStep.new(2, em_mark), ins_at_5) ==
               RemoveNodeMarkStep.new(2, em_mark)
    end

    test "step_map returns empty StepMap" do
      step = AttrStep.new(0, "level", 2)
      map = AttrStep.step_map(step)
      assert map.ranges == []
    end

    test "invert restores original attribute" do
      {doc_node, _} = doc([h1(["hello"])])

      step = AttrStep.new(0, "level", 2)
      result = AttrStep.apply(step, doc_node)
      assert result.failed == nil

      inv = AttrStep.invert(step, doc_node)
      inv_result = AttrStep.apply(inv, result.doc)
      assert inv_result.failed == nil
      assert Node.eq(inv_result.doc, doc_node)
    end

    test "map through identity returns same step" do
      step = AttrStep.new(0, "level", 2)
      mapped = AttrStep.map(step, StepMap.empty())
      assert mapped.pos == 0
      assert mapped.attr == "level"
      assert mapped.value == 2
    end

    test "map returns nil when position is deleted" do
      step = AttrStep.new(2, "level", 2)
      map = %StepMap{ranges: [1, 5, 0], inverted: false}
      mapped = AttrStep.map(step, map)
      assert mapped == nil
    end

    test "to_json serializes correctly" do
      step = AttrStep.new(0, "level", 3)
      json = AttrStep.to_json(step)
      assert json["stepType"] == "attr"
      assert json["pos"] == 0
      assert json["attr"] == "level"
      assert json["value"] == 3
    end

    test "from_json raises on invalid input" do
      schema = test_schema()

      assert_raise ArgumentError, fn ->
        AttrStep.from_json(schema, %{})
      end

      assert_raise ArgumentError, fn ->
        AttrStep.from_json(schema, %{"pos" => 0})
      end
    end

    test "from_json deserializes correctly" do
      schema = test_schema()
      json = %{"stepType" => "attr", "pos" => 0, "attr" => "level", "value" => 3}
      step = AttrStep.from_json(schema, json)
      assert step.pos == 0
      assert step.attr == "level"
      assert step.value == 3
    end

    test "JSON round-trip" do
      {doc_node, _} = doc([h1(["hello"])])
      step = AttrStep.new(0, "level", 2)
      test_step_json(doc_node, AttrStep, step)
    end

    test "JSON round-trip with nil value" do
      {doc_node, _} = doc([h1(["hello"])])
      step = AttrStep.new(0, "level", nil)
      test_step_json(doc_node, AttrStep, step)
    end
  end

  describe "DocAttrStep" do
    setup do
      # Create a schema with doc-level attrs for testing
      schema_with_doc_attrs =
        Schema.new(%{
          "nodes" => [
            {"doc", %{"content" => "block+", "attrs" => %{"meta" => %{"default" => nil}}}},
            {"paragraph", %{"content" => "inline*", "group" => "block"}},
            {"text", %{"group" => "inline"}}
          ],
          "marks" => []
        })

      %{schema: schema_with_doc_attrs}
    end

    test "sets an attribute on the doc node", %{schema: schema} do
      p_type = Schema.node_type(schema, "paragraph")
      text = Schema.text(schema, "hello")
      p_node = ProsemirrorEx.Model.NodeType.create(p_type, nil, Fragment.from(text), nil)
      doc_type = Schema.node_type(schema, "doc")
      doc_node = ProsemirrorEx.Model.NodeType.create(doc_type, nil, Fragment.from(p_node), nil)

      step = DocAttrStep.new("meta", "value")
      result = DocAttrStep.apply(step, doc_node)
      assert result.failed == nil
      assert result.doc.attrs["meta"] == "value"
    end

    test "step_map returns empty StepMap" do
      step = DocAttrStep.new("meta", "value")
      map = DocAttrStep.step_map(step)
      assert map.ranges == []
    end

    test "invert restores original doc attribute", %{schema: schema} do
      p_type = Schema.node_type(schema, "paragraph")
      text = Schema.text(schema, "hello")
      p_node = ProsemirrorEx.Model.NodeType.create(p_type, nil, Fragment.from(text), nil)
      doc_type = Schema.node_type(schema, "doc")
      doc_node = ProsemirrorEx.Model.NodeType.create(doc_type, nil, Fragment.from(p_node), nil)

      step = DocAttrStep.new("meta", "value")
      result = DocAttrStep.apply(step, doc_node)
      assert result.failed == nil

      inv = DocAttrStep.invert(step, doc_node)
      inv_result = DocAttrStep.apply(inv, result.doc)
      assert inv_result.failed == nil
      assert inv_result.doc.attrs == doc_node.attrs
    end

    test "map returns self" do
      step = DocAttrStep.new("meta", "value")
      mapped = DocAttrStep.map(step, StepMap.empty())
      assert mapped == step
    end

    test "to_json serializes correctly" do
      step = DocAttrStep.new("meta", "value")
      json = DocAttrStep.to_json(step)
      assert json["stepType"] == "docAttr"
      assert json["attr"] == "meta"
      assert json["value"] == "value"
    end

    test "from_json raises on invalid input" do
      schema = test_schema()

      assert_raise ArgumentError, fn ->
        DocAttrStep.from_json(schema, %{})
      end
    end

    test "from_json deserializes correctly" do
      schema = test_schema()
      json = %{"stepType" => "docAttr", "attr" => "meta", "value" => "test"}
      step = DocAttrStep.from_json(schema, json)
      assert step.attr == "meta"
      assert step.value == "test"
    end

    test "JSON round-trip", %{schema: schema} do
      p_type = Schema.node_type(schema, "paragraph")
      text = Schema.text(schema, "hello")
      p_node = ProsemirrorEx.Model.NodeType.create(p_type, nil, Fragment.from(text), nil)
      doc_type = Schema.node_type(schema, "doc")
      doc_node = ProsemirrorEx.Model.NodeType.create(doc_type, nil, Fragment.from(p_node), nil)

      step = DocAttrStep.new("meta", "value")

      # Apply the step
      result = DocAttrStep.apply(step, doc_node)
      assert result.failed == nil

      # Serialize to JSON
      json = DocAttrStep.to_json(step)

      # Deserialize (use the schema with doc attrs)
      recovered = DocAttrStep.from_json(schema, json)

      # Apply the recovered step
      result2 = DocAttrStep.apply(recovered, doc_node)
      assert result2.failed == nil

      assert Node.eq(result.doc, result2.doc)
    end

    test "merge returns nil (no merge support)" do
      step1 = DocAttrStep.new("meta", "a")
      step2 = DocAttrStep.new("meta", "b")
      assert DocAttrStep.merge(step1, step2) == nil
    end
  end

  describe "R2.7 attribute validation via NodeType.check_attrs/2" do
    test "AttrStep rejects invalid attr types and unknown attrs on Basic + List schema" do
      schema =
        Schema.new(%{
          "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
          "marks" => Basic.marks()
        })

      heading_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "hi")]),
          Schema.node(schema, "ordered_list", %{"order" => 1}, [
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "item")])
            ])
          ]),
          Schema.node(schema, "paragraph", nil, [
            Schema.node(schema, "image", %{"src" => "a.png", "alt" => nil})
          ])
        ])

      # Valid AttrSteps succeed (including string|null union for alt)
      assert %{failed: nil, doc: d1} = AttrStep.apply(AttrStep.new(0, "level", 3), heading_doc)
      assert Node.node_at(d1, 0).attrs["level"] == 3

      # Positions: heading ("hi" = 2, total 4), ordered_list at 4, list_item at 5,
      # para at 6, text "item" 7..11, close para 12, li 13, ol 14 -> second para at 14, image at 15
      assert %{failed: nil, doc: d2} = AttrStep.apply(AttrStep.new(15, "alt", "pic"), heading_doc)
      assert Node.node_at(d2, 15).attrs["alt"] == "pic"
      assert %{failed: nil} = AttrStep.apply(AttrStep.new(15, "alt", nil), d2)

      # Invalid types fail cleanly with StepResult.fail
      for bad_step <- [
            AttrStep.new(0, "level", "2"),
            AttrStep.new(0, "level", nil),
            AttrStep.new(4, "order", "1"),
            AttrStep.new(15, "src", 123),
            AttrStep.new(15, "src", nil),
            AttrStep.new(0, "bogus_attr", "anything"),
            AttrStep.new(0, :not_a_binary, 2),
            AttrStep.new("0", "level", 2)
          ] do
        res = AttrStep.apply(bad_step, heading_doc)
        assert res.doc == nil
        assert is_binary(res.failed)
      end

      assert_raise TransformError, fn ->
        Transform.new(heading_doc) |> Transform.step(AttrStep.new(0, "level", "2"))
      end

      assert_raise TransformError, fn ->
        Transform.new(heading_doc) |> Transform.step(AttrStep.new(0, "bogus", 1))
      end

      {:ok, server} = Server.start_link(schema: schema, doc: heading_doc)

      assert {:error, {:step_failed, _}} =
               Server.receive_steps(server, "c1", 0, [
                 AttrStep.to_json(AttrStep.new(0, "level", "2"))
               ])

      assert {:error, {:step_failed, _}} =
               Server.receive_steps(server, "c1", 0, [
                 AttrStep.to_json(AttrStep.new(0, "unknown", 1))
               ])

      assert Server.get_version(server) == 0
      assert Server.get_doc(server) == {Node.to_json(heading_doc), 0}
    end

    test "AttrStep and DocAttrStep catch exceptions from custom validate functions" do
      schema =
        Schema.new(%{
          "nodes" => [
            {"doc",
             %{
               "content" => "block+",
               "attrs" => %{
                 "title" => %{
                   "default" => "init",
                   "validate" => fn v ->
                     unless is_binary(v) and String.length(v) <= 5 do
                       raise ArgumentError, "title too long or not string"
                     end
                   end
                 },
                 "rev" => %{"default" => 1, "validate" => "number"}
               }
             }},
            {"paragraph",
             %{
               "content" => "inline*",
               "group" => "block",
               "attrs" => %{
                 "align" => %{
                   "default" => "left",
                   "validate" => fn v ->
                     unless v in ["left", "center", "right"] do
                       raise "invalid align"
                     end
                   end
                 }
               }
             }},
            {"text", %{"group" => "inline"}}
          ],
          "marks" => []
        })

      doc_node =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hi")])
        ])

      assert %{failed: nil} = AttrStep.apply(AttrStep.new(0, "align", "center"), doc_node)

      assert %{doc: nil, failed: "invalid align"} =
               AttrStep.apply(AttrStep.new(0, "align", "justify"), doc_node)

      assert %{failed: nil} = DocAttrStep.apply(DocAttrStep.new("title", "ok"), doc_node)

      assert %{doc: nil, failed: "title too long or not string"} =
               DocAttrStep.apply(DocAttrStep.new("title", "way too long"), doc_node)

      assert %{doc: nil, failed: msg} = DocAttrStep.apply(DocAttrStep.new("rev", "bad"), doc_node)
      assert is_binary(msg)

      assert %{doc: nil, failed: msg2} =
               DocAttrStep.apply(DocAttrStep.new("unknown", 1), doc_node)

      assert msg2 =~ "Unsupported attribute unknown"

      assert %{doc: nil, failed: _} = DocAttrStep.apply(DocAttrStep.new(123, "x"), doc_node)

      {:ok, server} = Server.start_link(schema: schema, doc: doc_node)

      assert {:error, {:step_failed, "title too long or not string"}} =
               Server.receive_steps(server, "c1", 0, [
                 DocAttrStep.to_json(DocAttrStep.new("title", "way too long"))
               ])

      assert Server.get_version(server) == 0
    end
  end
end
