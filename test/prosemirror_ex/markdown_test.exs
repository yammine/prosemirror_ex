defmodule ProsemirrorEx.MarkdownTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ProsemirrorEx.HTML
  alias ProsemirrorEx.Markdown
  alias ProsemirrorEx.Model.{Fragment, Node, Schema}
  alias ProsemirrorEx.Schema.{Basic, OrderedMap, Tiptap}
  alias ProsemirrorEx.Schema.List, as: SchemaList
  alias ProsemirrorEx.Tables

  defp list_schema do
    Schema.new(%{
      "nodes" => Basic.nodes() |> SchemaList.add_list_nodes("paragraph block*", "block"),
      "marks" => Basic.marks()
    })
  end

  defp pm_md_schema do
    nodes =
      Basic.nodes()
      |> SchemaList.add_list_nodes("paragraph block*", "block")
      |> OrderedMap.from()
      |> OrderedMap.update("code_block", %{
        "attrs" => %{"params" => %{"default" => "", "validate" => "string"}},
        "content" => "text*",
        "marks" => "",
        "group" => "block",
        "code" => true,
        "defining" => true
      })
      |> OrderedMap.update("bullet_list", %{
        "attrs" => %{"tight" => %{"default" => false, "validate" => "boolean"}},
        "content" => "list_item+",
        "group" => "block"
      })
      |> OrderedMap.update("ordered_list", %{
        "attrs" => %{
          "order" => %{"default" => 1, "validate" => "number"},
          "tight" => %{"default" => false, "validate" => "boolean"}
        },
        "content" => "list_item+",
        "group" => "block"
      })
      |> OrderedMap.to_list()

    marks =
      Basic.marks()
      |> OrderedMap.from()
      |> OrderedMap.add_before("code", "strike", %{})
      |> OrderedMap.to_list()

    Schema.new(%{"nodes" => nodes, "marks" => marks})
  end

  defp mention_schema do
    mention_spec = %{
      "inline" => true,
      "group" => "inline",
      "atom" => true,
      "attrs" => %{
        "id" => %{"default" => "", "validate" => "string"},
        "label" => %{"default" => "", "validate" => "string"}
      },
      "leafText" => fn node -> node.attrs["label"] end
    }

    badge_spec = %{
      "inline" => true,
      "group" => "inline",
      "atom" => true,
      "leafText" => "[BADGE]"
    }

    nodes =
      Basic.nodes()
      |> SchemaList.add_list_nodes("paragraph block*", "block")
      |> Kernel.++([{"mention", mention_spec}, {"badge", badge_spec}])

    Schema.new(%{"nodes" => nodes, "marks" => Basic.marks()})
  end

  defp minimal_schema do
    Schema.new(%{
      "nodes" => [
        {"doc", %{"content" => "paragraph+"}},
        {"paragraph", %{"content" => "text*"}},
        {"text", %{}}
      ],
      "marks" => []
    })
  end

  defp collect_nodes(doc, type_name) do
    Node.fold_descendants(doc, [], fn node, _pos, _parent, _idx, acc ->
      if node.type.name == type_name, do: [node | acc], else: acc
    end)
    |> Enum.reverse()
  end

  describe "Public API & argument validation" do
    test "supports parse/2-3 and parse!/2-3" do
      schema = list_schema()
      assert {:ok, %Node{} = d1} = Markdown.parse(schema, "# Hello")
      d2 = Markdown.parse!(schema, "# Hello")

      assert Node.eq(d1, d2)
      assert :ok == Node.check(d1)
    end

    test "returns {:error, _} and raises ArgumentError cleanly on invalid inputs" do
      schema = list_schema()
      bad_schema = Process.get(:unused_key, :not_a_schema)
      bad_md = Process.get(:unused_key, 123)
      bad_opts = Process.get(:unused_key, :invalid_opts)

      assert {:error, _} = Markdown.parse(bad_schema, "# Hello")
      assert {:error, _} = Markdown.parse(schema, bad_md)
      assert {:error, _} = Markdown.parse(schema, "# Hello", bad_opts)

      assert_raise ArgumentError, fn -> Markdown.parse!(schema, bad_md) end
      assert_raise ArgumentError, fn -> Markdown.to_markdown(bad_schema) end

      assert_raise ArgumentError, fn ->
        Markdown.to_markdown(Markdown.parse!(schema, "hi"), bad_opts)
      end

      assert_raise ArgumentError, ~r/Expected :schema option/, fn ->
        Markdown.to_markdown(Markdown.parse!(schema, "hi"), schema: :not_a_schema)
      end
    end

    test "supports to_markdown/1-2 and to_iodata/1-2 with Node and Fragment" do
      schema = list_schema()
      doc = Markdown.parse!(schema, "# Title\n\nBody *em*")

      assert Markdown.to_markdown(doc) == "# Title\n\nBody *em*"
      assert Markdown.to_markdown(doc, []) == "# Title\n\nBody *em*"
      assert Markdown.to_markdown(doc, schema: schema) == "# Title\n\nBody *em*"

      iodata = Markdown.to_iodata(doc, schema: schema)
      assert is_list(iodata)
      assert IO.iodata_to_binary(iodata) == "# Title\n\nBody *em*"

      assert Markdown.to_markdown(doc.content, schema: schema) == "# Title\n\nBody *em*"
      assert Markdown.to_markdown(Fragment.empty(), schema: schema) == ""
    end
  end

  describe "CommonMark block parsing and round-tripping" do
    test "ATX headings 1..6, closing hashes, and 7+ hashes as paragraph" do
      schema = list_schema()

      md = """
      # H1 #

      ## H2 ###

      ###### H6

      ####### Seven hashes
      """

      doc = Markdown.parse!(schema, md)
      assert :ok == Node.check(doc)

      headings = collect_nodes(doc, "heading")
      assert Enum.map(headings, & &1.attrs["level"]) == [1, 2, 6]
      assert Enum.map(headings, &Node.text_content/1) == ["H1", "H2", "H6"]

      paras = collect_nodes(doc, "paragraph")
      assert Enum.map(paras, &Node.text_content/1) == ["####### Seven hashes"]

      reparsed = Markdown.parse!(schema, Markdown.to_markdown(doc))
      assert Node.eq(doc, reparsed)
    end

    test "Setext headings level 1 and 2, including inside blockquote" do
      schema = list_schema()

      md = """
      Setext One
      ==========

      Setext Two
      ---

      > Quoted Heading
      > ===
      """

      doc = Markdown.parse!(schema, md)
      assert :ok == Node.check(doc)

      headings = collect_nodes(doc, "heading")
      assert Enum.map(headings, & &1.attrs["level"]) == [1, 2, 1]

      assert Enum.map(headings, &Node.text_content/1) == [
               "Setext One",
               "Setext Two",
               "Quoted Heading"
             ]
    end

    test "paragraphs, softbreaks, hard breaks, and lazy continuations" do
      schema = list_schema()

      md = """
      Line A
      Line B

      Hard1\\
      Hard2

      Trailing  
      Spaces

      > Quote line 1
      lazy line 2
      """

      doc = Markdown.parse!(schema, md)
      assert :ok == Node.check(doc)
      assert length(collect_nodes(doc, "hard_break")) == 2

      [p1, _p2, _p3, q_p] = collect_nodes(doc, "paragraph")
      assert Node.text_content(p1) == "Line A\nLine B"
      assert Node.text_content(q_p) == "Quote line 1\nlazy line 2"

      space_doc = Markdown.parse!(schema, "Line A\nLine B", softbreak: :space)
      assert Node.text_content(hd(collect_nodes(space_doc, "paragraph"))) == "Line A Line B"

      reparsed = Markdown.parse!(schema, Markdown.to_markdown(doc))
      assert Node.eq(doc, reparsed)
    end

    test "fenced and indented code blocks preserve content without extra trailing newline" do
      schema = pm_md_schema()

      md = """
      ```elixir
      IO.puts("hi")
      ```

      ~~~~
      ```
      nested fence
      ```
      ~~~~

          indented 1

          indented 2
      """

      doc = Markdown.parse!(schema, md)
      assert :ok == Node.check(doc)

      [cb1, cb2, cb3] = collect_nodes(doc, "code_block")
      assert cb1.attrs["params"] == "elixir"
      assert Node.text_content(cb1) == ~s{IO.puts("hi")}
      assert cb2.attrs["params"] == ""
      assert Node.text_content(cb2) == "```\nnested fence\n```"
      assert Node.text_content(cb3) == "indented 1\n\nindented 2"

      serialized = Markdown.to_markdown(doc)
      assert serialized =~ "````\n```\nnested fence\n```\n````"
      reparsed = Markdown.parse!(schema, serialized)
      assert Node.eq(doc, reparsed)
    end

    test "tight vs loose lists, custom ordered start, delimiter splitting, and nested lists" do
      schema = pm_md_schema()

      md = """
      - a
      - b
        - nested
      * different marker

      1. one

      2. two

      5) five
      6) six
      """

      doc = Markdown.parse!(schema, md)
      assert :ok == Node.check(doc)

      [b1, b2, b3] = collect_nodes(doc, "bullet_list")
      assert b1.attrs["tight"] == true
      assert b2.attrs["tight"] == true
      assert b3.attrs["tight"] == true

      [o1, o2] = collect_nodes(doc, "ordered_list")
      assert o1.attrs["order"] == 1
      assert o1.attrs["tight"] == false
      assert o2.attrs["order"] == 5
      assert o2.attrs["tight"] == true

      reparsed = Markdown.parse!(schema, Markdown.to_markdown(doc))
      assert :ok == Node.check(reparsed)
      assert length(collect_nodes(reparsed, "ordered_list")) == 2
    end

    test "horizontal rules, empty docs, CRLF, CR, and null byte sanitization" do
      schema = list_schema()

      for blank <- ["", "   \n\t\r\n  "] do
        doc = Markdown.parse!(schema, blank)
        assert :ok == Node.check(doc)
        assert Markdown.to_markdown(doc) == ""
      end

      doc = Markdown.parse!(schema, "***\r\r---\r\n\r\n___\r\n\r\nhi\x00there")
      assert :ok == Node.check(doc)
      assert length(collect_nodes(doc, "horizontal_rule")) == 3
      assert Node.text_content(doc) =~ "hi\uFFFDthere"
      refute Node.text_content(doc) =~ "\r"
      refute Node.text_content(doc) =~ "\x00"
    end

    test "enforces max_nesting without crashing on 25+ and 120+ nested blockquotes" do
      schema = list_schema()

      deep25 = String.duplicate("> ", 25) <> "deep"
      doc25 = Markdown.parse!(schema, deep25)
      assert :ok == Node.check(doc25)
      assert length(collect_nodes(doc25, "blockquote")) == 25
      assert Node.text_content(doc25) == "deep"

      deep120 = String.duplicate("> ", 120) <> "cap"
      doc120 = Markdown.parse!(schema, deep120, max_nesting: 10)
      assert :ok == Node.check(doc120)
      assert length(collect_nodes(doc120, "blockquote")) <= 10
      assert Node.text_content(doc120) =~ "cap"
    end
  end

  describe "CommonMark inline parsing, flanking rules, and escaping" do
    test "handles * and _ flanking rules, intraword underscores, and *** nesting" do
      schema = pm_md_schema()

      md = "foo_bar_baz _italic_ (_parens_) foo*bar*baz ***both*** ~~struck~~"
      doc = Markdown.parse!(schema, md)
      assert :ok == Node.check(doc)

      [para] = collect_nodes(doc, "paragraph")
      children = para.content.content

      assert Enum.any?(children, &(&1.text == "foo_bar_baz " and &1.marks == []))

      assert Enum.any?(
               children,
               &(&1.text == "italic" and Enum.map(&1.marks, fn m -> m.type.name end) == ["em"])
             )

      assert Enum.any?(
               children,
               &(&1.text == "parens" and Enum.map(&1.marks, fn m -> m.type.name end) == ["em"])
             )

      assert Enum.any?(
               children,
               &(&1.text == "bar" and Enum.map(&1.marks, fn m -> m.type.name end) == ["em"])
             )

      assert Enum.any?(
               children,
               &(&1.text == "both" and
                   Enum.sort(Enum.map(&1.marks, fn m -> m.type.name end)) == ["em", "strong"])
             )

      assert Enum.any?(
               children,
               &(&1.text == "struck" and Enum.map(&1.marks, fn m -> m.type.name end) == ["strike"])
             )

      reparsed = Markdown.parse!(schema, Markdown.to_markdown(doc))
      assert Node.eq(doc, reparsed)
    end

    test "handles inline code spans with variable backticks and space stripping" do
      schema = list_schema()

      md = "`` `tick` `` and ` a ` and `   ` and `unclosed"
      doc = Markdown.parse!(schema, md)
      assert :ok == Node.check(doc)

      [para] = collect_nodes(doc, "paragraph")

      code_texts =
        for n <- para.content.content, Enum.any?(n.marks, &(&1.type.name == "code")), do: n.text

      assert code_texts == ["`tick`", "a", "   "]
      assert Node.text_content(doc) =~ "`unclosed"

      reparsed = Markdown.parse!(schema, Markdown.to_markdown(doc))
      assert Node.eq(doc, reparsed)
    end

    test "handles links, balanced parens, autolinks, images, escapes, and entities" do
      schema = list_schema()

      md =
        ~s{[Wiki](https://en.wikipedia.org/wiki/Elixir_(programming_language) "Elixir") } <>
          ~s{and <https://elixir-lang.org> and <dev@example.com> and } <>
          ~s{![Alt](https://example.com/a.png 'Title') and \\*escaped\\* &amp; &#x1F600;}

      doc = Markdown.parse!(schema, md)
      assert :ok == Node.check(doc)

      assert Node.text_content(doc) =~ "*escaped* & 😀"

      reparsed = Markdown.parse!(schema, Markdown.to_markdown(doc))
      assert Node.eq(doc, reparsed)
    end

    test "serializer hoists whitespace outside emphasis and escapes line-start block syntax" do
      schema = list_schema()
      strong = Schema.mark(schema, "strong")
      em = Schema.mark(schema, "em")

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "hello"),
            Schema.text(schema, " world ", [strong]),
            Schema.text(schema, "!", []),
            Schema.text(schema, "   ", [em])
          ]),
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "# not a heading\n> not a quote\n1. not a list\n---")
          ]),
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "&amp; literal *star* [bracket] ~~tilde~~")
          ])
        ])

      md = Markdown.to_markdown(doc)
      assert md =~ "hello **world** !"
      assert md =~ "\\# not a heading"
      assert md =~ "\\> not a quote"
      assert md =~ "1\\. not a list"

      reparsed = Markdown.parse!(schema, md)
      assert :ok == Node.check(reparsed)
      assert Node.text_content(reparsed) == Node.text_content(doc)
    end

    test "treats raw HTML tags safely as literal text" do
      schema = list_schema()
      doc = Markdown.parse!(schema, "Hello <script>alert(1)</script> **world**")
      assert :ok == Node.check(doc)
      assert Node.text_content(doc) == "Hello <script>alert(1)</script> world"

      html = HTML.to_html(doc)
      refute html =~ "<script>"
      assert html =~ "&lt;script&gt;"
    end
  end

  describe "XSS URL sanitization (parse and serialize)" do
    test "strips dangerous link hrefs while preserving link text and drops dangerous image srcs" do
      schema = list_schema()

      dangerous_urls = [
        "javascript:alert(1)",
        "JAVASCRIPT:alert(1)",
        "vbscript:msgbox(1)",
        "java&#x09;script:alert(1)",
        "&#x6a;avascript:alert(1)",
        "data:text/html,<script>alert(1)</script>",
        "data:image/svg+xml,%3Csvg/onload=alert(1)%3E",
        "<data:image/svg+xml,%3Csvg onload=alert(1)%3E>"
      ]

      for bad_url <- dangerous_urls do
        doc1 = Markdown.parse!(schema, "Click [bad](#{bad_url}) here")
        assert :ok == Node.check(doc1)
        assert Node.text_content(doc1) == "Click bad here"

        for child <- hd(doc1.content.content).content.content do
          refute Enum.any?(child.marks, &(&1.type.name == "link"))
        end

        doc2 = Markdown.parse!(schema, "Pic ![alt text](#{bad_url})")
        assert :ok == Node.check(doc2)
        assert collect_nodes(doc2, "image") == []
        assert Node.text_content(doc2) == "Pic alt text"
      end

      auto_xss = Markdown.parse!(schema, "Try <javascript:alert(1)>")
      assert :ok == Node.check(auto_xss)

      for child <- hd(auto_xss.content.content).content.content do
        refute Enum.any?(child.marks, &(&1.type.name == "link"))
      end
    end

    test "to_markdown strips dangerous URLs from untrusted Node structs" do
      schema = list_schema()
      bad_link = Schema.mark(schema, "link", %{"href" => "javascript:alert(1)"})

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "click", [bad_link]),
            Schema.node(schema, "image", %{"src" => "data:image/svg+xml,<svg/>", "alt" => "pic"})
          ])
        ])

      md = Markdown.to_markdown(doc)
      refute md =~ "javascript:"
      refute md =~ "data:image/svg+xml"
      assert md =~ "click"
      assert md =~ "pic"
    end

    test "supports allow_data_images: true for raster data URIs while blocking SVG" do
      schema = list_schema()
      png = "data:image/png;base64,iVBORw0KGgo="

      doc = Markdown.parse!(schema, "![ok](#{png})", allow_data_images: true)
      [img] = collect_nodes(doc, "image")
      assert img.attrs["src"] == png

      md = Markdown.to_markdown(doc, allow_data_images: true)
      assert md =~ png
    end
  end

  describe "Schema compatibility: Basic, Tiptap, custom schemas, leafText, and HTML parity" do
    test "Tiptap StarterKit round-trips headings, lists (start attr), codeBlock (language attr), bold/italic/strike/code" do
      tiptap = Tiptap.schema()

      md = """
      # StarterKit

      **bold** and *italic* and ~~strike~~ and `**code**`

      ```elixir
      IO.inspect(:ok)
      ```

      4. fourth
      5. fifth
      """

      doc = Markdown.parse!(tiptap, md)
      assert :ok == Node.check(doc)

      [cb] = collect_nodes(doc, "codeBlock")
      assert cb.attrs["language"] == "elixir"

      [ol] = collect_nodes(doc, "orderedList")
      assert ol.attrs["start"] == 4
      assert length(ol.content.content) == 2

      # Tiptap code mark has excludes: "_" — bold/italic inside code are excluded
      [para | _] = collect_nodes(doc, "paragraph")
      code_node = List.last(para.content.content)
      assert code_node.text == "**code**"
      assert Enum.map(code_node.marks, & &1.type.name) == ["code"]

      # Graceful degradation when Tiptap lacks link and image
      degraded =
        Markdown.parse!(
          tiptap,
          "See [link](https://example.com) and ![alt](https://example.com/a.png)"
        )

      assert :ok == Node.check(degraded)
      assert Node.text_content(degraded) == "See link and alt"

      reparsed = Markdown.parse!(tiptap, Markdown.to_markdown(doc))
      assert Node.eq(doc, reparsed)
    end

    test "Basic schema without lists degrades lists gracefully and omits code_block attrs" do
      basic = Basic.schema()

      md = """
      ```python
      print(1)
      ```

      - one
      - two
      """

      doc = Markdown.parse!(basic, md)
      assert :ok == Node.check(doc)
      [cb] = collect_nodes(doc, "code_block")
      assert cb.attrs == %{}
      assert Node.text_content(cb) == "print(1)"
      assert length(collect_nodes(doc, "paragraph")) == 2
    end

    test "minimal schema with only doc, paragraph, and text degrades headings/quotes/hr/marks safely" do
      min = minimal_schema()
      doc = Markdown.parse!(min, "# Heading\n\n> Quoted *em* `code`\n\n---")
      assert :ok == Node.check(doc)
      assert Node.text_content(doc) =~ "Heading"
      assert Node.text_content(doc) =~ "Quoted em code"
    end

    test "custom leafText function and string leafText (Workflow 2 & 5 projection) serialize cleanly" do
      schema = mention_schema()
      std_schema = list_schema()
      em = Schema.mark(schema, "em")
      strong = Schema.mark(schema, "strong")

      link =
        Schema.mark(schema, "link", %{"href" => "https://elixir-lang.org", "title" => "Elixir"})

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 1}, [
            Schema.text(schema, "😀 Guide 中文")
          ]),
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "🚀 TOKEN_🎉 "),
            Schema.text(schema, "term", [em]),
            Schema.text(schema, " 中文 "),
            Schema.text(schema, "Elixir", [link, strong]),
            Schema.text(schema, " "),
            Schema.node(schema, "mention", %{"id" => "u9", "label" => "@bob"}),
            Schema.text(schema, " "),
            Schema.node(schema, "badge")
          ])
        ])

      md = Markdown.to_markdown(doc)
      assert md =~ "# 😀 Guide 中文"
      assert md =~ "[**Elixir**](https://elixir-lang.org \"Elixir\")"
      assert md =~ "@bob"
      assert md =~ "\\[BADGE\\]"

      std_doc = Markdown.parse!(std_schema, md)
      assert :ok == Node.check(std_doc)
      assert Node.text_content(std_doc) =~ "TOKEN_🎉"
      assert Node.text_content(std_doc) =~ "中文"
      assert Node.text_content(std_doc) =~ "@bob"
      assert Node.text_content(std_doc) =~ "[BADGE]"

      from_html = HTML.parse!(std_schema, HTML.to_html(std_doc))
      assert Node.eq(std_doc, from_html)
    end

    test "supports custom :nodes and :marks overrides on parse and serialize" do
      schema = list_schema()

      doc =
        Markdown.parse!(schema, "# H1\n\n*em*",
          nodes: %{heading: nil},
          marks: %{em: "strong"}
        )

      assert collect_nodes(doc, "heading") == []
      [p1, p2] = collect_nodes(doc, "paragraph")
      assert Node.text_content(p1) == "H1"
      assert hd(p2.content.content).marks |> Enum.map(& &1.type.name) == ["strong"]

      custom_md =
        Markdown.to_markdown(doc, marks: %{"strong" => {"<<", ">>"}})

      assert custom_md =~ "<<em>>"
    end
  end

  describe "Property-based tests" do
    property "arbitrary markdown strings always parse to valid documents with no empty text nodes" do
      schemas = [Basic.schema(), list_schema(), Tiptap.schema(), pm_md_schema()]

      token_gen =
        StreamData.one_of([
          StreamData.string(:printable, max_length: 12),
          StreamData.member_of([
            "# ",
            "## ",
            "> ",
            "- ",
            "* ",
            "1. ",
            "3) ",
            "```",
            "~~~",
            "---",
            "***",
            "*",
            "**",
            "_",
            "__",
            "~~",
            "`",
            "[",
            "]",
            "(",
            ")",
            "![",
            "\\",
            "\n",
            "\r\n",
            "  \n",
            "🎉",
            "中文",
            "&amp;",
            "javascript:alert(1)"
          ])
        ])

      check all(
              tokens <- StreamData.list_of(token_gen, min_length: 0, max_length: 30),
              schema <- StreamData.member_of(schemas)
            ) do
        md = Enum.join(tokens)
        assert {:ok, %Node{} = doc} = Markdown.parse(schema, md)
        assert :ok == Node.check(doc)

        Node.descendants(doc, fn node, _pos, _parent, _idx ->
          if Node.is_text(node) do
            assert node.text != ""
          end
        end)
      end
    end

    property "generated prose documents round-trip idempotently through serialize -> parse" do
      schema = list_schema()
      em = Schema.mark(schema, "em")
      strong = Schema.mark(schema, "strong")
      code = Schema.mark(schema, "code")
      link = Schema.mark(schema, "link", %{"href" => "https://example.com/path", "title" => "T"})

      word_gen = StreamData.string(:alphanumeric, min_length: 1, max_length: 8)

      inline_gen =
        StreamData.one_of([
          StreamData.map(word_gen, &Schema.text(schema, &1)),
          StreamData.map(word_gen, &Schema.text(schema, &1, [em])),
          StreamData.map(word_gen, &Schema.text(schema, &1, [strong])),
          StreamData.map(word_gen, &Schema.text(schema, &1, [code])),
          StreamData.map(word_gen, &Schema.text(schema, &1, [link]))
        ])

      block_gen =
        StreamData.one_of([
          StreamData.map(
            StreamData.list_of(inline_gen, min_length: 1, max_length: 4),
            fn inlines ->
              merged =
                Enum.reduce(inlines, [], fn
                  node, [prev | rest] ->
                    if Node.same_markup(prev, node) do
                      [Schema.text(schema, prev.text <> " " <> node.text, prev.marks) | rest]
                    else
                      [node, Schema.text(schema, " "), prev | rest]
                    end

                  node, [] ->
                    [node]
                end)
                |> Enum.reverse()

              Schema.node(schema, "paragraph", nil, merged)
            end
          ),
          StreamData.map(
            {StreamData.integer(1..6), word_gen},
            fn {lvl, w} ->
              Schema.node(schema, "heading", %{"level" => lvl}, [Schema.text(schema, w)])
            end
          ),
          StreamData.map(word_gen, fn w ->
            Schema.node(schema, "code_block", nil, [Schema.text(schema, w)])
          end),
          StreamData.constant(Schema.node(schema, "horizontal_rule"))
        ])

      check all(blocks <- StreamData.list_of(block_gen, min_length: 1, max_length: 5)) do
        doc = Schema.node(schema, "doc", nil, blocks)
        assert :ok == Node.check(doc)

        md = Markdown.to_markdown(doc)
        reparsed = Markdown.parse!(schema, md)
        assert :ok == Node.check(reparsed)
        assert Node.eq(doc, reparsed)
      end
    end
  end

  describe "Iteration 2 regression tests" do
    test "multi-token emphasis, bold, and strikethrough preserve forward order" do
      pm_schema = pm_md_schema()
      tiptap = Tiptap.schema()
      l_schema = list_schema()

      d1 = Markdown.parse!(pm_schema, "_(_foo_)_")
      assert Node.text_content(d1) == "(foo)"
      [p1] = collect_nodes(d1, "paragraph")
      assert [%{text: "(foo)", marks: [%{type: %{name: "em"}}]}] = p1.content.content

      d2 = Markdown.parse!(pm_schema, "**a*b**")
      assert Node.text_content(d2) == "a*b"
      [p2] = collect_nodes(d2, "paragraph")
      assert hd(p2.content.content).marks |> Enum.map(& &1.type.name) == ["strong"]

      d3 = Markdown.parse!(pm_schema, "*foo _bar* baz_")
      assert Node.text_content(d3) == "foo _bar baz_"

      d4 = Markdown.parse!(tiptap, "**bold `code` bold**")
      [p4] = collect_nodes(d4, "paragraph")

      assert Enum.map(p4.content.content, &{&1.text, Enum.map(&1.marks, fn m -> m.type.name end)}) ==
               [
                 {"bold ", ["bold"]},
                 {"code", ["code"]},
                 {" bold", ["bold"]}
               ]

      assert Markdown.to_markdown(d4) == "**bold** `code` **bold**"

      assert Node.text_content(Markdown.parse!(tiptap, Markdown.to_markdown(d4))) ==
               "bold code bold"

      d4_list = Markdown.parse!(l_schema, "**bold `code` bold**")
      assert Node.eq(d4_list, Markdown.parse!(l_schema, Markdown.to_markdown(d4_list)))

      d5 = Markdown.parse!(l_schema, "*hello\nworld*")
      assert Node.text_content(d5) == "hello\nworld"

      d6 = Markdown.parse!(l_schema, "*[click](https://a.com) here*")
      [p6] = collect_nodes(d6, "paragraph")
      assert Enum.map(p6.content.content, & &1.text) == ["click", " here"]

      assert Node.text_content(Markdown.parse!(l_schema, "*a **b** c*")) == "a b c"
      assert Node.text_content(Markdown.parse!(l_schema, "**a *b* c**")) == "a b c"
      assert Node.text_content(Markdown.parse!(l_schema, "__a _b_ c__")) == "a b c"
      assert Node.text_content(Markdown.parse!(l_schema, "*a `b` c*")) == "a b c"

      assert Node.text_content(Markdown.parse!(l_schema, "**[link](https://a.com) and *em***")) ==
               "link and em"

      assert Node.text_content(Markdown.parse!(l_schema, "*foo *bar* baz*")) == "foo bar baz"
      assert Node.text_content(Markdown.parse!(l_schema, "**foo **bar** baz**")) == "foo bar baz"

      d7 = Markdown.parse!(pm_schema, "~~a `b` c~~")
      [p7] = collect_nodes(d7, "paragraph")

      assert Enum.map(p7.content.content, &{&1.text, Enum.map(&1.marks, fn m -> m.type.name end)}) ==
               [
                 {"a ", ["strike"]},
                 {"b", ["strike", "code"]},
                 {" c", ["strike"]}
               ]
    end

    test "prefix fill_before inserts required prefix nodes before parsed child" do
      prefix_schema =
        Schema.new(%{
          "nodes" =>
            Basic.nodes()
            |> OrderedMap.from()
            |> OrderedMap.update("doc", %{"content" => "heading paragraph*"})
            |> OrderedMap.to_list(),
          "marks" => Basic.marks()
        })

      doc = Markdown.parse!(prefix_schema, "hello without heading\n\nsecond paragraph")
      assert :ok == Node.check(doc)

      [first, second, third] = doc.content.content
      assert first.type.name == "heading"
      assert second.type.name == "paragraph"
      assert Node.text_content(second) == "hello without heading"
      assert third.type.name == "paragraph"
      assert Node.text_content(third) == "second paragraph"
    end

    test "trailing and leading hard_break inside emphasis serialize without breaking delimiters" do
      schema = pm_md_schema()
      em = Schema.mark(schema, "em")
      strong = Schema.mark(schema, "strong")
      strike = Schema.mark(schema, "strike")

      for {mark, delim} <- [{em, "*"}, {strong, "**"}, {strike, "~~"}] do
        doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "paragraph", nil, [
              Schema.text(schema, "a", [mark]),
              Schema.node(schema, "hard_break", nil, nil, [mark]),
              Schema.text(schema, "b")
            ])
          ])

        md = Markdown.to_markdown(doc)
        assert md == "#{delim}a#{delim}\\\nb"
        refute md =~ "\\#{delim}"

        reparsed = Markdown.parse!(schema, md)
        assert :ok == Node.check(reparsed)
        assert length(collect_nodes(reparsed, "hard_break")) == 1
        [p] = collect_nodes(reparsed, "paragraph")
        [t1, hb, t2] = p.content.content
        assert t1.text == "a"
        assert Enum.map(t1.marks, & &1.type.name) == [mark.type.name]
        assert hb.type.name == "hard_break"
        assert t2.text == "b"
      end

      # Literal backslash + hard_break vs literal backslash + softbreak
      bs_hb_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "a\\", [em]),
            Schema.node(schema, "hard_break", nil, nil, [em]),
            Schema.text(schema, "b")
          ])
        ])

      bs_hb_md = Markdown.to_markdown(bs_hb_doc)
      assert bs_hb_md == "*a\\\\*\\\nb"
      reparsed_bs_hb = Markdown.parse!(schema, bs_hb_md)
      assert length(collect_nodes(reparsed_bs_hb, "hard_break")) == 1
      assert Node.text_content(reparsed_bs_hb) == "a\\b"

      bs_sb_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "a\\", [em]),
            Schema.text(schema, "\n", [em]),
            Schema.text(schema, "b")
          ])
        ])

      bs_sb_md = Markdown.to_markdown(bs_sb_doc)
      assert bs_sb_md == "*a\\\\*\nb"
      reparsed_bs_sb = Markdown.parse!(schema, bs_sb_md)
      assert collect_nodes(reparsed_bs_sb, "hard_break") == []

      # Leading hard_break inside emphasis
      lead_hb_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "a"),
            Schema.node(schema, "hard_break", nil, nil, [strong]),
            Schema.text(schema, "b", [strong])
          ])
        ])

      lead_md = Markdown.to_markdown(lead_hb_doc)
      assert lead_md == "a\\\n**b**"
      reparsed_lead = Markdown.parse!(schema, lead_md)
      assert length(collect_nodes(reparsed_lead, "hard_break")) == 1
      [lp] = collect_nodes(reparsed_lead, "paragraph")
      assert List.last(lp.content.content).marks |> Enum.map(& &1.type.name) == ["strong"]

      # Middle hard_break inside emphasis preserves round-trip exactly
      mid_hb_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "a", [strong]),
            Schema.node(schema, "hard_break", nil, nil, [strong]),
            Schema.text(schema, "b", [strong])
          ])
        ])

      mid_md = Markdown.to_markdown(mid_hb_doc)
      assert mid_md == "**a\\\nb**"
      assert Node.eq(mid_hb_doc, Markdown.parse!(schema, mid_md))
    end

    test "serializer escapes spaced thematic breaks, 4+ leading spaces, heading trailing # and hard_breaks" do
      schema = list_schema()

      for text <- [
            "line1\n--- -",
            "line1\n-- -",
            "    not code",
            "\tnot code",
            "line1\n    not code"
          ] do
        doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, text)])
          ])

        md = Markdown.to_markdown(doc)
        reparsed = Markdown.parse!(schema, md)
        assert :ok == Node.check(reparsed)
        assert Node.eq(doc, reparsed), "Failed round-trip for #{inspect(text)} via #{inspect(md)}"
      end

      h_hash =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "foo # ")])
        ])

      reparsed_h = Markdown.parse!(schema, Markdown.to_markdown(h_hash))
      assert Node.eq(h_hash, reparsed_h)

      h_hb =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 1}, [
            Schema.text(schema, "foo"),
            Schema.node(schema, "hard_break"),
            Schema.text(schema, "bar")
          ])
        ])

      h_hb_md = Markdown.to_markdown(h_hb)
      assert h_hb_md == "# foo bar"
      reparsed_hb = Markdown.parse!(schema, h_hb_md)
      assert collect_nodes(reparsed_hb, "paragraph") == []
      assert [%{attrs: %{"level" => 1}}] = collect_nodes(reparsed_hb, "heading")
      assert Node.text_content(reparsed_hb) == "foo bar"
    end

    test "adjacent lists inside list_item alternate markers/delimiters and round-trip" do
      schema = list_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "bullet_list", nil, [
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "outer")]),
              Schema.node(schema, "bullet_list", nil, [
                Schema.node(schema, "list_item", nil, [
                  Schema.node(schema, "paragraph", nil, [Schema.text(schema, "sub1")])
                ])
              ]),
              Schema.node(schema, "bullet_list", nil, [
                Schema.node(schema, "list_item", nil, [
                  Schema.node(schema, "paragraph", nil, [Schema.text(schema, "sub2")])
                ])
              ])
            ])
          ]),
          Schema.node(schema, "ordered_list", %{"order" => 1}, [
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "o_outer")]),
              Schema.node(schema, "ordered_list", %{"order" => 1}, [
                Schema.node(schema, "list_item", nil, [
                  Schema.node(schema, "paragraph", nil, [Schema.text(schema, "o1")])
                ])
              ]),
              Schema.node(schema, "ordered_list", %{"order" => 1}, [
                Schema.node(schema, "list_item", nil, [
                  Schema.node(schema, "paragraph", nil, [Schema.text(schema, "o2")])
                ])
              ])
            ])
          ])
        ])

      md = Markdown.to_markdown(doc)
      reparsed = Markdown.parse!(schema, md)
      assert :ok == Node.check(reparsed)
      assert Node.eq(doc, reparsed)
    end

    test "inline code spans normalize newlines without escaping and multiline link titles round-trip" do
      schema = list_schema()
      code = Schema.mark(schema, "code")

      code_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "foo\n# bar", [code])])
        ])

      code_md = Markdown.to_markdown(code_doc)
      refute code_md =~ "\\#"
      reparsed_code = Markdown.parse!(schema, code_md)
      assert collect_nodes(reparsed_code, "heading") == []
      [cp] = collect_nodes(reparsed_code, "paragraph")
      assert [%{text: "foo # bar", marks: [%{type: %{name: "code"}}]}] = cp.content.content

      link =
        Schema.mark(schema, "link", %{
          "href" => "https://example.com",
          "title" => "line1\n\nline2"
        })

      link_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "click", [link])])
        ])

      link_md = Markdown.to_markdown(link_doc)
      reparsed_link = Markdown.parse!(schema, link_md)
      assert :ok == Node.check(reparsed_link)
      assert Node.eq(link_doc, reparsed_link)
    end

    test "empty list item followed by blank line and another item marks list loose" do
      schema = pm_md_schema()

      d1 = Markdown.parse!(schema, "-\n\n- b")
      [b1] = collect_nodes(d1, "bullet_list")
      assert b1.attrs["tight"] == false

      d2 = Markdown.parse!(schema, "1.\n\n2. b")
      [o1] = collect_nodes(d2, "ordered_list")
      assert o1.attrs["tight"] == false

      d3 = Markdown.parse!(schema, "- a\n-\n\n- c")
      [b3] = collect_nodes(d3, "bullet_list")
      assert b3.attrs["tight"] == false

      d4 = Markdown.parse!(schema, "- a\n- \n")
      [b4] = collect_nodes(d4, "bullet_list")
      assert b4.attrs["tight"] == true
    end

    test "strict custom heading (text*) degrades disallowed inline nodes while keeping valid text" do
      strict_schema =
        Schema.new(%{
          "nodes" =>
            Basic.nodes()
            |> OrderedMap.from()
            |> OrderedMap.update("heading", %{
              "attrs" => %{"level" => %{"default" => 1, "validate" => "number"}},
              "content" => "text*",
              "group" => "block",
              "defining" => true
            })
            |> OrderedMap.to_list(),
          "marks" => Basic.marks()
        })

      doc = Markdown.parse!(strict_schema, "# Hello ![pic](https://example.com/a.png) world")
      assert :ok == Node.check(doc)
      [h] = collect_nodes(doc, "heading")
      assert Node.text_content(h) == "Hello pic world"

      doc_empty_alt = Markdown.parse!(strict_schema, "# Hello ![](https://example.com/a.png)")
      assert :ok == Node.check(doc_empty_alt)
      [h2] = collect_nodes(doc_empty_alt, "heading")
      assert Node.text_content(h2) == "Hello "
    end

    test "to_iodata/2 reports invalid options clearly" do
      schema = list_schema()
      doc = Markdown.parse!(schema, "hi")

      err =
        assert_raise ArgumentError, fn ->
          Markdown.to_iodata(doc, :bad_opts)
        end

      assert err.message == "Expected keyword options, got: :bad_opts"
    end

    test "BlockParser handles long alternating trailing space/tab runs efficiently" do
      schema = list_schema()
      md = "# Heading" <> String.duplicate(" \t", 5_000)
      doc = Markdown.parse!(schema, md)
      assert :ok == Node.check(doc)
      assert Node.text_content(doc) == "Heading"
    end
  end

  describe "Iteration 3 regression tests" do
    defp any_li_schema do
      nodes =
        Basic.nodes()
        |> SchemaList.add_list_nodes("block*", "block")
        |> OrderedMap.from()
        |> OrderedMap.update("code_block", %{
          "attrs" => %{"params" => %{"default" => "", "validate" => "string"}},
          "content" => "text*",
          "marks" => "",
          "group" => "block",
          "code" => true,
          "defining" => true
        })
        |> OrderedMap.update("bullet_list", %{
          "attrs" => %{"tight" => %{"default" => false, "validate" => "boolean"}},
          "content" => "list_item+",
          "group" => "block"
        })
        |> OrderedMap.update("ordered_list", %{
          "attrs" => %{
            "order" => %{"default" => 1, "validate" => "number"},
            "tight" => %{"default" => false, "validate" => "boolean"}
          },
          "content" => "list_item+",
          "group" => "block"
        })
        |> OrderedMap.to_list()

      Schema.new(%{"nodes" => nodes, "marks" => Basic.marks()})
    end

    test "CommonMark 5.3 tight/loose list matrix with empty items, nested containers, and indented code" do
      schema = pm_md_schema()

      tight_cases = [
        {"-\n- b", "bullet_list"},
        {"-\n- b\n", "bullet_list"},
        {"-\n- b\n\n", "bullet_list"},
        {"- \n- b", "bullet_list"},
        {"-\t\n- b", "bullet_list"},
        {"-     \n- b", "bullet_list"},
        {"1.\n2. b", "ordered_list"},
        {"- a\n-\n- b", "bullet_list"},
        {"-\n-", "bullet_list"},
        {"- a\n-\n", "bullet_list"},
        {"- a\n-\n\n", "bullet_list"},
        {"-\n\n", "bullet_list"},
        {"-\n  a", "bullet_list"},
        {"-\n  a\n- b", "bullet_list"},
        {"-\n\n  a", "bullet_list"},
        {"-\n\n  a\n- b", "bullet_list"},
        {"- >\n- b", "bullet_list"},
        {"- ```\n  ```\n- b", "bullet_list"},
        {"- -\n- b", "bullet_list"},
        {"> -\n> - b", "bullet_list"},
        {"- ## h\n  *\n  b", "bullet_list"},
        {"- a\n  > b\n  >\n  > c\n- d", "bullet_list"},
        {"- a\n  ```\n\n  ```\n- d", "bullet_list"},
        {"-     code\n\n", "bullet_list"},
        {"-     code\n\n      more", "bullet_list"}
      ]

      for {md, list_type} <- tight_cases do
        doc = Markdown.parse!(schema, md)
        assert :ok == Node.check(doc)
        [outer_list | _] = collect_nodes(doc, list_type)

        assert outer_list.attrs["tight"] == true,
               "Expected tight: true for #{inspect(md)}, got: #{inspect(outer_list.attrs)}"
      end

      loose_cases = [
        {"-\n\n- b", "bullet_list"},
        {"- \n\n- b", "bullet_list"},
        {"-   \n\n- b", "bullet_list"},
        {"1.\n\n2. b", "ordered_list"},
        {"- a\n-\n\n- c", "bullet_list"},
        {"-\n\n\n- b", "bullet_list"},
        {"-\n\n  a\n\n  b", "bullet_list"},
        {"- >\n\n- b", "bullet_list"},
        {"- ```\n  ```\n\n- b", "bullet_list"},
        {"- -\n\n- b", "bullet_list"},
        {"> -\n>\n> - b", "bullet_list"},
        {"- ## h\n  *\n\n  b", "bullet_list"},
        {"-     code\n\n- b", "bullet_list"},
        {"-     code\n\n  b", "bullet_list"}
      ]

      for {md, list_type} <- loose_cases do
        doc = Markdown.parse!(schema, md)
        assert :ok == Node.check(doc)
        [outer_list | _] = collect_nodes(doc, list_type)

        assert outer_list.attrs["tight"] == false,
               "Expected tight: false for #{inspect(md)}, got: #{inspect(outer_list.attrs)}"
      end

      # Sublist loose inside tight outer list
      nested_loose = Markdown.parse!(schema, "- a\n  - b\n\n  - c\n- d")
      assert :ok == Node.check(nested_loose)
      [outer_b, inner_b] = collect_nodes(nested_loose, "bullet_list")
      assert outer_b.attrs["tight"] == true
      assert inner_b.attrs["tight"] == false

      # Structural verification for empty item followed by indented blocks
      doc_one_block = Markdown.parse!(schema, "-\n\n  a")
      [b_one] = collect_nodes(doc_one_block, "bullet_list")
      assert b_one.attrs["tight"] == true
      [li_one] = b_one.content.content
      assert Enum.map(li_one.content.content, & &1.type.name) == ["paragraph"]
      assert Node.text_content(li_one) == "a"

      doc_two_blocks = Markdown.parse!(schema, "-\n\n  a\n\n  b")
      [b_two] = collect_nodes(doc_two_blocks, "bullet_list")
      assert b_two.attrs["tight"] == false
      [li_two] = b_two.content.content
      assert Enum.map(li_two.content.content, & &1.type.name) == ["paragraph", "paragraph"]
    end

    test "tight and loose empty-item lists round-trip cleanly" do
      any_schema = any_li_schema()

      for tight? <- [true, false] do
        doc =
          Schema.node(any_schema, "doc", nil, [
            Schema.node(any_schema, "bullet_list", %{"tight" => tight?}, [
              Schema.node(any_schema, "list_item", nil, []),
              Schema.node(any_schema, "list_item", nil, [
                Schema.node(any_schema, "paragraph", nil, [Schema.text(any_schema, "b")])
              ])
            ])
          ])

        assert :ok == Node.check(doc)
        md = Markdown.to_markdown(doc)
        reparsed = Markdown.parse!(any_schema, md)
        assert :ok == Node.check(reparsed)
        assert Node.eq(doc, reparsed)
      end
    end

    test "link titles, link destinations, and code info strings round-trip entities and backslashes" do
      schema = pm_md_schema()

      titles = [
        "literal &#10; title",
        "a &amp; b",
        "\\&amp;",
        "a \" b",
        "\\\\",
        "line1\n\nline2\rline3",
        "a & b",
        "a\n&#10;b"
      ]

      for title <- titles do
        link =
          Schema.mark(schema, "link", %{"href" => "https://example.com", "title" => title})

        doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "click", [link])])
          ])

        md = Markdown.to_markdown(doc)
        reparsed = Markdown.parse!(schema, md)
        assert :ok == Node.check(reparsed)

        assert Node.eq(doc, reparsed),
               "Failed title round-trip for #{inspect(title)} via #{inspect(md)}"
      end

      dests = [
        "https://example.com/?a=1&amp;b=2",
        "https://example.com/a\\*b",
        "https://example.com/a\\>b c",
        "https://example.com/?q=&#10; x",
        "https://example.com/a>b c"
      ]

      for dest <- dests do
        link = Schema.mark(schema, "link", %{"href" => dest, "title" => nil})

        doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "click", [link])])
          ])

        md = Markdown.to_markdown(doc)
        reparsed = Markdown.parse!(schema, md)
        assert :ok == Node.check(reparsed)

        assert Node.eq(doc, reparsed),
               "Failed dest round-trip for #{inspect(dest)} via #{inspect(md)}"
      end

      for info <- ["elixir&amp;", "lang\\*1"] do
        doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "code_block", %{"params" => info}, [
              Schema.text(schema, "IO.puts(:ok)")
            ])
          ])

        md = Markdown.to_markdown(doc)
        reparsed = Markdown.parse!(schema, md)
        assert :ok == Node.check(reparsed)

        assert Node.eq(doc, reparsed),
               "Failed info round-trip for #{inspect(info)} via #{inspect(md)}"
      end

      # Newline in untrusted code_block params must not inject extra lines outside the fence
      untrusted_cb =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "code_block", %{"params" => "elixir\n# injected"}, [
            Schema.text(schema, "1 + 1")
          ])
        ])

      cb_md = Markdown.to_markdown(untrusted_cb)
      reparsed_cb = Markdown.parse!(schema, cb_md)
      assert collect_nodes(reparsed_cb, "heading") == []
      assert [%{attrs: %{"params" => "elixir"}}] = collect_nodes(reparsed_cb, "code_block")
    end

    test "single-pass unescape and entity decoding prevents double-decoding and preserves XSS blocking" do
      schema = pm_md_schema()

      d_title = Markdown.parse!(schema, ~S{[x](https://a.com "\&amp;")})
      [p_title] = collect_nodes(d_title, "paragraph")
      [t_title] = p_title.content.content
      assert Enum.map(t_title.marks, & &1.attrs["title"]) == ["&amp;"]

      d_no_double = Markdown.parse!(schema, ~S{[x](https://a.com "&amp;#10;")})
      [p_nd] = collect_nodes(d_no_double, "paragraph")
      [t_nd] = p_nd.content.content
      assert Enum.map(t_nd.marks, & &1.attrs["title"]) == ["&#10;"]

      d_info = Markdown.parse!(schema, "```\\&amp;\ncode\n```")
      [cb] = collect_nodes(d_info, "code_block")
      assert cb.attrs["params"] == "&amp;"

      d_angle = Markdown.parse!(schema, "[x](<https://a.com/a\\>b c>)")
      [p_angle] = collect_nodes(d_angle, "paragraph")
      [t_angle] = p_angle.content.content
      assert Enum.map(t_angle.marks, & &1.attrs["href"]) == ["https://a.com/a>b c"]

      for xss_url <- [
            "java\\&#x09;script:alert(1)",
            "&amp;#x6a;avascript:alert(1)",
            "&#38;#x6a;avascript:alert(1)"
          ] do
        doc_link = Markdown.parse!(schema, "[bad](#{xss_url})")
        assert :ok == Node.check(doc_link)
        assert Node.text_content(doc_link) == "bad"

        for child <- hd(doc_link.content.content).content.content do
          refute Enum.any?(child.marks, &(&1.type.name == "link"))
        end

        doc_img = Markdown.parse!(schema, "![alt](#{xss_url})")
        assert :ok == Node.check(doc_img)
        assert collect_nodes(doc_img, "image") == []
        assert Node.text_content(doc_img) == "alt"
      end
    end

    test "rejects invalid UTF-8 binaries cleanly in Markdown.parse/3 and parse!/3" do
      schema = Basic.schema()
      invalid_bytes = <<0xFF, 0xFE>>
      heading_invalid = <<"# hello ", 0x80>>

      assert Markdown.parse(schema, invalid_bytes) == {:error, "Input must be valid UTF-8"}
      assert Markdown.parse(schema, heading_invalid) == {:error, "Input must be valid UTF-8"}

      assert_raise ArgumentError, "Input must be valid UTF-8", fn ->
        Markdown.parse!(schema, invalid_bytes)
      end
    end
  end

  describe "refc binary leak prevention, iodata composition, and option validation" do
    test "Markdown.parse/3 does not retain large input refc binaries in extracted text nodes" do
      schema = list_schema()
      large_md = String.duplicate("x", 100_000) <> "\n\ntiny"
      assert :binary.referenced_byte_size(large_md) >= 100_000

      assert {:ok, doc} = Markdown.parse(schema, large_md)
      tiny_para = Node.child(doc, 1)
      tiny_text = Node.child(tiny_para, 0).text
      assert tiny_text == "tiny"
      assert :binary.referenced_byte_size(tiny_text) < 1_000
    end

    test "to_iodata/2 composes nested iodata without flattening blockquotes, lists, or clean runs" do
      schema = list_schema()

      md =
        "# Heading\n\n> Quoted *bold* line\n>\n> - Item 1\n> - Item 2\n\nPlain text with *stars* and ~~strike~~"

      doc = Markdown.parse!(schema, md)

      iodata = Markdown.to_iodata(doc, schema: schema)
      assert is_list(iodata)
      assert IO.iodata_to_binary(iodata) == Markdown.to_markdown(doc, schema: schema)
    end

    test "fails fast with ArgumentError on unknown keyword options" do
      schema = list_schema()
      doc = Markdown.parse!(schema, "# Hello")

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Markdown.parse(schema, "# Hello", sanitise_urls: false)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Markdown.to_markdown(doc, schema: schema, tight_list: true)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Markdown.to_iodata(doc, unknown_opt: 1)
      end
    end
  end

  describe "security, serialization, memory, and DoS hardening regressions" do
    test "rejects Unicode whitespace-prefixed XSS URLs in Markdown parse and serialize" do
      schema = Basic.schema()

      unicode_xss_urls = [
        "\u2000javascript:alert(1)",
        "\u3000javascript:alert(1)",
        "\u0085data:text/html;base64,PHNjcmlwdD4=",
        "&#x3000;javascript:alert(1)"
      ]

      for bad <- unicode_xss_urls do
        assert {:ok, parsed} = Markdown.parse(schema, "[click](<#{bad}>)")
        assert :ok == Node.check(parsed)
        assert Node.text_content(parsed) == "click"

        for child <- hd(parsed.content.content).content.content do
          refute Enum.any?(child.marks, &(&1.type.name == "link"))
        end

        bad_link = Schema.mark(schema, "link", %{"href" => bad})

        untrusted_doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "click", [bad_link])])
          ])

        assert Markdown.to_markdown(untrusted_doc) == "click"
      end
    end

    test "1-arity Markdown.to_markdown/1 works on standalone non-top block nodes" do
      for schema <- [list_schema(), Tiptap.schema()] do
        strong_name = if Map.has_key?(schema.marks, "strong"), do: "strong", else: "bold"

        code_block_name =
          if Map.has_key?(schema.nodes, "code_block"), do: "code_block", else: "codeBlock"

        hr_name =
          if Map.has_key?(schema.nodes, "horizontal_rule"),
            do: "horizontal_rule",
            else: "horizontalRule"

        bl_name =
          if Map.has_key?(schema.nodes, "bullet_list"), do: "bullet_list", else: "bulletList"

        li_name = if Map.has_key?(schema.nodes, "list_item"), do: "list_item", else: "listItem"

        strong = Schema.mark(schema, strong_name)

        heading =
          Schema.node(schema, "heading", %{"level" => 2}, [
            Schema.text(schema, "Title", [strong])
          ])

        code_block = Schema.node(schema, code_block_name, nil, [Schema.text(schema, "x = 1")])

        blockquote =
          Schema.node(schema, "blockquote", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "quoted")])
          ])

        hr = Schema.node(schema, hr_name)

        bullet_list =
          Schema.node(schema, bl_name, nil, [
            Schema.node(schema, li_name, nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "one")])
            ])
          ])

        assert Markdown.to_markdown(heading) == "## **Title**"
        assert Markdown.to_markdown(heading) == Markdown.to_markdown(heading, schema: schema)
        assert Markdown.to_markdown(code_block) == "```\nx = 1\n```"

        assert Markdown.to_markdown(code_block) ==
                 Markdown.to_markdown(code_block, schema: schema)

        assert Markdown.to_markdown(blockquote) == "> quoted"

        assert Markdown.to_markdown(blockquote) ==
                 Markdown.to_markdown(blockquote, schema: schema)

        assert Markdown.to_markdown(hr) == "---"
        assert Markdown.to_markdown(hr) == Markdown.to_markdown(hr, schema: schema)
        assert Markdown.to_markdown(bullet_list) == "- one"

        assert Markdown.to_markdown(bullet_list) ==
                 Markdown.to_markdown(bullet_list, schema: schema)
      end
    end

    test "Markdown.parse/3 uses canonical schema node types with no flat_size memory blowup" do
      schema = Tiptap.schema()
      md = Enum.map_join(1..50, "\n", &"- item #{&1}") <> "\n\n>\n\n---"

      assert {:ok, parsed} = Markdown.parse(schema, md)
      assert :ok == Node.check(parsed)

      from_json = Node.from_json(schema, Node.to_json(parsed))
      parsed_size = :erts_debug.flat_size(parsed)
      json_size = :erts_debug.flat_size(from_json)

      assert parsed_size <= trunc(json_size * 1.2)
      assert parsed.type == Map.fetch!(schema.nodes, parsed.type.name)

      Node.descendants(parsed, fn node, _pos, _parent, _idx ->
        assert node.type == Map.fetch!(schema.nodes, node.type.name)
        true
      end)
    end

    test "InlineParser avoids quadratic O(N^2) blowup on unclosed link tails and unmatched emphasis" do
      {t_links, link_nodes} =
        :timer.tc(fn ->
          Markdown.InlineParser.parse(String.duplicate("[a](b", 5_000))
        end)

      assert t_links < 150_000
      assert [{:text, _}] = link_nodes

      {t_links_closed, _} =
        :timer.tc(fn ->
          Markdown.InlineParser.parse(String.duplicate("[a](b", 5_000) <> ")")
        end)

      assert t_links_closed < 150_000

      {t_emph, emph_nodes} =
        :timer.tc(fn ->
          Markdown.InlineParser.parse(String.duplicate("a* ", 10_000))
        end)

      assert t_emph < 150_000
      assert [{:text, _}] = emph_nodes

      # Ensure CommonMark emphasis pairing rules remain intact with openers_bottom
      assert Markdown.InlineParser.parse("*foo **bar** baz*") == [
               {:em, [{:text, "foo "}, {:strong, [{:text, "bar"}]}, {:text, " baz"}]}
             ]

      assert Markdown.InlineParser.parse("a*b**c*d**") == [
               {:text, "a"},
               {:em, [{:text, "b**c"}]},
               {:text, "d**"}
             ]
    end

    test "single-line 100 KB Markdown does not retain refc binary in short inline chunks or attrs" do
      schema = Basic.schema()
      prefix = String.duplicate("x", 100_000)

      large_em = prefix <> " *short*"
      assert :binary.referenced_byte_size(large_em) >= 100_000
      assert {:ok, em_doc} = Markdown.parse(schema, large_em)
      em_para = Node.child(em_doc, 0)
      short_node = Node.child(em_para, 1)
      assert short_node.text == "short"
      assert :binary.referenced_byte_size(short_node.text) < 1_000

      large_link = prefix <> " [tiny](https://example.com/ok) <https://example.org/auto>"
      assert {:ok, link_doc} = Markdown.parse(schema, large_link)
      link_para = Node.child(link_doc, 0)
      link_text_node = Node.child(link_para, 1)
      assert link_text_node.text == "tiny"
      assert :binary.referenced_byte_size(link_text_node.text) < 1_000
      [link_mark] = link_text_node.marks
      assert :binary.referenced_byte_size(link_mark.attrs["href"]) < 1_000

      auto_node = Node.child(link_para, 3)
      assert auto_node.text == "https://example.org/auto"
      assert :binary.referenced_byte_size(auto_node.text) < 1_000
      [auto_mark] = auto_node.marks
      assert :binary.referenced_byte_size(auto_mark.attrs["href"]) < 1_000
    end

    test "C3: InlineParser eliminates O(N^2) text/bracket/link-epoch/backtick and deep emphasis DoS" do
      schema = list_schema()

      # 50k bare '<' and 20k escaped chars (reversed iodata accumulation in prepend_text)
      {t_lt, lt_nodes} =
        :timer.tc(fn -> Markdown.InlineParser.parse(String.duplicate("<", 50_000)) end)

      assert t_lt < 500_000
      assert [{:text, lt_text}] = lt_nodes
      assert byte_size(lt_text) == 50_000

      {t_esc, esc_nodes} =
        :timer.tc(fn -> Markdown.InlineParser.parse(String.duplicate("\\*", 20_000)) end)

      assert t_esc < 500_000
      assert [{:text, esc_text}] = esc_nodes
      assert byte_size(esc_text) == 20_000

      # 20k softbreak lines (Markdown.Parser text buffer accumulation)
      {t_nl, {:ok, nl_doc}} =
        :timer.tc(fn -> Markdown.parse(schema, String.duplicate("a\n", 20_000)) end)

      assert t_nl < 1_000_000
      assert :ok == Node.check(nl_doc)

      # Bracket stack + O(1) link epoch deactivation (10k outer '[' + 5k inner links)
      outer_brackets_with_links =
        String.duplicate("[", 10_000) <> String.duplicate("[x](https://a.com)", 5_000)

      {t_bl, bl_nodes} =
        :timer.tc(fn -> Markdown.InlineParser.parse(outer_brackets_with_links) end)

      assert t_bl < 1_000_000
      link_count = Enum.count(bl_nodes, &match?({:link, "https://a.com", nil, _}, &1))
      assert link_count == 5_000

      # 10k nested '[a' + 10k ']' (O(1) failed bracket merging without quadratic ++ rebuild)
      nested_brackets = String.duplicate("[a", 10_000) <> String.duplicate("]", 10_000)

      {t_nb, nb_nodes} =
        :timer.tc(fn -> Markdown.InlineParser.parse(nested_brackets) end)

      assert t_nb < 500_000
      assert [{:text, nb_text}] = nb_nodes
      assert nb_text == nested_brackets

      # Unclosed double-quote link titles across 5k brackets
      unclosed_titles = String.duplicate("[a](b \"c", 5_000) <> ")"
      {t_ut, ut_nodes} = :timer.tc(fn -> Markdown.InlineParser.parse(unclosed_titles) end)
      assert t_ut < 500_000
      assert [{:text, ^unclosed_titles}] = ut_nodes

      # Unclosed backtick O(N^1.5) cmark DoS payload (200 distinct unclosed backtick run lengths)
      unclosed_ticks = Enum.map_join(1..200, " a ", &String.duplicate("`", &1))
      {t_bt, bt_nodes} = :timer.tc(fn -> Markdown.InlineParser.parse(unclosed_ticks) end)
      assert t_bt < 500_000
      assert [{:text, ^unclosed_ticks}] = bt_nodes

      # Deep emphasis nesting capped at max_inline_nesting (default 100)
      deep_stars = String.duplicate("*", 20_000) <> "x" <> String.duplicate("*", 20_000)
      {t_ds, ds_nodes} = :timer.tc(fn -> Markdown.InlineParser.parse(deep_stars) end)
      assert t_ds < 500_000
      assert inline_ast_depth(ds_nodes) <= 100

      {t_ds_doc, {:ok, ds_doc}} = :timer.tc(fn -> Markdown.parse(schema, deep_stars) end)
      assert t_ds_doc < 500_000
      assert :ok == Node.check(ds_doc)
      assert Node.text_content(ds_doc) =~ "x"

      # Separated nested emphasis (10k '*a ' + 'x' + 10k ' a*') capped and linear
      sep_stars = String.duplicate("*a ", 10_000) <> "x" <> String.duplicate(" a*", 10_000)
      {t_ss, ss_nodes} = :timer.tc(fn -> Markdown.InlineParser.parse(sep_stars) end)
      assert t_ss < 500_000
      assert inline_ast_depth(ss_nodes) <= 100

      # Explicit :max_inline_nesting option honored on InlineParser and Markdown.parse
      stars_40 = String.duplicate("*", 40) <> "x" <> String.duplicate("*", 40)
      capped_5 = Markdown.InlineParser.parse(stars_40, max_inline_nesting: 5)
      assert inline_ast_depth(capped_5) <= 5
      assert {:ok, capped_doc} = Markdown.parse(schema, stars_40, max_inline_nesting: 5)
      assert :ok == Node.check(capped_doc)
      assert Node.text_content(capped_doc) =~ "x"

      # Deeply nested images capped safely
      deep_imgs =
        String.duplicate("![a ", 2_000) <> "x" <> String.duplicate("](https://a.com)", 2_000)

      {t_img, _img_nodes} = :timer.tc(fn -> Markdown.InlineParser.parse(deep_imgs) end)
      assert t_img < 500_000
    end
  end

  describe "GFM pipe tables" do
    defp snake_table_schema do
      nodes =
        Basic.nodes()
        |> SchemaList.add_list_nodes("paragraph block*", "block")
        |> Tables.add_table_nodes(table_group: "block", cell_content: "block+")

      Schema.new(%{"nodes" => nodes, "marks" => Basic.marks()})
    end

    defp camel_table_schema(opts) do
      with_roles? = Keyword.get(opts, :with_table_roles, true)

      cell_attrs = %{
        "colspan" => %{"default" => 1, "validate" => "number"},
        "rowspan" => %{"default" => 1, "validate" => "number"},
        "colwidth" => %{"default" => nil}
      }

      maybe_role = fn spec, role ->
        if with_roles?, do: Map.put(spec, "tableRole", role), else: spec
      end

      table_nodes = [
        {"table",
         maybe_role.(
           %{"content" => "tableRow+", "group" => "block", "isolating" => true},
           "table"
         )},
        {"tableRow", maybe_role.(%{"content" => "(tableCell | tableHeader)*"}, "row")},
        {"tableCell",
         maybe_role.(
           %{"content" => "block+", "attrs" => cell_attrs, "isolating" => true},
           "cell"
         )},
        {"tableHeader",
         maybe_role.(
           %{"content" => "block+", "attrs" => cell_attrs, "isolating" => true},
           "header_cell"
         )}
      ]

      marks = Tiptap.marks() ++ [{"link", Basic.marks() |> Map.new() |> Map.fetch!("link")}]
      Schema.new(%{"nodes" => Tiptap.nodes() ++ table_nodes, "marks" => marks})
    end

    test "round-trips pipe tables with snake_case Tables schema and inline marks" do
      schema = snake_table_schema()

      md = """
      | Feature | Status | Link | Pipe |
      | :--- | :---: | ---: | --- |
      | **Bold** | `code` | [Hex](https://hex.pm) | a \\| b |
      | *Italic* | `x \\| y` | plain | end |
      """

      assert {:ok, doc} = Markdown.parse(schema, md)
      assert :ok == Node.check(doc)

      [table] = collect_nodes(doc, "table")
      rows = collect_nodes(table, "table_row")
      assert length(rows) == 3

      headers = collect_nodes(hd(rows), "table_header")
      assert Enum.map(headers, &Node.text_content/1) == ["Feature", "Status", "Link", "Pipe"]

      [row1, row2] = tl(rows)
      r1_cells = collect_nodes(row1, "table_cell")
      assert Enum.map(r1_cells, &Node.text_content/1) == ["Bold", "code", "Hex", "a | b"]

      # Verify inline marks inside cells
      [bold_p] = hd(r1_cells).content.content
      assert Enum.map(hd(bold_p.content.content).marks, & &1.type.name) == ["strong"]

      [code_p] = Enum.at(r1_cells, 1).content.content
      assert Enum.map(hd(code_p.content.content).marks, & &1.type.name) == ["code"]

      [link_p] = Enum.at(r1_cells, 2).content.content
      [link_mark] = hd(link_p.content.content).marks
      assert link_mark.type.name == "link"
      assert link_mark.attrs["href"] == "https://hex.pm"

      r2_cells = collect_nodes(row2, "table_cell")
      assert Enum.map(r2_cells, &Node.text_content/1) == ["Italic", "x | y", "plain", "end"]

      serialized = Markdown.to_markdown(doc)
      assert serialized =~ "| Feature | Status | Link | Pipe |"
      assert serialized =~ "| --- | --- | --- | --- |"
      assert serialized =~ "| **Bold** | `code` | [Hex](https://hex.pm) | a \\| b |"
      assert serialized =~ "| *Italic* | `x \\| y` | plain | end |"

      reparsed = Markdown.parse!(schema, serialized)
      assert :ok == Node.check(reparsed)
      assert Node.eq(doc, reparsed)
    end

    test "round-trips pipe tables with camelCase schema (with and without tableRole metadata)" do
      for with_roles? <- [true, false] do
        schema = camel_table_schema(with_table_roles: with_roles?)

        md = """
        | Col A | Col B |
        | :--- | ---: |
        | **1** | `2` |
        """

        doc = Markdown.parse!(schema, md)
        assert :ok == Node.check(doc)

        assert length(collect_nodes(doc, "table")) == 1
        assert length(collect_nodes(doc, "tableRow")) == 2
        assert length(collect_nodes(doc, "tableHeader")) == 2
        assert length(collect_nodes(doc, "tableCell")) == 2

        serialized = Markdown.to_markdown(doc)
        assert serialized == "| Col A | Col B |\n| --- | --- |\n| **1** | `2` |"

        reparsed = Markdown.parse!(schema, serialized)
        assert Node.eq(doc, reparsed)
      end
    end

    test "supports custom node names identified solely by tableRole metadata" do
      custom_table_schema =
        Schema.new(%{
          "nodes" =>
            Basic.nodes() ++
              [
                {"grid", %{"content" => "grid_row+", "group" => "block", "tableRole" => "table"}},
                {"grid_row", %{"content" => "(grid_cell | grid_head)*", "tableRole" => "row"}},
                {"grid_cell", %{"content" => "block+", "tableRole" => "cell"}},
                {"grid_head", %{"content" => "block+", "tableRole" => "header_cell"}}
              ],
          "marks" => Basic.marks()
        })

      doc = Markdown.parse!(custom_table_schema, "| H1 | H2 |\n| --- | --- |\n| A | B |")
      assert :ok == Node.check(doc)
      assert length(collect_nodes(doc, "grid")) == 1
      assert length(collect_nodes(doc, "grid_head")) == 2
      assert length(collect_nodes(doc, "grid_cell")) == 2

      md = Markdown.to_markdown(doc)
      assert md == "| H1 | H2 |\n| --- | --- |\n| A | B |"
      assert Node.eq(doc, Markdown.parse!(custom_table_schema, md))
    end

    test "handles tables without outer pipes, uneven rows, escaped pipes, header-only, and block termination" do
      schema = snake_table_schema()

      md = """
      Col A | Col B | Col C
      :--- | :---: | ---:
      only one
      1 | 2 | 3 | extra4 | extra5
      a \\| b | c \\\\| d
      # Next Heading
      """

      doc = Markdown.parse!(schema, md)
      assert :ok == Node.check(doc)

      [table] = collect_nodes(doc, "table")
      [h_row, r1, r2, r3] = collect_nodes(table, "table_row")

      assert Enum.map(collect_nodes(h_row, "table_header"), &Node.text_content/1) == [
               "Col A",
               "Col B",
               "Col C"
             ]

      # Padded with empty cells
      assert Enum.map(collect_nodes(r1, "table_cell"), &Node.text_content/1) == [
               "only one",
               "",
               ""
             ]

      # Truncated excess cells
      assert Enum.map(collect_nodes(r2, "table_cell"), &Node.text_content/1) == ["1", "2", "3"]

      # Escaped pipe inside cell and escaped backslash before unescaped delimiter
      assert Enum.map(collect_nodes(r3, "table_cell"), &Node.text_content/1) == [
               "a | b",
               "c \\",
               "d"
             ]

      # Heading terminated the table cleanly
      [heading] = collect_nodes(doc, "heading")
      assert Node.text_content(heading) == "Next Heading"

      # Header-only table
      header_only = Markdown.parse!(schema, "| Solo A | Solo B |\n| --- | --- |")
      assert :ok == Node.check(header_only)
      assert length(collect_nodes(header_only, "table_row")) == 1
      assert Markdown.to_markdown(header_only) == "| Solo A | Solo B |\n| --- | --- |"

      # Setext heading must NOT be misparsed as a table
      setext = Markdown.parse!(schema, "My Title\n---")
      assert collect_nodes(setext, "table") == []
      assert [%{attrs: %{"level" => 2}}] = collect_nodes(setext, "heading")
    end

    test "serializes headerless tables, empty tables, and multi-line cells gracefully" do
      schema = snake_table_schema()

      # Headerless table built via Tables.create_table/3
      headerless = Tables.create_table(schema, 2, 2)
      headerless_doc = Schema.node(schema, "doc", nil, [headerless])
      md = Markdown.to_markdown(headerless_doc)
      assert md == "|  |  |\n| --- | --- |\n|  |  |"
      assert :ok == Node.check(Markdown.parse!(schema, md))

      # Multi-line cell (two paragraphs + hard_break) flattened without raw newlines inside row
      multi_cell =
        Schema.node(schema, "table_cell", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "Line 1"),
            Schema.node(schema, "hard_break"),
            Schema.text(schema, "Line 2")
          ]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Line 3")])
        ])

      tbl =
        Schema.node(schema, "table", nil, [
          Schema.node(schema, "table_row", nil, [
            Schema.node(schema, "table_header", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Notes")])
            ])
          ]),
          Schema.node(schema, "table_row", nil, [multi_cell])
        ])

      multi_doc = Schema.node(schema, "doc", nil, [tbl])
      multi_md = Markdown.to_markdown(multi_doc)
      lines = String.split(multi_md, "\n")
      assert length(lines) == 3
      assert Enum.at(lines, 2) == "| Line 1 Line 2 Line 3 |"
      assert :ok == Node.check(Markdown.parse!(schema, multi_md))

      # Table with empty row (0 cells)
      empty_row_tbl =
        Schema.node(schema, "table", nil, [Schema.node(schema, "table_row", nil, [])])

      assert Markdown.to_markdown(empty_row_tbl) == ""
    end

    test "falls back cleanly on schemas without tables and honors gfm_tables: false" do
      md = """
      | Col A | Col B |
      | --- | --- |
      | 1 | 2 |
      """

      # Default :auto on schema without tables
      for no_table_schema <- [Basic.schema(), Tiptap.schema()] do
        doc_auto = Markdown.parse!(no_table_schema, md)
        assert :ok == Node.check(doc_auto)
        assert collect_nodes(doc_auto, "table") == []
        assert Node.text_content(doc_auto) =~ "Col A"
        assert Node.text_content(doc_auto) =~ "1"

        # Explicit gfm_tables: true still falls back cleanly without crashing
        doc_true = Markdown.parse!(no_table_schema, md, gfm_tables: true)
        assert :ok == Node.check(doc_true)
        assert collect_nodes(doc_true, "table") == []
        assert Node.text_content(doc_true) =~ "Col A"
      end

      # Explicit gfm_tables: false on a table-capable schema keeps paragraph
      table_schema = snake_table_schema()
      doc_disabled = Markdown.parse!(table_schema, md, gfm_tables: false)
      assert :ok == Node.check(doc_disabled)
      assert collect_nodes(doc_disabled, "table") == []
      assert length(collect_nodes(doc_disabled, "paragraph")) == 1
      assert Node.text_content(doc_disabled) =~ "| Col A | Col B |"
    end
  end

  describe "GFM task lists" do
    defp camel_task_schema do
      task_nodes = [
        {"taskList", %{"content" => "taskItem+", "group" => "block list"}},
        {"taskItem",
         %{
           "content" => "paragraph block*",
           "attrs" => %{"checked" => %{"default" => false, "validate" => "boolean"}},
           "defining" => true
         }}
      ]

      Schema.new(%{"nodes" => Tiptap.nodes() ++ task_nodes, "marks" => Tiptap.marks()})
    end

    defp snake_task_schema do
      task_nodes = [
        {"task_list", %{"content" => "task_item+", "group" => "block"}},
        {"task_item",
         %{
           "content" => "paragraph block*",
           "attrs" => %{"checked" => %{"default" => false, "validate" => "boolean"}},
           "defining" => true
         }}
      ]

      nodes =
        Basic.nodes()
        |> SchemaList.add_list_nodes("paragraph block*", "block")
        |> Kernel.++(task_nodes)

      Schema.new(%{"nodes" => nodes, "marks" => Basic.marks()})
    end

    test "parses and round-trips - [ ], - [x], - [X] in camelCase and snake_case schemas" do
      for {schema, list_name, item_name} <- [
            {camel_task_schema(), "taskList", "taskItem"},
            {snake_task_schema(), "task_list", "task_item"}
          ] do
        md = """
        - [ ] Todo **one**
        - [x] Done `two`
        - [X] Uppercase done
        """

        doc = Markdown.parse!(schema, md)
        assert :ok == Node.check(doc)

        [task_list] = collect_nodes(doc, list_name)
        items = collect_nodes(task_list, item_name)
        assert length(items) == 3

        assert Enum.map(items, & &1.attrs["checked"]) == [false, true, true]
        assert Enum.map(items, &Node.text_content/1) == ["Todo one", "Done two", "Uppercase done"]

        serialized = Markdown.to_markdown(doc)
        assert serialized == "- [ ] Todo **one**\n- [x] Done `two`\n- [x] Uppercase done"

        reparsed = Markdown.parse!(schema, serialized)
        assert :ok == Node.check(reparsed)
        assert Node.eq(doc, reparsed)
      end
    end

    test "round-trips nested task lists and mixed task/bullet items cleanly" do
      schema = camel_task_schema()

      nested_md = """
      - [ ] Parent task
        - [x] Subtask A
        - [ ] Subtask B
          - [x] Deep subtask
      - [x] Sibling task
      """

      doc = Markdown.parse!(schema, nested_md)
      assert :ok == Node.check(doc)
      assert collect_nodes(doc, "codeBlock") == []
      assert length(collect_nodes(doc, "taskList")) == 3
      assert length(collect_nodes(doc, "taskItem")) == 5

      serialized = Markdown.to_markdown(doc)
      assert serialized == String.trim_trailing(nested_md)

      reparsed = Markdown.parse!(schema, serialized)
      assert :ok == Node.check(reparsed)
      assert Node.eq(doc, reparsed)

      # Mixed bullet and task list items split cleanly into valid taskList + bulletList
      mixed_md = """
      - [ ] Task one
      - Regular bullet
      - [x] Task two
      """

      mixed_doc = Markdown.parse!(schema, mixed_md)
      assert :ok == Node.check(mixed_doc)
      assert length(collect_nodes(mixed_doc, "taskList")) == 2
      assert length(collect_nodes(mixed_doc, "bulletList")) == 1
    end

    test "falls back cleanly on schemas without task lists and honors task_lists: false" do
      md = """
      - [ ] Buy milk
      - [x] Ship release
      - [X] Celebrate
      """

      for schema <- [list_schema(), Tiptap.schema()] do
        for opts <- [[], [task_lists: true]] do
          doc = Markdown.parse!(schema, md, opts)
          assert :ok == Node.check(doc)

          items =
            if Map.has_key?(schema.nodes, "list_item"),
              do: collect_nodes(doc, "list_item"),
              else: collect_nodes(doc, "listItem")

          assert Enum.map(items, &Node.text_content/1) == [
                   "[ ] Buy milk",
                   "[x] Ship release",
                   "[X] Celebrate"
                 ]
        end
      end

      # Explicit task_lists: false on a task-capable schema emits regular bulletList
      task_schema = camel_task_schema()
      disabled = Markdown.parse!(task_schema, md, task_lists: false)
      assert :ok == Node.check(disabled)
      assert collect_nodes(disabled, "taskList") == []
      assert length(collect_nodes(disabled, "bulletList")) == 1

      assert Enum.map(collect_nodes(disabled, "listItem"), &Node.text_content/1) == [
               "[ ] Buy milk",
               "[x] Ship release",
               "[X] Celebrate"
             ]
    end
  end

  describe "GFM bare URL autolinks" do
    defp extract_links(doc) do
      Node.fold_descendants(doc, [], fn node, _pos, _parent, _idx, acc ->
        case Enum.find(node.marks || [], &(&1.type.name == "link")) do
          nil -> acc
          mark -> [{node.text, mark.attrs["href"]} | acc]
        end
      end)
      |> Enum.reverse()
    end

    test "autolinks https, http, and www URLs with GFM trailing punctuation and balanced paren rules" do
      schema = list_schema()

      md =
        "Package: https://hex.pm/packages/prosemirror_ex " <>
          "Visit https://example.com. " <>
          "Wiki: https://en.wikipedia.org/wiki/Elixir_(programming_language) " <>
          "Wrapped (https://en.wikipedia.org/wiki/Elixir_(programming_language)) " <>
          "Site: www.example.com/docs! " <>
          "Trailing https://example.org/q\"?"

      doc = Markdown.parse!(schema, md)
      assert :ok == Node.check(doc)

      links = extract_links(doc)

      assert links == [
               {"https://hex.pm/packages/prosemirror_ex",
                "https://hex.pm/packages/prosemirror_ex"},
               {"https://example.com", "https://example.com"},
               {"https://en.wikipedia.org/wiki/Elixir_(programming_language)",
                "https://en.wikipedia.org/wiki/Elixir_(programming_language)"},
               {"https://en.wikipedia.org/wiki/Elixir_(programming_language)",
                "https://en.wikipedia.org/wiki/Elixir_(programming_language)"},
               {"www.example.com/docs", "http://www.example.com/docs"},
               {"https://example.org/q", "https://example.org/q"}
             ]

      # Verify stripped punctuation remained as plain text
      assert Node.text_content(doc) =~ "Visit https://example.com."
      assert Node.text_content(doc) =~ "Site: www.example.com/docs!"
    end

    test "respects GFM trigger boundaries, skips code spans/links/autolinks, and honors autolinks: false" do
      schema = list_schema()

      # Trigger boundaries: start, whitespace, (, [, {, <, *, _, ~
      boundary_doc =
        Markdown.parse!(
          schema,
          "https://a.com (https://b.com) [https://c.com] {https://d.com} *https://e.com* " <>
            "_https://f.com_ ~https://g.com~ <https://h.com " <>
            "notfoohttps://skip.com barwww.skip.com"
        )

      assert extract_links(boundary_doc) == [
               {"https://a.com", "https://a.com"},
               {"https://b.com", "https://b.com"},
               {"https://c.com", "https://c.com"},
               {"https://d.com", "https://d.com"},
               {"https://e.com", "https://e.com"},
               {"https://f.com", "https://f.com"},
               {"https://g.com", "https://g.com"},
               {"https://h.com", "https://h.com"}
             ]

      # Skipped inside code spans, inline links, and existing angle autolinks
      skip_md =
        "`https://code.example.com` and [https://label.example.com](https://target.example.com) " <>
          "and <https://angle.example.com>"

      skip_doc = Markdown.parse!(schema, skip_md)
      assert :ok == Node.check(skip_doc)

      assert extract_links(skip_doc) == [
               {"https://label.example.com", "https://target.example.com"},
               {"https://angle.example.com", "https://angle.example.com"}
             ]

      # Disabled with autolinks: false (explicit links still work)
      off_doc =
        Markdown.parse!(
          schema,
          "Bare https://example.com and www.example.com and [ok](https://ok.example.com)",
          autolinks: false
        )

      assert extract_links(off_doc) == [{"ok", "https://ok.example.com"}]

      # Sanitizes schemes identically to explicit links
      https_only =
        Markdown.parse!(
          schema,
          "http://insecure.example.com www.insecure.example.com https://secure.example.com",
          allowed_schemes: ["https"]
        )

      assert extract_links(https_only) == [
               {"https://secure.example.com", "https://secure.example.com"}
             ]

      # Invalid GFM domains rejected
      invalid_domains =
        Markdown.parse!(
          schema,
          "http://localhost www.nodot https://a_b.c_d https://a..b.com"
        )

      assert extract_links(invalid_domains) == []
    end

    test "handles 20k http:// prefixes and adversarial inputs in linear O(N) time without refc leaks" do
      schema = list_schema()

      payloads = [
        String.duplicate("http://", 20_000),
        String.duplicate("http:// ", 20_000),
        String.duplicate("http://(", 20_000),
        String.duplicate("_www.a_b.", 10_000),
        "https://example.com" <> String.duplicate(")", 20_000)
      ]

      for payload <- payloads do
        {elapsed_us, nodes} =
          :timer.tc(fn ->
            Markdown.InlineParser.parse(payload, autolinks: true)
          end)

        assert elapsed_us < 500_000,
               "Expected linear O(N) time (< 500ms), took #{elapsed_us}us"

        assert is_list(nodes)
      end

      # Refc binary leak prevention on 100 KB line with short bare URL
      large_line = String.duplicate("x", 100_000) <> " https://hex.pm"
      assert :binary.referenced_byte_size(large_line) >= 100_000
      {:ok, doc} = Markdown.parse(schema, large_line)
      para = Node.child(doc, 0)
      url_node = Node.child(para, 1)
      assert url_node.text == "https://hex.pm"
      assert :binary.referenced_byte_size(url_node.text) < 1_000
      [link_mark] = url_node.marks
      assert :binary.referenced_byte_size(link_mark.attrs["href"]) < 1_000
    end
  end

  defp inline_ast_depth(nodes) when is_list(nodes) do
    nodes |> Enum.map(&inline_node_depth/1) |> Enum.max(fn -> 0 end)
  end

  defp inline_node_depth({:link, _, _, children}), do: 1 + inline_ast_depth(children)

  defp inline_node_depth({mark, children}) when mark in [:em, :strong, :strike],
    do: 1 + inline_ast_depth(children)

  defp inline_node_depth(_), do: 0
end
