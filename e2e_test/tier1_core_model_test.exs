defmodule ProsemirrorEx.E2E.Tier1CoreModelTest do
  use ExUnit.Case, async: true

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.E2EHelper

  alias ProsemirrorEx.Model.{
    ContentMatch,
    Fragment,
    Mark,
    Node,
    NodeRange,
    ResolvedPos,
    Schema,
    Slice,
    Utf16
  }

  @moduletag :e2e
  @moduletag :tier1
  @moduletag :m1_base

  test "constructs Basic and List schemas and validates document node/mark factories" do
    basic = E2EHelper.basic_schema()
    list = E2EHelper.list_schema()

    for name <-
          ~w(doc paragraph blockquote horizontal_rule heading code_block text image hard_break) do
      assert Map.has_key?(basic.nodes, name)
      assert Map.has_key?(list.nodes, name)
    end

    for name <- ~w(bullet_list ordered_list list_item) do
      refute Map.has_key?(basic.nodes, name)
      assert Map.has_key?(list.nodes, name)
    end

    for mark_name <- ~w(link em strong code) do
      assert Map.has_key?(basic.marks, mark_name)
      assert Map.has_key?(list.marks, mark_name)
    end

    em_mark = Schema.mark(list, "em")

    link_mark =
      Schema.mark(list, "link", %{"href" => "https://example.org", "title" => "Example"})

    img_node = Schema.node(list, "image", %{"src" => "pic.png", "alt" => "pic"})
    br_node = Schema.node(list, "hard_break")

    doc =
      Schema.node(list, "doc", nil, [
        Schema.node(list, "heading", %{"level" => 1}, [Schema.text(list, "Title")]),
        Schema.node(list, "paragraph", nil, [
          Schema.text(list, "Hello ", [em_mark]),
          Schema.text(list, "link", [link_mark]),
          img_node,
          br_node
        ]),
        Schema.node(list, "bullet_list", nil, [
          Schema.node(list, "list_item", nil, [
            Schema.node(list, "paragraph", nil, [Schema.text(list, "item 1")])
          ])
        ])
      ])

    E2EHelper.assert_valid_doc!(doc)
    assert Schema.node_type(list, "heading").name == "heading"
  end

  test "Node supports inspection, traversal, text extraction, marks, and equality" do
    schema = E2EHelper.basic_schema()
    em = Schema.mark(schema, "em")
    strong = Schema.mark(schema, "strong")

    h2 = Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "Title")])

    p =
      Schema.node(schema, "paragraph", nil, [
        Schema.text(schema, "hi "),
        Schema.text(schema, "bold", [em, strong])
      ])

    bq =
      Schema.node(schema, "blockquote", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "quoted")])
      ])

    doc = Schema.node(schema, "doc", nil, [h2, p, bq])
    E2EHelper.assert_valid_doc!(doc)

    # h2: 1+5+1=7, p: 1+3+4+1=9, bq: 1+(1+6+1)+1=10 -> content.size = 26, node_size = 28
    assert Node.child_count(doc) == 3
    assert Node.node_size(doc) == 28
    assert Node.text_content(doc) == "Titlehi boldquoted"
    assert Node.text_between(doc, 0, doc.content.size, "\n") == "Title\nhi bold\nquoted"

    assert Node.node_at(doc, 0).type.name == "heading"
    assert Node.node_at(doc, 1).text == "Title"
    assert Node.range_has_mark(doc, 7, 16, em)
    assert Node.range_has_mark(doc, 7, 16, strong)
    refute Node.range_has_mark(doc, 0, 7, em)

    visited_types =
      Node.fold_descendants(doc, [], fn node, _pos, _parent, _idx, acc ->
        [node.type.name | acc]
      end)
      |> Enum.reverse()

    assert visited_types == [
             "heading",
             "text",
             "paragraph",
             "text",
             "text",
             "blockquote",
             "paragraph",
             "text"
           ]

    assert Node.has_markup(h2, Schema.node_type(schema, "heading"), %{"level" => 2})
    refute Node.has_markup(h2, Schema.node_type(schema, "heading"), %{"level" => 1})
    assert Node.eq(doc, Node.copy(doc, doc.content))
  end

  test "Fragment merges adjacent same-markup text, cuts, appends, and diffs cleanly" do
    schema = E2EHelper.basic_schema()
    em = Schema.mark(schema, "em")

    t1 = Schema.text(schema, "hello ")
    t2 = Schema.text(schema, "world")
    t3 = Schema.text(schema, "!", [em])

    merged = Fragment.from_array([t1, t2])
    assert Fragment.child_count(merged) == 1
    assert Fragment.first_child(merged).text == "hello world"

    mixed = Fragment.append(merged, Fragment.from_array([t3]))
    assert Fragment.child_count(mixed) == 2
    assert mixed.size == 12

    cut_mid = Fragment.cut(mixed, 3, 12)
    assert Fragment.child_count(cut_mid) == 2
    assert Fragment.first_child(cut_mid).text == "lo world"
    assert Fragment.last_child(cut_mid).text == "!"

    cut_idx = Fragment.cut_by_index(mixed, 1, 2)
    assert Fragment.child_count(cut_idx) == 1
    assert Fragment.first_child(cut_idx).text == "!"

    p1 = Schema.node(schema, "paragraph", nil, [Schema.text(schema, "abcde")])
    p2 = Schema.node(schema, "paragraph", nil, [Schema.text(schema, "abXde")])
    f1 = Fragment.from_array([p1])
    f2 = Fragment.from_array([p2])

    assert Fragment.find_diff_start(f1, f2) == 3
    assert Fragment.find_diff_end(f1, f2) == %{a: 4, b: 4}
  end

  test "Mark sets preserve schema rank ordering, exclusions, and link non-inclusivity" do
    basic = E2EHelper.basic_schema()
    link1 = Schema.mark(basic, "link", %{"href" => "https://a.example"})
    link2 = Schema.mark(basic, "link", %{"href" => "https://b.example"})
    em = Schema.mark(basic, "em")
    strong = Schema.mark(basic, "strong")

    ordered = Mark.set_from([strong, em, link1])
    assert Enum.map(ordered, & &1.type.name) == ["link", "em", "strong"]

    # Same-type mark replaces previous link with updated attrs
    replaced = Mark.add_to_set(link2, ordered)
    assert Mark.is_in_set(link2, replaced)
    refute Mark.is_in_set(link1, replaced)
    assert length(replaced) == 3

    without_em = Mark.remove_from_set(em, replaced)
    refute Mark.is_in_set(em, without_em)
    assert length(without_em) == 2

    # Custom schema where code excludes all other marks ("_")
    excl_schema =
      Schema.new(%{
        "nodes" => [
          {"doc", %{"content" => "paragraph+"}},
          {"paragraph", %{"content" => "inline*"}},
          {"text", %{"group" => "inline"}}
        ],
        "marks" => [
          {"em", %{}},
          {"strong", %{}},
          {"code", %{"excludes" => "_"}}
        ]
      })

    excl_em = Schema.mark(excl_schema, "em")
    excl_strong = Schema.mark(excl_schema, "strong")
    excl_code = Schema.mark(excl_schema, "code")

    assert Mark.add_to_set(excl_code, [excl_em, excl_strong]) == [excl_code]
    assert Mark.add_to_set(excl_em, [excl_code]) == [excl_code]

    # Link has inclusive: false in Basic schema; boundary at end of link excludes link
    doc =
      Schema.node(basic, "doc", nil, [
        Schema.node(basic, "paragraph", nil, [
          Schema.text(basic, "click", [link1, em]),
          Schema.text(basic, " here", [em])
        ])
      ])

    # Pos 1 (start of "click") -> inside link & em? At pos 1, main is nil, other is "click" -> link is non-inclusive?
    # At pos 6 (between "click" and " here"), main has [link1, em], other has [em] -> link1 excluded, em preserved.
    marks_at_boundary = doc |> Node.resolve(6) |> ResolvedPos.marks()
    assert Mark.is_in_set(em, marks_at_boundary)
    refute Mark.is_in_set(link1, marks_at_boundary)
  end

  test "ResolvedPos, Slice, NodeRange, Node.slice/4, and Node.replace/4 splice open slices" do
    schema = E2EHelper.basic_schema()

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "alpha")]),
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "beta")])
      ])

    # doc: <0> <p> alpha </p> <7> <p> beta </p> <14>
    r_from = Node.resolve(doc, 3)
    r_to = Node.resolve(doc, 10)

    assert r_from.depth == 1
    assert ResolvedPos.parent(r_from).type.name == "paragraph"
    assert ResolvedPos.start(r_from, 1) == 1
    assert ResolvedPos.end_pos(r_from, 1) == 6
    assert ResolvedPos.before(r_from, 1) == 0
    assert ResolvedPos.after_pos(r_from, 1) == 7
    assert ResolvedPos.shared_depth(r_from, 10) == 0

    range = ResolvedPos.block_range(r_from, r_to)
    assert %NodeRange{depth: 0} = range
    assert NodeRange.parent(range).type.name == "doc"
    assert NodeRange.start(range) == 0
    assert NodeRange.end_pos(range) == 13

    open_slice = Node.slice(doc, 3, 10)
    assert open_slice.open_start == 1
    assert open_slice.open_end == 1

    max_slice = Slice.max_open(doc.content)
    assert max_slice.open_start == 1
    assert max_slice.open_end == 1

    # Replace middle of "alpha".."beta" with an open two-paragraph slice
    insert_frag =
      Fragment.from_array([
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "X")]),
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Y")])
      ])

    splice_slice = Slice.new(insert_frag, 1, 1)
    updated = Node.replace(doc, 3, 10, splice_slice)
    E2EHelper.assert_valid_doc!(updated)
    assert Node.text_between(updated, 0, updated.content.size, "|") == "alX|Yta"
  end

  test "ContentMatch parses expressions, matches fragments, fills defaults, and finds wrapping" do
    schema = E2EHelper.basic_schema()
    doc_match = schema.nodes["doc"].content_match
    p_type = schema.nodes["paragraph"]
    h_type = schema.nodes["heading"]
    bq_type = schema.nodes["blockquote"]
    text_type = schema.nodes["text"]

    custom_match = ContentMatch.parse("heading paragraph+ blockquote?", schema.nodes)
    assert custom_match.valid_end == false
    assert ContentMatch.default_type(custom_match).name == "heading"
    assert ContentMatch.edge_count(custom_match) == 1
    {edge_type, _next} = ContentMatch.edge(custom_match, 0)
    assert edge_type.name == "heading"

    # Filling before a lone paragraph inserts a heading
    p_frag =
      Fragment.from_array([Schema.node(schema, "paragraph", nil, [Schema.text(schema, "body")])])

    filled = ContentMatch.fill_before(custom_match, p_frag, true)
    assert filled != nil
    assert Fragment.child_count(filled) == 1
    assert Fragment.first_child(filled).type.name == "heading"

    # Valid sequence matches to valid_end
    full_frag =
      Fragment.from_array([
        Schema.node(schema, "heading", %{"level" => 1}),
        Schema.node(schema, "paragraph")
      ])

    matched = ContentMatch.match_fragment(custom_match, full_frag)
    assert matched != nil
    assert matched.valid_end == true

    # Wrapping text inside doc requires [paragraph]
    assert Enum.map(ContentMatch.find_wrapping(doc_match, text_type), & &1.name) == ["paragraph"]
    assert ContentMatch.compatible(p_type.content_match, h_type.content_match)
    refute ContentMatch.compatible(bq_type.content_match, p_type.content_match)
  end

  test "Utf16 enforces JS UTF-16 code-unit lengths, slicing, byte offsets, and ResolvedPos offsets" do
    schema = E2EHelper.basic_schema()
    str = "a👋b"

    # 👋 is U+1F44B -> 2 UTF-16 code units, 4 UTF-8 bytes
    assert Utf16.length(str) == 4
    assert Utf16.slice(str, 1, 3) == "👋"
    assert Utf16.slice(str, 0, 1) == "a"
    assert Utf16.slice(str, 3, 4) == "b"
    assert Utf16.byte_offset_to_utf16(str, 5) == 3
    assert Utf16.common_prefix("a👋x", "a👋y") == 3
    assert Utf16.common_suffix("x👋b", "y👋b") == 3

    text_node = Schema.text(schema, str)
    assert Node.node_size(text_node) == 4

    doc = Schema.node(schema, "doc", nil, [Schema.node(schema, "paragraph", nil, [text_node])])
    E2EHelper.assert_valid_doc!(doc)

    # <0><p><1> a(1..2) 👋(2..4) b(4..5) </5></6>
    assert doc.content.size == 6
    rpos_after_emoji = Node.resolve(doc, 4)
    assert rpos_after_emoji.parent_offset == 3
    assert Node.text_between(doc, 2, 4) == "👋"
  end
end
