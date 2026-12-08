defmodule ProsemirrorEx.MarkdownTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ProsemirrorEx.HTML
  alias ProsemirrorEx.Markdown
  alias ProsemirrorEx.Model.{Fragment, Node, Schema}
  alias ProsemirrorEx.Schema.{Basic, OrderedMap, Tiptap}
  alias ProsemirrorEx.Schema.List, as: SchemaList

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

  defp inline_ast_depth(nodes) when is_list(nodes) do
    nodes |> Enum.map(&inline_node_depth/1) |> Enum.max(fn -> 0 end)
  end

  defp inline_node_depth({:link, _, _, children}), do: 1 + inline_ast_depth(children)

  defp inline_node_depth({mark, children}) when mark in [:em, :strong, :strike],
    do: 1 + inline_ast_depth(children)

  defp inline_node_depth(_), do: 0
end
