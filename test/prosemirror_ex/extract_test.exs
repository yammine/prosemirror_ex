defmodule ProsemirrorEx.ExtractTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ProsemirrorEx.Extract
  alias ProsemirrorEx.Model.{Node, ResolvedPos, Schema}
  alias ProsemirrorEx.Schema.{Basic, List, Tiptap}
  alias ProsemirrorEx.Text
  alias ProsemirrorEx.Transform
  alias ProsemirrorEx.Transform.Mapping

  defp rich_schema do
    Schema.new(%{
      "nodes" => [
        {"doc", %{"content" => "block+"}},
        {"paragraph", %{"content" => "inline*", "group" => "block"}},
        {"blockquote", %{"content" => "block+", "group" => "block"}},
        {"heading",
         %{
           "attrs" => %{"level" => %{"default" => 1, "validate" => "number"}},
           "content" => "inline*",
           "group" => "block"
         }},
        {"text", %{"group" => "inline"}},
        {"hard_break", %{"inline" => true, "group" => "inline", "linebreakReplacement" => true}},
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
           "attrs" => %{
             "id" => %{"default" => ""},
             "label" => %{"default" => ""},
             "href" => %{"default" => nil}
           },
           "leafText" => fn node -> node.attrs["label"] end
         }}
      ],
      "marks" => [
        {"em", %{}},
        {"strong", %{}},
        {"code", %{}},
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
  end

  defp mark_mention_schema do
    Schema.new(%{
      "nodes" => [
        {"doc", %{"content" => "block+"}},
        {"paragraph", %{"content" => "inline*", "group" => "block"}},
        {"text", %{"group" => "inline"}},
        {"tag_node",
         %{
           "inline" => true,
           "group" => "inline",
           "atom" => true,
           "attrs" => %{
             "id" => %{"default" => ""},
             "label" => %{"default" => ""},
             "href" => %{"default" => nil}
           },
           "leafText" => fn node -> node.attrs["label"] end
         }}
      ],
      "marks" => [
        {"mention",
         %{
           "attrs" => %{
             "id" => %{"default" => ""},
             "label" => %{"default" => ""},
             "href" => %{"default" => nil}
           }
         }}
      ]
    })
  end

  describe "headings/1,2 and toc/1,2" do
    test "extracts ordered headings with exact UTF-16 positions, inline text, and collision-free slugs" do
      schema = rich_schema()
      em = Schema.mark(schema, "em")

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "a😀b")]),
          Schema.node(schema, "heading", %{"level" => 1}, [
            Schema.text(schema, "Intro "),
            Schema.text(schema, "Note", [em]),
            Schema.text(schema, " "),
            Schema.node(schema, "mention", %{"id" => "u1", "label" => "@alice"})
          ]),
          Schema.node(schema, "blockquote", nil, [
            Schema.node(schema, "heading", %{"level" => 2}, [
              Schema.text(schema, "Intro Note @alice")
            ])
          ]),
          Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "Foo")]),
          Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "Foo 2")]),
          Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "Foo")]),
          Schema.node(schema, "heading", %{"level" => 3}, [Schema.text(schema, "😀🚀")])
        ])

      entries = Extract.headings(doc)
      assert Extract.toc(doc) == entries
      assert length(entries) == 6

      assert Enum.map(entries, & &1.level) == [1, 2, 2, 2, 2, 3]

      assert Enum.map(entries, & &1.text) == [
               "Intro Note @alice",
               "Intro Note @alice",
               "Foo",
               "Foo 2",
               "Foo",
               "😀🚀"
             ]

      # "Foo", "Foo 2", duplicate "Foo" -> "foo", "foo-2", "foo-3" (no collision!)
      assert Enum.map(entries, & &1.slug) == [
               "intro-note-alice",
               "intro-note-alice-2",
               "foo",
               "foo-2",
               "foo-3",
               "section"
             ]

      for entry <- entries do
        found = Node.node_at(doc, entry.from)
        assert found.type.name == "heading"
        assert entry.to == entry.from + Node.node_size(found)
        assert entry.attrs["level"] == entry.level
        refute Map.has_key?(entry, :pos)
      end

      positions = Enum.map(entries, & &1.from)
      assert positions == Enum.sort(positions)
      assert Enum.uniq(positions) == positions
    end

    test "supports filtering options, custom slug_fn, unique_slugs: false, and nested: true" do
      schema = Basic.schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "One")]),
          Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "Two")]),
          Schema.node(schema, "heading", %{"level" => 3}, [Schema.text(schema, "Three")]),
          Schema.node(schema, "heading", %{"level" => 2}),
          Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "Two")]),
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "End")])
        ])

      assert Enum.map(Extract.headings(doc, min_level: 2, max_level: 3), & &1.text) == [
               "Two",
               "Three",
               "",
               "Two"
             ]

      assert Enum.map(Extract.headings(doc, levels: [1, 3]), & &1.text) == [
               "One",
               "Three",
               "End"
             ]

      assert Enum.map(Extract.headings(doc, include_empty: false), & &1.text) == [
               "One",
               "Two",
               "Three",
               "Two",
               "End"
             ]

      assert Enum.map(
               Extract.headings(doc,
                 include_empty: false,
                 unique_slugs: false,
                 slug_fn: &String.upcase/1
               ),
               & &1.slug
             ) == ["ONE", "TWO", "THREE", "TWO", "END"]

      nested = Extract.toc(doc, include_empty: false, nested: true)
      assert Enum.map(nested, & &1.text) == ["One", "End"]
      [one, _end] = nested
      assert Enum.map(one.children, & &1.text) == ["Two", "Two"]
      [two_a, two_b] = one.children
      assert Enum.map(two_a.children, & &1.text) == ["Three"]
      assert two_b.children == []
    end

    test "handles non-h1 root and skipped levels in nested TOC" do
      schema = Basic.schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "Pre")]),
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Main")]),
          Schema.node(schema, "heading", %{"level" => 3}, [Schema.text(schema, "Sub3")]),
          Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "Sub2")])
        ])

      nested = Extract.toc(doc, nested: true)
      assert Enum.map(nested, & &1.text) == ["Pre", "Main"]
      [pre, main] = nested
      assert pre.children == []
      assert Enum.map(main.children, & &1.text) == ["Sub3", "Sub2"]
    end

    test "preserves level <= 0 headings in nested TOC when enabled via :min_level or :levels" do
      schema = Basic.schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => -1}, [Schema.text(schema, "Super")]),
          Schema.node(schema, "heading", %{"level" => 0}, [Schema.text(schema, "Title")]),
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Sec 1")]),
          Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "Sub 1")]),
          Schema.node(schema, "heading", %{"level" => 0}, [Schema.text(schema, "Part 2")]),
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Sec 2")])
        ])

      nested_zero = Extract.toc(doc, min_level: 0, nested: true)
      assert Enum.map(nested_zero, &{&1.level, &1.text}) == [{0, "Title"}, {0, "Part 2"}]
      [title, part2] = nested_zero
      assert Enum.map(title.children, &{&1.level, &1.text}) == [{1, "Sec 1"}]
      [sec1] = title.children
      assert Enum.map(sec1.children, &{&1.level, &1.text}) == [{2, "Sub 1"}]
      assert Enum.map(part2.children, &{&1.level, &1.text}) == [{1, "Sec 2"}]

      nested_neg = Extract.toc(doc, levels: [-1, 0, 1], nested: true)
      assert [%{level: -1, text: "Super", children: super_children}] = nested_neg
      assert Enum.map(super_children, &{&1.level, &1.text}) == [{0, "Title"}, {0, "Part 2"}]
    end

    test "preserves NFD combining marks inside generated heading slugs" do
      schema = Basic.schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 1}, [
            Schema.text(schema, "Nai\u0308ve Cafe\u0301")
          ])
        ])

      assert [%{slug: "nai\u0308ve-cafe\u0301"}] = Extract.headings(doc)
    end
  end

  describe "marks/2,3 and links/1,2" do
    test "coalesces contiguous siblings sharing equal marks and flushes at parent boundaries" do
      schema = rich_schema()
      strong = Schema.mark(schema, "strong")
      em = Schema.mark(schema, "em")
      link_a = Schema.mark(schema, "link", %{"href" => "https://a.test", "title" => "A"})
      link_b = Schema.mark(schema, "link", %{"href" => "https://b.test", "title" => nil})

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "Hello ", [link_a]),
            Schema.text(schema, "world", [link_a, strong]),
            Schema.text(schema, "!", [link_a]),
            Schema.text(schema, " "),
            Schema.text(schema, "B1", [link_b]),
            Schema.text(schema, "B2", [link_a])
          ]),
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "Next", [link_a])
          ])
        ])

      links = Extract.links(doc)
      assert length(links) == 4

      assert Enum.map(links, & &1.text) == ["Hello world!", "B1", "B2", "Next"]

      assert Enum.map(links, & &1.href) == [
               "https://a.test",
               "https://b.test",
               "https://a.test",
               "https://a.test"
             ]

      assert Enum.map(links, & &1.title) == ["A", nil, "A", "A"]

      for l <- links do
        assert Node.text_between(doc, l.from, l.to) == l.text
        assert Node.range_has_mark(doc, l.from, l.to, schema.marks["link"])
      end

      # With coalesce: false, each sibling node is emitted separately
      uncoalesced = Extract.links(doc, coalesce: false)
      assert Enum.map(uncoalesced, & &1.text) == ["Hello ", "world", "!", "B1", "B2", "Next"]

      # Matchers: MarkType, list of names, predicate
      assert length(Extract.marks(doc, schema.marks["strong"])) == 1
      assert Extract.marks(doc, ["em"]) == []
      assert length(Extract.marks(doc, fn m -> m.type.name == "strong" end)) == 1
      assert em.type.name == "em"
    end

    test "handles overlapping marks and marked inline leaf nodes in document order" do
      schema = rich_schema()
      em = Schema.mark(schema, "em")
      strong = Schema.mark(schema, "strong")
      link = Schema.mark(schema, "link", %{"href" => "https://ex.test"})

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "outer ", [em]),
            Schema.text(schema, "both", [em, strong]),
            Schema.text(schema, " tail", [em])
          ]),
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "Ping ", [link]),
            Schema.node(schema, "mention", %{"id" => "u1", "label" => "@alice"}, nil, [link])
          ])
        ])

      spans = Extract.marks(doc, ["em", "strong"])

      assert Enum.map(spans, &{&1.type, &1.text, &1.from, &1.to}) == [
               {"em", "outer both tail", 1, 16},
               {"strong", "both", 7, 11}
             ]

      [link_entry] = Extract.links(doc)
      assert link_entry.text == "Ping @alice"
      assert link_entry.from == 18
      assert link_entry.to == 24
      assert Node.range_has_mark(doc, link_entry.from, link_entry.to, schema.marks["link"])
    end

    test "maintains exact UTF-16 positions matching Mapping.map across emoji/CJK edits" do
      schema = Basic.schema()
      link = Schema.mark(schema, "link", %{"href" => "https://elixir-lang.org", "title" => nil})

      doc0 =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "a😀b "),
            Schema.text(schema, "👋Elixir", [link])
          ])
        ])

      [link0] = Extract.links(doc0)
      assert link0.from == 6
      assert link0.to == 14
      assert Node.text_between(doc0, link0.from, link0.to) == "👋Elixir"

      rpos = Node.resolve(doc0, link0.from)
      assert ResolvedPos.parent(rpos).type.name == "paragraph"

      tr =
        doc0
        |> Transform.new()
        |> Transform.insert(5, Schema.text(schema, "🚀中"))

      [link1] = Extract.links(tr.doc)
      assert link1.from == Mapping.map(tr.mapping, link0.from)
      assert link1.to == Mapping.map(tr.mapping, link0.to)
      assert link1.from - link0.from == 3
      assert Node.text_between(tr.doc, link1.from, link1.to) == "👋Elixir"
    end

    test "supports Tiptap marks and standalone marked text node" do
      schema = Tiptap.schema()
      bold = Schema.mark(schema, "bold")
      text_node = Schema.text(schema, "Hi", [bold])

      assert [%{type: "bold", text: "Hi", from: 0, to: 2}] =
               Extract.marks(text_node, "bold")
    end

    test "supports atom-keyed attrs fallback in links/2" do
      schema = rich_schema()
      base_link = Schema.mark(schema, "link", %{"href" => "https://placeholder.test"})
      atom_link = %{base_link | attrs: %{href: "https://atom.test", title: "Atom Title"}}

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "Atom Link", [atom_link])
          ])
        ])

      assert [%{href: "https://atom.test", title: "Atom Title", text: "Atom Link"}] =
               Extract.links(doc)
    end
  end

  describe "mentions/1,2" do
    test "extracts mention nodes and mention marks without double-counting" do
      schema = mark_mention_schema()

      mention_mark =
        Schema.mark(schema, "mention", %{
          "id" => "u2",
          "label" => "@bob",
          "href" => "/users/u2"
        })

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "Hi "),
            Schema.node(schema, "tag_node", %{
              "id" => "u1",
              "label" => "@alice",
              "href" => "/users/u1"
            }),
            Schema.text(schema, " and "),
            Schema.text(schema, "@bob", [mention_mark]),
            Schema.text(schema, " and "),
            # Mention node that also carries a mention mark should not be double-counted
            Schema.node(schema, "tag_node", %{"id" => "u3", "label" => "@carol"}, nil, [
              mention_mark
            ])
          ])
        ])

      mentions = Extract.mentions(doc, node_names: ["tag_node"])
      assert length(mentions) == 3

      assert Enum.map(mentions, &{&1.id, &1.label, &1.href, &1.text}) == [
               {"u1", "@alice", "/users/u1", "@alice"},
               {"u2", "@bob", "/users/u2", "@bob"},
               {"u3", "@carol", nil, "@carol"}
             ]

      positions = Enum.map(mentions, & &1.from)
      assert positions == Enum.sort(positions)
      assert Enum.uniq(positions) == positions
    end

    test "returns empty list when schema has no mentions and supports custom node/mark names" do
      basic = Basic.schema()
      doc = Schema.node(basic, "doc", nil, [Schema.node(basic, "paragraph")])
      assert Extract.mentions(doc) == []

      custom =
        Schema.new(%{
          "nodes" => [
            {"doc", %{"content" => "block+"}},
            {"paragraph", %{"content" => "inline*", "group" => "block"}},
            {"text", %{"group" => "inline"}},
            {"user_tag",
             %{
               "inline" => true,
               "group" => "inline",
               "atom" => true,
               "attrs" => %{"id" => %{"default" => ""}, "label" => %{"default" => ""}}
             }}
          ],
          "marks" => []
        })

      custom_doc =
        Schema.node(custom, "doc", nil, [
          Schema.node(custom, "paragraph", nil, [
            Schema.node(custom, "user_tag", %{"id" => "99", "label" => "@zoe"})
          ])
        ])

      assert [%{id: "99", label: "@zoe", text: "@zoe", from: 1, to: 2} = entry] =
               Extract.mentions(custom_doc, node_names: "user_tag")

      refute Map.has_key?(entry, :pos)
    end

    test "falls back to text/id when mention label is empty string and handles adjacent/nested mention ranges" do
      schema =
        Schema.new(%{
          "nodes" => [
            {"doc", %{"content" => "block+"}},
            {"paragraph", %{"content" => "inline*", "group" => "block"}},
            {"text", %{"group" => "inline"}},
            {"mention_node",
             %{
               "inline" => true,
               "group" => "inline",
               "atom" => true,
               "attrs" => %{"id" => %{"default" => ""}, "label" => %{"default" => ""}}
             }},
            {"mention_box",
             %{
               "content" => "inline*",
               "group" => "block",
               "attrs" => %{"id" => %{"default" => ""}, "label" => %{"default" => ""}}
             }}
          ],
          "marks" => [
            {"mention",
             %{
               "attrs" => %{"id" => %{"default" => ""}, "label" => %{"default" => ""}}
             }}
          ]
        })

      empty_label_mark = Schema.mark(schema, "mention", %{"id" => "u2", "label" => ""})

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "mention_box", %{"id" => "box1", "label" => "Box"}, [
            Schema.text(schema, "inside ", [empty_label_mark]),
            Schema.node(schema, "mention_node", %{"id" => "inner1", "label" => ""}),
            Schema.text(schema, " tail", [empty_label_mark])
          ]),
          Schema.node(schema, "paragraph", nil, [
            Schema.node(schema, "mention_node", %{"id" => "u1", "label" => ""}),
            Schema.text(schema, "@mark_only", [empty_label_mark])
          ])
        ])

      mentions = Extract.mentions(doc, node_names: ["mention_box", "mention_node"])

      # mention_box (pos 0) encloses both inner mention marks, while inner mention node is still
      # extracted as a node mention; after mention_box, u1 and adjacent @mark_only are both kept
      # and fall back cleanly from "" label to id / text.
      assert Enum.map(mentions, &{&1.id, &1.label, &1.text}) == [
               {"box1", "Box", "inside  tail"},
               {"inner1", "inner1", "inner1"},
               {"u1", "u1", "u1"},
               {"u2", "@mark_only", "@mark_only"}
             ]
    end

    test "scales linearly with large counts of mention nodes and mention marks" do
      schema = mark_mention_schema()
      m_mark = Schema.mark(schema, "mention", %{"id" => "mk", "label" => "@mark"})

      paragraphs =
        for i <- 1..2_000 do
          Schema.node(schema, "paragraph", nil, [
            Schema.node(schema, "tag_node", %{"id" => "n#{i}", "label" => "@n#{i}"}, nil, [
              m_mark
            ]),
            Schema.text(schema, "@m#{i}", [m_mark])
          ])
        end

      doc = Schema.node(schema, "doc", nil, paragraphs)

      {elapsed_us, result} =
        :timer.tc(fn -> Extract.mentions(doc, node_names: ["tag_node"]) end)

      assert length(result) == 4_000
      assert elapsed_us < 2_000_000
    end
  end

  describe "nodes/2,3" do
    test "extracts matching nodes with string, list, NodeType, predicate, include_text, and skip_children" do
      schema =
        Schema.new(%{
          "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
          "marks" => Basic.marks()
        })

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Top")]),
          Schema.node(schema, "blockquote", nil, [
            Schema.node(schema, "blockquote", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Deep")])
            ])
          ]),
          Schema.node(schema, "paragraph", nil, [
            Schema.node(schema, "image", %{"src" => "a.png", "alt" => "A"})
          ])
        ])

      images = Extract.nodes(doc, "image")
      assert [%{type: "image", attrs: %{"src" => "a.png", "alt" => "A"}, from: p} = img] = images
      assert Node.node_at(doc, p).type.name == "image"
      refute Map.has_key?(img, :pos)
      refute Map.has_key?(img, :text)

      headings_and_paras =
        Extract.nodes(doc, ["heading", "paragraph"], include_text: true)

      assert Enum.map(headings_and_paras, &{&1.type, &1.text}) == [
               {"heading", "Top"},
               {"paragraph", "Deep"},
               {"paragraph", ""}
             ]

      assert length(Extract.nodes(doc, schema.nodes["blockquote"])) == 2
      assert length(Extract.nodes(doc, "blockquote", skip_children: true)) == 1

      leaf_nodes = Extract.nodes(doc, &Node.is_leaf/1)
      assert Enum.map(leaf_nodes, & &1.type) == ["text", "text", "image"]
    end

    test "raises ArgumentError on invalid arguments" do
      schema = Basic.schema()
      doc = Schema.node(schema, "doc", nil, [Schema.node(schema, "paragraph")])

      assert_raise ArgumentError, fn -> Extract.nodes(doc, 123) end
      assert_raise ArgumentError, fn -> Extract.headings("bad") end
      assert_raise ArgumentError, fn -> Extract.toc("bad") end
      assert_raise ArgumentError, fn -> Extract.marks("bad", "em") end
      assert_raise ArgumentError, fn -> Extract.links("bad") end
      assert_raise ArgumentError, fn -> Extract.mentions("bad") end
      assert_raise ArgumentError, fn -> Extract.nodes("bad", "paragraph") end
    end

    test "raises ArgumentError on unknown option keys across all option-taking functions" do
      schema = rich_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Title")]),
          Schema.node(schema, "paragraph", nil, [
            Schema.node(schema, "mention", %{"id" => "u1", "label" => "@alice"})
          ])
        ])

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Extract.headings(doc, nested: true)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Extract.headings(doc, min_lvl: 1)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Extract.headings(doc, node_type: "heading")
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Extract.headings(doc, node_name: "heading")
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Extract.headings(doc, slugify: &String.upcase/1)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Extract.toc(doc, nest: true)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Extract.marks(doc, "em", coalese: false)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Extract.links(doc, mark_names: "link")
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Extract.mentions(doc, node_types: ["mention"])
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Extract.mentions(doc, node_name: "mention")
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Extract.nodes(doc, "paragraph", include_texts: true)
      end

      assert_raise ArgumentError, ~r/Expected keyword options/, fn ->
        Extract.headings(doc, :not_a_list)
      end

      assert_raise ArgumentError, ~r/Expected keyword options/, fn ->
        Extract.toc(doc, :not_a_list)
      end

      assert_raise ArgumentError, ~r/Expected keyword options/, fn ->
        Extract.marks(doc, "em", :not_a_list)
      end

      assert_raise ArgumentError, ~r/Expected keyword options/, fn ->
        Extract.links(doc, :not_a_list)
      end

      assert_raise ArgumentError, ~r/Expected keyword options/, fn ->
        Extract.mentions(doc, :not_a_list)
      end

      assert_raise ArgumentError, ~r/Expected keyword options/, fn ->
        Extract.nodes(doc, "paragraph", :not_a_list)
      end

      # Text options forwarded through marks/links/mentions work alongside mark/mention opts
      link = Schema.mark(schema, "link", %{"href" => "https://example.com"})

      link_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.node(schema, "mention", %{"id" => "u1", "label" => "@alice"}, nil, [link])
          ])
        ])

      assert [%{text: "[@alice]"}] =
               Extract.links(link_doc,
                 coalesce: false,
                 leaf_text: fn n -> "[#{n.attrs["label"]}]" end
               )
    end
  end

  describe "property tests" do
    property "extracted headings and links satisfy UTF-16 position invariants" do
      schema = Basic.schema()
      link_mark = Schema.mark(schema, "link", %{"href" => "https://example.com", "title" => nil})

      text_gen =
        StreamData.one_of([
          StreamData.string(:alphanumeric, min_length: 1, max_length: 8),
          StreamData.member_of(["😀", "🚀", "中文", "👋"])
        ])
        |> StreamData.list_of(min_length: 1, max_length: 4)
        |> StreamData.map(&Enum.join/1)

      block_gen =
        StreamData.one_of([
          StreamData.tuple({StreamData.constant(:heading), StreamData.integer(1..6), text_gen}),
          StreamData.tuple({StreamData.constant(:link_para), text_gen, text_gen})
        ])

      doc_gen =
        StreamData.list_of(block_gen, min_length: 1, max_length: 5)
        |> StreamData.map(fn blocks ->
          children =
            Enum.map(blocks, fn
              {:heading, level, txt} ->
                Schema.node(schema, "heading", %{"level" => level}, [Schema.text(schema, txt)])

              {:link_para, pre, label} ->
                Schema.node(schema, "paragraph", nil, [
                  Schema.text(schema, pre),
                  Schema.text(schema, label, [link_mark])
                ])
            end)

          Schema.node(schema, "doc", nil, children)
        end)

      check all(doc <- doc_gen) do
        toc = Extract.toc(doc)
        slugs = Enum.map(toc, & &1.slug)
        positions = Enum.map(toc, & &1.from)

        assert Enum.uniq(slugs) == slugs
        assert positions == Enum.sort(positions)
        assert Enum.uniq(positions) == positions

        for h <- toc do
          assert Node.node_at(doc, h.from).type.name == "heading"
        end

        for l <- Extract.links(doc) do
          assert l.to > l.from
          assert Node.text_between(doc, l.from, l.to) == l.text
          assert Node.range_has_mark(doc, l.from, l.to, schema.marks["link"])
        end
      end
    end
  end

  describe "sections/1-2" do
    test "splits document by headings with preamble, breadcrumb paths, unique slugs, and exact UTF-16 ranges" do
      schema = rich_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Lead 🚀 intro")]),
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Guide")]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Overview body")]),
          Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "Setup")]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Install deps")]),
          Schema.node(schema, "heading", %{"level" => 3}, [Schema.text(schema, "Details")]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "More info")]),
          Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "Setup")]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Second setup")]),
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Appendix")]),
          Schema.node(schema, "heading", %{"level" => 3}, [Schema.text(schema, "Skipped Level")]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Tail")])
        ])

      sections = Extract.sections(doc)
      assert length(sections) == 7

      [s0, s1, s2, s3, s4, s5, s6] = sections

      assert s0.heading == nil
      assert s0.level == nil
      assert s0.slug == nil
      assert s0.path == []
      assert s0.text == "Lead 🚀 intro"
      assert s0.char_count == String.length("Lead 🚀 intro")
      assert s0.word_count == 3

      assert {s1.heading, s1.level, s1.slug, s1.path} == {"Guide", 1, "guide", ["Guide"]}
      assert s1.text == "Guide\nOverview body"
      assert s1.word_count == 3

      assert {s2.heading, s2.level, s2.slug, s2.path} ==
               {"Setup", 2, "setup", ["Guide", "Setup"]}

      assert {s3.heading, s3.level, s3.slug, s3.path} ==
               {"Details", 3, "details", ["Guide", "Setup", "Details"]}

      # Sibling H2 pops H3 and previous H2, keeps H1, and deduplicates slug
      assert {s4.heading, s4.level, s4.slug, s4.path} ==
               {"Setup", 2, "setup-2", ["Guide", "Setup"]}

      # Top-level H1 resets stack, and skipped H3 nests directly under it
      assert {s5.heading, s5.level, s5.slug, s5.path} == {"Appendix", 1, "appendix", ["Appendix"]}
      assert s5.text == "Appendix"

      assert {s6.heading, s6.level, s6.slug, s6.path} ==
               {"Skipped Level", 3, "skipped-level", ["Appendix", "Skipped Level"]}

      assert s6.text == "Skipped Level\nTail"

      # Exact partition of [0, doc.content.size] with matching Text.text_between
      assert hd(sections).from == 0
      assert Elixir.List.last(sections).to == doc.content.size

      sections
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.each(fn [a, b] -> assert a.to == b.from end)

      for sec <- sections do
        assert Text.text_between(doc, sec.from, sec.to) == sec.text
        assert sec.char_count == String.length(sec.text)
      end
    end

    test "handles documents with no headings, empty container nodes, and custom level/slug/text options" do
      schema = rich_schema()

      no_heading_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "First para")]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Second para")])
        ])

      assert [only] = Extract.sections(no_heading_doc)
      assert only.heading == nil
      assert only.level == nil
      assert only.slug == nil
      assert only.path == []
      assert only.from == 0
      assert only.to == no_heading_doc.content.size
      assert only.text == "First para\nSecond para"
      assert only.word_count == 4

      empty_p = Schema.node(schema, "paragraph", nil, [])
      assert Extract.sections(empty_p) == []

      # Level filtering treats out-of-range headings as body blocks
      mixed_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Title")]),
          Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "Sub")]),
          Schema.node(schema, "heading", %{"level" => 4}, [Schema.text(schema, "Minor")]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Body")])
        ])

      sections =
        Extract.sections(mixed_doc,
          min_level: 2,
          max_level: 3,
          unique_slugs: false,
          slug_fn: &("s_" <> String.downcase(&1)),
          block_separator: " | "
        )

      assert length(sections) == 2
      [lead, sub] = sections
      assert lead.heading == nil
      assert lead.text == "Title"
      assert sub.heading == "Sub"
      assert sub.slug == "s_sub"
      assert sub.path == ["Sub"]
      assert sub.text == "Sub | Minor | Body"
    end

    test "splits oversized sections on block boundaries with :max_chars while preserving metadata" do
      schema = rich_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Chapter")]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Alpha block.")]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Beta block.")]),
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "Single oversized block exceeding limit cleanly.")
          ]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Gamma.")])
        ])

      chunks = Extract.sections(doc, max_chars: 22)
      assert length(chunks) == 4

      assert Enum.map(chunks, & &1.text) == [
               "Chapter\nAlpha block.",
               "Beta block.",
               "Single oversized block exceeding limit cleanly.",
               "Gamma."
             ]

      # Every chunk inherits heading metadata and tiles [0, doc.content.size]
      assert hd(chunks).from == 0
      assert Elixir.List.last(chunks).to == doc.content.size

      chunks
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.each(fn [a, b] -> assert a.to == b.from end)

      for chunk <- chunks do
        assert chunk.heading == "Chapter"
        assert chunk.level == 1
        assert chunk.slug == "chapter"
        assert chunk.path == ["Chapter"]
        assert Text.text_between(doc, chunk.from, chunk.to) == chunk.text
        assert chunk.char_count == String.length(chunk.text)
      end
    end

    test "validates arguments and options strictly" do
      schema = rich_schema()
      doc = Schema.node(schema, "doc", nil, [Schema.node(schema, "paragraph", nil, [])])

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Extract.sections(doc, bad_opt: true)
      end

      assert_raise ArgumentError, ~r/:max_chars/, fn ->
        Extract.sections(doc, max_chars: 0)
      end

      assert_raise ArgumentError, ~r/:max_chars/, fn ->
        Extract.sections(doc, max_chars: -10)
      end

      assert_raise ArgumentError, ~r/keyword options/, fn ->
        Extract.sections(doc, :not_a_list)
      end

      assert_raise ArgumentError, ~r/Node/, fn ->
        Extract.sections(:not_a_node)
      end
    end
  end
end
