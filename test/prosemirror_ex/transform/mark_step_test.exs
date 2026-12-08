defmodule ProsemirrorEx.Transform.MarkStepTest do
  use ExUnit.Case, async: true

  import ProsemirrorEx.TestHelpers

  alias ProsemirrorEx.Model.{Mark, MarkType, Node}

  alias ProsemirrorEx.Transform.{
    AddMarkStep,
    AddNodeMarkStep,
    RemoveMarkStep,
    RemoveNodeMarkStep,
    Step,
    StepMap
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

  describe "AddMarkStep" do
    test "adds a mark to inline content" do
      {doc_node, _} = doc([p(["hello"])])
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)

      step = AddMarkStep.new(1, 6, em_mark)
      result = AddMarkStep.apply(step, doc_node)
      assert result.failed == nil

      {expected, _} = doc([p([em(["hello"])])])
      assert Node.eq(result.doc, expected)
    end

    test "adds a mark to partial inline content" do
      {doc_node, _} = doc([p(["hello"])])
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)

      step = AddMarkStep.new(2, 4, em_mark)
      result = AddMarkStep.apply(step, doc_node)
      assert result.failed == nil

      {expected, _} = doc([p(["h", em(["el"]), "lo"])])
      assert Node.eq(result.doc, expected)
    end

    test "step_map returns empty StepMap" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step = AddMarkStep.new(1, 6, em_mark)
      map = AddMarkStep.step_map(step)
      assert map.ranges == []
    end

    test "invert returns RemoveMarkStep" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step = AddMarkStep.new(1, 6, em_mark)
      inv = AddMarkStep.invert(step, nil)
      assert inv.__struct__ == RemoveMarkStep
      assert inv.from == 1
      assert inv.to == 6
      assert Mark.eq(inv.mark, em_mark)
    end

    test "map through identity returns same range" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step = AddMarkStep.new(2, 5, em_mark)
      mapped = AddMarkStep.map(step, StepMap.empty())
      assert mapped.from == 2
      assert mapped.to == 5
    end

    test "map returns nil when range is collapsed or deleted" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step = AddMarkStep.new(2, 5, em_mark)
      # A map that deletes positions 1-6
      map = %StepMap{ranges: [1, 5, 0], inverted: false}
      mapped = AddMarkStep.map(step, map)
      assert mapped == nil
    end

    test "merge overlapping ranges with same mark" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step1 = AddMarkStep.new(1, 3, em_mark)
      step2 = AddMarkStep.new(2, 4, em_mark)
      merged = AddMarkStep.merge(step1, step2)
      assert merged != nil
      assert merged.from == 1
      assert merged.to == 4
    end

    test "merge adjacent ranges with same mark" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step1 = AddMarkStep.new(1, 2, em_mark)
      step2 = AddMarkStep.new(2, 4, em_mark)
      merged = AddMarkStep.merge(step1, step2)
      assert merged != nil
      assert merged.from == 1
      assert merged.to == 4
    end

    test "does not merge separate ranges" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step1 = AddMarkStep.new(1, 2, em_mark)
      step2 = AddMarkStep.new(3, 4, em_mark)
      merged = AddMarkStep.merge(step1, step2)
      assert merged == nil
    end

    test "JSON round-trip" do
      {doc_node, _} = doc([p(["hello"])])
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step = AddMarkStep.new(1, 6, em_mark)
      test_step_json(doc_node, AddMarkStep, step)
    end

    test "to_json serializes correctly" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step = AddMarkStep.new(1, 6, em_mark)
      json = AddMarkStep.to_json(step)
      assert json["stepType"] == "addMark"
      assert json["from"] == 1
      assert json["to"] == 6
      assert json["mark"]["type"] == "em"
    end

    test "from_json raises on invalid input" do
      schema = test_schema()

      assert_raise ArgumentError, fn ->
        AddMarkStep.from_json(schema, %{})
      end
    end
  end

  describe "RemoveMarkStep" do
    test "removes a mark from inline content" do
      {doc_node, _} = doc([p([em(["hello"])])])
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)

      step = RemoveMarkStep.new(1, 6, em_mark)
      result = RemoveMarkStep.apply(step, doc_node)
      assert result.failed == nil

      {expected, _} = doc([p(["hello"])])
      assert Node.eq(result.doc, expected)
    end

    test "removes a mark from partial content" do
      {doc_node, _} = doc([p([em(["hello"])])])
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)

      step = RemoveMarkStep.new(2, 4, em_mark)
      result = RemoveMarkStep.apply(step, doc_node)
      assert result.failed == nil

      {expected, _} = doc([p([em(["h"]), "el", em(["lo"])])])
      assert Node.eq(result.doc, expected)
    end

    test "step_map returns empty StepMap" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step = RemoveMarkStep.new(1, 6, em_mark)
      map = RemoveMarkStep.step_map(step)
      assert map.ranges == []
    end

    test "invert returns AddMarkStep" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step = RemoveMarkStep.new(1, 6, em_mark)
      inv = RemoveMarkStep.invert(step, nil)
      assert inv.__struct__ == AddMarkStep
      assert inv.from == 1
      assert inv.to == 6
    end

    test "merge overlapping ranges with same mark" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step1 = RemoveMarkStep.new(1, 3, em_mark)
      step2 = RemoveMarkStep.new(2, 4, em_mark)
      merged = RemoveMarkStep.merge(step1, step2)
      assert merged != nil
      assert merged.from == 1
      assert merged.to == 4
    end

    test "does not merge separate ranges" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step1 = RemoveMarkStep.new(1, 2, em_mark)
      step2 = RemoveMarkStep.new(3, 4, em_mark)
      merged = RemoveMarkStep.merge(step1, step2)
      assert merged == nil
    end

    test "JSON round-trip" do
      {doc_node, _} = doc([p([em(["hello"])])])
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step = RemoveMarkStep.new(1, 6, em_mark)
      test_step_json(doc_node, RemoveMarkStep, step)
    end

    test "to_json serializes correctly" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step = RemoveMarkStep.new(1, 6, em_mark)
      json = RemoveMarkStep.to_json(step)
      assert json["stepType"] == "removeMark"
      assert json["from"] == 1
      assert json["to"] == 6
      assert json["mark"]["type"] == "em"
    end

    test "from_json raises on invalid input" do
      schema = test_schema()

      assert_raise ArgumentError, fn ->
        RemoveMarkStep.from_json(schema, %{})
      end
    end
  end

  describe "AddNodeMarkStep" do
    test "adds a mark to an inline leaf node (image)" do
      # Image is an inline leaf node that can have marks
      {doc_node, _} = doc([p([img()])])
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)

      # Add mark to the image node at position 1 (inside paragraph)
      step = AddNodeMarkStep.new(1, em_mark)
      result = AddNodeMarkStep.apply(step, doc_node)
      assert result.failed == nil

      # The image should now have the em mark
      img_node = Node.node_at(result.doc, 1)
      assert Mark.is_in_set(em_mark, img_node.marks || [])
    end

    test "fails when no node at position" do
      {doc_node, _} = doc([p(["hello"])])
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)

      step = AddNodeMarkStep.new(100, em_mark)
      result = AddNodeMarkStep.apply(step, doc_node)
      assert result.failed != nil
    end

    test "step_map returns empty StepMap" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step = AddNodeMarkStep.new(1, em_mark)
      map = AddNodeMarkStep.step_map(step)
      assert map.ranges == []
    end

    test "invert returns RemoveNodeMarkStep when mark is new" do
      {doc_node, _} = doc([p([img()])])
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step = AddNodeMarkStep.new(1, em_mark)
      inv = AddNodeMarkStep.invert(step, doc_node)
      assert inv.__struct__ == RemoveNodeMarkStep
      assert inv.pos == 1
    end

    test "map returns nil when position is deleted" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step = AddNodeMarkStep.new(2, em_mark)
      map = %StepMap{ranges: [1, 5, 0], inverted: false}
      mapped = AddNodeMarkStep.map(step, map)
      assert mapped == nil
    end

    test "to_json serializes correctly" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step = AddNodeMarkStep.new(1, em_mark)
      json = AddNodeMarkStep.to_json(step)
      assert json["stepType"] == "addNodeMark"
      assert json["pos"] == 1
      assert json["mark"]["type"] == "em"
    end

    test "from_json raises on invalid input" do
      schema = test_schema()

      assert_raise ArgumentError, fn ->
        AddNodeMarkStep.from_json(schema, %{})
      end
    end

    test "fails gracefully when applied to a text node" do
      {doc_node, _} = doc([p(["hello"])])
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"])

      step = AddNodeMarkStep.new(2, em_mark)
      result = AddNodeMarkStep.apply(step, doc_node)
      assert result.failed != nil
      assert result.doc == nil
    end

    test "returns nil on pure insertion at step.pos and shifts on earlier insertion (JS parity)" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"])
      ins_at_0 = StepMap.new([0, 0, 5])

      assert AddNodeMarkStep.map(AddNodeMarkStep.new(0, em_mark), ins_at_0) == nil

      mapped = AddNodeMarkStep.map(AddNodeMarkStep.new(1, em_mark), ins_at_0)
      assert mapped != nil
      assert mapped.pos == 6
    end

    test "invert handles replacing an excluded mark and re-adding an existing mark" do
      excl_schema =
        ProsemirrorEx.Model.Schema.new(%{
          "nodes" => [
            {"doc", %{"content" => "block+"}},
            {"paragraph", %{"content" => "inline*", "group" => "block"}},
            {"text", %{"group" => "inline"}},
            {"image",
             %{
               "group" => "inline",
               "inline" => true,
               "attrs" => %{"src" => %{"default" => "a.png"}}
             }}
          ],
          "marks" => [
            {"alpha", %{"excludes" => "beta"}},
            {"beta", %{"excludes" => "alpha"}}
          ]
        })

      alpha = MarkType.create(excl_schema.marks["alpha"])
      beta = MarkType.create(excl_schema.marks["beta"])

      img_node =
        ProsemirrorEx.Model.NodeType.create(excl_schema.nodes["image"], nil, nil, [alpha])

      p_node =
        ProsemirrorEx.Model.NodeType.create(excl_schema.nodes["paragraph"], nil, [img_node])

      doc_node = ProsemirrorEx.Model.NodeType.create(excl_schema.nodes["doc"], nil, [p_node])

      # Adding beta replaces alpha -> invert restores alpha
      inv_replace = AddNodeMarkStep.invert(AddNodeMarkStep.new(1, beta), doc_node)
      assert inv_replace.__struct__ == AddNodeMarkStep
      assert Mark.eq(inv_replace.mark, alpha)

      # Adding alpha when alpha is already present -> invert returns AddNodeMarkStep(1, alpha)
      inv_same = AddNodeMarkStep.invert(AddNodeMarkStep.new(1, alpha), doc_node)
      assert inv_same.__struct__ == AddNodeMarkStep
      assert Mark.eq(inv_same.mark, alpha)
    end

    test "JSON round-trip" do
      {doc_node, _} = doc([p([img()])])
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step = AddNodeMarkStep.new(1, em_mark)
      test_step_json(doc_node, AddNodeMarkStep, step)
    end
  end

  describe "RemoveNodeMarkStep" do
    test "removes a mark from a node" do
      {doc_node, _} = doc([p([img()])])
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)

      # Add mark first
      add_step = AddNodeMarkStep.new(1, em_mark)
      result = AddNodeMarkStep.apply(add_step, doc_node)
      assert result.failed == nil
      marked_doc = result.doc

      # Now remove it
      step = RemoveNodeMarkStep.new(1, em_mark)
      result2 = RemoveNodeMarkStep.apply(step, marked_doc)
      assert result2.failed == nil
      assert Node.eq(result2.doc, doc_node)
    end

    test "fails when no node at position" do
      {doc_node, _} = doc([p(["hello"])])
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)

      step = RemoveNodeMarkStep.new(100, em_mark)
      result = RemoveNodeMarkStep.apply(step, doc_node)
      assert result.failed != nil
    end

    test "step_map returns empty StepMap" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step = RemoveNodeMarkStep.new(1, em_mark)
      map = RemoveNodeMarkStep.step_map(step)
      assert map.ranges == []
    end

    test "invert when mark is in set returns AddNodeMarkStep" do
      {doc_node, _} = doc([p([img()])])
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)

      # Add the mark first
      add_step = AddNodeMarkStep.new(1, em_mark)
      result = AddNodeMarkStep.apply(add_step, doc_node)
      marked_doc = result.doc

      step = RemoveNodeMarkStep.new(1, em_mark)
      inv = RemoveNodeMarkStep.invert(step, marked_doc)
      assert inv.__struct__ == AddNodeMarkStep
      assert inv.pos == 1
    end

    test "invert when mark is not in set returns self" do
      {doc_node, _} = doc([p([img()])])
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)

      step = RemoveNodeMarkStep.new(1, em_mark)
      inv = RemoveNodeMarkStep.invert(step, doc_node)
      # When mark is not in the node's marks, it returns self
      assert inv.__struct__ == RemoveNodeMarkStep
    end

    test "to_json serializes correctly" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step = RemoveNodeMarkStep.new(1, em_mark)
      json = RemoveNodeMarkStep.to_json(step)
      assert json["stepType"] == "removeNodeMark"
      assert json["pos"] == 1
      assert json["mark"]["type"] == "em"
    end

    test "from_json raises on invalid input" do
      schema = test_schema()

      assert_raise ArgumentError, fn ->
        RemoveNodeMarkStep.from_json(schema, %{})
      end
    end

    test "fails gracefully when applied to a text node" do
      {doc_node, _} = doc([p(["hello"])])
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"])

      step = RemoveNodeMarkStep.new(2, em_mark)
      result = RemoveNodeMarkStep.apply(step, doc_node)
      assert result.failed != nil
      assert result.doc == nil
    end

    test "returns nil on pure insertion at step.pos and shifts on earlier insertion (JS parity)" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"])
      ins_at_0 = StepMap.new([0, 0, 5])

      assert RemoveNodeMarkStep.map(RemoveNodeMarkStep.new(0, em_mark), ins_at_0) == nil

      mapped = RemoveNodeMarkStep.map(RemoveNodeMarkStep.new(1, em_mark), ins_at_0)
      assert mapped != nil
      assert mapped.pos == 6
    end

    test "AddMarkStep and RemoveMarkStep return fail on out-of-bounds positions" do
      {doc_node, _} = doc([p(["hello"])])
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"])

      assert AddMarkStep.apply(AddMarkStep.new(0, 99, em_mark), doc_node).failed != nil
      assert AddMarkStep.apply(AddMarkStep.new(5, 2, em_mark), doc_node).failed != nil
      assert RemoveMarkStep.apply(RemoveMarkStep.new(0, 99, em_mark), doc_node).failed != nil
      assert RemoveMarkStep.apply(RemoveMarkStep.new(5, 2, em_mark), doc_node).failed != nil
    end

    test "JSON round-trip" do
      {doc_node, _} = doc([p([img()])])
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)

      # First add the mark
      add_step = AddNodeMarkStep.new(1, em_mark)
      result = AddNodeMarkStep.apply(add_step, doc_node)
      marked_doc = result.doc

      step = RemoveNodeMarkStep.new(1, em_mark)
      test_step_json(marked_doc, RemoveNodeMarkStep, step)
    end
  end

  describe "merge (from JS test-step.ts)" do
    # Port of JS merge tests that involve mark steps
    test "merges adding adjacent styles" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step1 = AddMarkStep.new(1, 2, em_mark)
      step2 = AddMarkStep.new(2, 4, em_mark)
      merged = AddMarkStep.merge(step1, step2)
      assert merged != nil
    end

    test "merges adding overlapping styles" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step1 = AddMarkStep.new(1, 3, em_mark)
      step2 = AddMarkStep.new(2, 4, em_mark)
      merged = AddMarkStep.merge(step1, step2)
      assert merged != nil
    end

    test "doesn't merge separate styles" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step1 = AddMarkStep.new(1, 2, em_mark)
      step2 = AddMarkStep.new(3, 4, em_mark)
      merged = AddMarkStep.merge(step1, step2)
      assert merged == nil
    end

    test "merges removing adjacent styles" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step1 = RemoveMarkStep.new(1, 2, em_mark)
      step2 = RemoveMarkStep.new(2, 4, em_mark)
      merged = RemoveMarkStep.merge(step1, step2)
      assert merged != nil
    end

    test "merges removing overlapping styles" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step1 = RemoveMarkStep.new(1, 3, em_mark)
      step2 = RemoveMarkStep.new(2, 4, em_mark)
      merged = RemoveMarkStep.merge(step1, step2)
      assert merged != nil
    end

    test "doesn't merge removing separate styles" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"], nil)
      step1 = RemoveMarkStep.new(1, 2, em_mark)
      step2 = RemoveMarkStep.new(3, 4, em_mark)
      merged = RemoveMarkStep.merge(step1, step2)
      assert merged == nil
    end
  end

  describe "C1 UTF-16 surrogate-splitting guard" do
    test "AddMarkStep and RemoveMarkStep fail cleanly at mid-surrogate pos 2 of doc(paragraph(\"😀\"))" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"])
      {emoji_doc, _} = doc([p(["😀"])])
      {marked_emoji_doc, _} = doc([p([em(["😀"])])])

      for {from, to} <- [{2, 2}, {1, 2}, {2, 3}] do
        add_res = AddMarkStep.apply(AddMarkStep.new(from, to, em_mark), emoji_doc)
        assert add_res.doc == nil
        assert add_res.failed == "Position splits a UTF-16 surrogate pair"

        rem_res = RemoveMarkStep.apply(RemoveMarkStep.new(from, to, em_mark), marked_emoji_doc)
        assert rem_res.doc == nil
        assert rem_res.failed == "Position splits a UTF-16 surrogate pair"
      end

      # Valid boundaries covering the full emoji succeed without corruption
      ok_add = AddMarkStep.apply(AddMarkStep.new(1, 3, em_mark), emoji_doc)
      assert ok_add.failed == nil
      assert Node.eq(ok_add.doc, marked_emoji_doc)

      ok_rem = RemoveMarkStep.apply(RemoveMarkStep.new(1, 3, em_mark), marked_emoji_doc)
      assert ok_rem.failed == nil
      assert Node.eq(ok_rem.doc, emoji_doc)
    end
  end
end
