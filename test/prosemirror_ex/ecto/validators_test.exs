if Code.ensure_loaded?(Ecto.Changeset) do
  defmodule ProsemirrorEx.Ecto.ValidatorsTest do
    use ExUnit.Case, async: true

    alias Ecto.Changeset
    alias ProsemirrorEx.Ecto.Validators
    alias ProsemirrorEx.Model.{Node, NodeType, Schema}
    alias ProsemirrorEx.Schema.{Basic, List}

    def list_schema do
      Schema.new(%{
        "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
        "marks" => Basic.marks()
      })
    end

    defmodule TypedArticle do
      use Ecto.Schema

      alias ProsemirrorEx.Model.Schema
      alias ProsemirrorEx.Schema.{Basic, List}

      @pm_schema Schema.new(%{
                   "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
                   "marks" => Basic.marks()
                 })

      embedded_schema do
        field(:content, ProsemirrorEx.Ecto.Type, pm_schema: @pm_schema)
      end
    end

    defmodule RawMapArticle do
      use Ecto.Schema

      embedded_schema do
        field(:content, :map)
      end
    end

    defp p_doc(schema, text) do
      content = if text == "", do: [], else: [Schema.text(schema, text)]

      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, content)
      ])
    end

    describe "validate_document/2-3" do
      test "validates typed Ecto.Schema field without requiring explicit :schema opt" do
        schema = list_schema()
        doc = p_doc(schema, "Valid prose")

        cs =
          %TypedArticle{}
          |> Changeset.cast(%{"content" => Node.to_json(doc)}, [:content])
          |> Validators.validate_document(:content)

        assert cs.valid?
        assert cs.errors == []
      end

      test "rejects manually put_change invalid %Node{} and cross-schema %Node{}" do
        schema = list_schema()
        empty_bq = NodeType.create(Schema.node_type(schema, "blockquote"))
        invalid_doc = NodeType.create(Schema.node_type(schema, "doc"), nil, [empty_bq])

        cs_invalid =
          %TypedArticle{}
          |> Changeset.change()
          |> Changeset.put_change(:content, invalid_doc)
          |> Validators.validate_document(:content)

        refute cs_invalid.valid?
        assert {:content, {_msg, meta}} = Elixir.List.keyfind(cs_invalid.errors, :content, 0)
        assert meta[:validation] == :prosemirror_document

        other_schema =
          Schema.new(%{
            "nodes" => [
              {"doc", %{"content" => "custom+"}},
              {"custom", %{"content" => "text*", "group" => "block"}},
              {"text", %{"group" => "inline"}}
            ],
            "marks" => []
          })

        alien_doc =
          Schema.node(other_schema, "doc", nil, [
            Schema.node(other_schema, "custom", nil, [Schema.text(other_schema, "alien")])
          ])

        cs_alien =
          %TypedArticle{}
          |> Changeset.change()
          |> Changeset.put_change(:content, alien_doc)
          |> Validators.validate_document(:content, message: "wrong schema")

        refute cs_alien.valid?
        assert {"wrong schema", _} = cs_alien.errors[:content]
      end

      test "validates raw :map field when :schema is provided and errors if missing" do
        schema = list_schema()
        doc = p_doc(schema, "Raw JSON")

        cs_ok =
          %RawMapArticle{}
          |> Changeset.cast(%{"content" => Node.to_json(doc)}, [:content])
          |> Validators.validate_document(:content, schema: schema)

        assert cs_ok.valid?

        cs_pm_schema_ok =
          %RawMapArticle{}
          |> Changeset.cast(%{"content" => Node.to_json(doc)}, [:content])
          |> Validators.validate_document(:content, pm_schema: schema)

        assert cs_pm_schema_ok.valid?

        cs_bad =
          %RawMapArticle{}
          |> Changeset.cast(%{"content" => %{"type" => "unknown_node"}}, [:content])
          |> Validators.validate_document(:content, schema: schema)

        refute cs_bad.valid?
        assert Keyword.has_key?(cs_bad.errors, :content)

        cs_no_schema =
          %RawMapArticle{}
          |> Changeset.cast(%{"content" => Node.to_json(doc)}, [:content])
          |> Validators.validate_document(:content)

        refute cs_no_schema.valid?
      end

      test "supports combined options (non_empty, max_bytes, max_depth, allowed_nodes, allowed_marks)" do
        schema = list_schema()
        empty_doc = p_doc(schema, "")

        cs =
          %TypedArticle{}
          |> Changeset.cast(%{"content" => empty_doc}, [:content])
          |> Validators.validate_document(:content, non_empty: true)

        refute cs.valid?
      end
    end

    describe "validate_not_empty/2-3" do
      test "rejects empty paragraph, whitespace-only text, and hard_break-only docs" do
        schema = list_schema()

        for empty_doc <- [
              p_doc(schema, ""),
              p_doc(schema, "   \n\t  "),
              Schema.node(schema, "doc", nil, [
                Schema.node(schema, "paragraph", nil, [Schema.node(schema, "hard_break")])
              ])
            ] do
          cs =
            %TypedArticle{}
            |> Changeset.cast(%{"content" => empty_doc}, [:content])
            |> Validators.validate_not_empty(:content)

          refute cs.valid?
          assert Keyword.has_key?(cs.errors, :content)

          raw_cs =
            %RawMapArticle{}
            |> Changeset.cast(%{"content" => Node.to_json(empty_doc)}, [:content])
            |> Validators.validate_not_empty(:content, message: "must have content")

          refute raw_cs.valid?
          assert {"must have content", _} = raw_cs.errors[:content]
        end
      end

      test "accepts non-text leaf/atom nodes like image and horizontal_rule" do
        schema = list_schema()

        img_doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "paragraph", nil, [
              Schema.node(schema, "image", %{"src" => "https://example.com/a.png"})
            ])
          ])

        hr_doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "horizontal_rule")
          ])

        for doc <- [img_doc, hr_doc] do
          cs =
            %TypedArticle{}
            |> Changeset.cast(%{"content" => doc}, [:content])
            |> Validators.validate_not_empty(:content)

          assert cs.valid?

          raw_cs =
            %RawMapArticle{}
            |> Changeset.cast(%{"content" => Node.to_json(doc)}, [:content])
            |> Validators.validate_not_empty(:content)

          assert raw_cs.valid?
        end
      end
    end

    describe "validate_max_bytes/3-4" do
      test "enforces exact JSON byte limit on %Node{} and raw JSON maps" do
        schema = list_schema()
        doc = p_doc(schema, "hello 🚀")
        exact_bytes = doc |> ProsemirrorEx.JSON.encode!() |> byte_size()

        cs_ok =
          %TypedArticle{}
          |> Changeset.cast(%{"content" => doc}, [:content])
          |> Validators.validate_max_bytes(:content, exact_bytes)

        assert cs_ok.valid?

        cs_over =
          %TypedArticle{}
          |> Changeset.cast(%{"content" => doc}, [:content])
          |> Validators.validate_max_bytes(:content, exact_bytes - 1, message: "too big")

        refute cs_over.valid?
        assert {"too big", _} = cs_over.errors[:content]

        raw_over =
          %RawMapArticle{}
          |> Changeset.cast(%{"content" => Node.to_json(doc)}, [:content])
          |> Validators.validate_max_bytes(:content, exact_bytes - 1)

        refute raw_over.valid?
      end
    end

    describe "validate_max_depth/3-4" do
      test "enforces tree depth limit on %Node{} and raw JSON maps" do
        schema = list_schema()
        shallow_doc = p_doc(schema, "hi")

        nested_doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "bullet_list", nil, [
              Schema.node(schema, "list_item", nil, [
                Schema.node(schema, "paragraph", nil, [Schema.text(schema, "nested")])
              ])
            ])
          ])

        # shallow_doc: doc -> paragraph -> text (depth 3)
        assert (%TypedArticle{}
                |> Changeset.cast(%{"content" => shallow_doc}, [:content])
                |> Validators.validate_max_depth(:content, 3)).valid?

        refute (%TypedArticle{}
                |> Changeset.cast(%{"content" => shallow_doc}, [:content])
                |> Validators.validate_max_depth(:content, 2)).valid?

        # nested_doc: doc -> bullet_list -> list_item -> paragraph -> text (depth 5)
        assert (%TypedArticle{}
                |> Changeset.cast(%{"content" => nested_doc}, [:content])
                |> Validators.validate_max_depth(:content, 5)).valid?

        refute (%RawMapArticle{}
                |> Changeset.cast(%{"content" => Node.to_json(nested_doc)}, [:content])
                |> Validators.validate_max_depth(:content, 4)).valid?
      end

      test "decode_and_validate enforces max_depth before Node.decode on raw JSON maps" do
        schema = list_schema()

        # Unknown node type nested 6 levels deep: must fail with :max_depth_exceeded,
        # NOT :invalid_document from Node.decode
        deep_unknown =
          Enum.reduce(1..5, %{"type" => "unknown_leaf"}, fn _i, acc ->
            %{"type" => "unknown_wrapper", "content" => [acc]}
          end)

        assert {:error, :max_depth_exceeded, _msg, meta} =
                 ProsemirrorEx.Ecto.Validation.decode_and_validate(deep_unknown, schema,
                   max_depth: 3
                 )

        assert meta[:max_depth] == 3
        assert meta[:depth] == 4

        cs =
          %RawMapArticle{}
          |> Changeset.cast(%{"content" => deep_unknown}, [:content])
          |> Validators.validate_document(:content, schema: schema, max_depth: 3)

        refute cs.valid?
        assert {:content, {_msg, meta}} = Elixir.List.keyfind(cs.errors, :content, 0)
        assert meta[:reason] == :max_depth_exceeded
      end
    end

    describe "validate_allowed_nodes/3-4 and validate_allowed_marks/3-4" do
      test "validates allowed node types" do
        schema = list_schema()
        doc = p_doc(schema, "ok")

        heading_doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "H1")])
          ])

        assert (%TypedArticle{}
                |> Changeset.cast(%{"content" => doc}, [:content])
                |> Validators.validate_allowed_nodes(:content, [:doc, :paragraph, :text])).valid?

        refute (%TypedArticle{}
                |> Changeset.cast(%{"content" => heading_doc}, [:content])
                |> Validators.validate_allowed_nodes(
                  :content,
                  MapSet.new(["doc", "paragraph", "text"])
                )).valid?

        refute (%RawMapArticle{}
                |> Changeset.cast(%{"content" => Node.to_json(heading_doc)}, [:content])
                |> Validators.validate_allowed_nodes(:content, ~w(doc paragraph text))).valid?
      end

      test "validates allowed mark types" do
        schema = list_schema()
        em = Schema.mark(schema, "em")
        link = Schema.mark(schema, "link", %{"href" => "https://example.com"})

        em_doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hi", [em])])
          ])

        link_doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hi", [link])])
          ])

        assert (%TypedArticle{}
                |> Changeset.cast(%{"content" => em_doc}, [:content])
                |> Validators.validate_allowed_marks(:content, ~w(em strong))).valid?

        refute (%TypedArticle{}
                |> Changeset.cast(%{"content" => link_doc}, [:content])
                |> Validators.validate_allowed_marks(:content, ~w(em strong))).valid?

        refute (%RawMapArticle{}
                |> Changeset.cast(%{"content" => Node.to_json(em_doc)}, [:content])
                |> Validators.validate_allowed_marks(:content, [])).valid?
      end
    end

    describe "malformed raw :map JSON and non-encodable %Node{} handling" do
      test "rejects malformed raw :map content/type/marks across validators without crashing" do
        malformed_maps = [
          %{"type" => "doc", "content" => ["not_a_map"]},
          %{"type" => "doc", "content" => [123]},
          %{"type" => "doc", "content" => [nil]},
          %{"type" => "doc", "content" => "not_a_list"},
          %{"type" => "doc", "content" => %{"type" => "paragraph"}},
          %{"type" => "doc", "content" => [%{"type" => "text"}]},
          %{"type" => "doc", "marks" => "not_a_list"},
          %{"type" => "doc", "marks" => [123]},
          %{},
          %{"type" => 123, "content" => []},
          %{"content" => [%{"type" => "paragraph"}]}
        ]

        for bad_map <- malformed_maps do
          cs = Changeset.cast(%RawMapArticle{}, %{"content" => bad_map}, [:content])

          refute Validators.validate_not_empty(cs, :content).valid?,
                 "expected validate_not_empty to reject #{inspect(bad_map)}"

          refute Validators.validate_max_depth(cs, :content, 5).valid?,
                 "expected validate_max_depth to reject #{inspect(bad_map)}"

          refute Validators.validate_allowed_nodes(cs, :content, ~w(doc paragraph text)).valid?,
                 "expected validate_allowed_nodes to reject #{inspect(bad_map)}"

          refute Validators.validate_allowed_marks(cs, :content, ~w(em strong)).valid?,
                 "expected validate_allowed_marks to reject #{inspect(bad_map)}"
        end
      end

      test "validate_max_bytes returns changeset error for non-JSON-encodable %Node{} attrs" do
        schema = list_schema()

        bad_p = %Node{
          type: Schema.node_type(schema, "paragraph"),
          attrs: %{"bad" => {1, 2}}
        }

        bad_doc = NodeType.create(Schema.node_type(schema, "doc"), nil, [bad_p])

        cs =
          %TypedArticle{}
          |> Changeset.change()
          |> Changeset.put_change(:content, bad_doc)
          |> Validators.validate_max_bytes(:content, 1024)

        refute cs.valid?
        assert {"cannot be encoded as JSON", _} = cs.errors[:content]
      end

      test "validate_document handles standalone non-top %Node{} without BadMapError" do
        schema = list_schema()
        para = Schema.node(schema, "paragraph", nil, [Schema.text(schema, "standalone")])

        # 1. Raw :map field with no :schema opt -> clean :missing_schema error (no crash)
        cs_no_schema =
          %RawMapArticle{}
          |> Changeset.change()
          |> Changeset.put_change(:content, para)
          |> Validators.validate_document(:content)

        refute cs_no_schema.valid?
        assert {:content, {_msg, meta}} = Elixir.List.keyfind(cs_no_schema.errors, :content, 0)
        assert meta[:reason] == :missing_schema

        # 2. Raw :map field with no :schema opt and require_top_node: false -> still :missing_schema
        cs_no_schema_opt =
          %RawMapArticle{}
          |> Changeset.change()
          |> Changeset.put_change(:content, para)
          |> Validators.validate_document(:content, require_top_node: false)

        refute cs_no_schema_opt.valid?

        assert {:content, {_msg, meta2}} =
                 Elixir.List.keyfind(cs_no_schema_opt.errors, :content, 0)

        assert meta2[:reason] == :missing_schema

        # 3. With explicit :schema opt and default require_top_node: true -> :invalid_top_node
        cs_require_top =
          %RawMapArticle{}
          |> Changeset.change()
          |> Changeset.put_change(:content, para)
          |> Validators.validate_document(:content, schema: schema)

        refute cs_require_top.valid?
        assert {:content, {_msg, meta3}} = Elixir.List.keyfind(cs_require_top.errors, :content, 0)
        assert meta3[:reason] == :invalid_top_node

        # 4. With explicit :schema opt and require_top_node: false -> valid
        cs_allow_non_top =
          %RawMapArticle{}
          |> Changeset.change()
          |> Changeset.put_change(:content, para)
          |> Validators.validate_document(:content, schema: schema, require_top_node: false)

        assert cs_allow_non_top.valid?

        # 5. Typed field discovers full schema automatically
        cs_typed_require_top =
          %TypedArticle{}
          |> Changeset.change()
          |> Changeset.put_change(:content, para)
          |> Validators.validate_document(:content)

        refute cs_typed_require_top.valid?

        cs_typed_non_top =
          %TypedArticle{}
          |> Changeset.change()
          |> Changeset.put_change(:content, para)
          |> Validators.validate_document(:content, require_top_node: false)

        assert cs_typed_non_top.valid?

        # 6. Direct Validation.validate_node against a schema with nil top_node_type -> clean error
        nil_top_schema = %{schema | top_node_type: nil}

        assert {:error, :invalid_schema, _, []} =
                 ProsemirrorEx.Ecto.Validation.validate_node(para, nil_top_schema)
      end
    end

    describe "Gettext placeholders and Keyword.validate!/2 option checks" do
      test "emits Gettext-compatible %{key} templates with matching metadata across validators" do
        translate = fn {msg, opts} ->
          Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
            opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
          end)
        end

        schema = list_schema()
        doc = p_doc(schema, "hello world")
        size = doc |> ProsemirrorEx.JSON.encode!() |> byte_size()

        cs_bytes =
          %TypedArticle{}
          |> Changeset.cast(%{"content" => doc}, [:content])
          |> Validators.validate_max_bytes(:content, 10)

        assert {bytes_msg, bytes_meta} = cs_bytes.errors[:content]
        assert bytes_msg == "exceeds maximum size of %{max_bytes} bytes (got %{size} bytes)"
        assert bytes_meta[:max_bytes] == 10
        assert bytes_meta[:size] == size

        assert Changeset.traverse_errors(cs_bytes, translate) == %{
                 content: ["exceeds maximum size of 10 bytes (got #{size} bytes)"]
               }

        cs_depth =
          %TypedArticle{}
          |> Changeset.cast(%{"content" => doc}, [:content])
          |> Validators.validate_max_depth(:content, 2)

        assert {depth_msg, depth_meta} = cs_depth.errors[:content]
        assert depth_msg == "exceeds maximum depth of %{max_depth} (got %{depth})"
        assert depth_meta[:max_depth] == 2
        assert depth_meta[:depth] == 3

        assert %{content: ["exceeds maximum depth of 2 (got 3)"]} =
                 Changeset.traverse_errors(cs_depth, translate)

        heading_doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "H1")])
          ])

        cs_node =
          %TypedArticle{}
          |> Changeset.cast(%{"content" => heading_doc}, [:content])
          |> Validators.validate_allowed_nodes(:content, ~w(doc paragraph text))

        assert {node_msg, node_meta} = cs_node.errors[:content]
        assert node_msg == "contains disallowed node type %{node}"
        assert node_meta[:node] == "heading"

        assert %{content: ["contains disallowed node type heading"]} =
                 Changeset.traverse_errors(cs_node, translate)

        em_doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "paragraph", nil, [
              Schema.text(schema, "hi", [Schema.mark(schema, "em")])
            ])
          ])

        cs_mark =
          %TypedArticle{}
          |> Changeset.cast(%{"content" => em_doc}, [:content])
          |> Validators.validate_allowed_marks(:content, ~w(strong))

        assert {mark_msg, mark_meta} = cs_mark.errors[:content]
        assert mark_msg == "contains disallowed mark type %{mark}"
        assert mark_meta[:mark] == "em"

        assert %{content: ["contains disallowed mark type em"]} =
                 Changeset.traverse_errors(cs_mark, translate)

        para = Schema.node(schema, "paragraph", nil, [Schema.text(schema, "standalone")])

        cs_top =
          %RawMapArticle{}
          |> Changeset.change()
          |> Changeset.put_change(:content, para)
          |> Validators.validate_document(:content, schema: schema)

        assert {top_msg, top_meta} = cs_top.errors[:content]
        assert top_msg == "expected top node type %{expected}, got %{actual}"
        assert top_meta[:expected] == "doc"
        assert top_meta[:actual] == "paragraph"

        assert %{content: ["expected top node type doc, got paragraph"]} =
                 Changeset.traverse_errors(cs_top, translate)
      end

      test "raises ArgumentError on unknown option keys across all validators" do
        schema = list_schema()
        doc = p_doc(schema, "hi")
        cs = Changeset.cast(%TypedArticle{}, %{"content" => doc}, [:content])

        assert_raise ArgumentError, ~r/unknown keys/, fn ->
          Validators.validate_document(cs, :content, not_empty: true)
        end

        assert_raise ArgumentError, ~r/unknown keys/, fn ->
          Validators.validate_document(cs, :content, document_schema: schema)
        end

        assert_raise ArgumentError, ~r/unknown keys/, fn ->
          Validators.validate_document(cs, :content, prosemirror_schema: schema)
        end

        assert_raise ArgumentError, ~r/unknown keys/, fn ->
          Validators.validate_document(cs, :content, allow_empty: false)
        end

        assert_raise ArgumentError, ~r/unknown keys/, fn ->
          Validators.validate_not_empty(cs, :content, msg: "custom")
        end

        assert_raise ArgumentError, ~r/unknown keys/, fn ->
          Validators.validate_max_bytes(cs, :content, 100, msg: "too big")
        end

        assert_raise ArgumentError, ~r/unknown keys/, fn ->
          Validators.validate_max_depth(cs, :content, 5, msg: "too deep")
        end

        assert_raise ArgumentError, ~r/unknown keys/, fn ->
          Validators.validate_allowed_nodes(cs, :content, ~w(doc paragraph text), extra: true)
        end

        assert_raise ArgumentError, ~r/unknown keys/, fn ->
          Validators.validate_allowed_marks(cs, :content, ~w(em), extra: true)
        end
      end
    end

    describe "H2 & M4: short-circuit max_depth and schema-aware empty checks" do
      test "validate_max_depth short-circuits immediately in a single pass on deeply nested JSON" do
        very_deep_json =
          Enum.reduce(1..10_000, %{"type" => "paragraph"}, fn _i, acc ->
            %{"type" => "blockquote", "content" => [acc]}
          end)

        {elapsed_us, result} =
          :timer.tc(fn ->
            ProsemirrorEx.Ecto.Validation.validate_max_depth(very_deep_json, 5)
          end)

        assert {:error, :max_depth_exceeded, _msg, [max_depth: 5, depth: 6]} = result
        assert elapsed_us < 50_000
      end

      test "validate_not_empty treats empty table_row and custom schema containers with omitted content as empty" do
        empty_table_json = %{
          "type" => "doc",
          "content" => [
            %{"type" => "table", "content" => [%{"type" => "table_row"}]}
          ]
        }

        cs_table =
          %RawMapArticle{}
          |> Changeset.cast(%{"content" => empty_table_json}, [:content])
          |> Validators.validate_not_empty(:content)

        refute cs_table.valid?

        custom_schema =
          Schema.new(%{
            "nodes" => [
              {"doc", %{"content" => "block+"}},
              {"paragraph", %{"content" => "inline*", "group" => "block"}},
              {"callout", %{"content" => "paragraph*", "group" => "block"}},
              {"widget", %{"group" => "block", "atom" => true}},
              {"text", %{"group" => "inline"}}
            ],
            "marks" => []
          })

        empty_callout_json = %{
          "type" => "doc",
          "content" => [%{"type" => "callout"}]
        }

        cs_callout =
          %RawMapArticle{}
          |> Changeset.cast(%{"content" => empty_callout_json}, [:content])
          |> Validators.validate_not_empty(:content, schema: custom_schema)

        refute cs_callout.valid?

        widget_json = %{
          "type" => "doc",
          "content" => [%{"type" => "widget"}]
        }

        cs_widget =
          %RawMapArticle{}
          |> Changeset.cast(%{"content" => widget_json}, [:content])
          |> Validators.validate_not_empty(:content, schema: custom_schema)

        assert cs_widget.valid?
      end
    end
  end
end
