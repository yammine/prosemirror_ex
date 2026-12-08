defmodule ProsemirrorEx.Schema.DomRulesTest do
  use ExUnit.Case, async: true

  alias ProsemirrorEx.HTML
  alias ProsemirrorEx.Model.{Node, Schema}
  alias ProsemirrorEx.Schema.{Basic, List, Tiptap}
  alias ProsemirrorEx.Tables.Schema, as: TablesSchema

  describe "ETF size budget with default schemas" do
    test "Basic.schema(), Basic + List, Tiptap.schema(), and Tiptap.full_schema() remain compact" do
      basic = Basic.schema()

      list =
        Schema.new(%{
          "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
          "marks" => Basic.marks()
        })

      tiptap = Tiptap.schema()
      tiptap_full = Tiptap.full_schema()

      assert :erlang.external_size(basic) < 250_000
      assert :erlang.external_size(list) < 250_000
      assert :erlang.external_size(tiptap) < 250_000
      assert :erlang.external_size(tiptap_full) < 400_000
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

  describe "Tables.Schema camelCase naming, DOM rules, and colwidth hardening" do
    test "supports naming: :camel_case in table_nodes/1, add_table_nodes/2, and DOM helpers" do
      camel_nodes = TablesSchema.table_nodes(table_group: "block", naming: :camel_case, dom: true)
      assert Enum.map(camel_nodes, &elem(&1, 0)) == ~w(table tableRow tableCell tableHeader)

      {_, table_spec} = Elixir.List.keyfind(camel_nodes, "table", 0)
      {_, row_spec} = Elixir.List.keyfind(camel_nodes, "tableRow", 0)
      {_, cell_spec} = Elixir.List.keyfind(camel_nodes, "tableCell", 0)
      {_, hdr_spec} = Elixir.List.keyfind(camel_nodes, "tableHeader", 0)

      assert table_spec["content"] == "tableRow+"
      assert table_spec["tableRole"] == "table"
      assert table_spec["group"] == "block"
      assert is_list(table_spec["toDOM"])
      assert is_list(table_spec["parseDOM"])

      assert row_spec["content"] == "(tableCell | tableHeader)*"
      assert row_spec["tableRole"] == "row"
      assert row_spec["toDOM"] == ["tr", 0]

      assert cell_spec["tableRole"] == "cell"
      assert is_function(cell_spec["toDOM"], 1)
      assert hdr_spec["tableRole"] == "header_cell"
      assert is_function(hdr_spec["toDOM"], 1)

      assert Map.keys(TablesSchema.dom_nodes()) |> Enum.sort() ==
               ~w(table table_cell table_header table_row)

      assert Map.keys(TablesSchema.dom_nodes(naming: :camel_case)) |> Enum.sort() ==
               ~w(table tableCell tableHeader tableRow)

      assert Map.keys(TablesSchema.dom_nodes(naming: :all)) |> Enum.sort() ==
               ~w(table tableCell tableHeader tableRow table_cell table_header table_row)

      assert_raise ArgumentError, ~r/expected :naming/, fn ->
        TablesSchema.table_nodes(naming: :kebab_case)
      end

      assert_raise ArgumentError, ~r/expected :naming/, fn ->
        TablesSchema.to_dom(naming: :kebab_case)
      end
    end

    test "table_cell_to_dom/1 filters colwidth strictly to valid non-negative numbers" do
      assert TablesSchema.table_cell_to_dom(%{attrs: %{"colwidth" => [100, 0, 200]}}) ==
               ["td", %{"data-colwidth" => "100,0,200"}, 0]

      assert TablesSchema.table_cell_to_dom(%{attrs: %{"colwidth" => [100, nil, -5, "bad", 50]}}) ==
               ["td", %{"data-colwidth" => "100,50"}, 0]

      assert TablesSchema.table_cell_to_dom(%{attrs: %{"colwidth" => [nil, -10, "evil"]}}) ==
               ["td", 0]

      assert TablesSchema.table_header_to_dom(%{attrs: %{"colwidth" => []}}) ==
               ["th", 0]
    end

    test "HTML.Serializer and HTML.Parser handle camelCase tables automatically with dom: false" do
      schema =
        Schema.new(%{
          "nodes" =>
            Basic.nodes()
            |> TablesSchema.add_table_nodes(table_group: "block", naming: :camel_case),
          "marks" => Basic.marks()
        })

      html =
        ~s(<table><tbody><tr><th colspan="2">H</th></tr>) <>
          ~s(<tr><td data-colwidth="100">A</td><td data-colwidth="150">B</td></tr></tbody></table>)

      assert {:ok, doc} = HTML.parse(schema, html)
      assert :ok == Node.check(doc)

      table = Node.child(doc, 0)
      assert table.type.name == "table"
      assert Node.child(table, 0).type.name == "tableRow"
      assert Node.child(Node.child(table, 0), 0).type.name == "tableHeader"
      assert Node.child(Node.child(table, 0), 0).attrs["colspan"] == 2
      assert Node.child(Node.child(table, 1), 0).type.name == "tableCell"
      assert Node.child(Node.child(table, 1), 0).attrs["colwidth"] == [100]

      roundtrip_html = HTML.to_html(doc)
      assert Node.eq(doc, HTML.parse!(schema, roundtrip_html))
    end
  end

  describe "Schema.Tiptap DOM rule exports and dom: true option" do
    test "exposes to_dom/0, parse_dom/0, dom_nodes/0, and dom_marks/0 for all Tiptap extensions" do
      to_dom = Tiptap.to_dom()
      parse_dom = Tiptap.parse_dom()

      expected_tiptap_nodes = ~w(
        blockquote bulletList codeBlock hardBreak heading horizontalRule
        image listItem mention orderedList paragraph table tableCell
        tableHeader tableRow taskItem taskList
      )

      assert Map.keys(to_dom.nodes) |> Enum.sort() == expected_tiptap_nodes

      assert Map.keys(to_dom.marks) |> Enum.sort() ==
               ~w(bold code highlight italic link strike underline)

      assert Map.keys(parse_dom.nodes) |> Enum.sort() == Map.keys(to_dom.nodes) |> Enum.sort()
      assert Map.keys(parse_dom.marks) |> Enum.sort() == Map.keys(to_dom.marks) |> Enum.sort()
      assert Tiptap.dom_marks()["strike"]["toDOM"] == ["s", 0]
      assert Tiptap.dom_marks()["underline"]["toDOM"] == ["u", 0]
      assert is_function(Tiptap.dom_marks()["link"]["toDOM"], 2)
      assert is_function(Tiptap.dom_marks()["highlight"]["toDOM"], 2)
    end

    test "Tiptap.schema(dom: true) and Tiptap.full_schema(dom: true) embed rules in active nodes/marks only" do
      schema = Tiptap.schema(dom: true, blockquote: false)
      refute Map.has_key?(schema.nodes, "blockquote")
      assert schema.nodes["paragraph"].spec["toDOM"] == ["p", 0]
      assert schema.marks["bold"].spec["toDOM"] == ["strong", 0]
      assert schema.marks["underline"].spec["toDOM"] == ["u", 0]
      assert is_function(schema.marks["link"].spec["toDOM"], 2)

      doc = HTML.parse!(schema, "<p><s>strike</s> <strong>bold</strong> <u>under</u></p>")
      assert HTML.to_html(doc) == "<p><s>strike</s> <strong>bold</strong> <u>under</u></p>"

      full_dom = Tiptap.full_schema(dom: true)
      full_plain = Tiptap.full_schema()
      assert Schema.fingerprint(full_dom) == Schema.fingerprint(full_plain)
      assert is_function(full_dom.nodes["mention"].spec["toDOM"], 1)
      assert is_function(full_dom.nodes["taskItem"].spec["toDOM"], 1)
      assert is_function(full_dom.nodes["tableCell"].spec["toDOM"], 1)
      assert is_function(full_dom.marks["highlight"].spec["toDOM"], 2)

      sample_html =
        ~s(<p><a class="cta" href="https://tiptap.dev" rel="noopener" target="_self">Tiptap</a> ) <>
          ~s(<mark data-color="cyan">hi</mark> <u>u</u> ) <>
          ~s(<span class="mention" data-id="u1" data-label="Alice" data-type="mention">@Alice</span> ) <>
          ~s(<img alt="pic" src="https://example.com/a.png"></p>) <>
          ~s(<ul data-type="taskList"><li data-checked="true" data-type="taskItem"><p>Done</p></li></ul>) <>
          ~s(<table><tbody><tr><th><p>H</p></th></tr><tr><td><p>C</p></td></tr></tbody></table>)

      doc_dom = HTML.parse!(full_dom, sample_html)
      doc_plain = HTML.parse!(full_plain, sample_html)

      assert HTML.to_html(doc_dom) == sample_html
      assert HTML.to_html(doc_plain) == sample_html
      assert Node.to_json(doc_dom) == Node.to_json(doc_plain)
    end
  end
end
