defmodule ProsemirrorEx.Schema.DomRulesTest do
  use ExUnit.Case, async: true

  alias ProsemirrorEx.HTML
  alias ProsemirrorEx.Model.{Node, Schema}
  alias ProsemirrorEx.Schema.{Basic, List, Tiptap}

  describe "ETF size budget with default schemas" do
    test "Basic.schema(), Basic + List, and Tiptap.schema() remain under 250_000 bytes" do
      basic = Basic.schema()

      list =
        Schema.new(%{
          "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
          "marks" => Basic.marks()
        })

      tiptap = Tiptap.schema()

      assert :erlang.external_size(basic) < 250_000
      assert :erlang.external_size(list) < 250_000
      assert :erlang.external_size(tiptap) < 250_000
    end
  end

  describe "Schema.Basic DOM rule exports and dom: true option" do
    test "exposes to_dom/0, parse_dom/0, dom_nodes/0, and dom_marks/0" do
      to_dom = Basic.to_dom()
      parse_dom = Basic.parse_dom()

      assert Map.keys(to_dom.nodes) |> Enum.sort() ==
               ~w(blockquote code_block hard_break heading horizontal_rule image paragraph)

      assert Map.keys(to_dom.marks) |> Enum.sort() == ~w(code em link strong)
      assert Map.keys(parse_dom.nodes) |> Enum.sort() == Map.keys(to_dom.nodes) |> Enum.sort()
      assert Map.keys(parse_dom.marks) |> Enum.sort() == Map.keys(to_dom.marks) |> Enum.sort()

      assert is_map(Basic.dom_nodes()["paragraph"])
      assert Basic.dom_nodes()["paragraph"]["toDOM"] == ["p", 0]
      assert Basic.dom_marks()["code"]["parseDOM"] == [%{"tag" => "code"}]
    end

    test "Basic.schema(dom: true) embeds rules in specs and round-trips HTML" do
      schema = Basic.schema(dom: true)
      assert schema.nodes["paragraph"].spec["toDOM"] == ["p", 0]
      assert schema.nodes["paragraph"].spec["parseDOM"] == [%{"tag" => "p"}]
      assert is_function(schema.marks["link"].spec["toDOM"], 2)

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Hi")]),
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "Link", [
              Schema.mark(schema, "link", %{"href" => "https://example.com"})
            ])
          ])
        ])

      html = HTML.to_html(doc)
      assert {:ok, parsed} = HTML.parse(schema, html)
      assert Node.eq(doc, parsed)
    end
  end

  describe "Schema.List DOM rule exports and dom: true option" do
    test "exposes to_dom/0, parse_dom/0, and dom_nodes/0 while keeping base specs untouched" do
      assert List.ordered_list() == %{
               "attrs" => %{"order" => %{"default" => 1, "validate" => "number"}}
             }

      assert List.bullet_list() == %{}
      assert List.list_item() == %{"defining" => true}

      to_dom = List.to_dom()
      parse_dom = List.parse_dom()

      assert Map.keys(to_dom.nodes) |> Enum.sort() == ~w(bullet_list list_item ordered_list)
      assert to_dom.marks == %{}
      assert Map.keys(parse_dom.nodes) |> Enum.sort() == ~w(bullet_list list_item ordered_list)
      assert List.dom_nodes()["bullet_list"]["toDOM"] == ["ul", 0]
    end

    test "List.add_list_nodes with dom: true embeds rules in list specs" do
      nodes =
        Basic.nodes(dom: true) |> List.add_list_nodes("paragraph block*", "block", dom: true)

      schema = Schema.new(%{"nodes" => nodes, "marks" => Basic.marks(dom: true)})

      assert schema.nodes["bullet_list"].spec["toDOM"] == ["ul", 0]
      assert is_function(schema.nodes["ordered_list"].spec["toDOM"], 1)

      doc =
        HTML.parse!(schema, "<ol start=\"3\"><li><p>Third</p></li></ol>")

      assert Node.child(doc, 0).attrs["order"] == 3
      assert HTML.to_html(doc) == "<ol start=\"3\"><li><p>Third</p></li></ol>"
    end
  end

  describe "Schema.Tiptap DOM rule exports and dom: true option" do
    test "exposes to_dom/0, parse_dom/0, dom_nodes/0, and dom_marks/0" do
      to_dom = Tiptap.to_dom()
      parse_dom = Tiptap.parse_dom()

      assert Map.keys(to_dom.nodes) |> Enum.sort() ==
               ~w(blockquote bulletList codeBlock hardBreak heading horizontalRule listItem orderedList paragraph)

      assert Map.keys(to_dom.marks) |> Enum.sort() == ~w(bold code italic strike)
      assert Map.keys(parse_dom.nodes) |> Enum.sort() == Map.keys(to_dom.nodes) |> Enum.sort()
      assert Map.keys(parse_dom.marks) |> Enum.sort() == Map.keys(to_dom.marks) |> Enum.sort()
      assert Tiptap.dom_marks()["strike"]["toDOM"] == ["s", 0]
    end

    test "Tiptap.schema(dom: true) embeds rules in active nodes/marks only" do
      schema = Tiptap.schema(dom: true, blockquote: false)
      refute Map.has_key?(schema.nodes, "blockquote")
      assert schema.nodes["paragraph"].spec["toDOM"] == ["p", 0]
      assert schema.marks["bold"].spec["toDOM"] == ["strong", 0]

      doc = HTML.parse!(schema, "<p><s>strike</s> <strong>bold</strong></p>")
      assert HTML.to_html(doc) == "<p><s>strike</s> <strong>bold</strong></p>"
    end
  end
end
