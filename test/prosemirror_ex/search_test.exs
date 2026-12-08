defmodule ProsemirrorEx.SearchTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ProsemirrorEx.Model.{Fragment, Node, ResolvedPos, Schema, Slice, Utf16}
  alias ProsemirrorEx.Schema.Basic
  alias ProsemirrorEx.Schema.List, as: SchemaList
  alias ProsemirrorEx.Search
  alias ProsemirrorEx.Search.{Query, Result}
  alias ProsemirrorEx.Transform
  alias ProsemirrorEx.Transform.{Mapping, Step, StepMap, TransformError}

  defp base_schema do
    Schema.new(%{
      "nodes" => Basic.nodes() |> SchemaList.add_list_nodes("paragraph block*", "block"),
      "marks" => Basic.marks()
    })
  end

  defp mention_schema do
    mention_spec = %{
      "inline" => true,
      "group" => "inline",
      "atom" => true,
      "attrs" => %{"id" => %{"default" => ""}, "label" => %{"default" => ""}},
      "leafText" => fn node -> node.attrs["label"] || "" end
    }

    Schema.new(%{
      "nodes" => Basic.nodes() ++ [{"mention", mention_spec}],
      "marks" => Basic.marks()
    })
  end

  defp p(schema, children) when is_list(children) do
    Schema.node(schema, "paragraph", nil, children)
  end

  defp p(schema, text) when is_binary(text) do
    if text == "" do
      Schema.node(schema, "paragraph", nil, [])
    else
      Schema.node(schema, "paragraph", nil, [Schema.text(schema, text)])
    end
  end

  describe "literal, case sensitivity, and bang variants" do
    test "find/2-3 and find!/2-3 support literal and case-sensitive search" do
      schema = base_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          p(schema, "Hello World"),
          p(schema, "hello Elixir hello")
        ])

      assert {:ok, [%Result{from: 1, to: 6, text: "Hello", match: nil} = m1, m2, m3]} =
               Search.find(doc, "hello")

      assert Search.find!(doc, "hello") == [m1, m2, m3]
      assert {m2.from, m2.to, m2.text} == {14, 19, "hello"}
      assert {m3.from, m3.to, m3.text} == {27, 32, "hello"}

      assert {:ok, [%Result{from: 14, to: 19}, %Result{from: 27, to: 32}]} =
               Search.find(doc, "hello", case_sensitive: true)
    end

    test "escapes regex metacharacters when regexp: false" do
      schema = base_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          p(schema, "price is $10.00 (a+b) [ok]? vs aab")
        ])

      assert {:ok, [m]} = Search.find(doc, "$10.00 (a+b) [ok]?", regexp: false)
      assert m.text == "$10.00 (a+b) [ok]?"
      assert Node.text_between(doc, m.from, m.to) == "$10.00 (a+b) [ok]?"
    end

    test "accepts pre-compiled Query struct" do
      schema = base_schema()
      doc = Schema.node(schema, "doc", nil, [p(schema, "alpha beta alpha")])

      {:ok, query} = Query.compile("ALPHA", case_sensitive: false, whole_word: true)
      {:ok, matches} = Search.find(doc, query)
      assert Enum.map(matches, & &1.text) == ["alpha", "alpha"]
    end
  end

  describe "whole_word and Unicode" do
    test "whole_word respects Unicode words, @mentions, and mark boundaries" do
      schema = base_schema()
      em = Schema.mark(schema, "em")

      doc =
        Schema.node(schema, "doc", nil, [
          p(schema, [
            Schema.text(schema, "foo "),
            Schema.text(schema, "bar", [em]),
            Schema.text(schema, " bazfoobar un café noir @bob! @bobby")
          ])
        ])

      assert {:ok, [%Result{from: 1, to: 4, text: "foo"}]} =
               Search.find(doc, "foo", whole_word: true)

      assert {:ok, [%Result{from: 5, to: 8, text: "bar"}]} =
               Search.find(doc, "bar", whole_word: true)

      assert {:ok, [%Result{text: "café"}]} =
               Search.find(doc, "café", whole_word: true)

      assert {:ok, [%Result{text: "@bob"}]} =
               Search.find(doc, "@bob", whole_word: true)

      # Combining mark prevents matching bare base letter as whole word
      comb_doc = Schema.node(schema, "doc", nil, [p(schema, "cafe\u0301")])
      assert Search.find(comb_doc, "cafe", whole_word: true) == {:ok, []}
    end

    test "whole_word handles combining marks (Mn, Mc, Me) at start and end for literal and regex queries" do
      schema = base_schema()

      # Nonspacing combining mark (Mn) at end of match
      comb_end = Schema.node(schema, "doc", nil, [p(schema, "cafe\u0301 cafe\u0301s cafe")])

      assert {:ok, [%Result{from: 14, to: 18, text: "cafe"}]} =
               Search.find(comb_end, "cafe", whole_word: true)

      assert {:ok, [%Result{from: 14, to: 18, text: "cafe"}]} =
               Search.find(comb_end, ~r/cafe/, whole_word: true)

      assert {:ok, [%Result{from: 14, to: 18, text: "cafe"}]} =
               Search.find(comb_end, "cafe", regexp: true, whole_word: true)

      assert {:ok, [%Result{from: 1, to: 6, text: "cafe\u0301"}]} =
               Search.find(comb_end, "cafe\u0301", whole_word: true)

      assert {:ok, [%Result{from: 1, to: 6, text: "cafe\u0301"}]} =
               Search.find(comb_end, ~r/cafe\p{M}/u, whole_word: true)

      # Nonspacing combining mark (Mn) at start of match
      comb_start = Schema.node(schema, "doc", nil, [p(schema, "a\u0301foo foo e\u0301")])

      assert {:ok, [%Result{from: 7, to: 10, text: "foo"}]} =
               Search.find(comb_start, "foo", whole_word: true)

      assert {:ok, [%Result{from: 7, to: 10, text: "foo"}]} =
               Search.find(comb_start, ~r/foo/, whole_word: true)

      assert Search.find(comb_start, "\u0301", whole_word: true) == {:ok, []}
      assert Search.find(comb_start, ~r/\x{0301}/u, whole_word: true) == {:ok, []}

      # Spacing combining mark (Mc) — Devanagari क + ा (U+0915 + U+093E)
      devanagari = Schema.node(schema, "doc", nil, [p(schema, "\u0915\u093E \u0915")])

      assert {:ok, [%Result{from: 4, to: 5, text: "\u0915"}]} =
               Search.find(devanagari, "\u0915", whole_word: true)

      assert {:ok, [%Result{from: 4, to: 5, text: "\u0915"}]} =
               Search.find(devanagari, ~r/\x{0915}/u, whole_word: true)

      assert {:ok, [%Result{from: 1, to: 3, text: "\u0915\u093E"}]} =
               Search.find(devanagari, "\u0915\u093E", whole_word: true)

      # Enclosing combining mark (Me) & Variation Selector-16 (Mn)
      keycap_doc = Schema.node(schema, "doc", nil, [p(schema, "1\u20E3 1\uFE0F\u20E3 1")])

      assert {:ok, [%Result{from: 8, to: 9, text: "1"}]} =
               Search.find(keycap_doc, "1", whole_word: true)

      assert {:ok, [%Result{from: 8, to: 9, text: "1"}]} =
               Search.find(keycap_doc, ~r/1/, whole_word: true)

      vs16_doc = Schema.node(schema, "doc", nil, [p(schema, "\u2764\uFE0F \u2764")])

      assert {:ok, [%Result{from: 4, to: 5, text: "\u2764"}]} =
               Search.find(vs16_doc, "\u2764", whole_word: true)

      assert {:ok, [%Result{from: 1, to: 3, text: "\u2764\uFE0F"}]} =
               Search.find(vs16_doc, "\u2764\uFE0F", whole_word: true)
    end

    test "whole_word handles combining marks across inline mark boundaries" do
      schema = base_schema()
      em = Schema.mark(schema, "em")
      strong = Schema.mark(schema, "strong")

      # Combining mark in a separate marked text node still blocks bare base match
      split_comb =
        Schema.node(schema, "doc", nil, [
          p(schema, [
            Schema.text(schema, "cafe"),
            Schema.text(schema, "\u0301", [em]),
            Schema.text(schema, " "),
            Schema.text(schema, "cafe", [strong])
          ])
        ])

      assert {:ok, [%Result{from: 7, to: 11, text: "cafe"}]} =
               Search.find(split_comb, "cafe", whole_word: true)

      assert {:ok, [%Result{from: 1, to: 6, text: "cafe\u0301"}]} =
               Search.find(split_comb, "cafe\u0301", whole_word: true)

      # Adjacent letters across mark boundary are still one word
      joined =
        Schema.node(schema, "doc", nil, [
          p(schema, [
            Schema.text(schema, "foo"),
            Schema.text(schema, "bar", [em])
          ])
        ])

      assert Search.find(joined, "foo", whole_word: true) == {:ok, []}
      assert Search.find(joined, "bar", whole_word: true) == {:ok, []}

      assert {:ok, [%Result{from: 1, to: 7, text: "foobar"}]} =
               Search.find(joined, "foobar", whole_word: true)
    end

    test "whole_word handles digits, underscores, connector punctuation, Unicode scripts, emoji, and ZWJ" do
      schema = base_schema()

      # Digits, ASCII underscore, and Unicode connector punctuation (\p{Pc})
      ident_doc =
        Schema.node(schema, "doc", nil, [
          p(schema, "foo_bar _foo foo_ foo1 1foo foo\u203Fbar foo\uFF3Fbar foo")
        ])

      assert {:ok, [%Result{text: "foo"}]} = Search.find(ident_doc, "foo", whole_word: true)
      assert {:ok, [%Result{text: "foo"}]} = Search.find(ident_doc, ~r/foo/, whole_word: true)

      # Unicode scripts (Greek, Cyrillic, CJK, Arabic harakat, Hebrew niqqud)
      scripts_doc =
        Schema.node(schema, "doc", nil, [
          p(
            schema,
            "αλφα αλφαβ привет приветик 日本語 日本語テスト ك\u062A\u064E\u0628\u064E ש\u05B8\u05C1לו\u05B9ם"
          )
        ])

      assert {:ok, [%Result{text: "αλφα"}]} = Search.find(scripts_doc, "αλφα", whole_word: true)

      assert {:ok, [%Result{text: "привет"}]} =
               Search.find(scripts_doc, "привет", whole_word: true)

      assert {:ok, [%Result{text: "日本語"}]} = Search.find(scripts_doc, "日本語", whole_word: true)
      assert Search.find(scripts_doc, "كت", whole_word: true) == {:ok, []}
      assert Search.find(scripts_doc, "ש", whole_word: true) == {:ok, []}

      # Astral emoji adjacent to words preserves exact UTF-16 offsets
      emoji_doc = Schema.node(schema, "doc", nil, [p(schema, "😀foo😀")])

      assert {:ok, [%Result{from: 3, to: 6, text: "foo"}]} =
               Search.find(emoji_doc, "foo", whole_word: true)

      # ZWJ sequences: full emoji matches, components do not split ZWJ, adjacent words still match
      family = "👨‍👩‍👧‍👦"
      zwj_doc = Schema.node(schema, "doc", nil, [p(schema, "hello #{family} world 👨")])

      assert {:ok, [%Result{text: ^family}]} = Search.find(zwj_doc, family, whole_word: true)

      assert {:ok, [%Result{from: 25, to: 27, text: "👨"}]} =
               Search.find(zwj_doc, "👨", whole_word: true)

      assert Search.find(zwj_doc, "👩", whole_word: true) == {:ok, []}
      assert Search.find(zwj_doc, "👦", whole_word: true) == {:ok, []}

      adj_zwj_doc = Schema.node(schema, "doc", nil, [p(schema, "foo#{family}bar foo\u200Dbar")])

      assert {:ok, [%Result{from: 1, to: 4, text: "foo"}]} =
               Search.find(adj_zwj_doc, "foo", whole_word: true)

      assert {:ok, [%Result{from: 15, to: 18, text: "bar"}]} =
               Search.find(adj_zwj_doc, "bar", whole_word: true)
    end

    test "whole_word preserves regex backtracking and overlapping literal restarts" do
      schema = base_schema()

      # Alternation backtracking & lazy quantifiers
      bt_doc = Schema.node(schema, "doc", nil, [p(schema, "foo foobar")])

      assert {:ok, [%Result{from: 1, to: 4, text: "foo"}]} =
               Search.find(bt_doc, ~r/fo|foo/, whole_word: true)

      assert {:ok,
              [
                %Result{from: 1, to: 4, text: "foo"},
                %Result{from: 5, to: 11, text: "foobar"}
              ]} = Search.find(bt_doc, ~r/f\w+?/, whole_word: true)

      # Overlapping literal where first candidate fails left boundary
      overlap_doc = Schema.node(schema, "doc", nil, [p(schema, "ba a a")])

      assert {:ok, [%Result{from: 4, to: 7, text: "a a"}]} =
               Search.find(overlap_doc, "a a", whole_word: true)
    end
  end

  describe "block boundaries, inline leaves, and root textblock" do
    test "never matches across separate blocks (paragraph, heading, blockquote, list, code_block)" do
      schema = base_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "foo")]),
          p(schema, "bar"),
          Schema.node(schema, "blockquote", nil, [p(schema, "foo")]),
          Schema.node(schema, "code_block", nil, [Schema.text(schema, "bar\nfoo")]),
          Schema.node(schema, "bullet_list", nil, [
            Schema.node(schema, "list_item", nil, [p(schema, "bar")])
          ])
        ])

      assert Search.find(doc, "foobar") == {:ok, []}
      assert Search.find(doc, ~r/foo\s*bar/, regexp: true) == {:ok, []}
      assert {:ok, [%Result{text: "bar\nfoo"}]} = Search.find(doc, ~r/bar\nfoo/, regexp: true)
    end

    test "handles root textblock document directly" do
      root_para_schema =
        Schema.new(%{
          "topNode" => "paragraph",
          "nodes" => Basic.nodes(),
          "marks" => Basic.marks()
        })

      doc =
        Schema.node(root_para_schema, "paragraph", nil, [
          Schema.text(root_para_schema, "root hello")
        ])

      assert {:ok, [%Result{from: 5, to: 10, text: "hello"}]} = Search.find(doc, "hello")
    end

    test "hard_break emits newline and image/mention emit U+FFFC with exact +1 doc offset" do
      schema = mention_schema()
      hb = Schema.node(schema, "hard_break")
      img = Schema.node(schema, "image", %{"src" => "https://example.com/a.png"})
      mention = Schema.node(schema, "mention", %{"id" => "u1", "label" => "@alice"})

      doc =
        Schema.node(schema, "doc", nil, [
          p(schema, [
            Schema.text(schema, "foo"),
            hb,
            Schema.text(schema, "bar"),
            img,
            Schema.text(schema, "baz "),
            mention,
            Schema.text(schema, " end")
          ])
        ])

      assert Search.find(doc, "foobar") == {:ok, []}
      assert Search.find(doc, "barbaz") == {:ok, []}

      assert {:ok, [%Result{from: 1, to: 8, text: "foo\nbar"}]} =
               Search.find(doc, ~r/foo\s+bar/, regexp: true)

      # "foo"(3) + hb(1) + "bar"(3) + img(1) = 8; content starts at 1 -> "baz" at 9..12
      assert {:ok, [%Result{from: 9, to: 12, text: "baz"}]} = Search.find(doc, "baz")

      # mention is at 13..14, " end" at 14..18 -> "end" at 15..18
      assert {:ok, [%Result{from: 15, to: 18, text: "end"}]} = Search.find(doc, "end")
      assert Node.text_between(doc, 15, 18) == "end"
    end

    test "handles exotic inline non-leaf container node" do
      inline_box_schema =
        Schema.new(%{
          "nodes" =>
            Basic.nodes() ++
              [
                {"chip", %{"inline" => true, "group" => "inline", "content" => "text*"}}
              ],
          "marks" => Basic.marks()
        })

      doc =
        Schema.node(inline_box_schema, "doc", nil, [
          p(inline_box_schema, [
            Schema.text(inline_box_schema, "pre "),
            Schema.node(inline_box_schema, "chip", nil, [Schema.text(inline_box_schema, "tag")]),
            Schema.text(inline_box_schema, " post")
          ])
        ])

      # "pre "(4) + open(1) = 5; content starts at 1 -> "tag" is at 6..9
      assert {:ok, [%Result{from: 6, to: 9, text: "tag"}]} = Search.find(doc, "tag")
      assert Node.text_between(doc, 6, 9) == "tag"
      # close(1) + " "(1) -> "post" starts at 11..15
      assert {:ok, [%Result{from: 11, to: 15, text: "post"}]} = Search.find(doc, "post")
      assert Node.text_between(doc, 11, 15) == "post"
    end

    test "supports :filter predicate to skip nodes" do
      schema = base_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          p(schema, "target in para"),
          Schema.node(schema, "code_block", nil, [Schema.text(schema, "target in code")])
        ])

      {:ok, matches} =
        Search.find(doc, "target", filter: fn node, _pos -> node.type.name != "code_block" end)

      assert length(matches) == 1
      assert hd(matches).from == 1
    end
  end

  describe "regex flags, captures, empty/zero-length, and ReDoS guards" do
    test "preserves %Regex{} :caseless flag unless :case_sensitive is explicitly passed" do
      schema = base_schema()
      doc = Schema.node(schema, "doc", nil, [p(schema, "Alpha alpha ALPHA")])

      assert length(Search.find!(doc, ~r/alpha/)) == 1
      assert length(Search.find!(doc, ~r/alpha/i)) == 3
      assert length(Search.find!(doc, ~r/alpha/, case_sensitive: false)) == 3
      assert length(Search.find!(doc, ~r/alpha/i, case_sensitive: true)) == 1
    end

    test "supports {:regexp, pattern} tuple and string regexp: true" do
      schema = base_schema()
      doc = Schema.node(schema, "doc", nil, [p(schema, "item-123 item-45")])

      {:ok, matches} = Search.find(doc, {:regexp, "item-(\\d+)"})
      assert Enum.map(matches, & &1.match) == [["item-123", "123"], ["item-45", "45"]]
    end

    test "handles empty queries, empty regexes, and zero-length matches without crashing or looping" do
      schema = base_schema()
      doc = Schema.node(schema, "doc", nil, [p(schema, "aba")])

      assert Search.find(doc, "") == {:ok, []}
      assert Search.find(doc, ~r//) == {:ok, []}
      assert Search.find(doc, ~r/(?:)/) == {:ok, []}
      assert Search.find(doc, "(?:)", regexp: true) == {:ok, []}
      assert Search.find(doc, ~r/z*/) == {:ok, []}
      assert Search.find(doc, ~r/(?=a)/) == {:ok, []}

      assert {:ok, [%Result{from: 1, to: 2, text: "a"}, %Result{from: 3, to: 4, text: "a"}]} =
               Search.find(doc, ~r/a*/)
    end

    test "handles optional capture groups ({-1, 0}) cleanly" do
      schema = base_schema()
      doc = Schema.node(schema, "doc", nil, [p(schema, "a b")])

      {:ok, [m_a, m_b]} = Search.find(doc, ~r/(a)|(b)/)
      assert m_a.match == ["a", "a"]
      assert m_b.match == ["b", "", "b"]

      {:ok, [m_trail]} = Search.find(doc, ~r/b(a)?/)
      assert m_trail.match == ["b"]
    end

    test "returns {:error, _} on invalid regex and ReDoS match_limit exceeded and bang variants raise ArgumentError" do
      schema = base_schema()
      doc = Schema.node(schema, "doc", nil, [p(schema, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaab")])

      assert {:error, _} = Search.find(doc, "[unclosed(", regexp: true)
      assert {:error, _} = Search.find(doc, {:regexp, "[unclosed("})

      assert {:error, _} =
               Search.find(doc, ~r/(a+)+$/, match_limit: 5_000, match_limit_recursion: 500)

      assert_raise ArgumentError, fn ->
        Search.find!(doc, "[unclosed(", regexp: true)
      end

      assert_raise ArgumentError, fn ->
        Search.find_next!(doc, "[unclosed(", 0, regexp: true)
      end

      assert_raise ArgumentError, fn ->
        Search.find_prev!(doc, "[unclosed(", nil, regexp: true)
      end
    end
  end

  describe "find_next, find_prev, and bang variants" do
    test "supports positional and keyword forms, nil defaults, and wrap: true" do
      schema = base_schema()
      doc = Schema.node(schema, "doc", nil, [p(schema, "one two one two one")])

      assert {:ok, %Result{from: 1, to: 4}} = Search.find_next(doc, "one")
      assert %Result{from: 1, to: 4} = Search.find_next!(doc, "one")
      assert {:ok, %Result{from: 9, to: 12}} = Search.find_next(doc, "one", 2)
      assert {:ok, %Result{from: 9, to: 12}} = Search.find_next(doc, "one", from: 2)
      assert {:ok, nil} == Search.find_next(doc, "one", 18)
      assert nil == Search.find_next!(doc, "one", 18)
      assert {:ok, %Result{from: 1, to: 4}} = Search.find_next(doc, "one", 18, wrap: true)
      assert {:ok, %Result{from: 1, to: 4}} = Search.find_next(doc, "one", from: 18, wrap: true)

      assert {:ok, %Result{from: 17, to: 20}} = Search.find_prev(doc, "one")
      assert %Result{from: 17, to: 20} = Search.find_prev!(doc, "one")
      assert {:ok, %Result{from: 9, to: 12}} = Search.find_prev(doc, "one", 15)
      assert {:ok, %Result{from: 9, to: 12}} = Search.find_prev(doc, "one", to: 15)
      assert {:ok, nil} == Search.find_prev(doc, "one", 2)
      assert nil == Search.find_prev!(doc, "one", 2)
      assert {:ok, %Result{from: 17, to: 20}} = Search.find_prev(doc, "one", 2, wrap: true)
      assert {:ok, %Result{from: 17, to: 20}} = Search.find_prev(doc, "one", to: 2, wrap: true)
    end

    test "clamps out-of-bounds and mid-surrogate :from / :to options cleanly" do
      schema = base_schema()
      doc = Schema.node(schema, "doc", nil, [p(schema, "😀hello😀")])

      assert {:ok, []} = Search.find(doc, "hello", from: 50, to: 100)
      assert {:ok, []} = Search.find(doc, "hello", from: 10, to: 2)
      assert {:ok, [%Result{from: 3, to: 8}]} = Search.find(doc, "hello", from: -10, to: 999)

      # Mid-surrogate from: 2 skips leading "😀" [1, 3), keeps "hello" [3, 8) and trailing "😀" [8, 10)
      assert {:ok, [%Result{from: 8, to: 10}]} = Search.find(doc, "😀", from: 2)
      assert {:ok, []} = Search.find(doc, "😀", from: 2, to: 8)
      assert {:ok, [%Result{from: 3, to: 8}]} = Search.find(doc, "hello", from: 2)
    end
  end

  describe "replace, replace_next, replace_all, and mark preservation" do
    test "preserves em, strong, and non-inclusive link marks at end of text, and strips inside code_block" do
      schema = base_schema()
      em = Schema.mark(schema, "em")
      strong = Schema.mark(schema, "strong")
      link = Schema.mark(schema, "link", %{"href" => "https://example.com"})

      doc =
        Schema.node(schema, "doc", nil, [
          p(schema, [
            Schema.text(schema, "plain "),
            Schema.text(schema, "foo", [em]),
            Schema.text(schema, " "),
            Schema.text(schema, "link foo", [link, strong])
          ]),
          Schema.node(schema, "code_block", nil, [Schema.text(schema, "code foo")])
        ])

      {:ok, tr} = Search.replace_all(doc, "foo", "BAR")
      assert :ok == Node.check(tr.doc)

      para = Node.child(tr.doc, 0)
      assert Node.child(para, 1).text == "BAR"
      assert Enum.map(Node.child(para, 1).marks, & &1.type.name) == ["em"]

      link_node = Node.child(para, 3)
      assert link_node.text == "link BAR"
      mark_names = link_node.marks |> Enum.map(& &1.type.name) |> Enum.sort()
      assert mark_names == ["link", "strong"]

      cb = Node.child(tr.doc, 1)
      assert Node.text_content(cb) == "code BAR"
      assert Node.child(cb, 0).marks == []
    end

    test "expands $&, $0, $1..$99, $$ for regex replacements unless literal: true" do
      schema = base_schema()
      doc = Schema.node(schema, "doc", nil, [p(schema, "id=42 id=7")])

      {:ok, tr_regex} = Search.replace_all(doc, ~r/id=(\d+)/, "[$&:$1:$$]")
      assert Node.text_content(tr_regex.doc) == "[id=42:42:$] [id=7:7:$]"

      {:ok, tr_lit_opt} = Search.replace_all(doc, ~r/id=(\d+)/, "$1-$$", literal: true)
      assert Node.text_content(tr_lit_opt.doc) == "$1-$$ $1-$$"

      doc_lit = Schema.node(schema, "doc", nil, [p(schema, "cost price")])
      {:ok, tr_lit} = Search.replace_all(doc_lit, "price", "$100 $$", regexp: false)
      assert Node.text_content(tr_lit.doc) == "cost $100 $$"
    end

    test "supports 1-arity replacement function, Node/Slice replacements, and empty string deletion" do
      schema = base_schema()
      em = Schema.mark(schema, "em")
      doc = Schema.node(schema, "doc", nil, [p(schema, "alpha remove beta")])

      {:ok, tr_fn} =
        Search.replace_next(doc, ~r/(\w+)/, fn %Result{text: t} -> String.upcase(t) end)

      assert Node.text_content(tr_fn.doc) == "ALPHA remove beta"

      {:ok, tr_del} = Search.replace_all(tr_fn, " remove", "")
      assert :ok == Node.check(tr_del.doc)
      assert Node.text_content(tr_del.doc) == "ALPHA beta"

      styled = Schema.text(schema, "BETA", [em])
      {:ok, [m_beta]} = Search.find(tr_del.doc, "beta")
      {:ok, tr_node} = Search.replace(tr_del, m_beta, styled)
      assert Node.text_content(tr_node.doc) == "ALPHA BETA"
      assert Node.range_has_mark(tr_node.doc, m_beta.from, m_beta.from + 4, em)

      slice = Slice.new(Fragment.from(Schema.text(schema, "GAMMA")), 0, 0)
      {:ok, tr_slice} = Search.replace(tr_node, {m_beta.from, m_beta.from + 4}, slice)
      assert Node.text_content(tr_slice.doc) == "ALPHA GAMMA"
    end

    test "bang variants return Transform or raise TransformError, and invalid ranges return {:error, _}" do
      schema = base_schema()
      doc = Schema.node(schema, "doc", nil, [p(schema, "a😀b")])

      assert %Transform{} = tr = Search.replace_next!(doc, "a", "A")
      assert Node.text_content(tr.doc) == "A😀b"

      assert %Transform{} = tr2 = Search.replace_all!(tr, "b", "B")
      assert Node.text_content(tr2.doc) == "A😀B"

      assert %Transform{} = tr3 = Search.replace!(tr2, {1, 2}, "X")
      assert Node.text_content(tr3.doc) == "X😀B"

      assert {:error, _} = Search.replace(doc, {-1, 2}, "x")
      assert {:error, _} = Search.replace(doc, {3, 2}, "x")
      assert {:error, _} = Search.replace(doc, {1, 99}, "x")
      # Mid-surrogate position inside "😀" [2, 4)
      assert {:error, _} = Search.replace(doc, {3, 4}, "x")

      assert_raise TransformError, fn ->
        Search.replace_all!(doc, "[unclosed(", "x", regexp: true)
      end
    end
  end

  describe "map_results" do
    test "tracks insertions, drops deletions/replacements, supports drop_modified, and recovers via undo mirror" do
      schema = base_schema()
      doc = Schema.node(schema, "doc", nil, [p(schema, "one two three")])

      {:ok, matches} = Search.find(doc, ~r/\w+/)
      assert Enum.map(matches, & &1.text) == ["one", "two", "three"]

      # Insert before "one" and at the end of "two"
      tr_ins =
        Transform.new(doc)
        |> Transform.insert(1, Schema.text(schema, ">> "))
        |> Transform.insert(11, Schema.text(schema, "!"))

      mapped_ins = Search.map_results(matches, tr_ins)

      assert Enum.map(mapped_ins, &Node.text_between(tr_ins.doc, &1.from, &1.to)) == [
               "one",
               "two",
               "three"
             ]

      # Delete "two" (at 5..8 in doc) and replace "one" (1..4) in place with "ONE"
      tr_del =
        Transform.new(doc)
        |> Transform.delete(5, 8)
        |> Transform.replace_with(1, 4, Schema.text(schema, "ONE"))

      mapped_del = Search.map_results(matches, tr_del)
      assert [%Result{text: "three"} = rem] = mapped_del
      assert Node.text_between(tr_del.doc, rem.from, rem.to) == "three"

      # Partial edit inside "three" (originally 9..14 -> delete "h" at 10..11)
      tr_partial = Transform.new(doc) |> Transform.delete(10, 11)
      kept_partial = Search.map_results(matches, tr_partial)
      assert length(kept_partial) == 3

      dropped_partial = Search.map_results(matches, tr_partial, drop_modified: true)
      assert Enum.map(dropped_partial, & &1.text) == ["one", "two"]

      # Undo with Mapping mirror recovers deleted match
      step_del = hd(Transform.steps(Transform.new(doc) |> Transform.delete(5, 8)))
      doc_after_del = Transform.new(doc) |> Transform.step(step_del) |> Map.fetch!(:doc)
      inv_step = Step.invert(step_del, doc)
      {:ok, step_result} = {:ok, Step.apply(inv_step, doc_after_del)}
      assert step_result.failed == nil

      undo_mapping =
        Mapping.new()
        |> Mapping.append_map(Step.step_map(step_del))
        |> Mapping.append_map(Step.step_map(inv_step), 0)

      recovered = Search.map_results(matches, undo_mapping)
      assert Enum.map(recovered, &{&1.from, &1.to}) == Enum.map(matches, &{&1.from, &1.to})
    end
  end

  describe "UTF-16 and property-based invariants" do
    test "handles surrogate pairs, ZWJ emoji, CJK, combining marks, and CRLF" do
      schema = base_schema()
      zwj = "👨‍👩‍👧‍👦"
      text = "e\u0301 #{zwj} 中文\r\n🚀 target 🎉"
      doc = Schema.node(schema, "doc", nil, [p(schema, text)])

      {:ok, [m]} = Search.find(doc, "target")
      expected_from = 1 + Utf16.length("e\u0301 #{zwj} 中文\r\n🚀 ")
      expected_to = expected_from + Utf16.length("target")
      assert {m.from, m.to} == {expected_from, expected_to}
      assert Node.text_between(doc, m.from, m.to) == "target"
    end

    property "all matches in random multi-block UTF-16 documents have exact positions and valid replace_all" do
      schema = base_schema()
      em = Schema.mark(schema, "em")
      link = Schema.mark(schema, "link", %{"href" => "https://example.com"})

      chunk_gen =
        StreamData.one_of([
          StreamData.constant({:text, "needle", []}),
          StreamData.constant({:text, "needle", [em]}),
          StreamData.constant({:text, "needle", [link]}),
          StreamData.constant({:text, "😀🚀", []}),
          StreamData.constant({:text, "中文", [em]}),
          StreamData.constant({:text, "alpha ", []}),
          StreamData.constant({:text, " beta", [link]}),
          StreamData.constant({:leaf, :hard_break}),
          StreamData.constant({:leaf, :image})
        ])

      para_gen = StreamData.list_of(chunk_gen, min_length: 1, max_length: 6)
      doc_gen = StreamData.list_of(para_gen, min_length: 1, max_length: 4)

      check all(paras <- doc_gen, max_runs: 40) do
        para_nodes =
          Enum.map(paras, fn chunks ->
            inline =
              Enum.map(chunks, fn
                {:text, txt, marks} ->
                  Schema.text(schema, txt, marks)

                {:leaf, :hard_break} ->
                  Schema.node(schema, "hard_break")

                {:leaf, :image} ->
                  Schema.node(schema, "image", %{"src" => "https://x.test/i.png"})
              end)

            p(schema, inline)
          end)

        doc = Schema.node(schema, "doc", nil, para_nodes)
        assert :ok == Node.check(doc)

        {:ok, matches} = Search.find(doc, "needle")

        for m <- matches do
          assert m.from < m.to
          assert Node.text_between(doc, m.from, m.to) == "needle"
          rpos = Node.resolve(doc, m.from)
          assert ResolvedPos.parent(rpos).type.name == "paragraph"
        end

        {:ok, tr} = Search.replace_all(doc, "needle", "FOUND_🎉")
        assert :ok == Node.check(tr.doc)
        assert Search.find(tr.doc, "needle") == {:ok, []}
        assert length(Search.find!(tr.doc, "FOUND_🎉")) == length(matches)
      end
    end
  end

  describe "M4c regression fixes (bounds, raw-byte regex, marks, extended whole_word, drop_modified, root filter)" do
    test "Fix 1: find_prev, find_next, and find reject non-integer :to/:from options" do
      schema = base_schema()
      doc = Schema.node(schema, "doc", nil, [p(schema, "one two three")])

      assert {:error, "Invalid search end position: :bad"} =
               Search.find_prev(doc, "one", :bad)

      assert {:error, "Invalid search end position: :bad"} =
               Search.find_prev(doc, "one", to: :bad)

      assert {:error, "Invalid search end position: \"end\""} =
               Search.find_prev(doc, "one", to: "end")

      assert {:error, "Invalid search start position: :bad"} =
               Search.find_prev(doc, "one", 10, from: :bad)

      assert {:error, "Invalid search start position: :bad"} =
               Search.find_next(doc, "one", :bad)

      assert {:error, "Invalid search start position: :bad"} =
               Search.find_next(doc, "one", from: :bad)

      assert {:error, "Invalid search end position: :bad"} =
               Search.find_next(doc, "one", 1, to: :bad)

      assert {:error, "Invalid search start position: :bad"} =
               Search.find(doc, "one", from: :bad)

      assert {:error, "Invalid search end position: :bad"} =
               Search.find(doc, "one", to: :bad)
    end

    test "Fix 2: rejects non-UTF-8 / raw-byte %Regex{} and invalid UTF-8 binary queries" do
      schema = base_schema()
      img = Schema.node(schema, "image", %{"src" => "https://example.com/a.png"})
      doc = Schema.node(schema, "doc", nil, [p(schema, [Schema.text(schema, "a😀b"), img])])

      for raw_byte <- [<<0x9F>>, <<0xF0>>, <<0xBC>>] do
        raw_regex = Regex.compile!(raw_byte, [])
        assert {:error, _} = Search.find(doc, raw_regex)
        assert {:error, _} = Search.replace_all(doc, raw_regex, "X")
        assert {:error, _} = Search.find(doc, raw_byte)
        assert {:error, _} = Search.find(doc, {:regexp, raw_byte})
      end

      # Valid ASCII pattern compiled without :unicode still recompiles safely with [:unicode, :ucp]
      non_uni_regex = Regex.compile!("a", [])
      assert {:ok, [%Result{from: 1, to: 2, text: "a"}]} = Search.find(doc, non_uni_regex)
    end

    test "Fix 3: validates :marks option in replace, replace_next, and replace_all" do
      schema = base_schema()
      em = Schema.mark(schema, "em")
      strong = Schema.mark(schema, "strong")
      doc = Schema.node(schema, "doc", nil, [p(schema, [Schema.text(schema, "one", [em])])])

      assert {:error, "Invalid marks option: :bad"} =
               Search.replace(doc, {1, 4}, "X", marks: :bad)

      assert {:error, "Invalid marks option: [:bad]"} =
               Search.replace(doc, {1, 4}, "X", marks: [:bad])

      assert {:error, "Invalid marks option: :bad"} =
               Search.replace(doc, {1, 4}, "", marks: :bad)

      assert {:error, "Invalid marks option: 123"} =
               Search.replace_next(doc, "one", "X", marks: 123)

      assert {:error, "Invalid marks option: :bad"} =
               Search.replace_all(doc, "missing", "X", marks: :bad)

      # Valid marks: [] clears marks; marks: [strong] replaces with explicit marks
      {:ok, tr_cleared} = Search.replace(doc, {1, 4}, "two", marks: [])
      assert Node.child(Node.child(tr_cleared.doc, 0), 0).marks == []

      {:ok, tr_strong} = Search.replace(doc, {1, 4}, "two", marks: [strong])
      assert Node.child(Node.child(tr_strong.doc, 0), 0).marks == [strong]
    end

    test "Fix 4: whole_word: true works on :extended regexes and inline (?x) with # comments" do
      schema = base_schema()
      doc = Schema.node(schema, "doc", nil, [p(schema, "someone one alone")])

      assert {:ok, [%Result{from: 9, to: 12, text: "one"}]} =
               Search.find(doc, ~r/one # comment/x, whole_word: true)

      assert {:ok, [%Result{from: 9, to: 12, text: "one"}]} =
               Search.find(doc, ~r/(?x)one # inline comment/, whole_word: true)

      assert {:ok, [%Result{from: 9, to: 12, text: "one"}]} =
               Search.find(doc, "(?x)one # string comment", regexp: true, whole_word: true)
    end

    test "Fix 5: map_results with drop_modified: true drops same-length interior edits and supports custom Mappable" do
      schema = base_schema()
      doc = Schema.node(schema, "doc", nil, [p(schema, "one two three")])
      {:ok, [m_one, m_two, m_three] = matches} = Search.find(doc, ~r/\w+/)

      # Same-length interior replacement: "two" [5, 8) -> "tWo"
      tr_same_len =
        Transform.new(doc) |> Transform.replace_with(6, 7, Schema.text(schema, "W"))

      assert [%Result{text: "one"}, %Result{text: "three"}] =
               Search.map_results(matches, tr_same_len, drop_modified: true)

      # Same-length replacement when drop_modified: false keeps the mapped result
      assert [%Result{text: "one"}, %Result{from: 5, to: 8}, %Result{text: "three"}] =
               Search.map_results(matches, tr_same_len, drop_modified: false)

      # Direct StepMap same-length interior edit
      step_map = StepMap.new([6, 1, 1])

      assert [%Result{text: "one"}, %Result{text: "three"}] =
               Search.map_results(matches, step_map, drop_modified: true)

      # Multi-step Transform: insert before "two", then same-length interior edit at shifted pos
      tr_shifted =
        Transform.new(doc)
        |> Transform.insert(1, Schema.text(schema, ">>"))
        |> Transform.replace_with(8, 9, Schema.text(schema, "W"))

      assert [%Result{from: 3, to: 6, text: "one"}, %Result{from: 11, to: 16, text: "three"}] =
               Search.map_results(matches, tr_shifted, drop_modified: true)

      # Adjacent boundary insertions at from/to do NOT count as modifying "two"
      tr_adj =
        Transform.new(doc)
        |> Transform.insert(5, Schema.text(schema, "["))
        |> Transform.insert(9, Schema.text(schema, "]"))

      assert [%Result{from: 6, to: 9, text: "two"}] =
               Search.map_results([m_two], tr_adj, drop_modified: true)

      # Undo with mirrored Mapping recovers match even when drop_modified: true
      step_del = hd(Transform.steps(Transform.new(doc) |> Transform.delete(5, 8)))
      doc_after_del = Transform.new(doc) |> Transform.step(step_del) |> Map.fetch!(:doc)
      inv_step = Step.invert(step_del, doc)
      assert Step.apply(inv_step, doc_after_del).failed == nil

      undo_mapping =
        Mapping.new()
        |> Mapping.append_map(Step.step_map(step_del))
        |> Mapping.append_map(Step.step_map(inv_step), 0)

      assert [%Result{from: 5, to: 8, text: "two"}] =
               Search.map_results([m_two], undo_mapping, drop_modified: true)

      # Mapping.slice respects active range [from, to) when checking modifications
      sliced_outside = Mapping.slice(tr_same_len.mapping, 0, 0)

      assert [%Result{from: 5, to: 8, text: "two"}] =
               Search.map_results([m_two], sliced_outside, drop_modified: true)

      # Inverted StepMap also detects same-length interior edit
      inv_map = StepMap.invert(StepMap.new([6, 1, 1]))

      assert [%Result{text: "one"}, %Result{text: "three"}] =
               Search.map_results(matches, inv_map, drop_modified: true)

      # Keep m_one and m_three explicit so there are no unused vars
      assert m_one.text == "one" and m_three.text == "three"
    end

    test "Fix 6: root textblock ignores invalid non-function :filter consistently with descendant scan" do
      root_para_schema =
        Schema.new(%{
          "topNode" => "paragraph",
          "nodes" => Basic.nodes(),
          "marks" => Basic.marks()
        })

      root_doc =
        Schema.node(root_para_schema, "paragraph", nil, [
          Schema.text(root_para_schema, "root hello")
        ])

      assert {:ok, [%Result{from: 5, to: 10, text: "hello"}]} =
               Search.find(root_doc, "hello", filter: :invalid_filter)
    end
  end

  describe "M4c Iteration 3 regression fixes (interleaved mirror undo, PCRE extended scanner, empty replace bounds, \\C)" do
    test "interleaved StepMap.empty / AddMarkStep and outside insert between mirrored delete and undo recover under drop_modified: true" do
      schema = base_schema()
      em = Schema.mark(schema, "em")
      doc = Schema.node(schema, "doc", nil, [p(schema, "one two three")])
      {:ok, [_m_one, m_two, _m_three]} = Search.find(doc, ~r/\w+/)

      step_del = hd(Transform.steps(Transform.new(doc) |> Transform.delete(5, 8)))
      doc1 = Transform.new(doc) |> Transform.step(step_del) |> Map.fetch!(:doc)
      inv_del = Step.invert(step_del, doc)

      # Case A1: delete(5, 8) + StepMap.empty() + invert(delete)
      m_undo_empty =
        Mapping.new()
        |> Mapping.append_map(Step.step_map(step_del))
        |> Mapping.append_map(StepMap.empty())
        |> Mapping.append_map(Step.step_map(inv_del), 0)

      assert [%Result{from: 5, to: 8, text: "two"}] =
               Search.map_results([m_two], m_undo_empty, drop_modified: true)

      # Case A2: real AddMarkStep interleaved between delete and invert
      step_mark = hd(Transform.steps(Transform.new(doc1) |> Transform.add_mark(1, 4, em)))

      m_undo_mark =
        Mapping.new()
        |> Mapping.append_map(Step.step_map(step_del))
        |> Mapping.append_map(Step.step_map(step_mark))
        |> Mapping.append_map(Step.step_map(inv_del), 0)

      assert [%Result{from: 5, to: 8, text: "two"}] =
               Search.map_results([m_two], m_undo_mark, drop_modified: true)

      # Case B: delete(5, 8) + outside insert(1, "XX") + mapped_invert(delete)
      step_ins_out =
        hd(Transform.steps(Transform.new(doc1) |> Transform.insert(1, Schema.text(schema, "XX"))))

      mapped_inv_out = Step.map(inv_del, Step.step_map(step_ins_out))

      m_undo_interleaved =
        Mapping.new()
        |> Mapping.append_map(Step.step_map(step_del))
        |> Mapping.append_map(Step.step_map(step_ins_out))
        |> Mapping.append_map(Step.step_map(mapped_inv_out), 0)

      assert [%Result{from: 7, to: 10, text: "two"}] =
               Search.map_results([m_two], m_undo_interleaved, drop_modified: true)

      # Case C: delete(5, 8) + insert(5, "X") at collapsed boundary + mapped_invert(delete)
      step_ins_5 =
        hd(Transform.steps(Transform.new(doc1) |> Transform.insert(5, Schema.text(schema, "X"))))

      mapped_inv_5 = Step.map(inv_del, Step.step_map(step_ins_5))

      m_undo_boundary_ins =
        Mapping.new()
        |> Mapping.append_map(Step.step_map(step_del))
        |> Mapping.append_map(Step.step_map(step_ins_5))
        |> Mapping.append_map(Step.step_map(mapped_inv_5), 0)

      assert [%Result{from: 6, to: 9, text: "two"}] =
               Search.map_results([m_two], m_undo_boundary_ins, drop_modified: true)
    end

    test "genuine unmirrored interior edits before, during partial mirror, or after mirrored undo are still dropped" do
      schema = base_schema()
      doc = Schema.node(schema, "doc", nil, [p(schema, "one two three")])
      {:ok, [_m_one, m_two, _m_three]} = Search.find(doc, ~r/\w+/)

      # 1. Mirrored interior insert + unmirrored interior replacement + mirrored undo -> dropped
      step_ins_mid =
        hd(Transform.steps(Transform.new(doc) |> Transform.insert(7, Schema.text(schema, "A"))))

      doc_mid = Transform.new(doc) |> Transform.step(step_ins_mid) |> Map.fetch!(:doc)

      step_rep_mid =
        hd(
          Transform.steps(
            Transform.new(doc_mid)
            |> Transform.replace_with(6, 7, Schema.text(schema, "Q"))
          )
        )

      inv_ins_mid = Step.invert(step_ins_mid, doc)

      m_interior_during =
        Mapping.new()
        |> Mapping.append_map(Step.step_map(step_ins_mid))
        |> Mapping.append_map(Step.step_map(step_rep_mid))
        |> Mapping.append_map(Step.step_map(inv_ins_mid), 0)

      assert [] = Search.map_results([m_two], m_interior_during, drop_modified: true)

      # 2. Partial mirrored delete ("tw") + unmirrored edit of remaining "o" + mirrored undo -> dropped
      step_part_del = hd(Transform.steps(Transform.new(doc) |> Transform.delete(5, 7)))
      doc_part = Transform.new(doc) |> Transform.step(step_part_del) |> Map.fetch!(:doc)

      step_rep_rem =
        hd(
          Transform.steps(
            Transform.new(doc_part)
            |> Transform.replace_with(5, 6, Schema.text(schema, "O"))
          )
        )

      inv_part_del = Step.invert(step_part_del, doc)

      m_partial_mirror =
        Mapping.new()
        |> Mapping.append_map(Step.step_map(step_part_del))
        |> Mapping.append_map(Step.step_map(step_rep_rem))
        |> Mapping.append_map(Step.step_map(inv_part_del), 0)

      assert [] = Search.map_results([m_two], m_partial_mirror, drop_modified: true)

      # 3. Delete + outside insert + mirrored undo + unmirrored interior edit after undo -> dropped
      step_del = hd(Transform.steps(Transform.new(doc) |> Transform.delete(5, 8)))
      doc1 = Transform.new(doc) |> Transform.step(step_del) |> Map.fetch!(:doc)

      step_ins_out =
        hd(Transform.steps(Transform.new(doc1) |> Transform.insert(1, Schema.text(schema, "XX"))))

      doc2 = Transform.new(doc1) |> Transform.step(step_ins_out) |> Map.fetch!(:doc)
      mapped_inv = Step.map(Step.invert(step_del, doc), Step.step_map(step_ins_out))
      doc3 = Transform.new(doc2) |> Transform.step(mapped_inv) |> Map.fetch!(:doc)

      step_after =
        hd(
          Transform.steps(
            Transform.new(doc3)
            |> Transform.replace_with(8, 9, Schema.text(schema, "W"))
          )
        )

      m_after =
        Mapping.new()
        |> Mapping.append_map(Step.step_map(step_del))
        |> Mapping.append_map(Step.step_map(step_ins_out))
        |> Mapping.append_map(Step.step_map(mapped_inv), 0)
        |> Mapping.append_map(Step.step_map(step_after))

      assert [] = Search.map_results([m_two], m_after, drop_modified: true)

      # 4. Unmirrored edit before mirrored delete/undo -> dropped
      step_before =
        hd(
          Transform.steps(
            Transform.new(doc)
            |> Transform.replace_with(6, 7, Schema.text(schema, "W"))
          )
        )

      doc_b1 = Transform.new(doc) |> Transform.step(step_before) |> Map.fetch!(:doc)
      step_b_del = hd(Transform.steps(Transform.new(doc_b1) |> Transform.delete(5, 8)))
      inv_b_del = Step.invert(step_b_del, doc_b1)

      m_before =
        Mapping.new()
        |> Mapping.append_map(Step.step_map(step_before))
        |> Mapping.append_map(Step.step_map(step_b_del))
        |> Mapping.append_map(Step.step_map(inv_b_del), 1)

      assert [] = Search.map_results([m_two], m_before, drop_modified: true)
    end

    test "Query.extended_mode? handles (?x-i), # (?-x) comments, toggles, (?-x) under :extended, escapes, and scoped groups" do
      schema = base_schema()
      doc = Schema.node(schema, "doc", nil, [p(schema, "someone one alone")])

      assert {:ok, [%Result{from: 9, to: 12, text: "one"}]} =
               Search.find(doc, ~r/(?x-i)one # comment/, whole_word: true)

      assert {:ok, [%Result{from: 9, to: 12, text: "one"}]} =
               Search.find(doc, ~r/(?x)one # (?-x) in comment/, whole_word: true)

      re_toggle = Regex.compile!("(?x)one # c1\n(?-x)alone(?x)# c2")
      assert {:ok, []} = Search.find(doc, re_toggle, whole_word: true)

      joined_doc = Schema.node(schema, "doc", nil, [p(schema, "x onealone y")])

      assert {:ok, [%Result{from: 3, to: 11, text: "onealone"}]} =
               Search.find(joined_doc, re_toggle, whole_word: true)

      re_neg_x = Regex.compile!("(?-x)one", [:extended])

      assert {:ok, [%Result{from: 9, to: 12, text: "one"}]} =
               Search.find(doc, re_neg_x, whole_word: true)

      assert {:ok, [%Result{from: 9, to: 12, text: "one"}]} =
               Search.find(doc, ~r/(?x)(?-x:one) # trailing comment/, whole_word: true)

      re_scoped = Regex.compile!("(?:(?x)one # scoped\n)")

      assert {:ok, [%Result{from: 9, to: 12, text: "one"}]} =
               Search.find(doc, re_scoped, whole_word: true)

      bs_hash_doc = Schema.node(schema, "doc", nil, [p(schema, "one\\")])

      assert {:ok, [%Result{from: 1, to: 5, text: "one\\"}]} =
               Search.find(bs_hash_doc, ~r/(?x)one\\# comment/, whole_word: true)

      hash_doc = Schema.node(schema, "doc", nil, [p(schema, "one#one")])

      assert {:ok, [%Result{from: 1, to: 8, text: "one#one"}]} =
               Search.find(hash_doc, ~r/(?x)one\#(?-x)one/, whole_word: true)

      comment_doc = Schema.node(schema, "doc", nil, [p(schema, "one # literal")])

      assert {:ok, [%Result{from: 1, to: 14, text: "one # literal"}]} =
               Search.find(comment_doc, ~r/(?# (?x )one # literal/, whole_word: false)

      assert {:ok, [%Result{from: 9, to: 12, text: "one"}]} =
               Search.find(doc, ~r/(?# (?x )one/, whole_word: true)

      assert {:ok, [%Result{from: 9, to: 12, text: "one"}]} =
               Search.find(doc, ~r/\Q(?x)\Eone|one/, whole_word: true)

      assert {:ok, [%Result{from: 9, to: 12, text: "one"}]} =
               Search.find(doc, ~r/[a(?x)]?one/, whole_word: true)
    end

    test "replace_next and replace_all validate :from and :to bounds even on empty queries" do
      schema = base_schema()
      doc = Schema.node(schema, "doc", nil, [p(schema, "hello")])

      assert {:error, "Invalid search start position: :bad"} =
               Search.replace_next(doc, "", "X", from: :bad)

      assert {:error, "Invalid search end position: :bad"} =
               Search.replace_next(doc, "", "X", to: :bad)

      assert {:error, "Invalid search start position: :bad"} =
               Search.replace_all(doc, "", "X", from: :bad)

      assert {:error, "Invalid search end position: :bad"} =
               Search.replace_all(doc, "", "X", to: :bad)
    end

    test "rejects unescaped \\C byte-match escape while allowing escaped \\\\C, comments, and literal queries" do
      schema = base_schema()
      emoji_doc = Schema.node(schema, "doc", nil, [p(schema, "a😀b")])

      assert {:error, _} = Search.find(emoji_doc, Regex.compile!("\\C", []))
      assert {:error, _} = Search.find(emoji_doc, Regex.compile!("a\\Cb", [:unicode, :ucp]))
      assert {:error, _} = Search.find(emoji_doc, "\\C", regexp: true)
      assert {:error, _} = Search.find(emoji_doc, {:regexp, "\\C"})
      assert {:error, _} = Search.find(emoji_doc, Regex.compile!("(?x)a # comment\n\\C"))
      assert {:error, _} = Search.replace_all(emoji_doc, "\\C", "X", regexp: true)

      # Escaped backslash + C, literal search, comments, \Q..\E, and \cC are still valid
      bs_doc = Schema.node(schema, "doc", nil, [p(schema, "foo \\C bar")])

      assert {:ok, [%Result{from: 5, to: 7, text: "\\C"}]} =
               Search.find(bs_doc, "\\\\C", regexp: true)

      assert {:ok, [%Result{from: 5, to: 7, text: "\\C"}]} =
               Search.find(bs_doc, "\\C", regexp: false)

      assert {:ok, [%Result{from: 5, to: 7, text: "\\C"}]} =
               Search.find(bs_doc, ~r/\Q\C\E/)

      one_doc = Schema.node(schema, "doc", nil, [p(schema, "one")])

      assert {:ok, [%Result{from: 1, to: 4, text: "one"}]} =
               Search.find(one_doc, ~r/(?x)one # \C in comment/)

      assert {:ok, [%Result{from: 1, to: 4, text: "one"}]} =
               Search.find(one_doc, ~r/(?# \C )one/)

      ctrl_doc = Schema.node(schema, "doc", nil, [p(schema, "a\x03b")])
      assert {:ok, [%Result{from: 2, to: 3, text: "\x03"}]} = Search.find(ctrl_doc, ~r/\cC/)
    end
  end

  describe "refc binary leak prevention and option validation" do
    test "Search.find/3 detaches Result.text and regex captures from large block binaries" do
      schema = base_schema()
      padding = String.duplicate("a", 100_000)
      doc = Schema.node(schema, "doc", nil, [p(schema, padding <> " needle_42 " <> padding)])

      {:ok, [lit_res]} = Search.find(doc, "needle_42")
      assert lit_res.text == "needle_42"
      assert :binary.referenced_byte_size(lit_res.text) < 1_000

      {:ok, [rx_res]} = Search.find(doc, ~r/(needle)_(\d+)/)
      assert rx_res.text == "needle_42"
      assert rx_res.match == ["needle_42", "needle", "42"]
      assert :binary.referenced_byte_size(rx_res.text) < 1_000

      for cap <- rx_res.match do
        assert :binary.referenced_byte_size(cap) < 1_000
      end
    end

    test "fails fast with ArgumentError on unknown keyword options" do
      schema = base_schema()
      doc = Schema.node(schema, "doc", nil, [p(schema, "hello world")])

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Search.find(doc, "hello", case_sensitve: true)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Search.find_next(doc, "hello", 0, wrap_around: true)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Search.find_prev(doc, "hello", nil, unknown_opt: true)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Search.replace(doc, {1, 6}, "hi", unknown_opt: true)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Search.replace_next(doc, "hello", "hi", unknown_opt: true)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Search.replace_all(doc, "hello", "hi", case_sensitve: true)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Search.map_results([], Mapping.new(), unknown_opt: true)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Query.compile("hello", bad_opt: 1)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Query.compile(~r/hello/, bad_opt: 1)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Query.compile({:regexp, "hello"}, bad_opt: 1)
      end

      {:ok, compiled} = Query.compile("hello")

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Query.compile(compiled, bad_opt: 1)
      end

      assert_raise ArgumentError, fn ->
        struct!(Result, from: 1, to: 4)
      end
    end
  end

  describe "H8 & H5: time budget, early-exit navigation, and UTF-8 replacement validation" do
    test "enforces document-wide :max_time_ms budget across textblocks" do
      schema = base_schema()

      paragraphs = Enum.map(1..20, fn i -> p(schema, "paragraph #{i} content") end)
      doc = Schema.node(schema, "doc", nil, paragraphs)

      slow_filter = fn node, _pos ->
        if node.type.name == "paragraph", do: Process.sleep(4)
        true
      end

      assert {:error, "Search exceeded time limit"} =
               Search.find(doc, "paragraph", filter: slow_filter, max_time_ms: 10)

      assert {:error, "Search exceeded time limit"} =
               Search.find_next(doc, "nonexistent", 0, filter: slow_filter, max_time_ms: 10)

      assert {:error, "Search exceeded time limit"} =
               Search.find_prev(doc, "nonexistent", nil, filter: slow_filter, max_time_ms: 10)

      assert {:error, _} = Search.find(doc, "paragraph", max_time_ms: 0)
      assert {:error, _} = Search.find(doc, "paragraph", max_time_ms: -5)
      assert {:ok, results} = Search.find(doc, "paragraph", max_time_ms: :infinity)
      assert length(results) == 20
    end

    test "find_next short-circuits on first matching textblock and find_prev scans in reverse" do
      schema = base_schema()

      paragraphs =
        [p(schema, "first needle")] ++
          Enum.map(2..49, fn i -> p(schema, "filler #{i}") end) ++
          [p(schema, "last needle")]

      doc = Schema.node(schema, "doc", nil, paragraphs)

      # find_next visits only the first paragraph and halts immediately
      Process.put(:visited_next, 0)

      next_filter = fn node, _pos ->
        if node.type.name == "paragraph" do
          Process.put(:visited_next, Process.get(:visited_next) + 1)
        end

        true
      end

      assert {:ok, %Result{from: 7, to: 13, text: "needle"}} =
               Search.find_next(doc, "needle", 0, filter: next_filter)

      assert Process.get(:visited_next) == 1

      # find_prev scans from the end, visits only paragraph 50, and halts immediately
      Process.put(:visited_prev, 0)

      prev_filter = fn node, _pos ->
        if node.type.name == "paragraph" do
          Process.put(:visited_prev, Process.get(:visited_prev) + 1)
        end

        true
      end

      assert {:ok, %Result{text: "needle"} = last_res} =
               Search.find_prev(doc, "needle", nil, filter: prev_filter)

      assert Process.get(:visited_prev) == 1
      assert Node.text_between(doc, last_res.from, last_res.to) == "needle"
      assert last_res.from > 400

      # find_prev respects container-level :filter skipping nested blocks
      nested_doc =
        Schema.node(schema, "doc", nil, [
          p(schema, "keep target"),
          Schema.node(schema, "blockquote", nil, [p(schema, "quoted target")])
        ])

      skip_bq = fn node, _pos -> node.type.name != "blockquote" end

      assert {:ok, %Result{from: 6, to: 12, text: "target"}} =
               Search.find_prev(nested_doc, "target", nil, filter: skip_bq)
    end

    test "replace/4, replace_next/4, and replace_all/4 reject invalid UTF-8 replacement strings" do
      schema = base_schema()
      doc = Schema.node(schema, "doc", nil, [p(schema, "hello world")])
      bad_utf8 = <<0xFF, 0xFE>>

      assert {:error, "Invalid UTF-8 in replacement string"} =
               Search.replace(doc, {1, 6}, bad_utf8)

      assert {:error, "Invalid UTF-8 in replacement string"} =
               Search.replace(doc, {1, 6}, fn _res -> bad_utf8 end)

      assert {:error, "Invalid UTF-8 in replacement string"} =
               Search.replace_next(doc, "hello", bad_utf8)

      assert {:error, "Invalid UTF-8 in replacement string"} =
               Search.replace_all(doc, "hello", bad_utf8)
    end
  end
end
