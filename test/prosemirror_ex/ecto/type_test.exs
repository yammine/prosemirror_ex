if Code.ensure_loaded?(Ecto.Type) do
  defmodule ProsemirrorEx.Ecto.TypeTest do
    use ExUnit.Case, async: true
    use ExUnitProperties

    alias ProsemirrorEx.Ecto.Type, as: PmType
    alias ProsemirrorEx.Ecto.Validators
    alias ProsemirrorEx.Model.{Fragment, Node, NodeType, Schema}
    alias ProsemirrorEx.Schema.{Basic, List, Tiptap}

    def list_schema do
      Schema.new(%{
        "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
        "marks" => Basic.marks()
      })
    end

    def basic_schema_with_tag(tag) when is_binary(tag) do
      Basic.schema()
    end

    defp sample_doc(schema) do
      em = Schema.mark(schema, "em")
      link = Schema.mark(schema, "link", %{"href" => "https://elixir-lang.org"})

      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "Title 👋")]),
        Schema.node(schema, "paragraph", nil, [
          Schema.text(schema, "Hello "),
          Schema.text(schema, "world", [em, link])
        ]),
        Schema.node(schema, "bullet_list", nil, [
          Schema.node(schema, "list_item", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Item 1")])
          ])
        ])
      ])
    end

    describe "init/1 and metadata callbacks" do
      test "accepts :pm_schema and standalone :schema, rejecting removed synonyms" do
        schema = list_schema()

        for key <- [:pm_schema, :schema] do
          params = PmType.init([{key, schema}])
          assert params.schema == schema
          assert PmType.type(params) == :map
          assert PmType.embed_as(:json, params) == :dump
        end

        for removed_key <- [:document_schema, :prosemirror_schema] do
          assert_raise ArgumentError, ~r/requires :pm_schema/, fn ->
            PmType.init([{removed_key, schema}])
          end
        end
      end

      test "supports MFA tuple and 0-arity function schema resolvers" do
        mfa_params = PmType.init(pm_schema: {__MODULE__, :list_schema, []})
        mfa_args_params = PmType.init(pm_schema: {__MODULE__, :basic_schema_with_tag, ["v1"]})
        fun_params = PmType.init(pm_schema: fn -> list_schema() end)

        doc = sample_doc(list_schema())
        json = Node.to_json(doc)

        assert {:ok, %Node{} = n1} = PmType.cast(json, mfa_params)
        assert Node.eq(n1, doc)

        assert {:ok, %Node{} = n2} = PmType.cast(json, fun_params)
        assert Node.eq(n2, doc)

        basic_doc =
          Schema.node(Basic.schema(), "doc", nil, [
            Schema.node(Basic.schema(), "paragraph", nil, [Schema.text(Basic.schema(), "ok")])
          ])

        assert {:ok, %Node{} = n3} = PmType.cast(basic_doc, mfa_args_params)
        assert Node.eq(n3, basic_doc)
      end

      test "raises ArgumentError when schema is missing or overwritten by Ecto.Schema" do
        assert_raise ArgumentError, ~r/requires :pm_schema/, fn ->
          PmType.init([])
        end

        assert_raise ArgumentError, ~r/non-nil/, fn ->
          PmType.init(schema: nil)
        end

        assert_raise ArgumentError, ~r/Use :pm_schema/, fn ->
          PmType.init(field: :content, schema: __MODULE__)
        end

        assert_raise ArgumentError, ~r/Invalid ProseMirror schema reference/, fn ->
          PmType.init(pm_schema: 123)
        end
      end

      test "validates option types in init/1" do
        schema = list_schema()

        assert_raise ArgumentError, ~r/Expected boolean/, fn ->
          PmType.init(schema: schema, allow_nil: "yes")
        end

        assert_raise ArgumentError, ~r/Expected positive integer/, fn ->
          PmType.init(schema: schema, max_bytes: 0)
        end

        assert_raise ArgumentError, ~r/Expected positive integer/, fn ->
          PmType.init(schema: schema, max_depth: -2)
        end

        assert_raise ArgumentError, ~r/Expected list or MapSet/, fn ->
          PmType.init(schema: schema, allowed_nodes: "paragraph")
        end

        assert_raise ArgumentError, ~r/Expected list of upcasters/, fn ->
          PmType.init(schema: schema, upcasters: 123)
        end

        assert_raise ArgumentError, ~r/Expected list of upcasters/, fn ->
          PmType.init(schema: schema, upcasters: {true, :upcasters})
        end
      end

      test "ignores unknown Ecto field options for forward compatibility while honoring known opts" do
        schema = list_schema()

        # Unknown / future Ecto field options are ignored rather than raising
        params_future =
          PmType.init(
            pm_schema: schema,
            future_ecto_field_opt: true,
            allow_empty: false
          )

        assert params_future.schema == schema
        # Dropped :allow_empty synonym is ignored; :non_empty controls emptiness
        assert params_future.allow_empty == true

        params_non_empty = PmType.init(pm_schema: schema, non_empty: true)
        assert params_non_empty.allow_empty == false

        # All standard Ecto.Schema field options pass alongside :pm_schema
        params =
          PmType.init(
            field: :body,
            schema: __MODULE__,
            default: nil,
            primary_key: false,
            source: :body_json,
            autogenerate: nil,
            read_after_writes: false,
            virtual: false,
            load_in_query: true,
            redact: false,
            writable: :always,
            on_writable_violation: :raise,
            skip_default_validation: false,
            pm_schema: schema,
            upcasters: []
          )

        assert params.schema == schema
        assert params.upcasters == []
      end
    end

    describe "form_value/1" do
      test "formats nil, raw binary, %Node{}, and plain JSON maps for LiveView hidden inputs" do
        schema = list_schema()
        doc = sample_doc(schema)
        json = Node.to_json(doc)
        encoded = ProsemirrorEx.JSON.encode!(json)

        assert PmType.form_value(nil) == ""
        assert PmType.form_value("") == ""
        assert PmType.form_value(encoded) == encoded
        assert PmType.form_value("not valid json {") == "not valid json {"
        assert PmType.form_value(doc) |> ProsemirrorEx.JSON.decode!() == json
        assert PmType.form_value(json) |> ProsemirrorEx.JSON.decode!() == json
      end
    end

    describe "cast/2, load/3, dump/3, and equal?/3" do
      setup do
        schema = list_schema()
        %{schema: schema, params: PmType.init(schema: schema)}
      end

      test "handles nil per standard Ecto ParameterizedType and allow_nil: false", %{
        schema: schema,
        params: params
      } do
        assert PmType.cast(nil, params) == {:ok, nil}
        assert PmType.load(nil, nil, params) == {:ok, nil}
        assert PmType.dump(nil, nil, params) == {:ok, nil}

        strict_params = PmType.init(schema: schema, allow_nil: false)
        assert PmType.cast(nil, strict_params) == :error
        assert PmType.load(nil, nil, strict_params) == {:ok, nil}
        assert PmType.dump(nil, nil, strict_params) == {:ok, nil}
      end

      test "casts %Node{}, JSON map, and JSON binary string", %{schema: schema, params: params} do
        doc = sample_doc(schema)
        json = Node.to_json(doc)
        json_str = ProsemirrorEx.JSON.encode!(json)

        assert {:ok, %Node{} = from_node} = PmType.cast(doc, params)
        assert {:ok, %Node{} = from_map} = PmType.cast(json, params)
        assert {:ok, %Node{} = from_str} = PmType.cast(json_str, params)

        assert Node.eq(from_node, doc)
        assert Node.eq(from_map, doc)
        assert Node.eq(from_str, doc)
      end

      test "rejects malformed JSON strings, non-maps, invalid attrs, and bad marks", %{
        params: params
      } do
        assert PmType.cast(123, params) == :error
        assert PmType.load(123, nil, params) == :error

        assert {:error, err_not_json} = PmType.cast("not json", params)
        assert err_not_json[:reason] == :invalid_json
        assert err_not_json[:message] == "is not valid JSON"

        for non_obj_json <- ["[]", "\"hello\""] do
          assert {:error, err} = PmType.cast(non_obj_json, params)
          assert err[:reason] == :invalid_json
          assert err[:message] == "expected a ProseMirror JSON object"
        end

        bad_maps = [
          %{},
          %{"type" => "nonexistent"},
          %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => "not top"}]},
          %{"type" => "doc", "content" => [%{"type" => "text", "text" => "illegal"}]},
          %{
            "type" => "doc",
            "content" => [
              %{
                "type" => "heading",
                "attrs" => %{"level" => "nan"},
                "content" => [%{"type" => "text", "text" => "x"}]
              }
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
                    "text" => "dup",
                    "marks" => [%{"type" => "em"}, %{"type" => "em"}]
                  }
                ]
              }
            ]
          },
          %{
            "type" => "doc",
            "content" => [
              %{
                "type" => "code_block",
                "content" => [%{"type" => "text", "text" => "x", "marks" => [%{"type" => "em"}]}]
              }
            ]
          }
        ]

        for bad <- bad_maps do
          assert {:error, err} = PmType.cast(bad, params)
          assert is_binary(err[:message])
          assert is_atom(err[:reason])
          assert PmType.load(bad, nil, params) == :error
        end

        assert PmType.load("not_a_map", nil, params) == :error

        # Conflicting marks (schema where code excludes all other marks)
        excl_schema =
          Schema.new(%{
            "nodes" => Basic.nodes(),
            "marks" =>
              Enum.map(Basic.marks(), fn
                {"code", spec} -> {"code", Map.put(spec, "excludes", "_")}
                other -> other
              end)
          })

        excl_params = PmType.init(schema: excl_schema)

        conflicting = %{
          "type" => "doc",
          "content" => [
            %{
              "type" => "paragraph",
              "content" => [
                %{
                  "type" => "text",
                  "text" => "conflict",
                  "marks" => [%{"type" => "code"}, %{"type" => "em"}]
                }
              ]
            }
          ]
        }

        assert {:error, conflict_err} = PmType.cast(conflicting, excl_params)
        assert conflict_err[:reason] == :invalid_document
        assert PmType.load(conflicting, nil, excl_params) == :error
      end

      test "rejects cross-schema %Node{} even when node names overlap", %{params: params} do
        custom_schema =
          Schema.new(%{
            "nodes" => [
              {"doc", %{"content" => "paragraph+"}},
              {"paragraph",
               %{"content" => "text*", "attrs" => %{"align" => %{"default" => "left"}}}},
              {"text", %{"group" => "inline"}}
            ],
            "marks" => []
          })

        alien_doc =
          Schema.node(custom_schema, "doc", nil, [
            Schema.node(custom_schema, "paragraph", %{"align" => "center"}, [
              Schema.text(custom_schema, "alien")
            ])
          ])

        assert {:error, alien_err} = PmType.cast(alien_doc, params)
        assert alien_err[:reason] == :schema_mismatch
        assert PmType.dump(alien_doc, nil, params) == :error

        different_top_schema =
          Schema.new(%{
            "nodes" => [
              {"doc", %{"content" => "custom_block+"}},
              {"custom_block", %{"content" => "text*", "group" => "block"}},
              {"text", %{"group" => "inline"}}
            ],
            "marks" => []
          })

        other_doc =
          Schema.node(different_top_schema, "doc", nil, [
            Schema.node(different_top_schema, "custom_block", nil, [
              Schema.text(different_top_schema, "x")
            ])
          ])

        assert {:error, other_err} = PmType.cast(other_doc, params)
        assert other_err[:reason] == :schema_mismatch
        assert PmType.dump(other_doc, nil, params) == :error
      end

      test "rejects manually constructed invalid %Node{} structs on cast and dump", %{
        schema: schema,
        params: params
      } do
        empty_bq = NodeType.create(Schema.node_type(schema, "blockquote"))
        invalid_doc = NodeType.create(Schema.node_type(schema, "doc"), nil, [empty_bq])

        assert {:error, err} = PmType.cast(invalid_doc, params)
        assert err[:reason] == :invalid_document
        assert PmType.dump(invalid_doc, nil, params) == :error
        assert PmType.dump("not_a_node", nil, params) == :error
        assert PmType.dump(%{}, nil, params) == :error
      end

      test "rejects manually constructed %Node{type: text_type, text: nil} on cast, dump, and validate_document",
           %{schema: schema, params: params} do
        text_type = Schema.node_type(schema, "text")
        p_type = Schema.node_type(schema, "paragraph")
        doc_type = Schema.node_type(schema, "doc")

        bad_text = %Node{
          type: text_type,
          text: nil,
          attrs: %{},
          marks: [],
          content: Fragment.empty()
        }

        bad_doc = NodeType.create(doc_type, nil, [NodeType.create(p_type, nil, [bad_text])])

        assert {:error, err} = PmType.cast(bad_doc, params)
        assert err[:reason] in [:invalid_document, :schema_mismatch]
        assert PmType.dump(bad_doc, nil, params) == :error

        fragment_params = PmType.init(schema: schema, require_top_node: false)
        assert {:error, frag_err} = PmType.cast(bad_text, fragment_params)
        assert frag_err[:reason] in [:invalid_document, :schema_mismatch]
        assert PmType.dump(bad_text, nil, fragment_params) == :error

        cs =
          %Ecto.Changeset{data: %{}, types: %{content: :map}}
          |> Ecto.Changeset.change(%{content: bad_doc})
          |> Validators.validate_document(:content, schema: schema)

        refute cs.valid?
        assert Keyword.has_key?(cs.errors, :content)
      end

      test "enforces optional cast constraints with detailed Gettext error metadata" do
        schema = list_schema()

        constrained =
          PmType.init(
            schema: schema,
            non_empty: true,
            max_bytes: 200,
            max_depth: 3,
            allowed_nodes: ~w(doc paragraph text),
            allowed_marks: ~w(em)
          )

        empty_doc = Schema.node(schema, "doc", nil, [Schema.node(schema, "paragraph", nil, [])])

        assert {:error, empty_err} = PmType.cast(empty_doc, constrained)
        assert empty_err[:reason] == :empty_document
        assert empty_err[:message] == "cannot be empty"

        # Persisted empty docs still load cleanly
        assert {:ok, %Node{}} = PmType.load(Node.to_json(empty_doc), nil, constrained)

        ok_doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "paragraph", nil, [
              Schema.text(schema, "hi", [Schema.mark(schema, "em")])
            ])
          ])

        assert {:ok, %Node{}} = PmType.cast(ok_doc, constrained)

        # Too deep (depth 4)
        bq_doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "blockquote", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "deep")])
            ])
          ])

        assert {:error, depth_err} = PmType.cast(bq_doc, constrained)
        assert depth_err[:reason] == :max_depth_exceeded
        assert depth_err[:message] == "exceeds maximum depth of %{max_depth} (got %{depth})"
        assert depth_err[:max_depth] == 3
        assert depth_err[:depth] == 4

        # Disallowed node (depth 3, within max_depth)
        heading_doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "H1")])
          ])

        assert {:error, node_err} = PmType.cast(heading_doc, constrained)
        assert node_err[:reason] == :disallowed_node
        assert node_err[:message] == "contains disallowed node type %{node}"
        assert node_err[:node] == "heading"

        # Disallowed mark
        strong_doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "paragraph", nil, [
              Schema.text(schema, "hi", [Schema.mark(schema, "strong")])
            ])
          ])

        assert {:error, mark_err} = PmType.cast(strong_doc, constrained)
        assert mark_err[:reason] == :disallowed_mark
        assert mark_err[:message] == "contains disallowed mark type %{mark}"
        assert mark_err[:mark] == "strong"

        # Exceeds max_bytes on %Node{} and JSON map
        big_doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "paragraph", nil, [
              Schema.text(schema, String.duplicate("a", 250))
            ])
          ])

        assert {:error, size_err} = PmType.cast(big_doc, constrained)
        assert size_err[:reason] == :max_bytes_exceeded

        assert size_err[:message] ==
                 "exceeds maximum size of %{max_bytes} bytes (got %{size} bytes)"

        assert size_err[:max_bytes] == 200
        assert size_err[:size] > 200
      end

      test "enforces max_bytes before JSON decode on binary input with Gettext metadata" do
        schema = list_schema()

        doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hi")])
          ])

        compact_json = doc |> Node.to_json() |> ProsemirrorEx.JSON.encode!()
        limit = byte_size(compact_json)

        params = PmType.init(schema: schema, max_bytes: limit)

        # Compact binary within max_bytes casts cleanly
        assert {:ok, %Node{} = cast_doc} = PmType.cast(compact_json, params)
        assert Node.eq(cast_doc, doc)

        # Same small document padded with spaces past max_bytes is rejected before JSON decode
        padded_json = String.duplicate(" ", 20) <> compact_json
        assert byte_size(padded_json) > limit
        assert {:error, pad_err} = PmType.cast(padded_json, params)
        assert pad_err[:reason] == :max_bytes_exceeded
        assert pad_err[:max_bytes] == limit
        assert pad_err[:size] == byte_size(padded_json)

        # Oversized malformed binary is rejected immediately before JSON decode
        oversized_garbage = String.duplicate("[", 10_000)
        assert {:error, garbage_err} = PmType.cast(oversized_garbage, params)
        assert garbage_err[:reason] == :max_bytes_exceeded
        assert garbage_err[:max_bytes] == limit
        assert garbage_err[:size] == 10_000
      end

      test "equal?/3 handles nil, numeric attrs (1 vs 1.0), and diffs", %{
        schema: schema,
        params: params
      } do
        doc1 =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Hi")])
          ])

        doc1_float =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "heading", %{"level" => 1.0}, [Schema.text(schema, "Hi")])
          ])

        doc2 =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "Hi")])
          ])

        assert PmType.equal?(nil, nil, params) == true
        assert PmType.equal?(doc1, nil, params) == false
        assert PmType.equal?(nil, doc1, params) == false
        assert PmType.equal?(doc1, doc1_float, params) == true
        assert PmType.equal?(doc1, doc2, params) == false
      end
    end

    describe "Ecto.Schema compilation and embeds_one roundtrip" do
      defmodule EmbeddedArticle do
        use Ecto.Schema

        alias ProsemirrorEx.Model.Schema
        alias ProsemirrorEx.Schema.{Basic, List}

        @pm_schema Schema.new(%{
                     "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
                     "marks" => Basic.marks()
                   })

        embedded_schema do
          field(:title, :string)
          field(:body, ProsemirrorEx.Ecto.Type, pm_schema: @pm_schema)

          field(:summary, ProsemirrorEx.Ecto.Type,
            pm_schema: {ProsemirrorEx.Ecto.TypeTest, :list_schema, []}
          )
        end
      end

      defmodule ParentPage do
        use Ecto.Schema

        embedded_schema do
          embeds_one(:article, EmbeddedArticle)
        end
      end

      test "casts, dumps, and reloads through Ecto.Schema and embeds_one" do
        schema = list_schema()
        doc = sample_doc(schema)
        json = Node.to_json(doc)

        cs =
          Ecto.Changeset.cast(
            %ParentPage{},
            %{
              "article" => %{
                "title" => "Hello",
                "body" => json,
                "summary" => ProsemirrorEx.JSON.encode!(json)
              }
            },
            []
          )
          |> Ecto.Changeset.cast_embed(:article,
            with: fn article, attrs ->
              Ecto.Changeset.cast(article, attrs, [:title, :body, :summary])
            end
          )

        assert cs.valid?
        page = Ecto.Changeset.apply_changes(cs)
        assert %Node{} = page.article.body
        assert %Node{} = page.article.summary
        assert Node.eq(page.article.body, doc)
        assert Node.eq(page.article.summary, doc)

        dumped = Ecto.embedded_dump(page, :json)
        assert dumped.article.body == json
        assert dumped.article.summary == json

        reloaded = Ecto.embedded_load(ParentPage, dumped, :json)
        assert %Node{} = reloaded.article.body
        assert Node.eq(reloaded.article.body, doc)
      end

      test "supports Tiptap.schema() with MFA resolver" do
        tiptap = Tiptap.schema()
        params = PmType.init(pm_schema: fn -> tiptap end)

        doc =
          Schema.node(tiptap, "doc", nil, [
            Schema.node(tiptap, "paragraph", nil, [
              Schema.text(tiptap, "Tiptap", [Schema.mark(tiptap, "bold")])
            ])
          ])

        assert {:ok, dumped} = PmType.dump(doc, nil, params)
        assert {:ok, loaded} = PmType.load(dumped, nil, params)
        assert PmType.equal?(doc, loaded, params)
      end

      defmodule ConstrainedArticle do
        use Ecto.Schema

        embedded_schema do
          field(:body, ProsemirrorEx.Ecto.Type,
            pm_schema: {ProsemirrorEx.Ecto.TypeTest, :list_schema, []},
            non_empty: true,
            max_bytes: 160,
            max_depth: 3,
            allowed_nodes: ~w(doc paragraph text),
            allowed_marks: ~w(em)
          )
        end
      end

      test "Ecto.Changeset.cast/4 preserves detailed error metadata and Gettext placeholders" do
        translate = fn {msg, opts} ->
          Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
            opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
          end)
        end

        schema = list_schema()

        # Max bytes exceeded on binary input
        oversized =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "paragraph", nil, [
              Schema.text(schema, String.duplicate("z", 200))
            ])
          ])
          |> Node.to_json()
          |> ProsemirrorEx.JSON.encode!()

        cs_bytes = Ecto.Changeset.cast(%ConstrainedArticle{}, %{"body" => oversized}, [:body])
        refute cs_bytes.valid?
        assert {msg, meta} = cs_bytes.errors[:body]
        assert msg == "exceeds maximum size of %{max_bytes} bytes (got %{size} bytes)"
        assert meta[:reason] == :max_bytes_exceeded
        assert meta[:max_bytes] == 160
        assert meta[:size] == byte_size(oversized)

        assert %{body: [rendered_bytes]} = Ecto.Changeset.traverse_errors(cs_bytes, translate)

        assert rendered_bytes ==
                 "exceeds maximum size of 160 bytes (got #{byte_size(oversized)} bytes)"

        # Disallowed node
        heading_json = %{
          "type" => "doc",
          "content" => [
            %{
              "type" => "heading",
              "attrs" => %{"level" => 1},
              "content" => [%{"type" => "text", "text" => "H"}]
            }
          ]
        }

        cs_node = Ecto.Changeset.cast(%ConstrainedArticle{}, %{"body" => heading_json}, [:body])
        refute cs_node.valid?

        assert %{body: ["contains disallowed node type heading"]} =
                 Ecto.Changeset.traverse_errors(cs_node, translate)

        # Disallowed mark
        strong_json = %{
          "type" => "doc",
          "content" => [
            %{
              "type" => "paragraph",
              "content" => [
                %{"type" => "text", "text" => "B", "marks" => [%{"type" => "strong"}]}
              ]
            }
          ]
        }

        cs_mark = Ecto.Changeset.cast(%ConstrainedArticle{}, %{"body" => strong_json}, [:body])
        refute cs_mark.valid?

        assert %{body: ["contains disallowed mark type strong"]} =
                 Ecto.Changeset.traverse_errors(cs_mark, translate)

        # Empty document
        empty_json = %{"type" => "doc", "content" => [%{"type" => "paragraph"}]}
        cs_empty = Ecto.Changeset.cast(%ConstrainedArticle{}, %{"body" => empty_json}, [:body])
        refute cs_empty.valid?
        assert %{body: ["cannot be empty"]} = Ecto.Changeset.traverse_errors(cs_empty, translate)
      end
    end

    describe "upcasters: lazy JSONB migration on load/3" do
      def legacy_upcasters do
        [
          ProsemirrorEx.Migration.rename_node("legacy_para", "paragraph"),
          ProsemirrorEx.Migration.rename_mark("bold", "strong")
        ]
      end

      def versioned_upcasters(from_v, to_v) do
        migrations = [
          {1, 2, [{:rename_node, "v1_para", "v2_para"}]},
          {2, 3, [{:rename_node, "v2_para", "paragraph"}, {:rename_mark, "bold", "strong"}]}
        ]

        ProsemirrorEx.Migration.pipeline(migrations, from: from_v, to: to_v)
      end

      def bad_upcasters_return, do: :not_upcasters

      defmodule MigratingArticle do
        use Ecto.Schema

        embedded_schema do
          field(:body_declarative, ProsemirrorEx.Ecto.Type,
            pm_schema: {ProsemirrorEx.Ecto.TypeTest, :list_schema, []},
            upcasters: [
              {:rename_node, "legacy_para", "paragraph"},
              {:rename_mark, "bold", "strong"}
            ]
          )

          field(:body_mfa2, ProsemirrorEx.Ecto.Type,
            pm_schema: {ProsemirrorEx.Ecto.TypeTest, :list_schema, []},
            upcasters: {ProsemirrorEx.Ecto.TypeTest, :legacy_upcasters}
          )

          field(:body_mfa3, ProsemirrorEx.Ecto.Type,
            pm_schema: {ProsemirrorEx.Ecto.TypeTest, :list_schema, []},
            upcasters: {ProsemirrorEx.Ecto.TypeTest, :versioned_upcasters, [1, 3]}
          )
        end
      end

      test "lazily migrates legacy JSONB via declarative steps, {Mod, :fun}, and {Mod, :fun, args} on load/3" do
        legacy_json = %{
          "type" => "doc",
          "content" => [
            %{
              "type" => "legacy_para",
              "content" => [
                %{"type" => "text", "text" => "migrated", "marks" => [%{"type" => "bold"}]}
              ]
            }
          ]
        }

        v1_json = %{
          "type" => "doc",
          "content" => [
            %{
              "type" => "v1_para",
              "content" => [
                %{"type" => "text", "text" => "from v1", "marks" => [%{"type" => "bold"}]}
              ]
            }
          ]
        }

        loaded =
          Ecto.embedded_load(
            MigratingArticle,
            %{
              "body_declarative" => legacy_json,
              "body_mfa2" => legacy_json,
              "body_mfa3" => v1_json
            },
            :json
          )

        assert %Node{} = loaded.body_declarative
        assert Node.child(loaded.body_declarative, 0).type.name == "paragraph"

        assert hd(Node.child(Node.child(loaded.body_declarative, 0), 0).marks).type.name ==
                 "strong"

        assert Node.eq(loaded.body_declarative, loaded.body_mfa2)

        assert %Node{} = loaded.body_mfa3
        assert Node.text_content(loaded.body_mfa3) == "from v1"
        assert hd(Node.child(Node.child(loaded.body_mfa3, 0), 0).marks).type.name == "strong"

        # cast/2 does NOT run upcasters — incoming writes must match current schema
        cs =
          Ecto.Changeset.cast(%MigratingArticle{}, %{"body_declarative" => legacy_json}, [
            :body_declarative
          ])

        refute cs.valid?
      end

      test "handles nil, 1-arity fun, require_top_node, failing upcasters, and bad MFA return" do
        schema = list_schema()

        fun_params =
          PmType.init(
            schema: schema,
            upcasters: fn json ->
              ProsemirrorEx.Migration.rename_node(json, "old_p", "paragraph")
            end
          )

        assert PmType.load(nil, nil, fun_params) == {:ok, nil}

        old_json = %{
          "type" => "doc",
          "content" => [%{"type" => "old_p", "content" => [%{"type" => "text", "text" => "ok"}]}]
        }

        assert {:ok, %Node{} = loaded} = PmType.load(old_json, nil, fun_params)
        assert Node.text_content(loaded) == "ok"

        # Non-top-node rejected when require_top_node: true (default)
        non_top_json = %{"type" => "old_p", "content" => [%{"type" => "text", "text" => "frag"}]}
        assert PmType.load(non_top_json, nil, fun_params) == :error

        non_top_params =
          PmType.init(
            schema: schema,
            require_top_node: false,
            upcasters: [{:rename_node, "old_p", "paragraph"}]
          )

        assert {:ok, %Node{type: %{name: "paragraph"}}} =
                 PmType.load(non_top_json, nil, non_top_params)

        # Failing or raising upcaster returns :error cleanly
        err_params = PmType.init(schema: schema, upcasters: fn _ -> {:error, :boom} end)
        assert PmType.load(old_json, nil, err_params) == :error

        raise_params = PmType.init(schema: schema, upcasters: fn _ -> raise "boom" end)
        assert PmType.load(old_json, nil, raise_params) == :error

        # Misconfigured MFA returning non-upcaster raises ArgumentError
        bad_mfa_params =
          PmType.init(schema: schema, upcasters: {__MODULE__, :bad_upcasters_return})

        assert_raise ArgumentError, ~r/to return a list of upcasters/, fn ->
          PmType.load(old_json, nil, bad_mfa_params)
        end
      end
    end

    describe "property tests" do
      property "cast -> dump -> JSON -> load -> equal? roundtrips arbitrary text and marks" do
        schema = list_schema()
        params = PmType.init(schema: schema)

        check all(
                text <- StreamData.string(:utf8, min_length: 1, max_length: 40),
                use_em? <- StreamData.boolean(),
                use_strong? <- StreamData.boolean()
              ) do
          marks =
            []
            |> then(&if(use_em?, do: [Schema.mark(schema, "em") | &1], else: &1))
            |> then(&if(use_strong?, do: [Schema.mark(schema, "strong") | &1], else: &1))

          doc =
            Schema.node(schema, "doc", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, text, marks)])
            ])

          json = Node.to_json(doc)
          assert {:ok, cast_doc} = PmType.cast(json, params)
          assert {:ok, dumped} = PmType.dump(cast_doc, nil, params)
          wire = dumped |> ProsemirrorEx.JSON.encode!() |> ProsemirrorEx.JSON.decode!()
          assert {:ok, loaded} = PmType.load(wire, nil, params)
          assert PmType.equal?(doc, loaded, params)
        end
      end
    end
  end

  defmodule ProsemirrorEx.Ecto.TypeMaxBytesExpansionTest do
    use ExUnit.Case, async: true

    alias ProsemirrorEx.Ecto.Type, as: PmType
    alias ProsemirrorEx.Model.{Node, Schema}

    test "H2: casting a compact JSON string enforces max_bytes against normalized schema-expanded JSON" do
      big_default = String.duplicate("x", 200)

      schema =
        Schema.new(%{
          "nodes" => [
            {"doc", %{"content" => "block+"}},
            {"paragraph",
             %{
               "content" => "inline*",
               "group" => "block",
               "attrs" => %{"meta" => %{"default" => big_default}}
             }},
            {"text", %{"group" => "inline"}}
          ],
          "marks" => []
        })

      # Raw string omits the default attr, so byte_size is tiny (~45 bytes)
      compact_json = ~s({"type":"doc","content":[{"type":"paragraph"}]})
      assert byte_size(compact_json) < 60

      # Normalized JSON expands "meta" => 200 bytes, exceeding max_bytes: 120
      params = PmType.init(schema: schema, max_bytes: 120)
      assert {:error, err} = PmType.cast(compact_json, params)
      assert err[:reason] == :max_bytes_exceeded
      assert err[:max_bytes] == 120
      assert err[:size] > 120

      # Raw string already exceeding max_bytes fails immediately before decoding
      oversized_raw = String.duplicate(" ", 150) <> compact_json
      assert {:error, raw_err} = PmType.cast(oversized_raw, params)
      assert raw_err[:reason] == :max_bytes_exceeded
      assert raw_err[:size] == byte_size(oversized_raw)

      # With a sufficient max_bytes cap, both raw and normalized JSON pass
      generous = PmType.init(schema: schema, max_bytes: 500)
      assert {:ok, %Node{} = cast_doc} = PmType.cast(compact_json, generous)
      assert Node.child(cast_doc, 0).attrs["meta"] == big_default
    end
  end
end
