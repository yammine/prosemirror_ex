defmodule ProsemirrorEx.Schema.TiptapTest do
  use ExUnit.Case, async: true

  alias ProsemirrorEx.{Extract, HTML, Markdown, Tables, Text}
  alias ProsemirrorEx.Model.{Mark, Node, NodeType, Schema}
  alias ProsemirrorEx.Schema.Tiptap
  alias ProsemirrorEx.Tables.Schema, as: TablesSchema
  alias ProsemirrorEx.Transform
  alias ProsemirrorEx.Transform.Structure

  describe "default StarterKit v3 schema" do
    test "includes all StarterKit v3 wire names (including link and underline) in expected order" do
      node_names = Tiptap.nodes() |> Enum.map(&elem(&1, 0))

      assert node_names == ~w(
        doc paragraph blockquote horizontalRule heading codeBlock
        text hardBreak bulletList orderedList listItem
      )

      mark_names = Tiptap.marks() |> Enum.map(&elem(&1, 0))
      assert mark_names == ~w(link bold italic strike underline code)

      schema = Tiptap.schema()
      assert %Schema{} = schema
      assert {:ok, ^schema} = Schema.validate(schema)
      assert schema.top_node_type.name == "doc"
      assert schema.linebreak_replacement.name == "hardBreak"
    end

    test "link and underline can be disabled individually to match legacy StarterKit v2" do
      schema = Tiptap.schema(link: false, underline: false)
      refute Map.has_key?(schema.marks, "link")
      refute Map.has_key?(schema.marks, "underline")

      assert Tiptap.marks(link: false, underline: false) |> Enum.map(&elem(&1, 0)) ==
               ~w(bold italic strike code)
    end

    test "node_specs/0 and mark_specs/0 expose StarterKit and opt-in extension spec maps" do
      nodes = Tiptap.node_specs()
      marks = Tiptap.mark_specs()

      assert is_map(nodes)
      assert is_map(marks)

      for name <-
            ~w(bulletList codeBlock image taskList taskItem mention table tableRow tableCell tableHeader) do
        assert Map.has_key?(nodes, name)
      end

      for name <- ~w(link bold italic strike underline code highlight) do
        assert Map.has_key?(marks, name)
      end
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

    test "link mark has Tiptap defaults, inclusive: false, and round-trips HTML and Markdown", %{
      schema: schema
    } do
      link_type = schema.marks["link"]
      assert link_type.spec["inclusive"] == false

      link = Schema.mark(schema, "link", %{"href" => "https://tiptap.dev"})

      assert link.attrs == %{
               "href" => "https://tiptap.dev",
               "target" => "_blank",
               "rel" => "noopener noreferrer nofollow",
               "class" => nil
             }

      custom_link =
        Schema.mark(schema, "link", %{
          "href" => "https://elixir-lang.org",
          "target" => "_self",
          "rel" => "nofollow",
          "class" => "ext-link"
        })

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "Click ", [custom_link]),
            Schema.text(schema, "here", [custom_link, Schema.mark(schema, "bold")])
          ])
        ])

      html = HTML.to_html(doc)

      assert html ==
               ~s(<p><a class="ext-link" href="https://elixir-lang.org" ) <>
                 ~s(rel="nofollow" target="_self">Click <strong>here</strong></a></p>)

      assert {:ok, parsed} = HTML.parse(schema, html)
      assert Node.eq(doc, parsed)

      # XSS URLs are stripped safely on parse
      assert {:ok, safe_doc} =
               HTML.parse(schema, ~s|<p><a href="javascript:alert(1)">evil</a></p>|)

      assert HTML.to_html(safe_doc) == "<p>evil</p>"

      # Custom allowed_schemes forwarded through HTML.parse
      assert {:ok, ftp_doc} =
               HTML.parse(schema, ~s(<p><a href="ftp://files.example.com">files</a></p>),
                 allowed_schemes: ["ftp", "https"]
               )

      assert [%{href: "ftp://files.example.com"}] = Extract.links(ftp_doc)

      # Markdown link round-trip works out of the box with default Tiptap.schema()
      md_doc = Markdown.parse!(schema, "Read [docs](https://elixir-lang.org).")
      assert [%{href: "https://elixir-lang.org", text: "docs"}] = Extract.links(md_doc)
      assert Markdown.to_markdown(md_doc) == "Read [docs](https://elixir-lang.org)."
    end

    test "underline mark parses <u> and CSS text-decoration and round-trips HTML", %{
      schema: schema
    } do
      html =
        ~s(<p><u>one</u> <span style="text-decoration: underline">two</span> ) <>
          ~s(<span style="text-decoration-line: underline line-through">both</span></p>)

      assert {:ok, doc} = HTML.parse(schema, html)
      assert :ok == Node.check(doc)

      para = Node.child(doc, 0)

      marks_by_text =
        para.content.content
        |> Enum.reject(&(&1.text == " "))
        |> Enum.map(&{&1.text, Enum.map(&1.marks, fn m -> m.type.name end)})

      assert marks_by_text == [
               {"one", ["underline"]},
               {"two", ["underline"]},
               {"both", ["strike", "underline"]}
             ]

      out_html = HTML.to_html(doc)
      assert out_html == "<p><u>one</u> <u>two</u> <s><u>both</u></s></p>"
      assert Node.eq(doc, HTML.parse!(schema, out_html))
    end

    test "code mark excludes all other marks via '_'", %{schema: schema} do
      bold = Schema.mark(schema, "bold")
      italic = Schema.mark(schema, "italic")
      underline = Schema.mark(schema, "underline")
      link = Schema.mark(schema, "link", %{"href" => "https://example.com"})
      code = Schema.mark(schema, "code")

      assert Mark.add_to_set(code, [link, bold, italic, underline]) == [code]
      assert Mark.add_to_set(bold, [code]) == [code]
      assert Mark.add_to_set(underline, [code]) == [code]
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

  describe "opt-in Tiptap extensions (image, taskList/taskItem, highlight, mention, table)" do
    test "image extension is opt-in, inline atom, validates attrs, and round-trips HTML/Markdown" do
      refute Map.has_key?(Tiptap.schema().nodes, "image")

      schema = Tiptap.schema(image: true)
      img_type = schema.nodes["image"]
      assert img_type.is_inline == true
      assert img_type.is_atom == true
      assert img_type.is_leaf == true
      assert img_type.default_attrs == %{"src" => nil, "alt" => nil, "title" => nil}

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.node(schema, "image", %{
              "src" => "https://example.com/pic.png",
              "alt" => "Pic",
              "title" => "Title"
            })
          ])
        ])

      assert :ok == Node.check(doc)
      html = HTML.to_html(doc)
      assert html == ~s(<p><img alt="Pic" src="https://example.com/pic.png" title="Title"></p>)
      assert Node.eq(doc, HTML.parse!(schema, html))

      # Data images work when allow_data_images: true
      png = "data:image/png;base64,iVBORw0KGgo="

      assert {:ok, data_doc} =
               HTML.parse(schema, ~s(<p><img src="#{png}" alt="dot"></p>),
                 allow_data_images: true
               )

      assert data_doc |> Node.child(0) |> Node.child(0) |> Map.fetch!(:attrs) |> Map.get("src") ==
               png

      # Markdown image round-trips cleanly
      md = Markdown.to_markdown(doc)
      assert md == ~s|![Pic](https://example.com/pic.png "Title")|
      assert Node.eq(doc, Markdown.parse!(schema, md))
    end

    test "taskList/taskItem opt-in via task_list: true or taskList: true round-trips Tiptap & GitHub HTML" do
      refute Map.has_key?(Tiptap.schema().nodes, "taskList")
      refute Map.has_key?(Tiptap.schema().nodes, "taskItem")

      s_snake = Tiptap.schema(task_list: true)
      s_camel = Tiptap.schema(taskList: true)
      assert Schema.fingerprint(s_snake) == Schema.fingerprint(s_camel)
      assert Map.has_key?(s_snake.nodes, "taskList")
      assert Map.has_key?(s_snake.nodes, "taskItem")

      assert_raise RuntimeError, ~r/Expected value of type boolean for attribute checked/, fn ->
        NodeType.check_attrs(s_snake.nodes["taskItem"], %{"checked" => "true"})
      end

      doc =
        Schema.node(s_snake, "doc", nil, [
          Schema.node(s_snake, "taskList", nil, [
            Schema.node(s_snake, "taskItem", %{"checked" => true}, [
              Schema.node(s_snake, "paragraph", nil, [Schema.text(s_snake, "Done")])
            ]),
            Schema.node(s_snake, "taskItem", %{"checked" => false}, [
              Schema.node(s_snake, "paragraph", nil, [Schema.text(s_snake, "Todo")])
            ])
          ])
        ])

      assert :ok == Node.check(doc)
      html = HTML.to_html(doc)

      assert html ==
               ~s(<ul data-type="taskList">) <>
                 ~s(<li data-checked="true" data-type="taskItem"><p>Done</p></li>) <>
                 ~s(<li data-checked="false" data-type="taskItem"><p>Todo</p></li></ul>)

      assert {:ok, parsed} = HTML.parse(s_snake, html)
      assert Node.eq(doc, parsed)

      # Tiptap live DOM format with <label><input type="checkbox">...</label><div><p>...</p></div>
      live_html =
        ~s(<ul data-type="taskList">) <>
          ~s(<li data-type="taskItem"><label><input type="checkbox" checked="checked">) <>
          ~s(<span></span></label><div><p>Done</p></div></li>) <>
          ~s(<li data-type="taskItem"><label><input type="checkbox">) <>
          ~s(<span></span></label><div><p>Todo</p></div></li>) <>
          ~s(</ul>)

      assert {:ok, live_doc} = HTML.parse(s_snake, live_html)
      assert Node.eq(doc, live_doc)

      # GitHub-style <ul><li><input type="checkbox" checked>...</li></ul> (tight & loose)
      gh_html =
        ~s(<ul>) <>
          ~s(<li><input type="checkbox" checked disabled> Done</li>) <>
          ~s(<li><input type="checkbox" disabled> Todo</li>) <>
          ~s(</ul>)

      assert {:ok, gh_doc} = HTML.parse(s_snake, gh_html)
      assert Node.child_count(gh_doc) == 1
      assert Node.child(gh_doc, 0).type.name == "taskList"
      assert Node.eq(doc, gh_doc)

      gh_loose_html =
        ~s(<ul>) <>
          ~s(<li><p><input type="checkbox" checked> Done</p></li>) <>
          ~s(<li><p><input type="checkbox"> Todo</p></li>) <>
          ~s(</ul>)

      assert {:ok, gh_loose_doc} = HTML.parse(s_snake, gh_loose_html)
      assert Node.eq(doc, gh_loose_doc)

      # Regular <ul> still parses as bulletList (not taskList)
      assert {:ok, bullet_doc} = HTML.parse(s_snake, "<ul><li><p>Regular</p></li></ul>")
      assert Node.child(bullet_doc, 0).type.name == "bulletList"

      # Nested regular <ul> inside taskItem and nested GitHub task list inside bulletList
      nested_html =
        ~s(<ul data-type="taskList">) <>
          ~s(<li data-type="taskItem" data-checked="true"><p>Parent</p>) <>
          ~s(<ul><li><p>Sub</p></li></ul></li></ul>)

      assert {:ok, nested_doc} = HTML.parse(s_snake, nested_html)
      task_item = nested_doc |> Node.child(0) |> Node.child(0)
      assert task_item.type.name == "taskItem"
      assert task_item.attrs["checked"] == true
      assert Node.child(task_item, 1).type.name == "bulletList"
    end

    test "highlight mark is opt-in, supports optional color attr, and round-trips HTML" do
      refute Map.has_key?(Tiptap.schema().marks, "highlight")

      schema = Tiptap.schema(highlight: true)
      hl_plain = Schema.mark(schema, "highlight")
      hl_yellow = Schema.mark(schema, "highlight", %{"color" => "#ffff00"})
      assert hl_plain.attrs == %{"color" => nil}
      assert hl_yellow.attrs == %{"color" => "#ffff00"}

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "plain", [hl_plain]),
            Schema.text(schema, " "),
            Schema.text(schema, "yellow", [hl_yellow])
          ])
        ])

      html = HTML.to_html(doc)
      assert html == ~s(<p><mark>plain</mark> <mark data-color="#ffff00">yellow</mark></p>)
      assert Node.eq(doc, HTML.parse!(schema, html))

      # Also parses Tiptap's inline background-color style
      style_doc =
        HTML.parse!(schema, ~s(<p><mark style="background-color: #ffe066">styled</mark></p>))

      [hl_mark] = style_doc |> Node.child(0) |> Node.child(0) |> Map.fetch!(:marks)
      assert hl_mark.type.name == "highlight"
      assert hl_mark.attrs["color"] == "#ffe066"
    end

    test "mention node is opt-in, inline atom with leafText, and works with Text, Extract, and HTML" do
      refute Map.has_key?(Tiptap.schema().nodes, "mention")

      schema = Tiptap.schema(mention: true)
      mt = schema.nodes["mention"]
      assert mt.is_inline == true
      assert mt.is_atom == true
      assert mt.is_leaf == true
      assert is_function(NodeType.leaf_text(mt), 1)

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "Hi "),
            Schema.node(schema, "mention", %{"id" => "u1", "label" => "Alice"}),
            Schema.text(schema, " and "),
            Schema.node(schema, "mention", %{"id" => "u2"})
          ])
        ])

      assert :ok == Node.check(doc)
      assert Text.to_text(doc) == "Hi @Alice and @u2"

      mentions = Extract.mentions(doc)
      assert length(mentions) == 2
      assert Enum.map(mentions, & &1.id) == ["u1", "u2"]

      html = HTML.to_html(doc)

      assert html ==
               ~s(<p>Hi <span class="mention" data-id="u1" data-label="Alice" ) <>
                 ~s(data-type="mention">@Alice</span> and ) <>
                 ~s(<span class="mention" data-id="u2" data-type="mention">@u2</span></p>)

      assert Node.eq(doc, HTML.parse!(schema, html))

      # External HTML without data-label still extracts label from text content
      ext_doc =
        HTML.parse!(
          schema,
          ~s(<p><span data-type="mention" data-id="u9" class="mention">@Bob</span></p>)
        )

      mention_node = ext_doc |> Node.child(0) |> Node.child(0)
      assert mention_node.type.name == "mention"
      assert mention_node.attrs == %{"id" => "u9", "label" => "Bob"}
    end

    test "table opt-in emits camelCase table nodes compatible with Tables commands and HTML" do
      refute Map.has_key?(Tiptap.schema().nodes, "table")

      schema = Tiptap.schema(table: true)

      for name <- ~w(table tableRow tableCell tableHeader) do
        assert Map.has_key?(schema.nodes, name)
      end

      types = TablesSchema.table_node_types(schema)
      assert types["table"].name == "table"
      assert types["row"].name == "tableRow"
      assert types["cell"].name == "tableCell"
      assert types["header_cell"].name == "tableHeader"

      tbl = Tables.create_table(schema, 2, 2, with_header_row: true)
      doc = Schema.node(schema, "doc", nil, [tbl])
      assert :ok == Node.check(doc)

      # Add row, add column, toggle header, merge (including full-width rowspan!), split, fix_tables
      # Position 3 is inside cell(0, 0)
      {:ok, tr1} = doc |> Transform.new() |> Tables.add_row_after(3)
      assert :ok == Node.check(tr1.doc)
      assert Node.child_count(Node.child(tr1.doc, 0)) == 3

      {:ok, tr2} = Tables.add_column_after(tr1, 3)
      assert :ok == Node.check(tr2.doc)

      # Full-width 2x2 merge verifies empty spanned tableRow is valid
      tbl2 = Tables.create_table(schema, 2, 2)
      doc2 = Schema.node(schema, "doc", nil, [tbl2])
      last_cell_pos = doc2.content.size - 4
      {:ok, merged_tr} = doc2 |> Transform.new() |> Tables.merge_cells(3, last_cell_pos)
      assert :ok == Node.check(merged_tr.doc)

      {:ok, split_tr} = Tables.split_cell(merged_tr, 3)
      assert :ok == Node.check(split_tr.doc)

      {:ok, fixed_tr} = Tables.fix_tables(split_tr.doc)
      assert fixed_tr.steps == []

      # HTML round-trip with dom: false
      html = HTML.to_html(doc)
      assert html =~ "<table><tbody><tr><th><p></p></th><th><p></p></th></tr>"
      assert Node.eq(doc, HTML.parse!(schema, html))

      # JSON round-trip
      json = Node.to_json(doc)
      assert Node.eq(doc, Node.from_json(schema, json))
    end
  end

  describe "full_schema/1, full_nodes/1, full_marks/1" do
    test "enables all StarterKit + opt-in extensions and honors overrides" do
      full = Tiptap.full_schema()
      assert {:ok, ^full} = Schema.validate(full)

      expected_full_nodes = ~w(
        doc paragraph blockquote horizontalRule heading codeBlock text hardBreak
        bulletList orderedList listItem image taskList taskItem mention
        table tableRow tableCell tableHeader
      )

      for name <- expected_full_nodes do
        assert Map.has_key?(full.nodes, name), "expected node #{name} in full_schema()"
      end

      for name <- ~w(link bold italic strike underline code highlight) do
        assert Map.has_key?(full.marks, name), "expected mark #{name} in full_schema()"
      end

      # Option overrides disable groups cleanly
      trimmed = Tiptap.full_schema(table: false, task_list: false, highlight: false, link: false)

      for name <- ~w(table tableRow tableCell tableHeader taskList taskItem) do
        refute Map.has_key?(trimmed.nodes, name)
      end

      refute Map.has_key?(trimmed.marks, "highlight")
      refute Map.has_key?(trimmed.marks, "link")
      assert Map.has_key?(trimmed.nodes, "image")
      assert Map.has_key?(trimmed.nodes, "mention")

      # full_nodes/1 + full_marks/1 compose identically to full_schema/1
      composed = Schema.new(%{"nodes" => Tiptap.full_nodes(), "marks" => Tiptap.full_marks()})
      assert Schema.fingerprint(full) == Schema.fingerprint(composed)
    end
  end

  describe "options toggling, strict validation, and error handling" do
    test "toggles extensions with atom/string and snake_case/camelCase keys" do
      schema =
        Tiptap.schema(%{
          "codeBlock" => false,
          blockquote: false,
          strike: false,
          bullet_list: false,
          link: false,
          underline: false
        })

      refute Map.has_key?(schema.nodes, "blockquote")
      refute Map.has_key?(schema.nodes, "bulletList")
      refute Map.has_key?(schema.nodes, "codeBlock")
      refute Map.has_key?(schema.marks, "strike")
      refute Map.has_key?(schema.marks, "link")
      refute Map.has_key?(schema.marks, "underline")
      assert Map.has_key?(schema.nodes, "paragraph")
      assert Map.has_key?(schema.marks, "bold")
    end

    test "accepts map options, true/nil keep, map spec overrides, and JS-only StarterKit no-op opts" do
      schema =
        Tiptap.schema(%{
          "heading" => %{"content" => "text*"},
          history: false,
          dropcursor: false,
          gapcursor: true,
          undo_redo: false,
          undoRedo: true,
          trailing_node: false,
          trailingNode: true,
          list_keymap: false,
          listKeymap: true,
          bold: true,
          italic: nil
        })

      assert Map.has_key?(schema.marks, "bold")
      assert Map.has_key?(schema.marks, "italic")
      assert schema.nodes["heading"].spec["content"] == "text*"
    end

    test "raises ArgumentError on unknown option keys (catching typos)" do
      assert_raise ArgumentError, ~r/Unknown option/, fn ->
        Tiptap.schema(blockqoute: false)
      end

      assert_raise ArgumentError, ~r/Unknown option/, fn ->
        Tiptap.nodes(bulletlist: false)
      end

      assert_raise ArgumentError, ~r/Unknown option/, fn ->
        Tiptap.marks(strke: false)
      end

      assert_raise ArgumentError, ~r/Unknown option/, fn ->
        Tiptap.full_schema(tabel: false)
      end

      assert_raise ArgumentError, ~r/Unknown option/, fn ->
        Tiptap.schema(%{"unknownExtension" => true})
      end
    end

    test "disabling doc or text raises RuntimeError in schema/1" do
      assert_raise RuntimeError, fn -> Tiptap.schema(doc: false) end
      assert_raise RuntimeError, fn -> Tiptap.schema(text: false) end
    end

    test "raises ArgumentError on invalid option container or option value" do
      invalid_opts = Process.get(:unused_tiptap_invalid_opts, :invalid)
      assert_raise ArgumentError, fn -> Tiptap.schema(invalid_opts) end
      assert_raise ArgumentError, fn -> Tiptap.nodes(blockquote: 123) end
      assert_raise ArgumentError, fn -> Tiptap.schema(dom: "yes") end
      assert_raise ArgumentError, fn -> Tiptap.schema(history: 42) end
    end
  end

  describe "full document and JSON wire round-trip" do
    test "builds complete full_schema document and round-trips through JSON and HTML" do
      schema = Tiptap.full_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 2}, [
            Schema.text(schema, "Title", [Schema.mark(schema, "bold")])
          ]),
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "A ", [Schema.mark(schema, "italic")]),
            Schema.text(schema, "B ", [Schema.mark(schema, "strike")]),
            Schema.text(schema, "U ", [Schema.mark(schema, "underline")]),
            Schema.text(schema, "H ", [Schema.mark(schema, "highlight", %{"color" => "yellow"})]),
            Schema.text(schema, "Link", [
              Schema.mark(schema, "link", %{"href" => "https://tiptap.dev"})
            ]),
            Schema.text(schema, " "),
            Schema.text(schema, "C", [Schema.mark(schema, "code")]),
            Schema.node(schema, "hardBreak"),
            Schema.node(schema, "mention", %{"id" => "u1", "label" => "Alice"}),
            Schema.text(schema, " "),
            Schema.node(schema, "image", %{"src" => "https://example.com/a.png", "alt" => "A"})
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
          Schema.node(schema, "taskList", nil, [
            Schema.node(schema, "taskItem", %{"checked" => true}, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Shipped")])
            ])
          ]),
          Tables.create_table(schema, 2, 2, with_header_row: true),
          Schema.node(schema, "codeBlock", %{"language" => "elixir"}, [
            Schema.text(schema, "IO.puts(:hi)")
          ]),
          Schema.node(schema, "horizontalRule")
        ])

      assert Node.check(doc) == :ok
      json = Node.to_json(doc)
      restored = json |> JSON.encode!() |> JSON.decode!() |> then(&Node.from_json(schema, &1))
      assert Node.eq(doc, restored)

      html = HTML.to_html(doc)
      assert {:ok, from_html} = HTML.parse(schema, html)
      assert Node.eq(doc, from_html)
    end
  end
end
