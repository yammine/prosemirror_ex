defmodule ProsemirrorEx.HTMLTest do
  use ExUnit.Case, async: true

  alias ProsemirrorEx.HTML
  alias ProsemirrorEx.HTML.Sanitizer
  alias ProsemirrorEx.Model.{Fragment, Node, Schema}
  alias ProsemirrorEx.Schema.{Basic, List, Tiptap}

  defp list_schema do
    Schema.new(%{
      "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
      "marks" => Basic.marks()
    })
  end

  defp custom_mention_schema do
    mention_spec = %{
      "inline" => true,
      "group" => "inline",
      "atom" => true,
      "attrs" => %{
        "id" => %{"default" => "", "validate" => "string"},
        "label" => %{"default" => "", "validate" => "string"}
      },
      "toDOM" => fn node ->
        {"span", %{"class" => "mention", "data-mention-id" => node.attrs["id"]},
         [node.attrs["label"]]}
      end,
      "parseDOM" => [
        %{
          "tag" => "span.mention[data-mention-id]",
          "getAttrs" => fn dom ->
            %{"id" => dom.attrs["data-mention-id"], "label" => extract_el_text(dom)}
          end
        }
      ]
    }

    nodes = Basic.nodes() ++ [{"mention", mention_spec}]
    Schema.new(%{"nodes" => nodes, "marks" => Basic.marks()})
  end

  defp extract_el_text(%{children: children}) do
    Enum.map_join(children, fn
      {:text, t} -> t
      %{children: _} = child -> extract_el_text(child)
    end)
  end

  describe "Sanitizer.escape_html/1 and decode_entities/1" do
    test "escapes all 5 special HTML characters" do
      assert HTML.escape_html(~s{<script>alert("xss" & '1')</script>}) ==
               "&lt;script&gt;alert(&quot;xss&quot; &amp; &#39;1&#39;)&lt;/script&gt;"
    end

    test "preserves UTF-8 emoji and CJK without mangling" do
      assert HTML.escape_html("Hello 🚀 中文 & more") == "Hello 🚀 中文 &amp; more"
    end

    test "decodes named, decimal, and hex entities safely" do
      assert Sanitizer.decode_entities("&lt;a&gt;&amp;&quot;&#39;&colon;&Tab;&NewLine;") ==
               "<a>&\"':\t\n"

      assert Sanitizer.decode_entities("&#106;&#x61;&#X76;&#0000097") == "java"
      assert Sanitizer.decode_entities("&#0;&#xD800;&#xDFFF;&#x110000;&unknown;") == "&unknown;"
    end
  end

  describe "Sanitizer.sanitize_url/1,2" do
    test "allows safe schemes and relative URLs" do
      for safe <- [
            "http://example.com",
            "https://example.com/path?a=1&b=2#sec",
            "mailto:user@example.com",
            "tel:+1-555-0100",
            "/",
            "/docs/guide",
            "/path/to/page",
            "/#sec",
            "/?q=1",
            "./image.png",
            "../parent",
            "#section",
            "?page=2",
            "assets/logo.png"
          ] do
        assert HTML.sanitize_url(safe) == safe
      end
    end

    test "rejects protocol-relative and backslash-prefixed URLs while preserving single-slash paths" do
      schema = Basic.schema()

      for bad <- [
            "//evil.com",
            "//evil.com/x",
            "///evil.com/x",
            "\\\\evil.com",
            "\\evil.com",
            "/\\evil.com",
            "\\/evil.com",
            "  //evil.com/x",
            "/\t/evil.com/x",
            "\u200B//evil.com/x",
            "&sol;&sol;evil.com/x",
            "&#47;&#47;evil.com/x",
            "&#92;&#92;evil.com/x",
            "&#x2f;&#x5c;evil.com/x"
          ] do
        assert HTML.sanitize_url(bad) == nil, "Expected #{inspect(bad)} to be rejected"

        assert HTML.sanitize_url(bad, allowed_schemes: ["mailto"]) == nil,
               "Expected #{inspect(bad)} to be rejected with mailto-only allowlist"

        assert HTML.sanitize_url(bad, allowed_schemes: ["https"]) == nil,
               "Expected #{inspect(bad)} to be rejected with https-only allowlist"

        assert {:ok, parsed} = HTML.parse(schema, ~s|<p><a href="#{bad}">click</a></p>|)
        assert HTML.to_html(parsed) == "<p>click</p>"

        bad_link = Schema.mark(schema, "link", %{"href" => bad})

        untrusted_doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "click", [bad_link])])
          ])

        assert HTML.to_html(untrusted_doc) == "<p><a>click</a></p>"
      end
    end

    test "validates keyword options in Sanitizer.sanitize_url/2 and HTML.sanitize_url/2" do
      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        HTML.sanitize_url("https://example.com", allowed_scheme: ["https"])
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Sanitizer.sanitize_url("https://example.com", unknown_opt: true)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Sanitizer.sanitize_url(nil, bad_opt: true)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Sanitizer.safe_url?("https://example.com", bad_opt: true)
      end

      assert_raise ArgumentError, ~r/Expected keyword options/, fn ->
        Sanitizer.sanitize_url("https://example.com", :bad_opts)
      end
    end

    test "rejects dangerous and obfuscated URL schemes" do
      for bad <- [
            "javascript:alert(1)",
            "JAVASCRIPT:alert(1)",
            "  \t\njavascript:alert(1)",
            "java\tscript:alert(1)",
            "java&#x09;script:alert(1)",
            "java&#10;script:alert(1)",
            "&#x6a;avascript:alert(1)",
            "&#0000106avascript:alert(1)",
            "java&Tab;script:alert(1)",
            "javascript&colon;alert(1)",
            "javascript%3aalert(1)",
            "%4Aavascript:alert(1)",
            "%4A%41%56%41%53%43%52%49%50%74:alert(1)",
            "%4Aavascript%3Aalert(1)",
            "%56bscript:msgbox(1)",
            "%44ata:text/html,<script>alert(1)</script>",
            "%44ata:image/svg+xml,<svg onload=alert(1)>",
            "java%09script:alert(1)",
            "java%00script:alert(1)",
            "java%20script:alert(1)",
            "%20javascript:alert(1)",
            "%254Aavascript:alert(1)",
            "&#x25;4Aavascript:alert(1)",
            "java%26%23x09%3bscript:alert(1)",
            "vbscript:msgbox(1)",
            "data:text/html,<script>alert(1)</script>",
            "data:image/svg+xml,<svg onload=alert(1)>",
            "file:///etc/passwd",
            "blob:https://example.com/123",
            "",
            "   ",
            nil,
            123
          ] do
        assert HTML.sanitize_url(bad) == nil, "Expected #{inspect(bad)} to be rejected"
      end
    end

    test "supports allow_data_images for raster images only and custom allowed_schemes" do
      png_data = "data:image/png;base64,iVBORw0KGgo="
      svg_data = "data:image/svg+xml;base64,PHN2Zz4="
      html_data = "data:text/html;base64,PHNjcmlwdD4="

      assert HTML.sanitize_url(png_data) == nil
      assert HTML.sanitize_url(png_data, allow_data_images: true) == png_data
      assert HTML.sanitize_url(svg_data, allow_data_images: true) == nil
      assert HTML.sanitize_url(html_data, allow_data_images: true) == nil

      assert HTML.sanitize_url("%44ata:image/svg+xml,<svg onload=alert(1)>",
               allow_data_images: true
             ) == nil

      assert HTML.sanitize_url("%44ata:text/html,<script>alert(1)</script>",
               allow_data_images: true
             ) == nil

      assert HTML.sanitize_url("ipfs://QmHash", allowed_schemes: ["https", "ipfs"]) ==
               "ipfs://QmHash"

      assert HTML.sanitize_url("http://example.com", allowed_schemes: ["https"]) == nil
    end

    test "strips uppercase percent-encoded dangerous schemes on parse and serialize" do
      schema = Basic.schema()

      for bad <- [
            "%4Aavascript:alert(1)",
            "%4A%41%56%41%53%43%52%49%50%74:alert(1)",
            "%56bscript:msgbox(1)",
            "%44ata:text/html,<script>alert(1)</script>",
            "java%09script:alert(1)"
          ] do
        assert {:ok, parsed_link} = HTML.parse(schema, ~s|<p><a href="#{bad}">click</a></p>|)
        assert :ok == Node.check(parsed_link)
        assert HTML.to_html(parsed_link) == "<p>click</p>"

        bad_link = Schema.mark(schema, "link", %{"href" => bad})

        untrusted_doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "click", [bad_link])])
          ])

        assert HTML.to_html(untrusted_doc) == "<p><a>click</a></p>"
      end
    end
  end

  describe "HTML serialization (to_html, to_iodata, to_heex)" do
    test "serializes Basic + List nodes and coalesces compatible marks" do
      schema = list_schema()
      em = Schema.mark(schema, "em")
      strong = Schema.mark(schema, "strong")
      code = Schema.mark(schema, "code")

      link =
        Schema.mark(schema, "link", %{"href" => "https://elixir-lang.org", "title" => "Lang"})

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 3}, [Schema.text(schema, "Title")]),
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "A", [link, em]),
            Schema.text(schema, "B", [link, strong]),
            Schema.text(schema, "C", [code])
          ]),
          Schema.node(schema, "ordered_list", nil, [
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "First")])
            ])
          ]),
          Schema.node(schema, "ordered_list", %{"order" => 4}, [
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Fourth")])
            ])
          ]),
          Schema.node(schema, "horizontal_rule")
        ])

      html = HTML.to_html(doc)

      assert html ==
               ~s{<h3>Title</h3><p><a href="https://elixir-lang.org" title="Lang"><em>A</em><strong>B</strong></a>} <>
                 ~s{<code>C</code></p><ol><li><p>First</p></li></ol><ol start="4"><li><p>Fourth</p></li></ol><hr>}

      assert IO.iodata_to_binary(HTML.to_iodata(doc)) == html
      assert {:safe, heex_io} = HTML.to_heex(doc)
      assert IO.iodata_to_binary(heex_io) == html
    end

    test "serializes non-spanning marks separately and supports xml_void_tags" do
      schema =
        Schema.new(%{
          "nodes" => [
            {"doc", %{"content" => "block+"}},
            {"paragraph", %{"content" => "inline*", "group" => "block"}},
            {"text", %{"group" => "inline"}},
            {"hard_break", %{"inline" => true, "group" => "inline"}}
          ],
          "marks" => [
            {"chip", %{"spanning" => false, "toDOM" => ["span", %{"class" => "chip"}, 0]}},
            {"em", %{"toDOM" => fn _mark, _inline -> ["em", 0] end}}
          ]
        })

      chip = Schema.mark(schema, "chip")
      em = Schema.mark(schema, "em")

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "a", [chip]),
            Schema.text(schema, "b", [chip, em]),
            Schema.node(schema, "hard_break")
          ])
        ])

      assert HTML.to_html(doc) ==
               "<p><span class=\"chip\">a</span><span class=\"chip\"><em>b</em></span><br></p>"

      assert HTML.to_html(doc, xml_void_tags: true) ==
               "<p><span class=\"chip\">a</span><span class=\"chip\"><em>b</em></span><br/></p>"
    end

    test "supports tuple DOMOutputSpec, 1-arity mark toDOM, and opts overrides" do
      schema = custom_mention_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "Hi "),
            Schema.node(schema, "mention", %{"id" => "u1", "label" => "@alice"}),
            Schema.text(schema, "!", [Schema.mark(schema, "em")])
          ])
        ])

      assert HTML.to_html(doc) ==
               "<p>Hi <span class=\"mention\" data-mention-id=\"u1\">@alice</span><em>!</em></p>"

      overridden =
        HTML.to_html(doc,
          nodes: %{"paragraph" => fn _ -> {"div", %{"class" => "p"}, 0} end},
          marks: %{"em" => fn _mark -> ["i", 0] end}
        )

      assert overridden ==
               "<div class=\"p\">Hi <span class=\"mention\" data-mention-id=\"u1\">@alice</span><i>!</i></div>"

      omitted_mark = HTML.to_html(doc, marks: %{"em" => nil})

      assert omitted_mark ==
               "<p>Hi <span class=\"mention\" data-mention-id=\"u1\">@alice</span>!</p>"

      assert {:ok, parsed} = HTML.parse(schema, HTML.to_html(doc))
      assert Node.eq(doc, parsed)
    end

    test "blocks suspicious array injection, dangerous tags, and unsafe attrs on serialize" do
      schema =
        Schema.new(%{
          "nodes" => [
            {"doc", %{"content" => "block+"}},
            {"paragraph", %{"content" => "inline*", "group" => "block"}},
            {"text", %{"group" => "inline"}},
            {"bad_tag", %{"group" => "block", "toDOM" => ["script", 0]}},
            {"bad_attr",
             %{
               "content" => "inline*",
               "group" => "block",
               "toDOM" => [
                 "div",
                 %{
                   "onclick" => "alert(1)",
                   "srcdoc" => "<svg>",
                   "style" => "x:y",
                   "data-ok" => "1"
                 },
                 0
               ]
             }},
            {"echo",
             %{
               "group" => "block",
               "attrs" => %{"raw" => %{"default" => ["img", %{"src" => "x"}]}},
               "toDOM" => fn node -> node.attrs["raw"] end
             }}
          ],
          "marks" => []
        })

      bad_tag_doc = Schema.node(schema, "doc", nil, [Schema.node(schema, "bad_tag")])
      assert_raise ArgumentError, ~r/Disallowed HTML tag/, fn -> HTML.to_html(bad_tag_doc) end

      echo_doc = Schema.node(schema, "doc", nil, [Schema.node(schema, "echo")])
      assert_raise ArgumentError, ~r/matches a node attribute/, fn -> HTML.to_html(echo_doc) end

      bad_attr_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "bad_attr", nil, [Schema.text(schema, "safe")])
        ])

      assert HTML.to_html(bad_attr_doc) == "<div data-ok=\"1\">safe</div>"
    end

    test "sanitizes untrusted link href and image src during serialization" do
      schema = Basic.schema()
      bad_link = Schema.mark(schema, "link", %{"href" => "java\tscript:alert(1)"})

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "click", [bad_link]),
            Schema.node(schema, "image", %{
              "src" => "data:text/html,<script>alert(1)</script>",
              "alt" => "\" onerror=\"alert(1)"
            })
          ])
        ])

      html = HTML.to_html(doc)
      refute String.contains?(String.downcase(html), "javascript:")
      refute String.contains?(String.downcase(html), "data:text/html")
      assert html == "<p><a>click</a><img alt=\"&quot; onerror=&quot;alert(1)\"></p>"
    end

    test "serializes Fragment directly and rejects invalid containers" do
      schema = Basic.schema()
      p = Schema.node(schema, "paragraph", nil, [Schema.text(schema, "frag")])
      assert HTML.to_html(Fragment.from([p])) == "<p>frag</p>"
      assert_raise ArgumentError, fn -> HTML.to_html("not a node") end
      assert_raise ArgumentError, fn -> HTML.to_iodata(p, :bad_opts) end
    end
  end

  describe "HTML parsing (parse, parse!, from_html, from_html!)" do
    test "parses Tiptap StarterKit including codeBlock language, orderedList start, strike, and style marks" do
      schema = Tiptap.schema()

      html =
        ~s{<h2>Title</h2>} <>
          ~s{<p><b style="font-weight:bold">B</b> <span style="font-style:italic">I</span> } <>
          ~s{<del>S</del> <span style="text-decoration:line-through">S2</span> } <>
          ~s{<b style="font-weight:normal">not bold</b> } <>
          ~s{<em><span style="font-style:normal">cleared</span></em></p>} <>
          ~s{<ol start="7"><li><p>Item</p></li></ol>} <>
          ~s{<pre><code class="language-elixir">IO.puts(1)\n  IO.puts(2)</code></pre>}

      assert {:ok, doc} = HTML.from_html(schema, html)
      assert :ok == Node.check(doc)

      code_block = Node.child(doc, 3)
      assert code_block.type.name == "codeBlock"
      assert code_block.attrs["language"] == "elixir"
      assert Node.text_content(code_block) == "IO.puts(1)\n  IO.puts(2)"

      ol = Node.child(doc, 2)
      assert ol.type.name == "orderedList"
      assert ol.attrs["start"] == 7

      roundtrip = HTML.to_html(doc)

      assert roundtrip =~
               "<pre><code class=\"language-elixir\">IO.puts(1)\n  IO.puts(2)</code></pre>"

      assert roundtrip =~ "<ol start=\"7\">"
      assert Node.eq(doc, HTML.from_html!(schema, roundtrip))
    end

    test "coerces malformed ordered_list start and heading levels safely" do
      schema = list_schema()

      html =
        "<ol start=\"abc\"><li>one</li></ol>" <>
          "<ol start=\"-5\"><li>two</li></ol>" <>
          "<ol start=\"0\"><li>zero</li></ol>"

      doc = HTML.parse!(schema, html)
      assert :ok == Node.check(doc)
      assert Node.child(doc, 0).attrs["order"] == 1
      assert Node.child(doc, 1).attrs["order"] == 1
      assert Node.child(doc, 2).attrs["order"] == 0
    end

    test "handles HTML5 quirks: comments, doctype, nested lists, implicit p/li closing, literal <" do
      schema = list_schema()

      html =
        "<!DOCTYPE html><!-- comment --><p>a < 5 &amp; b > 2<p>second" <>
          "<ul><li>top<ul><li>nested</li></ul><li>sibling</li></ul>" <>
          "<p><a href=\"https://example.com\" title=\"a>b\">link</a></p>"

      assert {:ok, doc} = HTML.parse(schema, html)
      assert :ok == Node.check(doc)
      assert Node.child_count(doc) == 4
      assert Node.text_content(Node.child(doc, 0)) == "a < 5 & b > 2"
      assert Node.text_content(Node.child(doc, 1)) == "second"

      ul = Node.child(doc, 2)
      assert ul.type.name == "bullet_list"
      assert Node.child_count(ul) == 2
      first_li = Node.child(ul, 0)
      assert Node.child(first_li, 1).type.name == "bullet_list"
    end

    test "handles script/style with < inside and nested dangerous subtrees" do
      schema = Basic.schema()

      html =
        ~s[<script>if (a < b && c > d) { alert('</fake>'); }</script>] <>
          ~s[<style>.x > .y { content: "<p>bad</p>"; }</style>] <>
          ~s[<textarea><p>hidden</p></textarea>] <>
          ~s[<noscript><img src="https://evil.test/x.png"></noscript>] <>
          ~s[<form action="https://evil.test"><input value="x"><button>Submit</button></form>] <>
          ~s[<p>clean</p>]

      assert {:ok, doc} = HTML.parse(schema, html)
      assert :ok == Node.check(doc)
      assert Node.text_content(doc) == "clean"
      assert HTML.to_html(doc) == "<p>clean</p>"
    end

    test "supports parseDOM context, priority, consuming, ignore, skip, and preserveWhitespace" do
      schema = Basic.schema()

      rules = [
        %{"tag" => "div.ignored", "ignore" => true, "priority" => 80},
        %{"tag" => "div.unwrap", "skip" => true, "priority" => 80},
        %{
          "tag" => "p",
          "context" => "blockquote/",
          "node" => "heading",
          "attrs" => %{"level" => 4},
          "priority" => 90
        }
      ]

      html =
        "<div class=\"ignored\"><p>secret</p></div>" <>
          "<div class=\"unwrap\"><p>kept</p></div>" <>
          "<blockquote><p>inside quote</p></blockquote>"

      doc = HTML.parse!(schema, html, rules: rules)
      assert :ok == Node.check(doc)
      refute Node.text_content(doc) =~ "secret"
      assert Node.child(doc, 0).type.name == "paragraph"
      assert Node.text_content(Node.child(doc, 0)) == "kept"

      bq = Node.child(doc, 1)
      assert bq.type.name == "blockquote"
      assert Node.first_child(bq).type.name == "heading"
      assert Node.first_child(bq).attrs["level"] == 4
    end

    test "supports preserve_whitespace: true with linebreak_replacement and :full" do
      schema = Basic.schema()

      doc_br = HTML.parse!(schema, "<p>line1\nline2</p>", preserve_whitespace: true)
      assert :ok == Node.check(doc_br)
      p_br = Node.child(doc_br, 0)
      assert Enum.map(p_br.content.content, & &1.type.name) == ["text", "hard_break", "text"]

      doc_full = HTML.parse!(schema, "<p>a\n  b</p>", preserve_whitespace: :full)
      assert :ok == Node.check(doc_full)
      assert Node.text_content(doc_full) == "a\n  b"
    end

    test "returns error tuples or raises on invalid arguments" do
      schema = Basic.schema()
      bad_html = Process.get(:unused_bad_html, 123)
      bad_schema = Process.get(:unused_bad_schema, :not_a_schema)

      assert {:error, _} = HTML.parse(bad_schema, "<p>x</p>")
      assert {:error, _} = HTML.parse(schema, bad_html)
      assert {:error, _} = HTML.parse(schema, "<p>x</p>", :bad_opts)

      assert_raise ArgumentError, fn -> HTML.parse!(schema, bad_html) end
      assert_raise ArgumentError, fn -> HTML.from_html!(bad_schema, "<p>x</p>") end
    end

    test "isolates dangerous subtrees against implicit and mismatched tag closures" do
      schema = list_schema()

      cases = [
        {"<p>hello<svg><p>leaked</p></svg></p>", "<p>hello</p>"},
        {"<p>hello<iframe><p>leaked</p></iframe></p>", "<p>hello</p>"},
        {"<p>hello<template><p>leaked</p></template></p>", "<p>hello</p>"},
        {"<p>hello<math><p>leaked</p></math></p>", "<p>hello</p>"},
        {"<p>hello<object><p>leaked</p></object></p>", "<p>hello</p>"},
        {"<p>hello<form><p>leaked</p></form></p>", "<p>hello</p>"},
        {"<p><b><svg></b>leaked</svg></p>", "<p></p>"},
        {"<p>before<svg><p><a href=\"https://evil.com\">phish</a></p></svg>after</p>",
         "<p>beforeafter</p>"},
        {"<ul><li>before<svg><li><a href=\"https://evil.com\">phish</a></li></svg>after</li></ul>",
         "<ul><li><p>beforeafter</p></li></ul>"},
        {"<p>before<svg></p><a href=\"https://evil.com\">phish</a></svg></p>", "<p>before</p>"},
        {"<ul><li>before<svg></li><li><a href=\"https://evil.com\">phish</a></li></svg></ul>",
         "<ul><li><p>before</p></li></ul>"},
        {"<p>before<svg><svg>inner</svg>still_inside</svg>after</p>", "<p>beforeafter</p>"},
        {"<p>before<svg><div><math>inner</svg>after</p>", "<p>beforeafter</p>"},
        {"<p>before<svg><p>leaked</p>", "<p>before</p>"}
      ]

      for {input, expected} <- cases do
        assert {:ok, doc} = HTML.parse(schema, input)
        assert :ok == Node.check(doc)
        assert HTML.to_html(doc) == expected
      end
    end

    test "does not leak preserveWhitespace across close_to_depth when closing <pre>" do
      schema = Basic.schema()

      assert {:ok, doc1} = HTML.parse(schema, "<pre>code<blockquote><p>a\n  b</p></blockquote>")
      assert :ok == Node.check(doc1)

      assert HTML.to_html(doc1) ==
               "<pre><code>code</code></pre><blockquote><p>a b</p></blockquote>"

      assert {:ok, doc2} = HTML.parse(schema, "<pre>line1<br>\n  line2</pre>")
      assert :ok == Node.check(doc2)
      assert HTML.to_html(doc2) == "<pre><code>line1</code></pre><p><br>line2</p>"

      assert {:ok, doc3} =
               HTML.parse(
                 schema,
                 "<pre><img src=\"https://ok.com/a.png\">\n  hello\n  world</pre>"
               )

      assert :ok == Node.check(doc3)

      assert HTML.to_html(doc3) ==
               "<pre><code></code></pre><p><img src=\"https://ok.com/a.png\"> hello world</p>"

      assert {:ok, doc4} = HTML.parse(schema, "<pre>code<hr>\n  after\n  hr</pre>")
      assert :ok == Node.check(doc4)
      assert HTML.to_html(doc4) == "<pre><code>code</code></pre><hr><p>after hr</p>"
    end

    test "honors boolean false for consuming and preserveWhitespace parseDOM rules" do
      base_nodes = Basic.nodes()
      base_marks = Basic.marks()

      cons_marks =
        Enum.map(base_marks, fn
          {"em", spec} ->
            {"em",
             Map.put(spec, "parseDOM", [
               %{"tag" => "span.both", "consuming" => false, "priority" => 60}
             ])}

          {"strong", spec} ->
            {"strong",
             Map.put(spec, "parseDOM", [
               %{"tag" => "span.both", "priority" => 50}
             ])}

          {"code", spec} ->
            {"code",
             Map.put(spec, "parseDOM", [
               %{"tag" => "span.both", "priority" => 40}
             ])}

          other ->
            other
        end)

      cons_schema = Schema.new(%{"nodes" => base_nodes, "marks" => cons_marks})

      assert {:ok, cons_doc} = HTML.parse(cons_schema, "<p><span class=\"both\">hi</span></p>")
      assert :ok == Node.check(cons_doc)
      assert HTML.to_html(cons_doc) == "<p><em><strong>hi</strong></em></p>"

      pws_nodes =
        Enum.map(base_nodes, fn
          {"paragraph", spec} ->
            {"paragraph",
             Map.put(spec, "parseDOM", [
               %{"tag" => "p", "preserveWhitespace" => false}
             ])}

          other ->
            other
        end)

      pws_schema = Schema.new(%{"nodes" => pws_nodes, "marks" => base_marks})

      assert {:ok, pws_doc} =
               HTML.parse(pws_schema, "<p>a   \n   b</p>", preserve_whitespace: true)

      assert :ok == Node.check(pws_doc)
      assert HTML.to_html(pws_doc) == "<p>a b</p>"

      assert {:ok, inline_style_override_doc} =
               HTML.parse(pws_schema, "<p style=\"white-space: pre\">a   \n   b</p>")

      assert :ok == Node.check(inline_style_override_doc)
      assert HTML.to_html(inline_style_override_doc) == "<p>a b</p>"
    end

    test "does not leak preserveWhitespace in with_temp_preserve_ws across wrappers, frame replacements, or nesting" do
      basic = Basic.schema()
      bl = list_schema()

      cases = [
        {"<div style=\"white-space: pre\">a</div><p>c   \n  d</p>", "<p>a</p><p>c d</p>"},
        {"<span style=\"white-space: pre\">a</span><p>c   \n  d</p>", "<p>a</p><p>c d</p>"},
        {"<b style=\"white-space: pre\">a</b><p>c   \n  d</p>",
         "<p><strong>a</strong></p><p>c d</p>"},
        {"<blockquote><span style=\"white-space: pre\">a</span><p>c   \n  d</p></blockquote>",
         "<blockquote><p>a</p><p>c d</p></blockquote>"},
        {"<pre><span style=\"white-space: pre\">a<p>b</p></span>c   \n  d</pre>",
         "<pre><code>a</code></pre><p>b</p><p>c d</p>"},
        {"<pre><span style=\"white-space: pre\">a<br>b</span>\n  after\n  span</pre>",
         "<pre><code>a</code></pre><p><br>b after span</p>"},
        {"<pre><span style=\"white-space: pre\">a<br>b</span>   </pre>",
         "<pre><code>a</code></pre><p><br>b</p>"},
        {"<pre><em style=\"white-space: pre\">a<br>b</em>\n  after</pre>",
         "<pre><code>a</code></pre><p><em><br>b</em> after</p>"},
        {"<pre><span style=\"white-space: pre\">a<hr>b</span>\n  c</pre>",
         "<pre><code>a</code></pre><hr><p>b c</p>"},
        {"<span style=\"white-space: pre\">a   \n  b</span>c   \n  d", "<p>a   \n  bc d</p>"},
        {"<div style=\"white-space: pre\">a   </div><p>c   \n  d</p>", "<p>a   </p><p>c d</p>"},
        {"<div style=\"white-space: pre\"><span style=\"white-space: normal\">a   \n  b</span>c   \n  d</div><p>e   \n  f</p>",
         "<p>a bc   \n  d</p><p>e f</p>"},
        {"<div style=\"white-space: pre\"><b style=\"white-space: pre\">a   \n  b</b>c   \n  d</div><p>e   \n  f</p>",
         "<p><strong>a   \n  b</strong>c   \n  d</p><p>e f</p>"},
        {"<pre><span style=\"white-space: normal\">a   \n  b</span>\n  c</pre>",
         "<pre><code>a b\n  c</code></pre>"}
      ]

      for schema <- [basic, bl], {html, expected} <- cases do
        assert {:ok, doc} = HTML.parse(schema, html)
        assert :ok == Node.check(doc)
        assert HTML.to_html(doc) == expected
      end
    end

    test "rejects trailing newlines in Sanitizer tag/attr/event regexes and schema font-weight regexes" do
      assert Sanitizer.valid_tag_name?("div") == true
      assert Sanitizer.valid_tag_name?("div\n") == false
      assert Sanitizer.valid_tag_name?("\ndiv") == false

      assert Sanitizer.valid_attr_name?("id") == true
      assert Sanitizer.valid_attr_name?("id\n") == false
      assert Sanitizer.valid_attr_name?("\nid") == false

      assert Sanitizer.dangerous_attr?("onclick") == true
      assert Sanitizer.dangerous_attr?("onclick\n") == false

      assert Basic.bold_font_weight_attrs("bold") == nil
      assert Basic.bold_font_weight_attrs("700") == nil
      assert Basic.bold_font_weight_attrs("bold\nfoo") == false

      assert Tiptap.bold_font_weight_attrs("bold") == nil
      assert Tiptap.bold_font_weight_attrs("700") == nil
      assert Tiptap.bold_font_weight_attrs("bold\nfoo") == false

      newline_schema =
        Schema.new(%{
          "nodes" => [
            {"doc", %{"content" => "block+"}},
            {"bad_tag", %{"group" => "block", "toDOM" => ["div\n", 0]}},
            {"bad_attr",
             %{
               "content" => "text*",
               "group" => "block",
               "toDOM" => ["div", %{"id\n" => "x", "data-ok" => "1"}, 0]
             }},
            {"text", %{"group" => "inline"}}
          ],
          "marks" => []
        })

      bad_tag_doc =
        Schema.node(newline_schema, "doc", nil, [Schema.node(newline_schema, "bad_tag")])

      assert_raise ArgumentError, ~r/Invalid HTML tag name/, fn -> HTML.to_html(bad_tag_doc) end

      bad_attr_doc =
        Schema.node(newline_schema, "doc", nil, [
          Schema.node(newline_schema, "bad_attr", nil, [Schema.text(newline_schema, "hi")])
        ])

      assert HTML.to_html(bad_attr_doc) == "<div data-ok=\"1\">hi</div>"
    end

    test "drops <head> and <title> subtrees as raw text and never parses tags inside <title>" do
      schema = Basic.schema()

      assert Sanitizer.raw_text_tag?("title") == true
      assert Sanitizer.raw_text_tag?("TITLE") == true
      assert Sanitizer.dangerous_tag?("title") == true
      assert Sanitizer.dangerous_tag?("head") == true

      full_doc_html =
        "<!DOCTYPE html><html><head><title>Page Title</title>" <>
          "<meta charset=\"utf-8\"><style>p{color:red}</style></head>" <>
          "<body><p>Hello</p></body></html>"

      assert {:ok, doc} = HTML.parse(schema, full_doc_html)
      assert :ok == Node.check(doc)
      assert HTML.to_html(doc) == "<p>Hello</p>"

      # Unclosed <head> before <body> (valid HTML5)
      assert {:ok, no_close_head} =
               HTML.parse(
                 schema,
                 "<html><head><title>Hidden</title><body><p>Visible</p></body></html>"
               )

      assert HTML.to_html(no_close_head) == "<p>Visible</p>"

      # <body> inside <iframe> must not escape iframe isolation
      assert {:ok, iframe_doc} =
               HTML.parse(
                 schema,
                 "<iframe><head><title>x</title><body><p>leaked</p></body></iframe><p>safe</p>"
               )

      assert HTML.to_html(iframe_doc) == "<p>safe</p>"

      # Tags inside <title> must not be parsed as nodes
      assert {:ok, title_img} =
               HTML.parse(schema, ~s(<title><img src="https://evil.test/x.png"></title>))

      assert :ok == Node.check(title_img)
      assert HTML.to_html(title_img) == "<p></p>"

      assert {:ok, title_then_p} =
               HTML.parse(
                 schema,
                 ~s(<title><img src="https://evil.test/x.png"></title><p>Clean</p>)
               )

      assert HTML.to_html(title_then_p) == "<p>Clean</p>"
    end

    test "rejects invalid UTF-8 binaries cleanly in HTML.parse/3, parse!/3, and Parser.parse_with/3" do
      schema = Basic.schema()
      invalid_bytes = <<0xFF, 0xFE>>
      wrapped_invalid = <<"<p>", 0xFF, "</p>">>

      assert HTML.parse(schema, invalid_bytes) == {:error, "Input must be valid UTF-8"}
      assert HTML.parse(schema, wrapped_invalid) == {:error, "Input must be valid UTF-8"}

      parser = HTML.Parser.from_schema(schema)

      assert HTML.Parser.parse_with(parser, invalid_bytes) ==
               {:error, "Input must be valid UTF-8"}

      assert_raise ArgumentError, "Input must be valid UTF-8", fn ->
        HTML.parse!(schema, invalid_bytes)
      end
    end

    test "preserves space after non-linebreak inline leaf nodes while stripping after linebreaks" do
      basic = Basic.schema()

      img_html = ~s(<p><img src="https://example.com/a.png"> hello</p>)
      assert {:ok, img_doc} = HTML.parse(basic, img_html)
      assert :ok == Node.check(img_doc)
      assert HTML.to_html(img_doc) == img_html

      mention_schema = custom_mention_schema()
      mention_html = ~s(<p><span class="mention" data-mention-id="u1">@alice</span> hello</p>)
      assert {:ok, mention_doc} = HTML.parse(mention_schema, mention_html)
      assert :ok == Node.check(mention_doc)
      assert HTML.to_html(mention_doc) == mention_html

      # Linebreak leaf nodes still strip following collapsed space
      assert {:ok, br_basic} = HTML.parse(basic, "<p>line1<br> line2</p>")
      assert HTML.to_html(br_basic) == "<p>line1<br>line2</p>"

      tiptap = Tiptap.schema()
      assert {:ok, br_tiptap} = HTML.parse(tiptap, "<p>line1<br> line2</p>")
      assert HTML.to_html(br_tiptap) == "<p>line1<br>line2</p>"

      # Custom linebreakReplacement node also strips following collapsed space
      custom_lbr_schema =
        Schema.new(%{
          "nodes" => [
            {"doc", %{"content" => "block+"}},
            {"paragraph", %{"content" => "inline*", "group" => "block"}},
            {"text", %{"group" => "inline"}},
            {"custom_br",
             %{
               "inline" => true,
               "group" => "inline",
               "linebreakReplacement" => true,
               "parseDOM" => [%{"tag" => "br"}],
               "toDOM" => ["br"]
             }}
          ],
          "marks" => []
        })

      assert {:ok, br_custom} = HTML.parse(custom_lbr_schema, "<p>a<br> b</p>")
      assert HTML.to_html(br_custom) == "<p>a<br>b</p>"

      # Block leaf <hr> still strips leading space of following text
      assert {:ok, hr_doc} = HTML.parse(basic, "<hr> hello")
      assert HTML.to_html(hr_doc) == "<hr><p>hello</p>"
    end
  end

  describe "refc binary leak prevention and option validation" do
    test "HTML.parse/3 does not retain large input refc binaries in extracted text or attrs" do
      schema = Basic.schema()
      huge_script = "<script>" <> String.duplicate("x", 100_000) <> "</script>"
      large_html = huge_script <> ~s(<p><a href="https://example.com/ok">tiny</a></p>)
      assert :binary.referenced_byte_size(large_html) >= 100_000

      assert {:ok, doc} = HTML.parse(schema, large_html)
      text_node = doc |> Node.child(0) |> Node.child(0)
      assert text_node.text == "tiny"
      assert :binary.referenced_byte_size(text_node.text) < 1_000

      [link_mark] = text_node.marks
      href = link_mark.attrs["href"]
      assert href == "https://example.com/ok"
      assert :binary.referenced_byte_size(href) < 1_000
    end

    test "fails fast with ArgumentError on unknown keyword options" do
      schema = Basic.schema()
      doc = HTML.parse!(schema, "<p>hello</p>")

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        HTML.to_html(doc, sanitise_urls: false)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        HTML.to_iodata(doc, unknown_opt: true)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        HTML.to_heex(doc, bad_flag: 1)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        HTML.parse(schema, "<p>hi</p>", preserve_ws: true)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        HTML.parse!(schema, "<p>hi</p>", unknown_parse_opt: true)
      end
    end
  end

  describe "security, memory, and parser hardening regressions" do
    test "rejects Unicode whitespace/format-prefixed XSS URLs and invalid UTF-8 without crashing" do
      schema = Basic.schema()

      unicode_xss_urls = [
        "\u2000javascript:alert(1)",
        "\u3000javascript:alert(1)",
        "\u1680javascript:alert(1)",
        "\u2028javascript:alert(1)",
        "\u2029javascript:alert(1)",
        "\u202Fjavascript:alert(1)",
        "\u205Fjavascript:alert(1)",
        "\u200Bjavascript:alert(1)",
        "\u0085data:text/html,<script>alert(1)</script>",
        "\u3000vbscript:msgbox(1)",
        "&#x3000;javascript:alert(1)",
        "&#x2000;javascript:alert(1)",
        "java\u3000script:alert(1)",
        "java&#x200B;script:alert(1)"
      ]

      for bad <- unicode_xss_urls do
        assert Sanitizer.sanitize_url(bad) == nil, "Expected #{inspect(bad)} to return nil"

        assert {:ok, parsed} = HTML.parse(schema, ~s|<p><a href="#{bad}">click</a></p>|)
        assert :ok == Node.check(parsed)
        assert HTML.to_html(parsed) == "<p>click</p>"

        bad_link = Schema.mark(schema, "link", %{"href" => bad})

        untrusted_doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "click", [bad_link])])
          ])

        assert HTML.to_html(untrusted_doc) == "<p><a>click</a></p>"
        assert {:safe, heex} = HTML.to_heex(untrusted_doc)
        assert IO.iodata_to_binary(heex) == "<p><a>click</a></p>"
      end

      # Invalid UTF-8 binaries return nil instead of raising ArgumentError
      assert Sanitizer.sanitize_url(<<0xFF, "javascript:alert(1)">>) == nil
      assert Sanitizer.sanitize_url(<<0x80, 0xFF>>) == nil
    end

    test "HTML.parse/3 uses canonical schema node types with no flat_size memory blowup" do
      schema = Tiptap.schema()
      html = String.duplicate("<p>hello</p>", 20) <> "<blockquote></blockquote><hr>"

      assert {:ok, parsed} = HTML.parse(schema, html)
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

    test "HTML.Parser clamps excessive table colspan and rowspan attributes" do
      table_schema =
        Schema.new(%{
          "nodes" => Basic.nodes() |> ProsemirrorEx.Tables.add_table_nodes(table_group: "block"),
          "marks" => Basic.marks()
        })

      html =
        ~s(<table><tr><td colspan="10000000" rowspan="10000000">a</td><th colspan="3" rowspan="2">b</th></tr></table>)

      assert {:ok, doc} = HTML.parse(table_schema, html)
      assert :ok == Node.check(doc)

      table = Node.child(doc, 0)
      row = Node.child(table, 0)
      td = Node.child(row, 0)
      th = Node.child(row, 1)

      assert td.attrs["colspan"] == 1000
      assert td.attrs["rowspan"] == 1000
      assert th.attrs["colspan"] == 3
      assert th.attrs["rowspan"] == 2
    end
  end
end
