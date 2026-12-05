defmodule ProsemirrorEx.E2E.Tier1CoreTransformTest do
  use ExUnit.Case, async: true

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.E2EHelper

  alias ProsemirrorEx.Model.{
    Fragment,
    MarkType,
    Node,
    NodeRange,
    NodeType,
    ResolvedPos,
    Schema,
    Slice
  }

  alias ProsemirrorEx.Schema.{Basic, List}

  alias ProsemirrorEx.Transform.{
    Mapping,
    Step,
    StepMap,
    StepResult,
    Structure,
    Transform
  }

  @moduletag :e2e
  @moduletag :tier1
  @moduletag :m1_base

  defmodule CustomNoopStep do
    @behaviour ProsemirrorEx.Transform.Step

    defstruct [:step_type, :tag]

    @impl true
    def apply(%__MODULE__{}, doc), do: StepResult.ok(doc)

    @impl true
    def invert(%__MODULE__{} = step, _doc), do: step

    @impl true
    def step_map(%__MODULE__{}), do: StepMap.empty()

    @impl true
    def merge(_step, _other), do: nil

    @impl true
    def map(%__MODULE__{} = step, _mappable), do: step

    @impl true
    def to_json(%__MODULE__{step_type: step_type, tag: tag}) do
      %{"stepType" => step_type, "tag" => tag}
    end

    @impl true
    def from_json(_schema, %{"stepType" => step_type, "tag" => tag}) do
      %__MODULE__{step_type: step_type, tag: tag}
    end
  end

  test "Transform insert, replace_with, delete, replace_range and inverse recovery" do
    schema = E2EHelper.basic_schema()

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hello world")])
      ])

    tr =
      Transform.new(doc)
      |> Transform.insert(6, Schema.text(schema, " Elixir"))
      |> Transform.replace_with(1, 6, Schema.text(schema, "hi"))
      |> Transform.delete(10, 16)

    assert Transform.doc_changed?(tr)
    assert Node.eq(Transform.before(tr), doc)
    E2EHelper.assert_valid_doc!(tr.doc)
    assert Node.text_content(tr.doc) == "hi Elixir"
    assert Transform.changed_range(tr) == %{from: 1, to: 10}

    # Invert every step in reverse order to recover original doc
    {reverted_doc, _} =
      Transform.steps(tr)
      |> Enum.zip(Transform.docs(tr))
      |> Enum.reverse()
      |> Enum.reduce({tr.doc, nil}, fn {step, pre_doc}, {cur_doc, _} ->
        inv = Step.invert(step, pre_doc)
        res = Step.apply(inv, cur_doc)
        assert res.doc != nil
        {res.doc, nil}
      end)

    assert Node.eq(reverted_doc, doc)

    # replace_range across two paragraphs joins/replaces cleanly
    doc2 =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "first")]),
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "second")])
      ])

    tr2 =
      Transform.new(doc2)
      |> Transform.replace_range(3, 10, Slice.new(Fragment.from(Schema.text(schema, "-")), 0, 0))

    E2EHelper.assert_valid_doc!(tr2.doc)
    assert Node.text_content(tr2.doc) == "fi-cond"
  end

  test "Structure operations wrap, split, set_block_type, set_node_markup, join, and lift" do
    schema = E2EHelper.basic_schema()
    bq_type = schema.nodes["blockquote"]
    heading_type = schema.nodes["heading"]
    p_type = schema.nodes["paragraph"]

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hello world")])
      ])

    # Wrap paragraph in blockquote
    range1 = ResolvedPos.block_range(Node.resolve(doc, 1), Node.resolve(doc, 12))
    wrappers = Structure.find_wrapping(range1, bq_type)
    assert length(wrappers) == 1

    tr =
      Transform.new(doc)
      |> Transform.wrap(range1, wrappers)

    E2EHelper.assert_valid_doc!(tr.doc)
    assert Node.first_child(tr.doc).type.name == "blockquote"

    # Split inside blockquote at "hello| world" -> <0><bq><1><p><2>hello<7>...
    tr = Transform.split(tr, 7)
    E2EHelper.assert_valid_doc!(tr.doc)
    assert Node.child_count(Node.first_child(tr.doc)) == 2

    # Convert first paragraph inside blockquote to heading level 2
    tr = Transform.set_block_type(tr, 2, 7, heading_type, %{"level" => 2})
    E2EHelper.assert_valid_doc!(tr.doc)
    first_bq_child = tr.doc |> Node.first_child() |> Node.first_child()
    assert first_bq_child.type.name == "heading"
    assert first_bq_child.attrs["level"] == 2

    # Change heading back to paragraph via set_node_markup
    tr = Transform.set_node_markup(tr, 1, p_type, %{})
    E2EHelper.assert_valid_doc!(tr.doc)

    assert tr.doc |> Node.first_child() |> Node.first_child() |> Map.get(:type) |> Map.get(:name) ==
             "paragraph"

    # Join the two paragraphs back into one
    assert Structure.can_join(tr.doc, 8)
    tr = Transform.join(tr, 8)
    E2EHelper.assert_valid_doc!(tr.doc)
    assert Node.child_count(Node.first_child(tr.doc)) == 1

    # join_point finds joinable non-textblock containers (two adjacent blockquotes)
    two_bq_doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "blockquote", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "a")])
        ]),
        Schema.node(schema, "blockquote", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "b")])
        ])
      ])

    assert Structure.join_point(two_bq_doc, 6, -1) == 5

    # Lift paragraph out of blockquote
    range2 = ResolvedPos.block_range(Node.resolve(tr.doc, 2), Node.resolve(tr.doc, 13))
    target = Structure.lift_target(range2)
    assert target == 0
    tr = Transform.lift(tr, range2, target)
    E2EHelper.assert_valid_doc!(tr.doc)
    assert Node.eq(tr.doc, doc)
  end

  test "Inline mark steps and node mark steps apply, invert, and merge" do
    schema = E2EHelper.basic_schema()
    em = Schema.mark(schema, "em")
    strong = Schema.mark(schema, "strong")
    img = Schema.node(schema, "image", %{"src" => "a.png"})

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [
          Schema.text(schema, "hello world"),
          img
        ])
      ])

    # Add em to "hello", then add strong, then remove em
    tr =
      Transform.new(doc)
      |> Transform.add_mark(1, 6, em)
      |> Transform.add_mark(1, 6, strong)
      |> Transform.remove_mark(1, 6, em)

    E2EHelper.assert_valid_doc!(tr.doc)
    refute Node.range_has_mark(tr.doc, 1, 6, em)
    assert Node.range_has_mark(tr.doc, 1, 6, strong)

    # Add and remove node mark on image at pos 12
    tr =
      tr
      |> Transform.add_node_mark(12, em)

    E2EHelper.assert_valid_doc!(tr.doc)
    assert Node.range_has_mark(tr.doc, 12, 13, em)

    tr = Transform.remove_node_mark(tr, 12, em)
    E2EHelper.assert_valid_doc!(tr.doc)
    refute Node.range_has_mark(tr.doc, 12, 13, em)

    # Step.merge on adjacent identical AddMarkStep
    s1 = ProsemirrorEx.Transform.AddMarkStep.new(1, 4, em)
    s2 = ProsemirrorEx.Transform.AddMarkStep.new(4, 6, em)
    merged = Step.merge(s1, s2)
    assert merged == ProsemirrorEx.Transform.AddMarkStep.new(1, 6, em)
    assert Step.invert(s1, doc) == ProsemirrorEx.Transform.RemoveMarkStep.new(1, 4, em)
  end

  test "AttrStep and DocAttrStep update attributes and invert cleanly" do
    schema =
      Schema.new(%{
        "nodes" => [
          {"doc", %{"content" => "block+", "attrs" => %{"title" => %{"default" => "Untitled"}}}},
          {"paragraph", %{"content" => "inline*", "group" => "block"}},
          {"heading",
           %{
             "attrs" => %{"level" => %{"default" => 1}},
             "content" => "inline*",
             "group" => "block"
           }},
          {"text", %{"group" => "inline"}}
        ],
        "marks" => Basic.marks()
      })

    doc =
      Schema.node(schema, "doc", %{"title" => "Draft"}, [
        Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Header")])
      ])

    tr =
      Transform.new(doc)
      |> Transform.set_node_attribute(0, "level", 3)
      |> Transform.set_doc_attribute("title", "Published")

    E2EHelper.assert_valid_doc!(tr.doc)
    assert Node.first_child(tr.doc).attrs["level"] == 3
    assert tr.doc.attrs["title"] == "Published"

    # Invert both steps
    [attr_step, doc_attr_step] = Transform.steps(tr)
    [pre_attr_doc, pre_doc_attr_doc] = Transform.docs(tr)

    inv_doc_attr = Step.invert(doc_attr_step, pre_doc_attr_doc)
    inv_attr = Step.invert(attr_step, pre_attr_doc)

    res1 = Step.apply(inv_doc_attr, tr.doc)
    res2 = Step.apply(inv_attr, res1.doc)
    assert Node.eq(res2.doc, doc)
  end

  test "Mapping and StepMap track assoc sides and recover positions through mirrored inversions" do
    schema = E2EHelper.basic_schema()

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "abcdef")])
      ])

    # Insert "XY" at pos 3 (between "ab" and "cdef")
    tr_ins =
      Transform.new(doc)
      |> Transform.insert(3, Schema.text(schema, "XY"))

    # Position 3 with assoc -1 stays at 3; assoc 1 shifts to 5
    assert Mapping.map(tr_ins.mapping, 3, -1) == 3
    assert Mapping.map(tr_ins.mapping, 3, 1) == 5

    # Delete "bcde" (pos 2..6 in original doc) then undo with mirrored map -> recovers pos 4
    tr_del =
      Transform.new(doc)
      |> Transform.delete(2, 6)

    del_result = Mapping.map_result(tr_del.mapping, 4, 1)
    assert ProsemirrorEx.Transform.MapResult.deleted?(del_result)

    [del_map] = Mapping.maps(tr_del.mapping)

    undo_mapping =
      tr_del.mapping
      |> Mapping.append_map(StepMap.invert(del_map), 0)

    assert Mapping.get_mirror(undo_mapping, 0) == 1
    assert Mapping.map(undo_mapping, 4, 1) == 4

    # Inverting a mirrored mapping preserves mirror relationships
    inverted_undo = Mapping.new() |> Mapping.append_mapping_inverted(undo_mapping)
    assert Mapping.get_mirror(inverted_undo, 0) == 1
    assert Mapping.map(inverted_undo, 4, 1) == 4
  end

  test "Custom Step registered via Step.json_id/2 works in Transform and Step JSON round-trips" do
    schema = E2EHelper.basic_schema()
    step_type = "e2e_noop_#{System.unique_integer([:positive])}"
    assert Step.json_id(step_type, CustomNoopStep) == CustomNoopStep

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "unchanged")])
      ])

    step = %CustomNoopStep{step_type: step_type, tag: "v1"}
    tr = Transform.new(doc) |> Transform.step(step)
    assert Node.eq(tr.doc, doc)

    json = Step.to_json(step)
    assert json == %{"stepType" => step_type, "tag" => "v1"}

    roundtripped =
      json
      |> Jason.encode!()
      |> Jason.decode!()
      |> then(&Step.from_json(schema, &1))

    assert roundtripped == step
  end

  @tag :m1_fix
  test "R3.4 core parity APIs: ProsemirrorEx.Transform, Transform.add_step/3, NodeRange.new/3, Fragment.size/1, and validate specs" do
    E2EHelper.require_module!(ProsemirrorEx.Transform)

    schema = E2EHelper.basic_schema()

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hello")])
      ])

    assert E2EHelper.call_or_fail!(Fragment, :size, [doc.content]) == doc.content.size

    r_from = Node.resolve(doc, 1)
    r_to = Node.resolve(doc, 6)
    range = E2EHelper.call_or_fail!(NodeRange, :new, [r_from, r_to, 0])
    assert %NodeRange{depth: 0} = range
    assert NodeRange.parent(range).type.name == "doc"
    assert NodeRange.start(range) == 0
    assert NodeRange.end_pos(range) == 7

    step =
      ProsemirrorEx.Transform.ReplaceStep.new(
        6,
        6,
        Slice.new(Fragment.from(Schema.text(schema, "!")), 0, 0)
      )

    res = Step.apply(step, doc)
    assert res.doc != nil

    tr = Transform.new(doc)
    tr2 = E2EHelper.call_or_fail!(Transform, :add_step, [tr, step, res.doc])
    assert Node.eq(tr2.doc, res.doc)
    assert Node.eq(Transform.before(tr2), doc)
    assert Transform.doc_changed?(tr2)
    assert Mapping.map(tr2.mapping, 6, 1) == 7

    # Basic & List "validate" attr specs
    heading_spec = Basic.node_specs()["heading"]
    image_spec = Basic.node_specs()["image"]
    link_spec = Basic.mark_specs()["link"]
    ol_spec = List.ordered_list()

    assert Map.has_key?(heading_spec["attrs"]["level"], "validate")
    assert Map.has_key?(image_spec["attrs"]["src"], "validate")
    assert Map.has_key?(link_spec["attrs"]["href"], "validate")
    assert Map.has_key?(ol_spec["attrs"]["order"], "validate")

    assert :ok = NodeType.check_attrs(schema.nodes["heading"], %{"level" => 2})

    assert_raise RuntimeError, fn ->
      NodeType.check_attrs(schema.nodes["heading"], %{"level" => "two"})
    end

    assert :ok =
             MarkType.check_attrs(schema.marks["link"], %{"href" => "https://ok", "title" => nil})

    assert_raise RuntimeError, fn ->
      MarkType.check_attrs(schema.marks["link"], %{"href" => 123, "title" => nil})
    end
  end

  @tag :m1_fix
  test "R3.4 use ProsemirrorEx.Transform.Step macro provides default callbacks and behaviour wiring" do
    assert macro_exported?(ProsemirrorEx.Transform.Step, :__using__, 1),
           "Expected ProsemirrorEx.Transform.Step to define `use Step` (__using__/1)"

    uniq = System.unique_integer([:positive])
    mod_name = "ProsemirrorEx.E2E.GeneratedUsingStep#{uniq}"

    code = """
    defmodule #{mod_name} do
      use ProsemirrorEx.Transform.Step

      defstruct [:marker]

      @impl true
      def apply(_step, doc), do: ProsemirrorEx.Transform.StepResult.ok(doc)

      @impl true
      def invert(step, _doc), do: step

      @impl true
      def step_map(_step), do: ProsemirrorEx.Transform.StepMap.empty()

      @impl true
      def map(step, _mappable), do: step

      @impl true
      def to_json(%__MODULE__{marker: m}), do: %{"stepType" => "e2e_using_#{uniq}", "marker" => m}

      @impl true
      def from_json(_schema, %{"marker" => m}), do: %__MODULE__{marker: m}
    end
    """

    [{compiled_mod, _}] = Code.compile_string(code)
    step = struct(compiled_mod, marker: "ok")
    schema = E2EHelper.basic_schema()

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hi")])
      ])

    tr = Transform.new(doc) |> Transform.step(step)
    assert Node.eq(tr.doc, doc)
    assert Step.step_map(step) == StepMap.empty()
    assert Step.invert(step, doc) == step
    assert Step.merge(step, step) == nil
  end
end
