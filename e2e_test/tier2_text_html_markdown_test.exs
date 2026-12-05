defmodule ProsemirrorEx.E2E.Tier2TextHtmlMarkdownTest do
  use ExUnit.Case, async: true

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.E2EHelper
  alias ProsemirrorEx.Model.{Node, Schema}

  @moduletag :e2e
  @moduletag :tier2
  @moduletag :m3

  @text_mod ProsemirrorEx.Text
  @extract_mod ProsemirrorEx.Extract
  @html_mod ProsemirrorEx.HTML
  @markdown_mod ProsemirrorEx.Markdown

  # ── Dynamic Zero-Warning Dispatch Helpers ───────────────────────────

  defp call_first!(mod, candidates) do
    E2EHelper.require_module!(mod)

    case Enum.find(candidates, fn {fun, args} ->
           function_exported?(mod, fun, length(args))
         end) do
      {fun, args} ->
        apply(mod, fun, args)

      nil ->
        tried =
          Enum.map_join(candidates, ", ", fn {fun, args} -> "#{fun}/#{length(args)}" end)

        flunk("Expected #{inspect(mod)} to export one of: #{tried}")
    end
  end

  defp unwrap_doc!({:ok, %Node{} = doc}), do: doc
  defp unwrap_doc!(%Node{} = doc), do: doc

  defp unwrap_doc!(other),
    do: flunk("Expected %Node{} or {:ok, %Node{}}, got: #{inspect(other)}")

  defp unwrap_binary!({:safe, io}), do: IO.iodata_to_binary(io)
  defp unwrap_binary!({:ok, io}), do: IO.iodata_to_binary(io)
  defp unwrap_binary!(io) when is_binary(io) or is_list(io), do: IO.iodata_to_binary(io)

  defp get_field(entry, keys) when is_map(entry) do
    Enum.find_value(keys, fn k ->
      case Map.fetch(entry, k) do
        {:ok, v} -> v
        :error -> nil
      end
    end)
  end

  defp text_plain!(doc) do
    call_first!(@text_mod, [
      {:to_text, [doc]},
      {:plain_text, [doc]},
      {:text, [doc]},
      {:extract, [doc]}
    ])
  end

  defp text_word_count!(doc) do
    E2EHelper.require_module!(@text_mod)

    cond do
      function_exported?(@text_mod, :word_count, 1) ->
        apply(@text_mod, :word_count, [doc])

      function_exported?(@text_mod, :count_words, 1) ->
        apply(@text_mod, :count_words, [doc])

      function_exported?(@text_mod, :stats, 1) ->
        stats = apply(@text_mod, :stats, [doc])
        get_field(stats, [:words, :word_count, "words", "word_count"])

      true ->
        flunk("Expected #{inspect(@text_mod)} to export word_count/1, count_words/1, or stats/1")
    end
  end

  defp text_char_count!(doc) do
    E2EHelper.require_module!(@text_mod)

    cond do
      function_exported?(@text_mod, :char_count, 1) ->
        apply(@text_mod, :char_count, [doc])

      function_exported?(@text_mod, :count_chars, 1) ->
        apply(@text_mod, :count_chars, [doc])

      function_exported?(@text_mod, :stats, 1) ->
        stats = apply(@text_mod, :stats, [doc])
        get_field(stats, [:chars, :char_count, "chars", "char_count"])

      true ->
        flunk("Expected #{inspect(@text_mod)} to export char_count/1, count_chars/1, or stats/1")
    end
  end

  defp extract_toc!(doc) do
    call_first!(@extract_mod, [{:toc, [doc]}, {:headings, [doc]}])
  end

  defp extract_links!(doc) do
    E2EHelper.call_or_fail!(@extract_mod, :links, [doc])
  end

  defp extract_mentions!(doc) do
    E2EHelper.call_or_fail!(@extract_mod, :mentions, [doc])
  end

  defp html_to_html!(doc) do
    call_first!(@html_mod, [{:to_html, [doc]}]) |> unwrap_binary!()
  end

  defp html_parse!(schema, html) do
    call_first!(@html_mod, [{:parse, [schema, html]}, {:parse, [html, schema]}])
    |> unwrap_doc!()
  end

  defp md_parse!(schema, md) do
    call_first!(@markdown_mod, [{:parse, [schema, md]}, {:parse, [md, schema]}])
    |> unwrap_doc!()
  end

  @named_entities %{
    "Tab" => "\t",
    "tab" => "\t",
    "NewLine" => "\n",
    "newline" => "\n",
    "colon" => ":",
    "amp" => "&",
    "AMP" => "&",
    "lt" => "<",
    "LT" => "<",
    "gt" => ">",
    "GT" => ">",
    "quot" => "\"",
    "QUOT" => "\"",
    "apos" => "'",
    "nbsp" => " "
  }

  defp decode_codepoint(digits, base) do
    case Integer.parse(digits, base) do
      {cp, ""} when cp > 0 and cp <= 0x10FFFF and (cp < 0xD800 or cp > 0xDFFF) ->
        <<cp::utf8>>

      _ ->
        ""
    end
  end

  defp decode_html_entities(str) when is_binary(str) do
    Regex.replace(
      ~r/&(?:#[xX][0-9a-fA-F]+;?|#[0-9]+;?|Tab;|tab;|NewLine;|newline;|colon;|amp;|AMP;|lt;|LT;|gt;|GT;|quot;|QUOT;|apos;|nbsp;)/,
      str,
      fn
        "&#x" <> rest ->
          rest |> String.trim_trailing(";") |> decode_codepoint(16)

        "&#X" <> rest ->
          rest |> String.trim_trailing(";") |> decode_codepoint(16)

        "&#" <> rest ->
          rest |> String.trim_trailing(";") |> decode_codepoint(10)

        "&" <> _ = full ->
          Map.get(
            @named_entities,
            full |> String.trim_leading("&") |> String.trim_trailing(";"),
            full
          )
      end
    )
  end

  defp normalize_url_check(str) when is_binary(str) do
    str
    |> decode_html_entities()
    |> String.replace(~r/[\x00-\x20]+/, "")
    |> String.downcase()
  end

  defp dangerous_url?(url) when is_binary(url) do
    norm = normalize_url_check(url)

    String.starts_with?(norm, "javascript:") or
      String.starts_with?(norm, "vbscript:") or
      String.starts_with?(norm, "data:text/html") or
      String.starts_with?(norm, "data:image/svg+xml")
  end

  defp dangerous_url?(_), do: false

  defp assert_no_dangerous_urls_in_doc!(doc) do
    Node.descendants(doc, fn node, _pos, _parent, _idx ->
      if node.type.name == "image" do
        refute dangerous_url?(node.attrs["src"]),
               "Expected image src to be sanitized, got: #{inspect(node.attrs["src"])}"
      end

      for mark <- node.marks || [] do
        if mark.type.name == "link" do
          refute dangerous_url?(mark.attrs["href"]),
                 "Expected link href to be sanitized, got: #{inspect(mark.attrs["href"])}"
        end
      end
    end)
  end

  defp assert_no_dangerous_schemes_in_html!(html) do
    lower = String.downcase(html)
    compact = normalize_url_check(html)

    for bad <- ["javascript:", "vbscript:", "data:text/html", "data:image/svg+xml"] do
      refute String.contains?(lower, bad), "Dangerous scheme #{bad} leaked in HTML: #{html}"
      refute String.contains?(compact, bad), "Obfuscated scheme #{bad} leaked in HTML: #{html}"
    end
  end

  # ── Tests (10 boundary / negative / XSS security tests) ─────────────

  test "R4.3: Text & Extract handle empty paragraphs and non-text leaf nodes gracefully" do
    schema = E2EHelper.basic_schema()

    empty_doc = Schema.node(schema, "doc", nil, [Schema.node(schema, "paragraph")])

    assert String.trim(text_plain!(empty_doc)) == ""
    assert text_word_count!(empty_doc) == 0
    assert text_char_count!(empty_doc) == 0
    assert extract_toc!(empty_doc) == []
    assert extract_links!(empty_doc) == []
    assert extract_mentions!(empty_doc) == []

    leaf_only_doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "horizontal_rule"),
        Schema.node(schema, "paragraph", nil, [
          Schema.node(schema, "image", %{"src" => "https://example.com/a.png"}),
          Schema.node(schema, "hard_break")
        ])
      ])

    assert is_binary(text_plain!(leaf_only_doc))
    assert is_integer(text_word_count!(leaf_only_doc))
    assert is_integer(text_char_count!(leaf_only_doc))
    assert extract_toc!(leaf_only_doc) == []
    assert extract_links!(leaf_only_doc) == []
    assert extract_mentions!(leaf_only_doc) == []
  end

  test "R4.3: Extract computes exact UTF-16 supplementary-plane emoji positions for TOC and links" do
    schema = E2EHelper.basic_schema()
    link = Schema.mark(schema, "link", %{"href" => "https://example.com/emoji", "title" => nil})

    # <0><p><1>a(1) 😀(2) b(1) </5></6>
    # <6><h1><7>Heading</h1><15>
    # <15><p><16>prefix(6) 🚀(2) -> pos 24; link "👋link" (2+4=6) -> 24..30</30></31>
    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "a😀b")]),
        Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Heading")]),
        Schema.node(schema, "paragraph", nil, [
          Schema.text(schema, "prefix🚀"),
          Schema.text(schema, "👋link", [link])
        ])
      ])

    [heading] = extract_toc!(doc)
    assert get_field(heading, [:level, "level"]) == 1
    assert get_field(heading, [:text, "text"]) == "Heading"
    h_pos = get_field(heading, [:pos, :from, "pos", "from"])
    assert h_pos in [6, 7]

    [extracted_link] = extract_links!(doc)
    l_from = get_field(extracted_link, [:from, :pos, "from", "pos"])
    l_to = get_field(extracted_link, [:to, "to"])

    assert l_from == 24
    assert l_to == 30
    assert Node.text_between(doc, l_from, l_to) == "👋link"
    assert Node.range_has_mark(doc, l_from, l_to, schema.marks["link"])
  end

  test "R4.4 (XSS): HTML.parse strips dangerous tags and inline event handlers" do
    schema = E2EHelper.basic_schema()

    payloads = [
      "<script>alert(1)</script><p>ok</p>",
      "<SCRIPT>alert(2)</SCRIPT><p>ok</p>",
      "<p>safe<script>evil()</script>text</p>",
      "<p><img src=\"https://example.com/a.png\" onerror=\"alert(1)\" onload=\"alert(2)\"></p>",
      "<svg onload=\"alert(1)\"><script>alert(1)</script></svg><p>after</p>",
      "<iframe src=\"https://evil.test\"></iframe><p>after</p>",
      "<object data=\"x\"></object><p>after</p>",
      "<embed src=\"x\"><p>after</p>",
      "<style>body{background:url(javascript:alert(1))}</style><p>styled</p>",
      "<p onclick=\"alert(1)\" onmouseover=\"evil()\">hi</p>"
    ]

    for payload <- payloads do
      doc = html_parse!(schema, payload)
      E2EHelper.assert_valid_doc!(doc)

      text = Node.text_content(doc)
      refute String.contains?(text, "alert(1)")
      refute String.contains?(text, "alert(2)")
      refute String.contains?(text, "evil()")
      refute String.contains?(text, "background:url")

      serialized = html_to_html!(doc)
      lower = String.downcase(serialized)

      for forbidden <- ["<script", "<svg", "<iframe", "<object", "<embed", "<style"] do
        refute String.contains?(lower, forbidden),
               "Forbidden tag #{forbidden} survived into output: #{serialized}"
      end

      refute Regex.match?(~r/\bon[a-z]+\s*=/i, serialized),
             "Event handler attribute leaked into output: #{serialized}"
    end
  end

  test "R4.4 (XSS): HTML.parse rejects dangerous and obfuscated URL schemes while preserving safe links" do
    schema = E2EHelper.basic_schema()

    dangerous_urls = [
      "javascript:alert(1)",
      "JAVASCRIPT:alert(1)",
      "  javascript:alert(1)",
      "vbscript:msgbox(1)",
      "java&#x09;script:alert(1)",
      "java&#10;script:alert(1)",
      "&#x6a;avascript:alert(1)",
      "data:text/html,<script>alert(1)</script>",
      "data:image/svg+xml,<svg onload=alert(1)>"
    ]

    for bad_url <- dangerous_urls do
      for html <- [
            "<p><a href=\"#{bad_url}\">click</a></p>",
            "<p><img src=\"#{bad_url}\" alt=\"pic\"></p>"
          ] do
        doc = html_parse!(schema, html)
        E2EHelper.assert_valid_doc!(doc)
        assert_no_dangerous_urls_in_doc!(doc)

        Node.descendants(doc, fn node, _pos, _parent, _idx ->
          if node.type.name == "image" do
            assert node.attrs["src"] in [nil, ""],
                   "Expected image with dangerous src #{inspect(bad_url)} to be stripped, got: #{inspect(node.attrs["src"])}"
          end

          for mark <- node.marks || [] do
            if mark.type.name == "link" do
              assert mark.attrs["href"] in [nil, ""],
                     "Expected link with dangerous href #{inspect(bad_url)} to be stripped, got: #{inspect(mark.attrs["href"])}"
            end
          end
        end)

        out = html_to_html!(doc)
        assert_no_dangerous_schemes_in_html!(out)
      end
    end

    safe_html =
      "<p><a href=\"https://example.com/ok\">safe</a> and <a href=\"mailto:user@example.com\">mail</a></p>"

    safe_doc = html_parse!(schema, safe_html)
    E2EHelper.assert_valid_doc!(safe_doc)
    safe_out = html_to_html!(safe_doc)
    assert String.contains?(safe_out, "https://example.com/ok")
    assert String.contains?(safe_out, "mailto:user@example.com")
  end

  test "R4.4 (XSS): HTML.to_html and to_heex sanitize dangerous URLs in untrusted Node structs" do
    schema = E2EHelper.basic_schema()

    dangerous_urls = [
      "javascript:alert(1)",
      "JAVASCRIPT:alert(1)",
      "java\tscript:alert(1)",
      "vbscript:msgbox(1)",
      "data:text/html,<script>alert(1)</script>",
      "data:image/svg+xml,<svg onload=alert(1)>"
    ]

    for bad_url <- dangerous_urls do
      bad_link = Schema.mark(schema, "link", %{"href" => bad_url})

      doc_with_link =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "click", [bad_link])
          ])
        ])

      doc_with_img =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.node(schema, "image", %{"src" => bad_url, "alt" => "x"})
          ])
        ])

      for doc <- [doc_with_link, doc_with_img] do
        html = html_to_html!(doc)
        assert_no_dangerous_schemes_in_html!(html)

        heex =
          call_first!(@html_mod, [{:to_heex, [doc]}, {:to_heex, [doc, []]}])
          |> unwrap_binary!()

        assert_no_dangerous_schemes_in_html!(heex)
      end
    end
  end

  test "R4.4 (XSS): HTML.to_html escapes <, >, &, quotes in text nodes and attributes with round-trip recovery" do
    schema = E2EHelper.basic_schema()

    evil_text = "<script>alert(\"xss\")</script> & 'quoted'"
    evil_alt = "\" onerror=\"alert(1)"
    evil_title = "' onmouseover='alert(1) & <>"
    safe_href = "https://example.com/?a=1&b=2"

    link = Schema.mark(schema, "link", %{"href" => safe_href, "title" => evil_title})

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [
          Schema.text(schema, evil_text, [link]),
          Schema.node(schema, "image", %{
            "src" => "https://example.com/a.png",
            "alt" => evil_alt,
            "title" => evil_title
          })
        ])
      ])

    html = html_to_html!(doc)

    refute String.contains?(html, "<script>")
    assert String.contains?(html, "&lt;script&gt;")
    assert String.contains?(html, "&amp;")
    assert String.contains?(html, "&quot;")
    assert String.contains?(html, "&#39;") or String.contains?(html, "&#x27;")

    refute String.contains?(html, ~s(alt="" onerror=))
    refute String.contains?(html, ~s(title='' onmouseover=))
    refute Regex.match?(~r/=\s*"[^"]*"\s+on(?:error|mouseover)\s*=/i, html)
    refute Regex.match?(~r/=\s*'[^']*'\s+on(?:error|mouseover)\s*=/i, html)

    reparsed = html_parse!(schema, html)
    E2EHelper.assert_valid_doc!(reparsed)
    assert String.contains?(Node.text_content(reparsed), evil_text)

    {images, link_marks} =
      Node.fold_descendants(reparsed, {[], []}, fn node, _pos, _parent, _idx, {imgs, links} ->
        imgs = if node.type.name == "image", do: [node | imgs], else: imgs

        links =
          Enum.reduce(node.marks || [], links, fn mark, acc ->
            if mark.type.name == "link", do: [mark | acc], else: acc
          end)

        {imgs, links}
      end)

    assert [reparsed_img] = images
    assert reparsed_img.attrs["src"] == "https://example.com/a.png"
    assert reparsed_img.attrs["alt"] == evil_alt
    assert reparsed_img.attrs["title"] == evil_title

    assert Enum.any?(link_marks, fn mark ->
             mark.attrs["href"] == safe_href and mark.attrs["title"] == evil_title
           end)
  end

  test "R4.4: HTML.parse handles empty, whitespace-only, unclosed, mismatched, and unknown tags without crashing" do
    schema = E2EHelper.basic_schema()

    inputs = [
      "",
      "   \n\t  ",
      "<p>unclosed paragraph",
      "<div><span>nested unknown</span><p>ok</p></div>",
      "<p><b><i>mismatched</b></i></p>",
      "<unknown-tag data-x='1'>text</unknown-tag>"
    ]

    for html <- inputs do
      doc = html_parse!(schema, html)
      E2EHelper.assert_valid_doc!(doc)
    end
  end

  test "R4.5: Markdown.parse handles empty, whitespace-only, and CRLF documents cleanly" do
    schema = E2EHelper.list_schema()

    for blank <- ["", "   \n\n\t  "] do
      doc = md_parse!(schema, blank)
      E2EHelper.assert_valid_doc!(doc)
    end

    crlf_doc = md_parse!(schema, "# Heading\r\n\r\nLine 1\r\nLine 2\r\n")
    E2EHelper.assert_valid_doc!(crlf_doc)
    text = Node.text_content(crlf_doc)
    assert String.contains?(text, "Heading")
    assert String.contains?(text, "Line 1")
    assert String.contains?(text, "Line 2")
    refute String.contains?(text, "\r")
  end

  test "R4.5: Markdown.parse handles malformed, unclosed, and deeply nested CommonMark gracefully" do
    schema = E2EHelper.list_schema()

    malformed_inputs = [
      "```elixir\ndef foo",
      "**bold *italic",
      "[broken](https://example.com",
      "![alt](",
      String.duplicate("> ", 25) <> "deep",
      "######### nine hashes"
    ]

    for md <- malformed_inputs do
      doc = md_parse!(schema, md)
      E2EHelper.assert_valid_doc!(doc)
    end
  end

  test "R4.5: Markdown handles UTF-16 emoji and unsafe javascript links without crashing or leaking XSS" do
    schema = E2EHelper.list_schema()

    md = "# 🎉 Launch\n\nClick [bad](javascript:alert(1)) or [ok](https://example.com/😀)"
    doc = md_parse!(schema, md)
    E2EHelper.assert_valid_doc!(doc)
    assert_no_dangerous_urls_in_doc!(doc)

    text = Node.text_content(doc)
    assert String.contains?(text, "🎉")
    assert String.contains?(text, "Launch")
    assert String.contains?(text, "bad")

    html = html_to_html!(doc)
    assert_no_dangerous_schemes_in_html!(html)
    assert String.contains?(html, "https://example.com/")
  end
end
