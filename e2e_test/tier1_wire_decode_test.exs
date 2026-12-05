defmodule ProsemirrorEx.E2E.Tier1WireDecodeTest do
  use ExUnit.Case, async: true

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.E2EHelper
  alias ProsemirrorEx.Model.{Fragment, Mark, Node, NodeType, Schema, Slice}
  alias ProsemirrorEx.Schema.Basic

  alias ProsemirrorEx.Transform.{
    AddMarkStep,
    AddNodeMarkStep,
    AttrStep,
    DocAttrStep,
    RemoveMarkStep,
    RemoveNodeMarkStep,
    ReplaceAroundStep,
    ReplaceStep,
    Step
  }

  @moduletag :e2e
  @moduletag :tier1
  @moduletag :m1_base

  defp doc_attr_schema do
    Schema.new(%{
      "nodes" => [
        {"doc", %{"content" => "block+", "attrs" => %{"title" => %{"default" => "Untitled"}}}},
        {"paragraph", %{"content" => "inline*", "group" => "block"}},
        {"blockquote", %{"content" => "block+", "group" => "block", "defining" => true}},
        {"heading",
         %{
           "attrs" => %{"level" => %{"default" => 1}},
           "content" => "inline*",
           "group" => "block",
           "defining" => true
         }},
        {"text", %{"group" => "inline"}},
        {"image",
         %{
           "inline" => true,
           "attrs" => %{
             "src" => %{},
             "alt" => %{"default" => nil},
             "title" => %{"default" => nil}
           },
           "group" => "inline"
         }}
      ],
      "marks" => Basic.marks()
    })
  end

  test "round-trips all 8 repository JSON fixtures via Node.from_json, Node.to_json, and Jason.encode!" do
    schema = E2EHelper.list_schema()
    fixture_paths = Path.wildcard(Path.join([__DIR__, "..", "test", "fixtures", "*.json"]))
    assert length(fixture_paths) == 8

    for path <- fixture_paths do
      json = path |> File.read!() |> Jason.decode!()
      node = E2EHelper.doc_from_json!(schema, json)
      E2EHelper.assert_valid_doc!(node)
      assert Node.to_json(node) == json
      assert Jason.decode!(Jason.encode!(node)) == json
      E2EHelper.assert_json_roundtrip!(schema, node)
    end
  end

  test "round-trips nested block, attrs, and multi-mark Node documents through JSON" do
    schema = E2EHelper.list_schema()
    em = Schema.mark(schema, "em")
    strong = Schema.mark(schema, "strong")
    link = Schema.mark(schema, "link", %{"href" => "https://prosemirror.net", "title" => "PM"})

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "heading", %{"level" => 3}, [Schema.text(schema, "Section")]),
        Schema.node(schema, "blockquote", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "nested ", [em]),
            Schema.text(schema, "styled", [link, strong]),
            Schema.node(schema, "image", %{"src" => "logo.svg", "alt" => "logo", "title" => nil})
          ])
        ]),
        Schema.node(schema, "ordered_list", %{"order" => 4}, [
          Schema.node(schema, "list_item", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "fourth")])
          ])
        ])
      ])

    roundtripped = E2EHelper.assert_json_roundtrip!(schema, doc)
    assert Node.child(roundtripped, 0).attrs == %{"level" => 3}
    assert Node.child(roundtripped, 2).attrs == %{"order" => 4}
  end

  test "round-trips Fragment and Mark structs via to_json/from_json and Jason.encode!" do
    schema = E2EHelper.basic_schema()
    em = Schema.mark(schema, "em")
    link = Schema.mark(schema, "link", %{"href" => "https://elixir-lang.org", "title" => nil})

    assert Mark.to_json(em) == %{"type" => "em"}

    assert Mark.to_json(link) == %{
             "type" => "link",
             "attrs" => %{"href" => "https://elixir-lang.org", "title" => nil}
           }

    em_rt =
      em
      |> Mark.to_json()
      |> Jason.encode!()
      |> Jason.decode!()
      |> then(&Mark.from_json(schema, &1))

    link_rt = link |> Jason.encode!() |> Jason.decode!() |> then(&Mark.from_json(schema, &1))
    assert Mark.eq(em, em_rt)
    assert Mark.eq(link, link_rt)

    frag =
      Fragment.from_array([
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "one", [em])]),
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "two", [link])])
      ])

    frag_json = Fragment.to_json(frag)
    assert is_list(frag_json)
    assert length(frag_json) == 2

    frag_rt =
      frag
      |> Jason.encode!()
      |> Jason.decode!()
      |> then(&Fragment.from_json(schema, &1))

    assert Fragment.eq(frag, frag_rt)
    assert Fragment.to_json(Fragment.empty()) == nil
    assert Fragment.eq(Fragment.from_json(schema, nil), Fragment.empty())
  end

  test "round-trips closed, open, asymmetric, and empty Slices via Slice.to_json/from_json" do
    schema = E2EHelper.basic_schema()

    p1 = Schema.node(schema, "paragraph", nil, [Schema.text(schema, "alpha")])
    p2 = Schema.node(schema, "paragraph", nil, [Schema.text(schema, "beta")])
    bq = Schema.node(schema, "blockquote", nil, [p1, p2])
    doc = Schema.node(schema, "doc", nil, [bq])

    closed = Slice.new(Fragment.from_array([p1]), 0, 0)
    open = Slice.new(Fragment.from_array([p1, p2]), 1, 1)

    # Asymmetric slice from inside blockquote's first paragraph to second paragraph at doc boundary
    asymmetric = Node.slice(doc, 3, 14)
    assert asymmetric.open_start != asymmetric.open_end

    for s <- [closed, open, asymmetric] do
      json = Slice.to_json(s)
      assert is_map(json)
      encoded = Jason.encode!(s)
      decoded = Jason.decode!(encoded)
      assert decoded == json
      rt = Slice.from_json(schema, decoded)
      assert Slice.eq(s, rt)
    end

    assert Slice.to_json(Slice.empty()) == nil
    assert Slice.eq(Slice.from_json(schema, nil), Slice.empty())
    assert Slice.eq(Slice.from_json(schema, %{}), Slice.empty())
  end

  test "round-trips ReplaceStep, ReplaceAroundStep, AttrStep, and DocAttrStep JSON with apply and invert" do
    schema = doc_attr_schema()
    bq_type = schema.nodes["blockquote"]

    doc =
      Schema.node(schema, "doc", %{"title" => "v1"}, [
        Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Head")]),
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hello")])
      ])

    # <0><h1@0>Head</h1><6><p@6>hello</p><13>
    replace_step =
      ReplaceStep.new(
        12,
        12,
        Slice.new(Fragment.from(Schema.text(schema, "!")), 0, 0)
      )

    replace_around_step =
      ReplaceAroundStep.new(
        6,
        13,
        6,
        13,
        Slice.new(Fragment.from(NodeType.create(bq_type)), 0, 0),
        1,
        true
      )

    attr_step = AttrStep.new(0, "level", 2)
    doc_attr_step = DocAttrStep.new("title", "v2")

    expected_types = [
      {replace_step, "replace"},
      {replace_around_step, "replaceAround"},
      {attr_step, "attr"},
      {doc_attr_step, "docAttr"}
    ]

    for {step, expected_type} <- expected_types do
      json = Step.to_json(step)
      assert json["stepType"] == expected_type

      decoded = json |> Jason.encode!() |> Jason.decode!() |> then(&Step.from_json(schema, &1))
      assert decoded == step

      res_orig = Step.apply(step, doc)
      res_rt = Step.apply(decoded, doc)
      assert res_orig.doc != nil
      assert Node.eq(res_orig.doc, res_rt.doc)

      inv = Step.invert(decoded, doc)
      res_inv = Step.apply(inv, res_rt.doc)
      assert res_inv.doc != nil
      assert Node.eq(res_inv.doc, doc)
    end
  end

  test "round-trips AddMarkStep, RemoveMarkStep, AddNodeMarkStep, and RemoveNodeMarkStep JSON with apply and invert" do
    schema = doc_attr_schema()
    em = Schema.mark(schema, "em")
    img = Schema.node(schema, "image", %{"src" => "img.png"})

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [
          Schema.text(schema, "plain "),
          Schema.text(schema, "italics", [em]),
          img
        ])
      ])

    # <0><p> plain(1..7) italics(7..14) img(14..15) </p><16>
    add_mark = AddMarkStep.new(1, 6, em)
    remove_mark = RemoveMarkStep.new(7, 14, em)
    add_node_mark = AddNodeMarkStep.new(14, em)

    doc_with_node_mark = Step.apply(add_node_mark, doc).doc
    remove_node_mark = RemoveNodeMarkStep.new(14, em)

    cases = [
      {add_mark, "addMark", doc},
      {remove_mark, "removeMark", doc},
      {add_node_mark, "addNodeMark", doc},
      {remove_node_mark, "removeNodeMark", doc_with_node_mark}
    ]

    for {step, expected_type, base_doc} <- cases do
      json = Step.to_json(step)
      assert json["stepType"] == expected_type

      decoded = json |> Jason.encode!() |> Jason.decode!() |> then(&Step.from_json(schema, &1))
      assert decoded == step

      res_orig = Step.apply(step, base_doc)
      res_rt = Step.apply(decoded, base_doc)
      assert res_orig.doc != nil
      assert Node.eq(res_orig.doc, res_rt.doc)

      inv = Step.invert(decoded, base_doc)
      res_inv = Step.apply(inv, res_rt.doc)
      assert res_inv.doc != nil
      assert Node.eq(res_inv.doc, base_doc)
    end
  end

  @tag :m1_fix
  test "R2.10: Jason.encode! encodes empty Fragment and empty Slice as JSON null" do
    schema = E2EHelper.basic_schema()

    assert Jason.encode!(Fragment.empty()) == "null"
    assert Jason.encode!(Slice.empty()) == "null"

    assert Fragment.eq(
             "null" |> Jason.decode!() |> then(&Fragment.from_json(schema, &1)),
             Fragment.empty()
           )

    assert Slice.eq(
             "null" |> Jason.decode!() |> then(&Slice.from_json(schema, &1)),
             Slice.empty()
           )
  end

  @tag :m1_fix
  test "R3.2: Jason.encode! directly encodes all 8 Step structs and mixed step lists to wire JSON" do
    schema = doc_attr_schema()
    em = Schema.mark(schema, "em")
    img = Schema.node(schema, "image", %{"src" => "a.png"})

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "H")]),
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hi"), img])
      ])

    steps = [
      ReplaceStep.new(5, 5, Slice.new(Fragment.from(Schema.text(schema, "!")), 0, 0)),
      ReplaceAroundStep.new(
        3,
        8,
        3,
        8,
        Slice.new(Fragment.from(NodeType.create(schema.nodes["blockquote"])), 0, 0),
        1,
        true
      ),
      AddMarkStep.new(4, 6, em),
      RemoveMarkStep.new(4, 6, em),
      AddNodeMarkStep.new(6, em),
      RemoveNodeMarkStep.new(6, em),
      AttrStep.new(0, "level", 2),
      DocAttrStep.new("title", "Encoded")
    ]

    for step <- steps do
      encoded = Jason.encode!(step)
      decoded_json = Jason.decode!(encoded)
      assert decoded_json == Step.to_json(step)

      rt_step = Step.from_json(schema, decoded_json)
      assert rt_step == step
      res = Step.apply(rt_step, doc)
      assert res.doc != nil and res.failed == nil
    end

    envelope = Jason.encode!(%{"steps" => steps}) |> Jason.decode!()
    assert length(envelope["steps"]) == 8
    assert Enum.map(envelope["steps"], & &1["stepType"]) == ~w(
      replace replaceAround addMark removeMark addNodeMark removeNodeMark attr docAttr
    )
  end

  @tag :m1_fix
  test "R3.3: safe Node.decode/2 and Node.validate/1 succeed on valid documents" do
    schema = E2EHelper.list_schema()

    for fixture <- ["complex_marks.json", "list_document.json"] do
      json =
        Path.join([__DIR__, "..", "test", "fixtures", fixture])
        |> File.read!()
        |> Jason.decode!()

      assert {:ok, %Node{} = node} = E2EHelper.call_or_fail!(Node, :decode, [schema, json])
      assert Node.eq(node, Node.from_json(schema, json))

      validate_result = E2EHelper.call_or_fail!(Node, :validate, [node])
      assert validate_result == :ok or match?({:ok, %Node{}}, validate_result)

      if match?({:ok, %Node{}}, validate_result) do
        {:ok, validated_node} = validate_result
        assert Node.eq(validated_node, node)
      end
    end
  end

  @tag :m1_fix
  test "R3.3: safe Slice.decode/2, Fragment.decode/2, Mark.decode/2, and Step.decode/2 return {:ok, struct}" do
    schema = E2EHelper.basic_schema()
    em = Schema.mark(schema, "em")
    link = Schema.mark(schema, "link", %{"href" => "https://example.com", "title" => nil})

    p = Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hello", [em])])
    frag = Fragment.from_array([p])
    slice = Slice.new(frag, 1, 1)
    r_step = ReplaceStep.new(1, 1, Slice.new(Fragment.from(Schema.text(schema, "x")), 0, 0))
    m_step = AddMarkStep.new(1, 6, em)

    assert {:ok, rt_frag} =
             E2EHelper.call_or_fail!(Fragment, :decode, [schema, Fragment.to_json(frag)])

    assert Fragment.eq(rt_frag, frag)
    assert {:ok, empty_frag} = E2EHelper.call_or_fail!(Fragment, :decode, [schema, nil])
    assert Fragment.eq(empty_frag, Fragment.empty())

    assert {:ok, rt_slice} =
             E2EHelper.call_or_fail!(Slice, :decode, [schema, Slice.to_json(slice)])

    assert Slice.eq(rt_slice, slice)
    assert {:ok, empty_slice} = E2EHelper.call_or_fail!(Slice, :decode, [schema, nil])
    assert Slice.eq(empty_slice, Slice.empty())

    assert {:ok, rt_em} = E2EHelper.call_or_fail!(Mark, :decode, [schema, Mark.to_json(em)])
    assert Mark.eq(rt_em, em)
    assert {:ok, rt_link} = E2EHelper.call_or_fail!(Mark, :decode, [schema, Mark.to_json(link)])
    assert Mark.eq(rt_link, link)

    assert {:ok, rt_r_step} =
             E2EHelper.call_or_fail!(Step, :decode, [schema, Step.to_json(r_step)])

    assert rt_r_step == r_step

    assert {:ok, rt_m_step} =
             E2EHelper.call_or_fail!(Step, :decode, [schema, Step.to_json(m_step)])

    assert rt_m_step == m_step
  end
end
