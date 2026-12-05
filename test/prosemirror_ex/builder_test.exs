defmodule ProsemirrorEx.BuilderTest do
  use ExUnit.Case, async: true

  alias ProsemirrorEx.Builder
  alias ProsemirrorEx.Model.{Node, Schema}
  alias ProsemirrorEx.Schema.{Basic, List, OrderedMap, Tiptap}

  defp list_schema do
    Schema.new(%{
      "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
      "marks" => Basic.marks()
    })
  end

  describe "node/2-5, leaf/2-3, mark/3-4, build/2" do
    test "builds identical documents across Basic+List and Tiptap schemas" do
      ls = list_schema()

      {doc_list, tags_list} =
        Builder.node(ls, "doc", [
          Builder.node(ls, "heading", %{"level" => 2}, ["Guide"]),
          Builder.node(ls, "paragraph", [
            "Read ",
            Builder.mark(ls, "strong", ["<a>carefully<b>"]),
            Builder.leaf(ls, "hard_break"),
            Builder.leaf(ls, "image", %{"src" => "https://example.com/a.png"})
          ]),
          Builder.leaf(ls, "horizontal_rule")
        ])

      assert Node.check(doc_list) == :ok
      assert tags_list == %{"a" => 13, "b" => 22}
      assert Node.text_between(doc_list, 13, 22) == "carefully"

      tt = Tiptap.schema()

      {doc_tt, tags_tt} =
        Builder.node(tt, "doc", [
          Builder.node(tt, "heading", %{"level" => 1}, ["Tiptap"]),
          Builder.node(tt, "bulletList", [
            Builder.node(tt, "listItem", [
              Builder.node(tt, "paragraph", [
                Builder.mark(tt, "bold", [
                  Builder.mark(tt, "italic", ["<a>nested<b>"])
                ])
              ])
            ])
          ])
        ])

      assert Node.check(doc_tt) == :ok
      assert Node.text_between(doc_tt, tags_tt["a"], tags_tt["b"]) == "nested"
    end

    test "supports node/2, single non-list child, plain %Node{} child, and build/2" do
      schema = Basic.schema()
      raw_p = Schema.node(schema, "paragraph", nil, [Schema.text(schema, "raw")])

      {empty_p, %{}} = Builder.node(schema, "paragraph")
      assert empty_p.type.name == "paragraph"
      assert empty_p.content.size == 0

      {single_doc, %{"a" => 1}} =
        Builder.node(schema, "doc", Builder.node(schema, "paragraph", "<a>x"))

      assert Node.check(single_doc) == :ok

      {with_raw, %{}} = Builder.node(schema, "doc", [raw_p])
      assert Node.child_count(with_raw) == 1

      {b1, %{}} = Builder.build(schema, "horizontal_rule")
      {b2, %{}} = Builder.build(schema, {"image", %{"src" => "x.png"}})
      {b3, %{}} = Builder.build(schema, {"paragraph", ["hi"]})
      {b4, %{}} = Builder.build(schema, {"heading", %{"level" => 3}, ["H3"]})

      assert b1.type.name == "horizontal_rule"
      assert b2.attrs["src"] == "x.png"
      assert Node.text_content(b3) == "hi"
      assert b4.attrs["level"] == 3
    end

    test "supports atom keys in attrs and merges adjacent identically-marked text" do
      schema = Basic.schema()

      {doc, _tags} =
        Builder.node(schema, "doc", [
          Builder.node(schema, "heading", %{level: 2}, ["Head"]),
          Builder.node(schema, "paragraph", [
            Builder.mark(schema, "em", ["a"]),
            Builder.mark(schema, "em", ["b"])
          ])
        ])

      assert Node.child(doc, 0).attrs == %{"level" => 2}
      p = Node.child(doc, 1)
      assert Node.child_count(p) == 1
      assert Node.child(p, 0).text == "ab"
    end

    test "allows empty slice-endpoint nodes by default and validates with check: true" do
      schema = Basic.schema()

      {empty_doc, %{}} = Builder.node(schema, "doc", [])
      assert empty_doc.content.size == 0

      assert_raise RuntimeError, ~r/Invalid content for node doc/, fn ->
        Builder.node(schema, "doc", nil, [], check: true)
      end

      assert_raise RuntimeError, ~r/Invalid content for node doc/, fn ->
        Builder.node(schema, "doc", nil, ["orphan text"], check: true)
      end
    end

    test "tags: false disables tag parsing in string children" do
      schema = Basic.schema()
      {p, tags} = Builder.node(schema, "paragraph", nil, ["<a>hello<b>"], tags: false)
      assert tags == %{}
      assert Node.text_content(p) == "<a>hello<b>"
    end
  end

  describe "builders/1-2 and for_schema/1-2" do
    test "returns string-keyed closures for nodes, leaves, and marks" do
      schema = Tiptap.schema()
      b = Builder.builders(schema)
      assert b == Builder.for_schema(schema) |> then(fn fs -> Map.take(b, Map.keys(fs)) end)
      refute Map.has_key?(b, "text")

      {doc, tags} =
        b["doc"].(%{}, [
          b["heading"].(%{"level" => 2}, ["Hi"]),
          b["paragraph"].(nil, [b["bold"].(%{}, ["<a>there<b>"]), b["hardBreak"].(nil)]),
          b["horizontalRule"].(%{})
        ])

      assert Node.check(doc) == :ok
      assert Node.text_between(doc, tags["a"], tags["b"]) == "there"
    end

    test "supports custom specs with preset attrs, overrides, and OrderedMap input" do
      schema = Basic.schema()

      specs =
        OrderedMap.from([
          {"h1", %{"nodeType" => "heading", "level" => 1}},
          {"h2", %{nodeType: "heading", attrs: %{level: 2}}},
          {"a", %{"markType" => "link", "href" => "https://default.test"}},
          {"logo", %{"nodeType" => "image", "src" => "logo.png"}}
        ])

      b = Builder.builders(schema, specs)

      {doc, %{}} =
        b["doc"].(%{}, [
          b["h1"].(%{}, ["One"]),
          b["h2"].(%{"level" => 4}, ["Override"]),
          b["paragraph"].(%{}, [
            b["a"].(%{}, ["link1"]),
            b["a"].(%{"href" => "https://custom.test"}, ["link2"]),
            b["logo"].(nil)
          ])
        ])

      assert Node.check(doc) == :ok
      assert Node.child(doc, 0).attrs == %{"level" => 1}
      assert Node.child(doc, 1).attrs == %{"level" => 4}
      p = Node.child(doc, 2)
      assert hd(Node.child(p, 0).marks).attrs["href"] == "https://default.test"
      assert hd(Node.child(p, 1).marks).attrs["href"] == "https://custom.test"
      assert Node.child(p, 2).attrs["src"] == "logo.png"
    end
  end

  describe "extract_tags/1-2 and strip_tags/1" do
    test "handles adjacent, multi-char, numeric, empty-text, and UTF-16 emoji/diacritic tags" do
      assert Builder.extract_tags("plain text") == {"plain text", %{}}
      assert Builder.extract_tags("a < b") == {"a < b", %{}}

      assert Builder.extract_tags("<a><b>x<1><before>") ==
               {"x", %{"a" => 0, "b" => 0, "1" => 1, "before" => 1}}

      assert Builder.extract_tags("<a>") == {"", %{"a" => 0}}

      # 👨‍👩‍👧 = 5 UTF-16 code units (2+1+2+1+2? Wait: U+1F468(2)+U+200D(1)+U+1F469(2)+U+200D(1)+U+1F467(2) = 8)
      family = "👨‍👩‍👧"
      {clean, tags} = Builder.extract_tags("a👋<b>#{family}<c>e\u0301<d>", 10)
      assert clean == "a👋#{family}e\u0301"
      assert tags["b"] == 10 + 1 + 2
      assert tags["c"] == 13 + 8
      assert tags["d"] == 21 + 2

      assert Builder.strip_tags("hi <a>world<b>!") == "hi world!"
    end

    test "flattens 1,000 sibling children linearly without quadratic slowdown" do
      schema = Basic.schema()
      children = Enum.map(1..1_000, fn i -> Builder.node(schema, "paragraph", ["p#{i}"]) end)
      {doc, tags} = Builder.node(schema, "doc", children)
      assert Node.child_count(doc) == 1_000
      assert tags == %{}
    end
  end

  describe "error handling" do
    test "rejects unknown types, text node creation, invalid attrs, and bad children" do
      schema = Basic.schema()

      assert_raise RuntimeError, ~r/Unknown node type/, fn ->
        Builder.node(schema, "missing_node", [])
      end

      assert_raise RuntimeError, ~r/Unknown mark type/, fn ->
        Builder.mark(schema, "missing_mark", ["x"])
      end

      assert_raise RuntimeError, ~r/NodeType\.create can't construct text nodes/, fn ->
        Builder.node(schema, "text", [])
      end

      assert_raise RuntimeError, ~r/No value supplied for attribute src/, fn ->
        Builder.leaf(schema, "image", %{})
      end

      assert_raise RuntimeError, ~r/No value supplied for attribute href/, fn ->
        Builder.mark(schema, "link", %{}, ["broken"])
      end

      assert_raise RuntimeError, ~r/Expected value of type number for attribute level/, fn ->
        Builder.node(schema, "heading", %{"level" => "bad"}, ["H"])
      end

      assert_raise RuntimeError, ~r/Unsupported attribute bogus/, fn ->
        Builder.node(schema, "heading", %{"bogus" => 1}, ["H"])
      end

      assert_raise ArgumentError, ~r/Invalid builder child/, fn ->
        Builder.node(schema, "paragraph", [12_345])
      end

      assert_raise ArgumentError, ~r/must specify nodeType or markType/, fn ->
        Builder.builders(schema, %{"bad" => %{"foo" => 1}})
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Builder.node(schema, "doc", nil, [], chekc: true)
      end

      assert_raise ArgumentError, ~r/Expected keyword options/, fn ->
        Builder.node(schema, "doc", nil, [], :not_a_list)
      end
    end
  end
end
