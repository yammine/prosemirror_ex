defmodule ProsemirrorEx.MigrationTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ProsemirrorEx.Migration
  alias ProsemirrorEx.Model.{Node, Schema}
  alias ProsemirrorEx.Schema.Basic
  alias ProsemirrorEx.Schema.List, as: SchemaList

  defp basic_schema, do: Basic.schema()

  defp list_schema do
    Schema.new(%{
      "nodes" => Basic.nodes() |> SchemaList.add_list_nodes("paragraph block*", "block"),
      "marks" => Basic.marks()
    })
  end

  describe "migrate/3 and migrate!/3 core behavior" do
    test "applies sequential v1 -> v2 -> v3 upcasters and returns validated %Node{}" do
      schema = basic_schema()

      v1_json = %{
        "type" => "doc",
        "content" => [
          %{
            "type" => "h_v1",
            "attrs" => %{"level" => "2"},
            "content" => [%{"type" => "text", "text" => "Changelog"}]
          },
          %{
            "type" => "p_v1",
            "content" => [
              %{
                "type" => "text",
                "text" => "Important",
                "marks" => [%{"type" => "bold_v1"}, %{"type" => "deprecated_mark"}]
              }
            ]
          },
          %{"type" => "deprecated_banner", "content" => []}
        ]
      }

      upcasters = [
        # v1 -> v2
        fn json ->
          json
          |> Migration.rename_node("h_v1", "h_v2")
          |> Migration.rename_node("p_v1", "p_v2")
          |> Migration.rename_mark("bold_v1", "bold_v2")
        end,
        # v2 -> v3
        fn json ->
          json
          |> Migration.rename_node("h_v2", "heading")
          |> Migration.rename_node("p_v2", "paragraph")
          |> Migration.rename_mark("bold_v2", "strong")
          |> Migration.remove_mark("deprecated_mark")
          |> Migration.remove_node("deprecated_banner")
          |> Migration.transform_attr("heading", "level", fn
            lvl when is_binary(lvl) -> String.to_integer(lvl)
            lvl -> lvl
          end)
        end
      ]

      assert {:ok, %Node{} = doc} = Migration.migrate(v1_json, upcasters, schema)
      assert Node.eq(doc, Migration.migrate!(v1_json, upcasters, schema))
      assert :ok == Node.check(doc)
      assert Node.child_count(doc) == 2

      heading = Node.child(doc, 0)
      assert heading.type.name == "heading"
      assert heading.attrs["level"] == 2
      assert Node.text_content(heading) == "Changelog"

      para = Node.child(doc, 1)
      assert para.type.name == "paragraph"
      text_node = Node.child(para, 0)
      assert text_node.text == "Important"
      assert Enum.map(text_node.marks, & &1.type.name) == ["strong"]

      # Idempotency on already-current doc
      assert {:ok, %Node{} = doc_again} = Migration.migrate(Node.to_json(doc), upcasters, schema)
      assert Node.eq(doc, doc_again)

      assert_raise ArgumentError, fn ->
        Migration.migrate!(%{}, [], schema)
      end

      assert_raise ArgumentError, ~r/stop_here/, fn ->
        Migration.migrate!(v1_json, [fn _ -> {:error, :stop_here} end], schema)
      end
    end

    test "supports empty upcaster list, single function, {:ok, map}, and declarative steps" do
      schema = basic_schema()

      valid_json = %{
        "type" => "doc",
        "content" => [
          %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => "hello"}]}
        ]
      }

      assert {:ok, %Node{} = doc0} = Migration.migrate(valid_json, [], schema)
      assert Node.text_content(doc0) == "hello"

      single_fn = fn json -> {:ok, Migration.rename_node(json, "old_p", "paragraph")} end

      legacy_single = %{
        "type" => "doc",
        "content" => [
          %{"type" => "old_p", "content" => [%{"type" => "text", "text" => "single"}]}
        ]
      }

      assert {:ok, %Node{} = doc1} = Migration.migrate(legacy_single, single_fn, schema)
      assert Node.text_content(doc1) == "single"

      declarative = [
        {:rename_node, "old_h", "heading"},
        {:set_default_attr, "heading", "level", 3},
        {:rename_mark, "b", "strong"},
        {:remove_mark, "obsolete"},
        {:remove_node, "spacer"},
        {:transform_attr, "heading", "level", fn n -> n end},
        {:walk_nodes, fn node -> node end},
        {:walk_marks, fn mark -> mark end}
      ]

      legacy_decl = %{
        "type" => "doc",
        "content" => [
          %{
            "type" => "old_h",
            "content" => [
              %{
                "type" => "text",
                "text" => "Declarative",
                "marks" => [%{"type" => "b"}, %{"type" => "obsolete"}]
              }
            ]
          },
          %{"type" => "spacer"}
        ]
      }

      assert {:ok, %Node{} = doc2} = Migration.migrate(legacy_decl, declarative, schema)
      assert Node.child_count(doc2) == 1
      h = Node.child(doc2, 0)
      assert h.type.name == "heading"
      assert h.attrs["level"] == 3
      assert Enum.map(Node.child(h, 0).marks, & &1.type.name) == ["strong"]
    end

    test "accepts nested step lists and versioned step tuples directly in migrate/3" do
      schema = basic_schema()

      json = %{
        "type" => "doc",
        "content" => [
          %{"type" => "p_v1", "content" => [%{"type" => "text", "text" => "nested"}]}
        ]
      }

      steps = [
        {1, 2, [Migration.rename_node("p_v1", "p_v2")]},
        %{from: 2, to: 3, up: {:rename_node, "p_v2", "paragraph"}}
      ]

      assert {:ok, %Node{} = doc} = Migration.migrate(json, steps, schema)
      assert Node.child(doc, 0).type.name == "paragraph"
      assert Node.text_content(doc) == "nested"
    end

    test "preserves UTF-16 emojis, CJK, marks with attrs, and deep nested structures" do
      schema = list_schema()

      legacy = %{
        "type" => "doc",
        "content" => [
          %{
            "type" => "blockquote",
            "content" => [
              %{
                "type" => "old_ul",
                "content" => [
                  %{
                    "type" => "old_li",
                    "content" => [
                      %{
                        "type" => "paragraph",
                        "content" => [
                          %{
                            "type" => "text",
                            "text" => "Hi 👋🏻 中文 ",
                            "marks" => [%{"type" => "italic"}]
                          },
                          %{
                            "type" => "text",
                            "text" => "docs 🚀",
                            "marks" => [
                              %{
                                "type" => "anchor",
                                "attrs" => %{
                                  "href" => "https://elixir-lang.org",
                                  "title" => "Elixir"
                                }
                              },
                              %{"type" => "bold"}
                            ]
                          }
                        ]
                      }
                    ]
                  }
                ]
              }
            ]
          },
          %{
            "type" => "code_block",
            "content" => [%{"type" => "text", "text" => "IO.puts(\"🎉\")"}]
          }
        ]
      }

      upcasters = [
        Migration.rename_node("old_ul", "bullet_list"),
        Migration.rename_node("old_li", "list_item"),
        Migration.rename_mark("italic", "em"),
        Migration.rename_mark("bold", "strong"),
        Migration.rename_mark("anchor", "link")
      ]

      assert {:ok, %Node{} = doc} = Migration.migrate(legacy, upcasters, schema)
      assert :ok == Node.check(doc)
      assert Node.text_content(doc) == "Hi 👋🏻 中文 docs 🚀IO.puts(\"🎉\")"
      assert Node.eq(doc, Node.from_json(schema, Node.to_json(doc)))

      bq = Node.child(doc, 0)
      ul = Node.child(bq, 0)
      li = Node.child(ul, 0)
      p = Node.child(li, 0)
      link_text = Node.child(p, 1)
      link_mark = Enum.find(link_text.marks, &(&1.type.name == "link"))
      assert link_mark.attrs == %{"href" => "https://elixir-lang.org", "title" => "Elixir"}
    end
  end

  describe "combinators" do
    test "walk_nodes/2 unwraps nested containers and wraps nodes safely in post-order" do
      schema = basic_schema()

      nested_wrappers = %{
        "type" => "doc",
        "content" => [
          %{
            "type" => "wrapper",
            "content" => [
              %{
                "type" => "wrapper",
                "content" => [
                  %{"type" => "old_p", "content" => [%{"type" => "text", "text" => "inside"}]}
                ]
              },
              %{"type" => "drop_me"}
            ]
          }
        ]
      }

      unwrap =
        Migration.walk_nodes(fn
          %{"type" => "wrapper", "content" => children} -> children
          %{"type" => "old_p"} = n -> %{n | "type" => "paragraph"}
          %{"type" => "drop_me"} -> nil
          other -> other
        end)

      assert {:ok, %Node{} = doc} = Migration.migrate(nested_wrappers, [unwrap], schema)
      assert Node.child_count(doc) == 1
      assert Node.child(doc, 0).type.name == "paragraph"
      assert Node.text_content(doc) == "inside"

      # Post-order wrapping does not infinite-loop
      wrap_para =
        Migration.walk_nodes(fn
          %{"type" => "paragraph"} = p -> %{"type" => "blockquote", "content" => [p]}
          other -> other
        end)

      assert {:ok, %Node{} = wrapped} = Migration.migrate(Node.to_json(doc), [wrap_para], schema)
      assert Node.child(wrapped, 0).type.name == "blockquote"
      assert Node.child(Node.child(wrapped, 0), 0).type.name == "paragraph"

      # Non-map input returned untouched
      assert Migration.walk_nodes(:not_a_map, & &1) == :not_a_map
    end

    test "walk_marks/2 replaces, removes, and splices marks and cleans up empty marks key" do
      json = %{
        "type" => "doc",
        "content" => [
          %{
            "type" => "paragraph",
            "content" => [
              %{"type" => "text", "text" => "a", "marks" => [%{"type" => "drop"}]},
              %{"type" => "text", "text" => "b", "marks" => [%{"type" => "bold_italic"}]}
            ]
          }
        ]
      }

      result =
        Migration.walk_marks(json, fn
          %{"type" => "drop"} -> nil
          %{"type" => "bold_italic"} -> [%{"type" => "strong"}, %{"type" => "em"}]
          other -> other
        end)

      [t1, t2] = get_in(result, ["content", Access.at(0), "content"])
      refute Map.has_key?(t1, "marks")
      assert t2["marks"] == [%{"type" => "strong"}, %{"type" => "em"}]
      assert Migration.walk_marks(123, & &1) == 123
    end

    test "rename_mark/3 collapses duplicates introduced by rename but preserves pre-existing duplicates" do
      schema = basic_schema()

      colliding = %{
        "type" => "doc",
        "content" => [
          %{
            "type" => "paragraph",
            "content" => [
              %{
                "type" => "text",
                "text" => "both",
                "marks" => [%{"type" => "bold"}, %{"type" => "strong"}]
              }
            ]
          }
        ]
      }

      assert {:ok, %Node{} = doc} =
               Migration.migrate(colliding, [Migration.rename_mark("bold", "strong")], schema)

      assert Enum.map(Node.child(Node.child(doc, 0), 0).marks, & &1.type.name) == ["strong"]

      # Pre-existing unrelated duplicate marks must still fail validation
      pre_existing_dups = %{
        "type" => "doc",
        "content" => [
          %{
            "type" => "paragraph",
            "content" => [
              %{
                "type" => "text",
                "text" => "bad",
                "marks" => [%{"type" => "em"}, %{"type" => "em"}]
              }
            ]
          }
        ]
      }

      assert {:error, _} =
               Migration.migrate(
                 pre_existing_dups,
                 [Migration.rename_mark("bold", "strong")],
                 schema
               )
    end

    test "set_default_attr/4 sets missing attrs and preserves existing values including nil/false" do
      json = %{
        "type" => "doc",
        "content" => [
          %{"type" => "heading", "content" => [%{"type" => "text", "text" => "A"}]},
          %{
            "type" => "heading",
            "attrs" => nil,
            "content" => [%{"type" => "text", "text" => "B"}]
          },
          %{
            "type" => "heading",
            "attrs" => %{"level" => 4},
            "content" => [%{"type" => "text", "text" => "C"}]
          },
          %{
            "type" => "image",
            "attrs" => %{"src" => "https://example.com/a.png", "alt" => nil}
          }
        ]
      }

      migrated =
        json
        |> Migration.set_default_attr("heading", "level", 2)
        |> Migration.set_default_attr("image", "alt", "default alt")
        |> Migration.set_default_attr("image", "title", "default title")

      [h1, h2, h3, img] = migrated["content"]
      assert h1["attrs"] == %{"level" => 2}
      assert h2["attrs"] == %{"level" => 2}
      assert h3["attrs"] == %{"level" => 4}
      # Existing nil alt is preserved, missing title gets default
      assert img["attrs"]["alt"] == nil
      assert img["attrs"]["title"] == "default title"
    end

    test "transform_attr/4 supports 1-arity and 2-arity transform functions" do
      schema = basic_schema()

      json = %{
        "type" => "doc",
        "content" => [
          %{
            "type" => "heading",
            "attrs" => %{"level" => "3"},
            "content" => [%{"type" => "text", "text" => "Sub"}]
          },
          %{
            "type" => "heading",
            "content" => [%{"type" => "text", "text" => "Default Level"}]
          }
        ]
      }

      up1 =
        Migration.transform_attr("heading", "level", fn
          val when is_binary(val) -> String.to_integer(val)
          val -> val
        end)

      up2 =
        Migration.transform_attr("heading", "level", fn val, node ->
          if node["type"] == "heading" and val == 3, do: 2, else: val
        end)

      assert {:ok, %Node{} = doc} = Migration.migrate(json, [up1, up2], schema)
      assert Node.child(doc, 0).attrs["level"] == 2
      assert Node.child(doc, 1).attrs["level"] == 1
    end
  end

  describe "pipeline/2 versioned migration chains" do
    test "resolves tuple list, map list, tuple-keyed map, and integer-keyed map formats" do
      schema = basic_schema()

      v1_json = %{
        "type" => "doc",
        "content" => [
          %{
            "type" => "p_v1",
            "content" => [%{"type" => "text", "text" => "v1", "marks" => [%{"type" => "b1"}]}]
          }
        ]
      }

      tuple_steps = [
        {1, 2, [Migration.rename_node("p_v1", "p_v2"), Migration.rename_mark("b1", "b2")]},
        {2, 3,
         [Migration.rename_node("p_v2", "paragraph"), Migration.rename_mark("b2", "strong")]}
      ]

      # Full chain via keyword opts
      up_1_to_3 = Migration.pipeline(tuple_steps, from: 1, to: 3)
      assert {:ok, %Node{} = doc} = Migration.migrate(v1_json, up_1_to_3, schema)
      assert Node.child(doc, 0).type.name == "paragraph"
      assert Enum.map(Node.child(Node.child(doc, 0), 0).marks, & &1.type.name) == ["strong"]

      # Sub-range via :from/:to keyword options and 2-tuple shorthand
      v2_json = %{
        "type" => "doc",
        "content" => [
          %{
            "type" => "p_v2",
            "content" => [%{"type" => "text", "text" => "v1", "marks" => [%{"type" => "b2"}]}]
          }
        ]
      }

      up_2_to_3_kw = Migration.pipeline(tuple_steps, from: 2, to: 3)
      up_2_to_3_tuple = Migration.pipeline(tuple_steps, {2, 3})
      assert {:ok, doc_kw} = Migration.migrate(v2_json, up_2_to_3_kw, schema)
      assert {:ok, doc_tuple} = Migration.migrate(v2_json, up_2_to_3_tuple, schema)
      assert Node.eq(doc, doc_kw)
      assert Node.eq(doc, doc_tuple)

      # Inferred bounds: omitted :to defaults to terminal, omitted :from defaults to root
      assert {:ok, doc_inferred} =
               Migration.migrate(v1_json, Migration.pipeline(tuple_steps), schema)

      assert Node.eq(doc, doc_inferred)

      # Already at latest version returns [] (no-op)
      assert Migration.pipeline(tuple_steps, from: 3, to: 3) == []
      assert Migration.pipeline(tuple_steps, from: 3) == []

      # Map list format
      map_steps = [
        %{from: "1.0", to: "2.0", up: {:rename_node, "p_v1", "p_v2"}},
        %{
          from: "2.0",
          to: "3.0",
          up: [{:rename_node, "p_v2", "paragraph"}, {:rename_mark, "b1", "strong"}]
        }
      ]

      up_semver = Migration.pipeline(map_steps, from: "1.0", to: "3.0")
      assert {:ok, doc_semver} = Migration.migrate(v1_json, up_semver, schema)
      assert Node.eq(doc, doc_semver)

      # Integer-keyed map shorthand (v => v + 1)
      int_map = %{
        1 => [Migration.rename_node("p_v1", "p_v2"), Migration.rename_mark("b1", "b2")],
        2 => [Migration.rename_node("p_v2", "paragraph"), Migration.rename_mark("b2", "strong")]
      }

      assert {:ok, doc_int_map} =
               Migration.migrate(v1_json, Migration.pipeline(int_map, from: 1, to: 3), schema)

      assert Node.eq(doc, doc_int_map)

      # Tuple-keyed map format
      tuple_map = %{
        {1, 2} => [Migration.rename_node("p_v1", "p_v2"), Migration.rename_mark("b1", "b2")],
        {2, 3} => [
          Migration.rename_node("p_v2", "paragraph"),
          Migration.rename_mark("b2", "strong")
        ]
      }

      assert {:ok, doc_tuple_map} =
               Migration.migrate(v1_json, Migration.pipeline(tuple_map, from: 1, to: 3), schema)

      assert Node.eq(doc, doc_tuple_map)
    end

    test "prefers shortest path when direct jump exists and handles cycles safely" do
      schema = basic_schema()

      json = %{
        "type" => "doc",
        "content" => [%{"type" => "p_v1", "content" => [%{"type" => "text", "text" => "jump"}]}]
      }

      steps = [
        {1, 2, Migration.rename_node("p_v1", "p_v2")},
        {2, 1, Migration.rename_node("p_v2", "p_v1")},
        {2, 3, Migration.rename_node("p_v2", "paragraph")},
        {1, 3, Migration.rename_node("p_v1", "paragraph")}
      ]

      upcasters = Migration.pipeline(steps, from: 1, to: 3)
      assert length(upcasters) == 1
      assert {:ok, %Node{} = doc} = Migration.migrate(json, upcasters, schema)
      assert Node.text_content(doc) == "jump"
    end

    test "raises ArgumentError on missing path, invalid steps, or uninferable bounds" do
      steps = [
        {1, 2, Migration.rename_node("a", "b")},
        {3, 4, Migration.rename_node("c", "d")}
      ]

      assert_raise ArgumentError, ~r/No migration path/, fn ->
        Migration.pipeline(steps, from: 1, to: 4)
      end

      assert_raise ArgumentError, ~r/No migration path/, fn ->
        Migration.pipeline(steps, from: 2, to: 1)
      end

      assert_raise ArgumentError, ~r/Could not infer unique/, fn ->
        Migration.pipeline(steps, from: 1)
      end

      assert_raise ArgumentError, ~r/Cannot infer/, fn ->
        Migration.pipeline([], [])
      end

      assert Migration.pipeline([], from: 1, to: 1) == []

      assert_raise ArgumentError, ~r/Invalid versioned migration step/, fn ->
        Migration.pipeline([:invalid], from: 1, to: 2)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Migration.pipeline(steps, from: 1, target: 2)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Migration.pipeline(steps, version: 1)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Migration.pipeline(steps, from_version: 1, to_version: 2)
      end
    end
  end

  describe "negative & malformed inputs (never crashes)" do
    test "returns {:error, _} for non-map inputs, unknown nodes, invalid content, and invalid attr types" do
      schema = basic_schema()
      identity = [fn doc -> doc end]

      valid_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "ok")])
        ])

      bad_inputs = [
        nil,
        42,
        3.14,
        true,
        :atom,
        "raw string",
        [],
        valid_doc,
        %{},
        %{"type" => "unknown_unhandled_node"},
        %{"type" => "doc", "content" => []},
        %{
          "type" => "doc",
          "content" => [
            %{"type" => "heading", "attrs" => %{"level" => "still_not_int"}, "content" => []}
          ]
        },
        %{
          "type" => "doc",
          "content" => [
            %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => ""}]}
          ]
        },
        %{
          "type" => "doc",
          "content" => [
            %{
              "type" => "paragraph",
              "content" => [
                %{
                  "type" => "text",
                  "text" => "bad link",
                  "marks" => [%{"type" => "link", "attrs" => %{"href" => 999}}]
                }
              ]
            }
          ]
        },
        %{
          "type" => "doc",
          "content" => [
            %{"type" => "paragraph", "attrs" => %{"unexpected" => true}}
          ]
        }
      ]

      for bad <- bad_inputs do
        assert {:error, _reason} = Migration.migrate(bad, identity, schema)
      end
    end

    test "returns {:error, _} on invalid schema, invalid upcasters, raising/throwing/exiting upcasters" do
      schema = basic_schema()

      valid_json = %{
        "type" => "doc",
        "content" => [
          %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => "ok"}]}
        ]
      }

      # Invalid schema
      assert {:error, _} = Migration.migrate(valid_json, [], nil)
      assert {:error, _} = Migration.migrate(valid_json, [], %{})

      # Invalid upcasters
      assert {:error, _} = Migration.migrate(valid_json, :not_a_list, schema)
      assert {:error, _} = Migration.migrate(valid_json, [123], schema)
      assert {:error, _} = Migration.migrate(valid_json, [fn _a, _b -> %{} end], schema)

      # Upcaster returning {:error, reason} short-circuits subsequent steps
      test_pid = self()

      halting = [
        fn _json -> {:error, :stop_here} end,
        fn json ->
          send(test_pid, :should_not_run)
          json
        end
      ]

      assert {:error, :stop_here} = Migration.migrate(valid_json, halting, schema)
      refute_received :should_not_run

      # Upcaster returning non-map
      assert {:error, _} = Migration.migrate(valid_json, [fn _ -> nil end], schema)
      assert {:error, _} = Migration.migrate(valid_json, [fn _ -> "bad" end], schema)
      assert {:error, _} = Migration.migrate(valid_json, [Migration.remove_node("doc")], schema)

      # Upcaster raising, throwing, or exiting
      assert {:error, msg1} =
               Migration.migrate(valid_json, [fn _ -> raise "boom" end], schema)

      assert msg1 =~ "boom"

      assert {:error, msg2} =
               Migration.migrate(valid_json, [fn _ -> throw(:aborted) end], schema)

      assert msg2 =~ ":aborted"

      assert {:error, msg3} =
               Migration.migrate(valid_json, [fn _ -> exit(:killed_step) end], schema)

      assert msg3 =~ ":killed_step"
    end

    test "enforces custom schema attr validator functions" do
      custom_schema =
        Schema.new(%{
          "nodes" => [
            {"doc", %{"content" => "heading+"}},
            {
              "heading",
              %{
                "attrs" => %{
                  "level" => %{
                    "default" => 1,
                    "validate" => fn v ->
                      unless is_integer(v) and v in 1..6 do
                        raise "level must be an integer between 1 and 6"
                      end
                    end
                  }
                },
                "content" => "inline*",
                "group" => "block"
              }
            },
            {"text", %{"group" => "inline"}}
          ],
          "marks" => []
        })

      bad_level = %{
        "type" => "doc",
        "content" => [%{"type" => "heading", "attrs" => %{"level" => 99}}]
      }

      assert {:error, msg} = Migration.migrate(bad_level, [], custom_schema)
      assert msg =~ "between 1 and 6"

      clamped =
        Migration.transform_attr("heading", "level", fn v -> min(max(v, 1), 6) end)

      assert {:ok, %Node{} = doc} = Migration.migrate(bad_level, [clamped], custom_schema)
      assert Node.child(doc, 0).attrs["level"] == 6
    end
  end

  describe "properties" do
    defp non_empty_utf16_text_gen do
      StreamData.one_of([
        StreamData.string(:alphanumeric, min_length: 1, max_length: 20),
        StreamData.constant("Hi 👋🏻"),
        StreamData.constant("Elixir 🚀 中文"),
        StreamData.constant("café 日本語 🎉")
      ])
    end

    defp legacy_mark_gen do
      StreamData.one_of([
        StreamData.constant(%{"type" => "bold"}),
        StreamData.constant(%{"type" => "italic"}),
        StreamData.constant(%{"type" => "deprecated_hl"}),
        StreamData.constant(%{"type" => "anchor", "attrs" => %{"href" => "https://example.com"}})
      ])
    end

    defp legacy_inline_gen do
      StreamData.bind(non_empty_utf16_text_gen(), fn text ->
        StreamData.bind(StreamData.list_of(legacy_mark_gen(), max_length: 3), fn marks ->
          unique_marks = Enum.uniq_by(marks, & &1["type"])

          node =
            if unique_marks == [] do
              %{"type" => "text", "text" => text}
            else
              %{"type" => "text", "text" => text, "marks" => unique_marks}
            end

          StreamData.constant(node)
        end)
      end)
    end

    defp legacy_block_gen do
      StreamData.one_of([
        StreamData.bind(
          StreamData.list_of(legacy_inline_gen(), min_length: 1, max_length: 3),
          fn inlines ->
            StreamData.constant(%{"type" => "p_v1", "content" => inlines})
          end
        ),
        StreamData.bind(StreamData.integer(1..6), fn level ->
          StreamData.bind(non_empty_utf16_text_gen(), fn title ->
            StreamData.constant(%{
              "type" => "h_v1",
              "attrs" => %{"level" => Integer.to_string(level)},
              "content" => [%{"type" => "text", "text" => title}]
            })
          end)
        end),
        StreamData.bind(non_empty_utf16_text_gen(), fn item_text ->
          StreamData.constant(%{
            "type" => "old_ul",
            "content" => [
              %{
                "type" => "old_li",
                "content" => [
                  %{"type" => "p_v1", "content" => [%{"type" => "text", "text" => item_text}]}
                ]
              }
            ]
          })
        end)
      ])
    end

    property "multi-step migration always produces valid, round-trippable, idempotent docs" do
      schema = list_schema()

      migrations = [
        {1, 2,
         [
           Migration.rename_node("p_v1", "p_v2"),
           Migration.rename_node("h_v1", "h_v2"),
           Migration.rename_mark("bold", "bold_v2")
         ]},
        {2, 3,
         [
           Migration.rename_node("p_v2", "paragraph"),
           Migration.rename_node("h_v2", "heading"),
           Migration.rename_node("old_ul", "bullet_list"),
           Migration.rename_node("old_li", "list_item"),
           Migration.rename_mark("bold_v2", "strong"),
           Migration.rename_mark("italic", "em"),
           Migration.rename_mark("anchor", "link"),
           Migration.remove_mark("deprecated_hl"),
           Migration.transform_attr("heading", "level", fn
             lvl when is_binary(lvl) -> String.to_integer(lvl)
             lvl -> lvl
           end)
         ]}
      ]

      upcasters = Migration.pipeline(migrations, from: 1, to: 3)

      check all(blocks <- StreamData.list_of(legacy_block_gen(), min_length: 1, max_length: 5)) do
        v1_doc = %{"type" => "doc", "content" => blocks}

        assert {:ok, %Node{} = doc} = Migration.migrate(v1_doc, upcasters, schema)
        assert :ok == Node.check(doc)
        assert Node.eq(doc, Node.from_json(schema, Node.to_json(doc)))

        # Idempotent re-migration
        assert {:ok, %Node{} = doc2} = Migration.migrate(Node.to_json(doc), upcasters, schema)
        assert Node.eq(doc, doc2)
      end
    end

    property "non-map inputs always return {:error, _} without crashing" do
      schema = basic_schema()

      non_map_gen =
        StreamData.one_of([
          StreamData.constant(nil),
          StreamData.integer(),
          StreamData.float(),
          StreamData.boolean(),
          StreamData.binary(),
          StreamData.atom(:alphanumeric),
          StreamData.list_of(StreamData.integer(), max_length: 5)
        ])

      check all(bad <- non_map_gen) do
        assert {:error, _} = Migration.migrate(bad, [fn x -> x end], schema)
      end
    end
  end

  describe "H2 & M3: walk_nodes max_depth guard and canonical rename_mark deduplication" do
    test "walk_nodes enforces bounded max_depth (default 128) and custom max_depth option" do
      schema = basic_schema()

      deep_json =
        Enum.reduce(1..200, %{"type" => "paragraph"}, fn _i, acc ->
          %{"type" => "blockquote", "content" => [acc]}
        end)

      deep_doc = %{"type" => "doc", "content" => [deep_json]}

      assert_raise ArgumentError, ~r/maximum of 128/, fn ->
        Migration.walk_nodes(deep_doc, fn n -> n end)
      end

      assert {:error, msg} =
               Migration.migrate(deep_doc, [Migration.rename_node("old", "new")], schema)

      assert msg =~ "maximum of 128"

      # Custom max_depth option on walk_nodes/2 and walk_nodes/3
      shallow_doc = %{
        "type" => "doc",
        "content" => [
          %{"type" => "blockquote", "content" => [%{"type" => "paragraph"}]}
        ]
      }

      assert shallow_doc == Migration.walk_nodes(shallow_doc, fn n -> n end, max_depth: 3)

      assert_raise ArgumentError, ~r/maximum of 2/, fn ->
        Migration.walk_nodes(shallow_doc, fn n -> n end, max_depth: 2)
      end

      curried = Migration.walk_nodes(fn n -> n end, max_depth: 2)

      assert_raise ArgumentError, ~r/maximum of 2/, fn ->
        curried.(shallow_doc)
      end

      assert_raise ArgumentError, ~r/Expected positive integer for :max_depth/, fn ->
        Migration.walk_nodes(shallow_doc, fn n -> n end, max_depth: 0)
      end
    end

    test "rename_mark canonicalizes nil/empty/omitted attrs when deduplicating renamed marks" do
      schema = basic_schema()

      json_a = %{
        "type" => "doc",
        "content" => [
          %{
            "type" => "paragraph",
            "content" => [
              %{
                "type" => "text",
                "text" => "hello",
                "marks" => [
                  %{"type" => "strong", "attrs" => %{}},
                  %{"type" => "bold"}
                ]
              }
            ]
          }
        ]
      }

      renamed_a = Migration.rename_mark(json_a, "bold", "strong")
      [p_a] = renamed_a["content"]
      [t_a] = p_a["content"]
      assert length(t_a["marks"]) == 1

      assert {:ok, %Node{}} =
               Migration.migrate(json_a, [Migration.rename_mark("bold", "strong")], schema)

      json_b = %{
        "type" => "doc",
        "content" => [
          %{
            "type" => "paragraph",
            "content" => [
              %{
                "type" => "text",
                "text" => "world",
                "marks" => [
                  %{"type" => "bold", "attrs" => %{}},
                  %{"type" => "strong"},
                  %{"type" => "bold", "attrs" => nil}
                ]
              }
            ]
          }
        ]
      }

      renamed_b = Migration.rename_mark(json_b, "bold", "strong")
      [p_b] = renamed_b["content"]
      [t_b] = p_b["content"]
      assert length(t_b["marks"]) == 1

      assert {:ok, %Node{}} =
               Migration.migrate(json_b, [Migration.rename_mark("bold", "strong")], schema)
    end
  end
end
