defmodule ProsemirrorEx.TextTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ProsemirrorEx.Model.{Node, Schema, Utf16}
  alias ProsemirrorEx.Schema.{Basic, List, Tiptap}
  alias ProsemirrorEx.Text

  defp basic_list_schema do
    Schema.new(%{
      "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
      "marks" => Basic.marks()
    })
  end

  defp custom_leaf_schema do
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
        {"hard_break", %{"inline" => true, "group" => "inline", "linebreakReplacement" => true}},
        {"star", %{"inline" => true, "group" => "inline", "atom" => true, "leafText" => "*"}},
        {"image",
         %{
           "inline" => true,
           "group" => "inline",
           "attrs" => %{"src" => %{}, "alt" => %{"default" => ""}}
         }},
        {"mention",
         %{
           "inline" => true,
           "group" => "inline",
           "atom" => true,
           "attrs" => %{"id" => %{"default" => ""}, "label" => %{"default" => nil}},
           "leafText" => fn node -> node.attrs["label"] end
         }}
      ],
      "marks" => Basic.marks()
    })
  end

  describe "to_text/1,2 and plain_text/1,2" do
    test "extracts plain text with block separation across Basic + List nodes" do
      schema = basic_list_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Title")]),
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "Line 1"),
            Schema.node(schema, "hard_break"),
            Schema.text(schema, "Line 2")
          ]),
          Schema.node(schema, "blockquote", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Quoted")])
          ]),
          Schema.node(schema, "bullet_list", nil, [
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Item 1")])
            ]),
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Item 2")])
            ])
          ]),
          Schema.node(schema, "horizontal_rule"),
          Schema.node(schema, "code_block", nil, [Schema.text(schema, "a + b")])
        ])

      expected = "Title\nLine 1\nLine 2\nQuoted\nItem 1\nItem 2\na + b"
      assert Text.to_text(doc) == expected
      assert Text.plain_text(doc) == expected
    end

    test "works with Schema.Tiptap including hardBreak and codeBlock" do
      schema = Tiptap.schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "Tiptap")]),
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "First"),
            Schema.node(schema, "hardBreak"),
            Schema.text(schema, "Second")
          ]),
          Schema.node(schema, "codeBlock", %{"language" => "elixir"}, [
            Schema.text(schema, ":ok")
          ])
        ])

      assert Text.to_text(doc) == "Tiptap\nFirst\nSecond\n:ok"
      assert Text.to_text(doc, hard_break_text: " ") == "Tiptap\nFirst Second\n:ok"
    end

    test "resolves leaf text in priority order: :leaf_text opt -> spec leafText -> hard_break -> empty" do
      schema = custom_leaf_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "Hi "),
            Schema.node(schema, "mention", %{"id" => "u1", "label" => "@alice"}),
            Schema.node(schema, "star"),
            Schema.node(schema, "image", %{"src" => "a.png", "alt" => "Logo"}),
            Schema.node(schema, "hard_break"),
            Schema.node(schema, "mention", %{"id" => "u2", "label" => nil}),
            Schema.text(schema, "end")
          ])
        ])

      # Default: mention uses spec fn (nil coerced to ""), star uses "*", image -> "", hard_break -> "\n"
      assert Text.to_text(doc) == "Hi @alice*\nend"

      # Map :leaf_text overrides image while falling through for mention, star, hard_break
      assert Text.to_text(doc,
               leaf_text: %{"image" => fn n -> "[#{n.attrs["alt"]}]" end},
               hard_break_text: " / "
             ) == "Hi @alice*[Logo] / end"

      # Binary :leaf_text overrides all non-text leaf nodes
      assert Text.to_text(doc, leaf_text: "?") == "Hi ?????end"

      # Function :leaf_text overrides all non-text leaf nodes
      assert Text.to_text(doc, leaf_text: fn n -> "<#{n.type.name}>" end) ==
               "Hi <mention><star><image><hard_break><mention>end"
    end

    test "supports custom :block_separator" do
      schema = Basic.schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "One")]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Two")])
        ])

      assert Text.to_text(doc, block_separator: "\n\n") == "One\n\nTwo"
      assert Text.to_text(doc, block_separator: "") == "OneTwo"
      assert Text.to_text(doc, block_separator: nil) == "OneTwo"
    end

    test "handles standalone text nodes and standalone non-text leaf nodes" do
      schema = custom_leaf_schema()

      text_node = Schema.text(schema, "Hello 😀")
      assert Text.to_text(text_node) == "Hello 😀"

      hb = Schema.node(schema, "hard_break")
      assert Text.to_text(hb) == "\n"
      assert Text.to_text(hb, hard_break_text: " ") == " "

      mention = Schema.node(schema, "mention", %{"id" => "u1", "label" => "@alice"})
      assert Text.to_text(mention) == "@alice"
      assert Text.to_text(mention, leaf_text: "MENTION") == "MENTION"

      img = Schema.node(schema, "image", %{"src" => "x.png", "alt" => "Pic"})
      assert Text.to_text(img) == ""
      assert Text.to_text(img, leaf_text: %{"image" => fn n -> n.attrs["alt"] end}) == "Pic"
    end

    test "handles empty paragraphs and plain-map NodeType without raising" do
      schema = Basic.schema()

      empty_doc = Schema.node(schema, "doc", nil, [Schema.node(schema, "paragraph")])
      assert Text.to_text(empty_doc) == ""

      two_empty =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph"),
          Schema.node(schema, "paragraph")
        ])

      assert Text.to_text(two_empty) == "\n"

      plain_leaf = %Node{
        type: %{name: "hard_break", is_leaf: true, is_block: false, spec: %{}},
        attrs: %{},
        content: nil
      }

      assert Text.to_text(plain_leaf) == "\n"
    end

    test "raises ArgumentError on non-Node input or invalid :leaf_text option" do
      assert_raise ArgumentError, fn -> Text.to_text("not a node") end
      assert_raise ArgumentError, fn -> Text.plain_text(nil) end

      schema = custom_leaf_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.node(schema, "star")])
        ])

      assert_raise ArgumentError, fn -> Text.to_text(doc, leaf_text: 123) end
    end

    test "validates :leaf_text, :block_separator, and :hard_break_text eagerly even without leaf nodes" do
      schema = Basic.schema()

      no_leaf_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Plain text only")])
        ])

      assert_raise ArgumentError, fn -> Text.to_text(no_leaf_doc, leaf_text: 123) end
      assert_raise ArgumentError, fn -> Text.to_text(no_leaf_doc, leaf_text: no_leaf_doc) end
      assert_raise ArgumentError, fn -> Text.to_text(no_leaf_doc, block_separator: 123) end
      assert_raise ArgumentError, fn -> Text.to_text(no_leaf_doc, hard_break_text: nil) end
      assert_raise ArgumentError, fn -> Text.to_text(no_leaf_doc, hard_break_text: :br) end

      assert_raise ArgumentError, fn -> Text.plain_text(no_leaf_doc, leaf_text: :invalid) end
      assert_raise ArgumentError, fn -> Text.word_count(no_leaf_doc, leaf_text: 123) end
      assert_raise ArgumentError, fn -> Text.char_count(no_leaf_doc, hard_break_text: 99) end
      assert_raise ArgumentError, fn -> Text.stats(no_leaf_doc, block_separator: :sep) end

      assert_raise ArgumentError, fn ->
        Text.text_between(no_leaf_doc, 1, 5, leaf_text: 123)
      end

      assert_raise ArgumentError, fn ->
        Text.text_between(no_leaf_doc, 5, 5, leaf_text: 123)
      end

      assert_raise ArgumentError, fn ->
        Text.text_between(no_leaf_doc, 1, 5, block_separator: 123)
      end

      assert_raise ArgumentError, fn ->
        Text.text_between(no_leaf_doc, 1, 5, hard_break_text: nil)
      end

      assert_raise ArgumentError, fn ->
        Text.text_between(no_leaf_doc, 1, 5, "\n", 123)
      end
    end
  end

  describe "text_between/3,4,5" do
    test "supports keyword opts and positional args with UTF-16 positions" do
      schema = custom_leaf_schema()

      # <0><p><1>a(1) 😀(2) b(1) <hb>(1) c(1)</7></8>
      # <8><p><9>d(1) e(1)</11></12>
      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "a😀b"),
            Schema.node(schema, "hard_break"),
            Schema.text(schema, "c")
          ]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "de")])
        ])

      assert Text.text_between(doc, 1, 11) == "a😀b\nc\nde"
      assert Text.text_between(doc, 2, 6, hard_break_text: "|") == "😀b|"
      assert Text.text_between(doc, 1, 11, block_separator: " :: ") == "a😀b\nc :: de"
      assert Text.text_between(doc, 1, 11, " / ", "*") == "a😀b*c / de"
      assert Text.text_between(doc, 1, 11, nil) == "a😀b\ncde"

      assert Text.text_between(doc, 5, 5) == ""
      assert Text.text_between(doc, 7, 3) == ""
    end

    test "handles standalone text and leaf nodes" do
      schema = custom_leaf_schema()
      text_node = Schema.text(schema, "a😀b")
      assert Text.text_between(text_node, 1, 3) == "😀"
      assert Text.text_between(text_node, 3, 1) == ""

      mention = Schema.node(schema, "mention", %{"id" => "u1", "label" => "@bob"})
      assert Text.text_between(mention, 0, 1) == "@bob"
      assert Text.text_between(mention, 1, 2) == ""
      assert Text.text_between(mention, 0, 0) == ""
    end
  end

  describe "word_count/1,2" do
    test "counts words accurately across empty, whitespace, emoji, CJK, and :mode options" do
      schema = Basic.schema()
      empty_doc = Schema.node(schema, "doc", nil, [Schema.node(schema, "paragraph")])
      assert Text.word_count(empty_doc) == 0

      ws_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "   \t  ")]),
          Schema.node(schema, "paragraph", nil, [Schema.node(schema, "hard_break")])
        ])

      assert Text.word_count(ws_doc) == 0

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "😀 Guide 中文")]),
          Schema.node(schema, "code_block", nil, [Schema.text(schema, "a + b")])
        ])

      assert Text.word_count(doc) == 6
      assert Text.word_count(doc, mode: :alphanumeric) == 4
    end

    test "does not split NFD combining-mark words in :alphanumeric mode" do
      schema = Basic.schema()

      nfd_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "nai\u0308ve cafe\u0301 re\u0301sume\u0301")
          ])
        ])

      assert Text.word_count(nfd_doc, mode: :alphanumeric) == 3
      assert Text.word_count(nfd_doc, mode: :whitespace) == 3

      stray_mark_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "a \u0308 b")])
        ])

      assert Text.word_count(stray_mark_doc, mode: :alphanumeric) == 2
    end

    test "raises ArgumentError on invalid mode or non-Node" do
      schema = Basic.schema()
      doc = Schema.node(schema, "doc", nil, [Schema.node(schema, "paragraph")])
      assert_raise ArgumentError, fn -> Text.word_count(doc, mode: :unknown) end
      assert_raise ArgumentError, fn -> Text.word_count(:bad) end
    end
  end

  describe "char_count/1,2" do
    test "supports :graphemes, :codepoints, :utf16, :bytes, :non_whitespace, and :include_whitespace" do
      schema = Basic.schema()

      # "e\u0301 😀" -> 3 graphemes (é, space, 😀), 4 codepoints, 5 utf16 units, 8 bytes
      # Without whitespace: "e\u0301😀" -> 2 graphemes, 3 codepoints, 4 utf16 units, 7 bytes
      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "e\u0301 😀")])
        ])

      assert Text.char_count(doc) == 3
      assert Text.char_count(doc, unit: :graphemes) == 3
      assert Text.char_count(doc, unit: :codepoints) == 4
      assert Text.char_count(doc, unit: :utf16) == 5
      assert Text.char_count(doc, unit: :bytes) == 8
      assert Text.char_count(doc, include_whitespace: false) == 2
      assert Text.char_count(doc, unit: :non_whitespace) == 2
      assert Text.char_count(doc, mode: :non_whitespace) == 2
      assert Text.char_count(doc, unit: :utf16, include_whitespace: false) == 4
    end

    test "raises ArgumentError on invalid unit" do
      schema = Basic.schema()
      doc = Schema.node(schema, "doc", nil, [Schema.node(schema, "paragraph")])
      assert_raise ArgumentError, fn -> Text.char_count(doc, unit: :invalid) end
    end
  end

  describe "reading_time/1,2 and stats/1,2" do
    test "calculates reading time and stats consistently" do
      schema = Basic.schema()
      empty_doc = Schema.node(schema, "doc", nil, [Schema.node(schema, "paragraph")])

      assert Text.reading_time(empty_doc) == 0
      assert Text.reading_time(empty_doc, unit: :seconds) == 0

      assert Text.stats(empty_doc) == %{
               words: 0,
               chars: 0,
               codepoints: 0,
               graphemes: 0,
               utf16_chars: 0,
               non_whitespace_chars: 0,
               reading_time: 0,
               reading_time_minutes: 0,
               reading_time_seconds: 0
             }

      words_201 = Enum.map_join(1..201, " ", fn i -> "w#{i}" end)

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, words_201)])
        ])

      assert Text.reading_time(doc) == 2
      assert Text.reading_time(doc, wpm: 201) == 1
      assert Text.reading_time(doc, wpm: 100, unit: :seconds) == 121
      assert Text.reading_time(doc, wpm: 100, reading_unit: :seconds) == 121

      st = Text.stats(doc, wpm: 200)
      assert st.words == Text.word_count(doc)
      assert st.chars == Text.char_count(doc)
      assert st.graphemes == Text.char_count(doc, unit: :graphemes)
      assert st.codepoints == Text.char_count(doc, unit: :codepoints)
      assert st.utf16_chars == Text.char_count(doc, unit: :utf16)
      assert st.non_whitespace_chars == Text.char_count(doc, include_whitespace: false)
      assert st.reading_time == Text.reading_time(doc, wpm: 200)
      assert st.reading_time_minutes == st.reading_time
      assert st.reading_time_seconds == Text.reading_time(doc, wpm: 200, unit: :seconds)
    end

    test "raises ArgumentError on invalid wpm or unit" do
      schema = Basic.schema()
      doc = Schema.node(schema, "doc", nil, [Schema.node(schema, "paragraph")])

      assert_raise ArgumentError, fn -> Text.reading_time(doc, wpm: 0) end
      assert_raise ArgumentError, fn -> Text.reading_time(doc, wpm: -50) end
      assert_raise ArgumentError, fn -> Text.reading_time(doc, wpm: "200") end
      assert_raise ArgumentError, fn -> Text.reading_time(doc, unit: :hours) end
      assert_raise ArgumentError, fn -> Text.stats(doc, wpm: 0) end
    end

    test "raises ArgumentError on unknown option keys across all option-taking functions" do
      schema = Basic.schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hello")])
        ])

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Text.to_text(doc, block_seperator: " ")
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Text.plain_text(doc, hard_break: "\n")
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Text.text_between(doc, 0, 5, leaf_texts: "x")
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Text.word_count(doc, wpm: 200)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Text.char_count(doc, reading_unit: :seconds)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Text.reading_time(doc, include_whitespace: false)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Text.stats(doc, unit: :utf16)
      end

      assert_raise ArgumentError, ~r/Expected keyword options/, fn ->
        Text.to_text(doc, :not_a_list)
      end

      assert_raise ArgumentError, ~r/Expected keyword options/, fn ->
        Text.word_count(doc, :not_a_list)
      end

      assert_raise ArgumentError, ~r/Expected keyword options/, fn ->
        Text.char_count(doc, :not_a_list)
      end

      assert_raise ArgumentError, ~r/Expected keyword options/, fn ->
        Text.reading_time(doc, :not_a_list)
      end

      assert_raise ArgumentError, ~r/Expected keyword options/, fn ->
        Text.stats(doc, :not_a_list)
      end
    end
  end

  describe "property tests" do
    property "char_count and stats invariants hold for arbitrary Unicode documents" do
      schema = Basic.schema()

      chunk_gen =
        StreamData.one_of([
          StreamData.string(:ascii, min_length: 1, max_length: 12),
          StreamData.member_of(["😀", "🚀", "中文", "e\u0301", " ", "\t", "👋"])
        ])

      para_gen =
        StreamData.list_of(chunk_gen, min_length: 0, max_length: 6)
        |> StreamData.map(fn chunks ->
          str = Enum.join(chunks)

          children =
            if str == "" do
              []
            else
              [Schema.text(schema, str)]
            end

          Schema.node(schema, "paragraph", nil, children)
        end)

      doc_gen =
        StreamData.list_of(para_gen, min_length: 1, max_length: 5)
        |> StreamData.map(fn paras -> Schema.node(schema, "doc", nil, paras) end)

      check all(doc <- doc_gen) do
        plain = Text.to_text(doc)
        assert Text.char_count(doc, unit: :utf16) == Utf16.length(plain)
        assert Text.char_count(doc) >= Text.char_count(doc, include_whitespace: false)
        assert Text.char_count(doc, unit: :bytes) >= Text.char_count(doc, unit: :utf16)
        assert Text.char_count(doc, unit: :codepoints) >= Text.char_count(doc, unit: :graphemes)

        st = Text.stats(doc)
        assert st.words == Text.word_count(doc)
        assert st.chars == Text.char_count(doc)
        assert st.utf16_chars == Text.char_count(doc, unit: :utf16)
      end
    end
  end
end
