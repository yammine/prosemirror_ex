defmodule ProsemirrorEx.E2E.Tier1TextHtmlMarkdownTest do
  use ExUnit.Case, async: true

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.E2EHelper
  alias ProsemirrorEx.Model.{Node, Schema}

  @moduletag :e2e
  @moduletag :tier1
  @moduletag :m3

  @text_mod ProsemirrorEx.Text
  @extract_mod ProsemirrorEx.Extract
  @html_mod ProsemirrorEx.HTML
  @markdown_mod ProsemirrorEx.Markdown
  @tiptap_mod ProsemirrorEx.Schema.Tiptap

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

  defp md_serialize!(doc, schema) do
    call_first!(@markdown_mod, [{:serialize, [doc]}, {:serialize, [doc, schema]}])
    |> unwrap_binary!()
  end

  defp tiptap_schema! do
    call_first!(@tiptap_mod, [{:schema, []}, {:schema, [[]]}, {:schema, [%{}]}])
  end

  defp collect_nodes(doc, type_name) do
    Node.fold_descendants(doc, [], fn node, _pos, _parent, _idx, acc ->
      if node.type.name == type_name, do: [node | acc], else: acc
    end)
    |> Enum.reverse()
  end

  # ── Tests (8 isolated happy-path tests) ─────────────────────────────

  test "R4.3: ProsemirrorEx.Text extracts plain text with block separation, hard_break/leafText, and counts" do
    schema =
      Schema.new(%{
        "nodes" => [
          {"doc", %{"content" => "block+"}},
          {"paragraph", %{"content" => "inline*", "group" => "block"}},
          {"heading",
           %{
             "attrs" => %{"level" => %{"default" => 1, "validate" => "number"}},
             "content" => "inline*",
             "group" => "block"
           }},
          {"code_block",
           %{"content" => "text*", "marks" => "", "group" => "block", "code" => true}},
          {"text", %{"group" => "inline"}},
          {"hard_break", %{"inline" => true, "group" => "inline", "leafText" => "\n"}},
          {"mention",
           %{
             "inline" => true,
             "group" => "inline",
             "atom" => true,
             "attrs" => %{"label" => %{"default" => ""}},
             "leafText" => fn node -> node.attrs["label"] end
           }}
        ],
        "marks" => []
      })

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Title")]),
        Schema.node(schema, "paragraph", nil, [
          Schema.text(schema, "Hello "),
          Schema.node(schema, "mention", %{"label" => "@alice"})
        ]),
        Schema.node(schema, "paragraph", nil, [
          Schema.text(schema, "Line1"),
          Schema.node(schema, "hard_break"),
          Schema.text(schema, "Line2")
        ]),
        Schema.node(schema, "code_block", nil, [Schema.text(schema, "a + b")])
      ])

    plain = text_plain!(doc)
    assert is_binary(plain)
    assert String.contains?(plain, "Title")
    assert String.contains?(plain, "Hello @alice")
    assert String.contains?(plain, "Line1")
    assert String.contains?(plain, "Line2")
    assert String.contains?(plain, "a + b")
    # Blocks must be separated, not smashed together
    refute String.contains?(plain, "TitleHello")
    refute String.contains?(plain, "@aliceLine1")
    refute String.contains?(plain, "Line1Line2")

    words = text_word_count!(doc)
    chars = text_char_count!(doc)
    assert is_integer(words) and words >= 6
    assert is_integer(chars) and chars >= String.length("TitleHello @aliceLine1Line2a + b")
  end

  test "R4.3: ProsemirrorEx.Extract extracts ordered TOC headings, links with positions, and mentions" do
    mention_schema =
      Schema.new(%{
        "nodes" => [
          {"doc", %{"content" => "block+"}},
          {"paragraph", %{"content" => "inline*", "group" => "block"}},
          {"heading",
           %{
             "attrs" => %{"level" => %{"default" => 1, "validate" => "number"}},
             "content" => "inline*",
             "group" => "block"
           }},
          {"text", %{"group" => "inline"}},
          {"mention",
           %{
             "inline" => true,
             "group" => "inline",
             "atom" => true,
             "attrs" => %{
               "id" => %{"default" => "", "validate" => "string"},
               "label" => %{"default" => "", "validate" => "string"}
             },
             "leafText" => fn node -> node.attrs["label"] end
           }}
        ],
        "marks" => [
          {"em", %{}},
          {"link",
           %{
             "attrs" => %{
               "href" => %{"validate" => "string"},
               "title" => %{"default" => nil, "validate" => "string|null"}
             },
             "inclusive" => false
           }}
        ]
      })

    em = Schema.mark(mention_schema, "em")

    link1 =
      Schema.mark(mention_schema, "link", %{
        "href" => "https://elixir-lang.org",
        "title" => "Elixir"
      })

    link2 =
      Schema.mark(mention_schema, "link", %{"href" => "https://prosemirror.net", "title" => nil})

    doc =
      Schema.node(mention_schema, "doc", nil, [
        Schema.node(mention_schema, "heading", %{"level" => 1}, [
          Schema.text(mention_schema, "Intro "),
          Schema.text(mention_schema, "Note", [em])
        ]),
        Schema.node(mention_schema, "paragraph", nil, [
          Schema.text(mention_schema, "Visit "),
          Schema.text(mention_schema, "Elixir", [link1]),
          Schema.text(mention_schema, " and "),
          Schema.node(mention_schema, "mention", %{"id" => "u1", "label" => "@alice"})
        ]),
        Schema.node(mention_schema, "heading", %{"level" => 2}, [
          Schema.text(mention_schema, "API")
        ]),
        Schema.node(mention_schema, "heading", %{"level" => 3}, [
          Schema.text(mention_schema, "Ref")
        ]),
        Schema.node(mention_schema, "paragraph", nil, [
          Schema.text(mention_schema, "PM", [link2])
        ])
      ])

    toc = extract_toc!(doc)
    assert length(toc) == 3
    assert Enum.map(toc, &get_field(&1, [:level, "level"])) == [1, 2, 3]
    assert Enum.map(toc, &get_field(&1, [:text, "text"])) == ["Intro Note", "API", "Ref"]

    toc_positions = Enum.map(toc, &get_field(&1, [:pos, :from, "pos", "from"]))
    assert toc_positions == Enum.sort(toc_positions)
    assert Enum.uniq(toc_positions) == toc_positions

    links = extract_links!(doc)
    assert length(links) == 2

    [first_link, second_link] = links
    assert get_field(first_link, [:href, "href"]) == "https://elixir-lang.org"
    assert get_field(first_link, [:title, "title"]) == "Elixir"
    assert get_field(first_link, [:text, "text"]) == "Elixir"

    l1_from = get_field(first_link, [:from, :pos, "from", "pos"])
    l1_to = get_field(first_link, [:to, "to"])
    assert is_integer(l1_from) and is_integer(l1_to) and l1_to > l1_from
    assert Node.text_between(doc, l1_from, l1_to) == "Elixir"
    assert Node.range_has_mark(doc, l1_from, l1_to, mention_schema.marks["link"])

    assert get_field(second_link, [:href, "href"]) == "https://prosemirror.net"
    assert get_field(second_link, [:title, "title"]) == nil
    assert get_field(second_link, [:text, "text"]) == "PM"

    mentions = extract_mentions!(doc)
    assert length(mentions) == 1
    [mention] = mentions
    assert get_field(mention, [:id, "id"]) == "u1"
    assert get_field(mention, [:label, "label"]) == "@alice"
    m_pos = get_field(mention, [:pos, :from, "pos", "from"])
    assert is_integer(m_pos) and m_pos >= 0
  end

  test "R4.4: ProsemirrorEx.HTML serializes and parses rich Basic + List documents symmetrically" do
    schema = E2EHelper.list_schema()
    em = Schema.mark(schema, "em")
    strong = Schema.mark(schema, "strong")
    code = Schema.mark(schema, "code")
    link = Schema.mark(schema, "link", %{"href" => "https://elixir-lang.org", "title" => "Lang"})

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "Overview")]),
        Schema.node(schema, "paragraph", nil, [
          Schema.text(schema, "bold", [strong]),
          Schema.text(schema, " "),
          Schema.text(schema, "italic", [em]),
          Schema.text(schema, " "),
          Schema.text(schema, "inline_code", [code]),
          Schema.text(schema, " "),
          Schema.text(schema, "Elixir", [link]),
          Schema.node(schema, "hard_break"),
          Schema.node(schema, "image", %{
            "src" => "https://example.com/logo.png",
            "alt" => "Logo",
            "title" => "Logo Title"
          })
        ]),
        Schema.node(schema, "blockquote", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Quoted")])
        ]),
        Schema.node(schema, "horizontal_rule"),
        Schema.node(schema, "code_block", nil, [Schema.text(schema, "x = 1 + 2")]),
        Schema.node(schema, "bullet_list", nil, [
          Schema.node(schema, "list_item", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "alpha")])
          ])
        ]),
        Schema.node(schema, "ordered_list", %{"order" => 3}, [
          Schema.node(schema, "list_item", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "third")])
          ])
        ])
      ])

    html = html_to_html!(doc)

    for fragment <- [
          "<h2",
          "<strong>",
          "<em>",
          "<code>",
          "<a ",
          "href=\"https://elixir-lang.org\"",
          "<img ",
          "<blockquote>",
          "<hr",
          "<pre>",
          "<ul>",
          "<ol",
          "start=\"3\"",
          "<li>"
        ] do
      assert String.contains?(html, fragment),
             "Expected HTML output to contain #{inspect(fragment)}, got: #{html}"
    end

    parsed = html_parse!(schema, html)
    E2EHelper.assert_valid_doc!(parsed)
    assert Node.eq(doc, parsed)
    E2EHelper.assert_json_roundtrip!(schema, parsed)
  end

  test "R4.4: ProsemirrorEx.HTML to_html, to_iodata, and to_heex produce identical valid markup" do
    schema = E2EHelper.basic_schema()
    strong = Schema.mark(schema, "strong")
    link = Schema.mark(schema, "link", %{"href" => "https://prosemirror.net"})

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [
          Schema.text(schema, "Hello ", [strong]),
          Schema.text(schema, "PM", [link]),
          Schema.node(schema, "image", %{"src" => "https://example.com/a.png", "alt" => "A"})
        ])
      ])

    html = html_to_html!(doc)

    iodata = call_first!(@html_mod, [{:to_iodata, [doc]}, {:to_iodata, [doc, []]}])
    assert IO.iodata_to_binary(iodata) == html

    heex_bin =
      call_first!(@html_mod, [{:to_heex, [doc]}, {:to_heex, [doc, []]}])
      |> unwrap_binary!()

    assert String.contains?(heex_bin, "<strong>Hello </strong>")
    assert String.contains?(heex_bin, "https://prosemirror.net")
    assert String.contains?(heex_bin, "https://example.com/a.png")
  end

  test "R4.4: ProsemirrorEx.HTML round-trips canonical HTML with Schema.Tiptap StarterKit" do
    tiptap_schema = tiptap_schema!()

    canonical_html =
      "<h1>Heading</h1>" <>
        "<p>Hello <strong>bold</strong> <em>italic</em> <code>code</code></p>" <>
        "<blockquote><p>Quoted</p></blockquote>" <>
        "<ul><li><p>Item 1</p></li></ul>" <>
        "<pre><code>x = 1</code></pre>" <>
        "<hr>"

    doc = html_parse!(tiptap_schema, canonical_html)
    E2EHelper.assert_valid_doc!(doc)

    serialized = html_to_html!(doc)
    reparsed = html_parse!(tiptap_schema, serialized)
    E2EHelper.assert_valid_doc!(reparsed)

    assert Node.eq(doc, reparsed)
    assert Node.text_content(reparsed) =~ "Heading"
    assert Node.text_content(reparsed) =~ "Quoted"
    assert Node.text_content(reparsed) =~ "x = 1"
    E2EHelper.assert_json_roundtrip!(tiptap_schema, reparsed)
  end

  test "R4.5: ProsemirrorEx.Markdown round-trips CommonMark prose, headings, blockquotes, hr, and inline marks" do
    schema = E2EHelper.list_schema()

    md = """
    # Heading 1

    ## Heading 2

    ### Heading 3

    Plain *italic* and **bold** and `inline` and [Elixir](https://elixir-lang.org "Lang").

    > Quoted text

    ---
    """

    doc = md_parse!(schema, md)
    E2EHelper.assert_valid_doc!(doc)

    headings = collect_nodes(doc, "heading")
    assert Enum.map(headings, & &1.attrs["level"]) == [1, 2, 3]
    assert length(collect_nodes(doc, "blockquote")) == 1
    assert length(collect_nodes(doc, "horizontal_rule")) == 1

    serialized = md_serialize!(doc, schema)
    assert is_binary(serialized)
    reparsed = md_parse!(schema, serialized)
    E2EHelper.assert_valid_doc!(reparsed)
    assert Node.eq(doc, reparsed)
  end

  test "R4.5: ProsemirrorEx.Markdown round-trips bullet, ordered (custom start), and nested lists" do
    schema = E2EHelper.list_schema()

    md = """
    - alpha
    - beta
      - nested

    3. third
    4. fourth
    """

    doc = md_parse!(schema, md)
    E2EHelper.assert_valid_doc!(doc)

    bullets = collect_nodes(doc, "bullet_list")
    ordered = collect_nodes(doc, "ordered_list")
    assert length(bullets) == 2
    assert length(ordered) == 1
    assert hd(ordered).attrs["order"] == 3

    serialized = md_serialize!(doc, schema)
    reparsed = md_parse!(schema, serialized)
    E2EHelper.assert_valid_doc!(reparsed)
    assert Node.eq(doc, reparsed)
  end

  test "R4.5: ProsemirrorEx.Markdown round-trips fenced code blocks, hard line breaks, links, and images" do
    schema = E2EHelper.list_schema()

    md = """
    ```elixir
    def f, do: :ok
    ```

    line1\\
    line2

    See [PM](https://prosemirror.net) and ![Logo](https://example.com/logo.png "Logo Title").
    """

    doc = md_parse!(schema, md)
    E2EHelper.assert_valid_doc!(doc)

    code_blocks = collect_nodes(doc, "code_block")
    assert length(code_blocks) == 1
    assert Node.text_content(hd(code_blocks)) == "def f, do: :ok"

    assert length(collect_nodes(doc, "hard_break")) >= 1

    images = collect_nodes(doc, "image")
    assert length(images) == 1
    assert hd(images).attrs["src"] == "https://example.com/logo.png"
    assert hd(images).attrs["alt"] == "Logo"
    assert hd(images).attrs["title"] == "Logo Title"

    serialized = md_serialize!(doc, schema)
    reparsed = md_parse!(schema, serialized)
    E2EHelper.assert_valid_doc!(reparsed)
    assert Node.eq(doc, reparsed)
  end
end
