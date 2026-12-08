defmodule ProsemirrorEx.Schema.TiptapTest do
  use ExUnit.Case, async: true

  alias ProsemirrorEx.Model.{Mark, Node, NodeType, Schema}
  alias ProsemirrorEx.Schema.Tiptap
  alias ProsemirrorEx.Transform
  alias ProsemirrorEx.Transform.Structure

  describe "default StarterKit schema" do
    test "includes all StarterKit v2 wire names in expected order" do
      node_names = Tiptap.nodes() |> Enum.map(&elem(&1, 0))

      assert node_names == ~w(
        doc paragraph blockquote horizontalRule heading codeBlock
        text hardBreak bulletList orderedList listItem
      )

      mark_names = Tiptap.marks() |> Enum.map(&elem(&1, 0))
      assert mark_names == ~w(bold italic strike code)

      schema = Tiptap.schema()
      assert %Schema{} = schema
      assert {:ok, ^schema} = Schema.validate(schema)
      assert schema.top_node_type.name == "doc"
      assert schema.linebreak_replacement.name == "hardBreak"
    end

    test "node_specs/0 and mark_specs/0 expose individual spec maps" do
      nodes = Tiptap.node_specs()
      marks = Tiptap.mark_specs()

      assert is_map(nodes)
      assert is_map(marks)
      assert Map.has_key?(nodes, "bulletList")
      assert Map.has_key?(nodes, "codeBlock")
      assert Map.has_key?(marks, "bold")
      assert Map.has_key?(marks, "code")
    end

    test "create_and_fill on doc fills with paragraph as default block" do
      schema = Tiptap.schema()
      filled = NodeType.create_and_fill(schema.nodes["doc"])
      assert Node.check(filled) == :ok
      assert Node.child(filled, 0).type.name == "paragraph"
    end
  end

  describe "attribute defaults, validate rules, and mark/whitespace semantics" do
    setup do
      %{schema: Tiptap.schema()}
    end

    test "heading.level defaults to 1 and validates number", %{schema: schema} do
      h = Schema.node(schema, "heading", nil, [Schema.text(schema, "Hi")])
      assert h.attrs == %{"level" => 1}

      assert_raise RuntimeError, ~r/Expected value of type number for attribute level/, fn ->
        NodeType.check_attrs(schema.nodes["heading"], %{"level" => "2"})
      end
    end

    test "orderedList.start defaults to 1 and validates number", %{schema: schema} do
      ol =
        Schema.node(schema, "orderedList", nil, [
          Schema.node(schema, "listItem", nil, [Schema.node(schema, "paragraph")])
        ])

      assert ol.attrs == %{"start" => 1}

      assert_raise RuntimeError, ~r/Expected value of type number for attribute start/, fn ->
        NodeType.check_attrs(schema.nodes["orderedList"], %{"start" => "1"})
      end
    end

    test "codeBlock.language defaults to nil, validates string|null, and disallows marks", %{
      schema: schema
    } do
      cb = Schema.node(schema, "codeBlock", nil, [Schema.text(schema, "x = 1")])
      assert cb.attrs == %{"language" => nil}
      assert cb.type.is_textblock
      assert NodeType.whitespace(cb.type) == "pre"

      cb_elixir = Schema.node(schema, "codeBlock", %{"language" => "elixir"}, [])
      assert cb_elixir.attrs == %{"language" => "elixir"}

      assert_raise RuntimeError,
                   ~r/Expected value of type string\|null for attribute language/,
                   fn ->
                     NodeType.check_attrs(schema.nodes["codeBlock"], %{"language" => 42})
                   end

      doc = Schema.node(schema, "doc", nil, [cb])
      bold = Schema.mark(schema, "bold")
      tr = doc |> Transform.new() |> Transform.add_mark(1, 6, bold)
      refute Node.range_has_mark(tr.doc, 1, 6, bold)
    end

    test "code mark excludes all other marks via '_'", %{schema: schema} do
      bold = Schema.mark(schema, "bold")
      italic = Schema.mark(schema, "italic")
      code = Schema.mark(schema, "code")

      assert Mark.add_to_set(code, [bold, italic]) == [code]
      assert Mark.add_to_set(bold, [code]) == [code]
    end

    test "hardBreak linebreakReplacement round-trips codeBlock <-> paragraph newlines", %{
      schema: schema
    } do
      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "codeBlock", nil, [Schema.text(schema, "a\nb")])
        ])

      para_tr =
        doc
        |> Transform.new()
        |> Structure.set_block_type(0, doc.content.size, schema.nodes["paragraph"])

      assert Node.check(para_tr.doc) == :ok
      para = Node.child(para_tr.doc, 0)
      assert Enum.any?(para.content.content, &(&1.type.name == "hardBreak"))

      cb_tr =
        para_tr.doc
        |> Transform.new()
        |> Structure.set_block_type(0, para_tr.doc.content.size, schema.nodes["codeBlock"])

      assert Node.check(cb_tr.doc) == :ok
      assert Node.text_content(cb_tr.doc) == "a\nb"
    end
  end

  describe "options toggling, overrides, and error handling" do
    test "toggles extensions with atom/string and snake_case/camelCase keys" do
      schema =
        Tiptap.schema(%{
          "codeBlock" => false,
          blockquote: false,
          strike: false,
          bullet_list: false
        })

      refute Map.has_key?(schema.nodes, "blockquote")
      refute Map.has_key?(schema.nodes, "bulletList")
      refute Map.has_key?(schema.nodes, "codeBlock")
      refute Map.has_key?(schema.marks, "strike")
      assert Map.has_key?(schema.nodes, "paragraph")
      assert Map.has_key?(schema.marks, "bold")
    end

    test "accepts map options, true/nil keep, map spec overrides, and non-schema StarterKit opts" do
      schema =
        Tiptap.schema(%{
          "heading" => %{"content" => "text*"},
          history: false,
          dropcursor: false,
          gapcursor: true,
          bold: true,
          italic: nil
        })

      assert Map.has_key?(schema.marks, "bold")
      assert Map.has_key?(schema.marks, "italic")
      assert schema.nodes["heading"].spec["content"] == "text*"
    end

    test "disabling doc or text raises RuntimeError in schema/1" do
      assert_raise RuntimeError, fn -> Tiptap.schema(doc: false) end
      assert_raise RuntimeError, fn -> Tiptap.schema(text: false) end
    end

    test "raises ArgumentError on invalid option container or option value" do
      invalid_opts = Process.get(:unused_tiptap_invalid_opts, :invalid)
      assert_raise ArgumentError, fn -> Tiptap.schema(invalid_opts) end
      assert_raise ArgumentError, fn -> Tiptap.nodes(blockquote: 123) end
    end
  end

  describe "full document and JSON wire round-trip" do
    test "builds complete StarterKit document and round-trips through JSON" do
      schema = Tiptap.schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 2}, [
            Schema.text(schema, "Title", [Schema.mark(schema, "bold")])
          ]),
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "A ", [Schema.mark(schema, "italic")]),
            Schema.text(schema, "B ", [Schema.mark(schema, "strike")]),
            Schema.text(schema, "C", [Schema.mark(schema, "code")]),
            Schema.node(schema, "hardBreak"),
            Schema.text(schema, "D")
          ]),
          Schema.node(schema, "blockquote", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Quote")])
          ]),
          Schema.node(schema, "bulletList", nil, [
            Schema.node(schema, "listItem", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Bullet")])
            ])
          ]),
          Schema.node(schema, "orderedList", %{"start" => 5}, [
            Schema.node(schema, "listItem", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Fifth")])
            ])
          ]),
          Schema.node(schema, "codeBlock", %{"language" => "elixir"}, [
            Schema.text(schema, "IO.puts(:hi)")
          ]),
          Schema.node(schema, "horizontalRule")
        ])

      assert Node.check(doc) == :ok
      json = Node.to_json(doc)
      restored = json |> JSON.encode!() |> JSON.decode!() |> then(&Node.from_json(schema, &1))
      assert Node.eq(doc, restored)
    end
  end
end
