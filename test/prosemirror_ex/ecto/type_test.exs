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
      test "accepts :pm_schema, :document_schema, :prosemirror_schema, and standalone :schema" do
        schema = list_schema()

        for key <- [:pm_schema, :document_schema, :prosemirror_schema, :schema] do
          params = PmType.init([{key, schema}])
          assert params.schema == schema
          assert PmType.type(params) == :map
          assert PmType.embed_as(:json, params) == :dump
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
        bad_inputs = [
          123,
          "not json",
          "[]",
          "\"hello\"",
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

        for bad <- bad_inputs do
          assert PmType.cast(bad, params) == :error
        end

        for bad <- Enum.reject(bad_inputs, &is_binary/1) do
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

        assert PmType.cast(conflicting, excl_params) == :error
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

        assert PmType.cast(alien_doc, params) == :error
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

        assert PmType.cast(other_doc, params) == :error
        assert PmType.dump(other_doc, nil, params) == :error
      end

      test "rejects manually constructed invalid %Node{} structs on cast and dump", %{
        schema: schema,
        params: params
      } do
        empty_bq = NodeType.create(Schema.node_type(schema, "blockquote"))
        invalid_doc = NodeType.create(Schema.node_type(schema, "doc"), nil, [empty_bq])

        assert PmType.cast(invalid_doc, params) == :error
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

        assert PmType.cast(bad_doc, params) == :error
        assert PmType.dump(bad_doc, nil, params) == :error

        fragment_params = PmType.init(schema: schema, require_top_node: false)
        assert PmType.cast(bad_text, fragment_params) == :error
        assert PmType.dump(bad_text, nil, fragment_params) == :error

        cs =
          %Ecto.Changeset{data: %{}, types: %{content: :map}}
          |> Ecto.Changeset.change(%{content: bad_doc})
          |> Validators.validate_document(:content, schema: schema)

        refute cs.valid?
        assert Keyword.has_key?(cs.errors, :content)
      end

      test "enforces optional cast constraints (non_empty, max_bytes, max_depth, allowed_nodes/marks)" do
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
        assert PmType.cast(empty_doc, constrained) == :error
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

        assert PmType.cast(bq_doc, constrained) == :error

        # Disallowed mark
        strong_doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "paragraph", nil, [
              Schema.text(schema, "hi", [Schema.mark(schema, "strong")])
            ])
          ])

        assert PmType.cast(strong_doc, constrained) == :error
      end

      test "enforces max_bytes before JSON decode on binary input" do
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
        assert PmType.cast(padded_json, params) == :error

        # Oversized malformed binary is rejected immediately before JSON decode
        oversized_garbage = String.duplicate("[", 10_000)
        assert PmType.cast(oversized_garbage, params) == :error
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

  defmodule ProsemirrorEx.Ecto.TypeNoDoubleEncodeTest do
    use ExUnit.Case, async: false

    alias ProsemirrorEx.Ecto.Type, as: PmType
    alias ProsemirrorEx.Model.{Node, Schema}
    alias ProsemirrorEx.Schema.Basic

    defmodule DecodeOnlyJsonLib do
      def decode(binary) do
        if Code.ensure_loaded?(Elixir.JSON) do
          Elixir.JSON.decode(binary)
        else
          Jason.decode(binary)
        end
      end

      def decode!(binary) do
        if Code.ensure_loaded?(Elixir.JSON) do
          Elixir.JSON.decode!(binary)
        else
          Jason.decode!(binary)
        end
      end

      def encode_to_iodata(_term) do
        raise "unexpected re-encoding during Ecto.Type.cast/2 of binary input"
      end

      def encode!(_term) do
        raise "unexpected re-encoding during Ecto.Type.cast/2 of binary input"
      end
    end

    test "casting a JSON binary with max_bytes does not re-encode the decoded Node back to JSON" do
      schema = Basic.schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "no double encode")])
        ])

      json_str = ProsemirrorEx.JSON.encode!(doc)
      params = PmType.init(schema: schema, max_bytes: byte_size(json_str) + 16)

      prev = Application.get_env(:prosemirror_ex, :json_library)
      Application.put_env(:prosemirror_ex, :json_library, DecodeOnlyJsonLib)

      try do
        assert {:ok, %Node{} = cast_doc} = PmType.cast(json_str, params)
        assert Node.eq(cast_doc, doc)
      after
        if is_nil(prev) do
          Application.delete_env(:prosemirror_ex, :json_library)
        else
          Application.put_env(:prosemirror_ex, :json_library, prev)
        end
      end
    end
  end
end
