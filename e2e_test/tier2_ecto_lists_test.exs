defmodule ProsemirrorEx.E2E.Tier2EctoListsTest do
  use ExUnit.Case, async: true

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.E2EHelper
  alias ProsemirrorEx.Model.{Node, NodeType, ResolvedPos, Schema, Utf16}
  alias ProsemirrorEx.Schema.{Basic, List}
  alias ProsemirrorEx.Schema.List, as: SchemaList
  alias ProsemirrorEx.Transform
  alias ProsemirrorEx.Transform.Step

  @moduletag :e2e
  @moduletag :tier2
  @moduletag :m4

  # ── Dynamic Ecto Adapters ─────────────────────────────────────────────

  defp require_ecto_type! do
    E2EHelper.require_module!(Ecto.Type)
    E2EHelper.require_module!(ProsemirrorEx.Ecto.Type)
  end

  defp require_ecto_validators! do
    E2EHelper.require_module!(Ecto.Schema)
    E2EHelper.require_module!(Ecto.Changeset)
    E2EHelper.require_module!(ProsemirrorEx.Ecto.Type)
    E2EHelper.require_module!(ProsemirrorEx.Ecto.Validators)
  end

  defp ecto_init(schema) do
    mod = require_ecto_type!()

    if function_exported?(mod, :init, 1) do
      apply(mod, :init, [[schema: schema]])
    else
      schema
    end
  end

  defp ecto_cast(value, params) do
    mod = require_ecto_type!()
    apply(mod, :cast, [value, params])
  end

  defp ecto_load(value, params) do
    mod = require_ecto_type!()

    if function_exported?(mod, :load, 3) do
      apply(mod, :load, [value, nil, params])
    else
      apply(mod, :load, [value, params])
    end
  end

  defp ecto_dump(value, params) do
    mod = require_ecto_type!()

    if function_exported?(mod, :dump, 3) do
      apply(mod, :dump, [value, nil, params])
    else
      apply(mod, :dump, [value, params])
    end
  end

  defp ecto_equal?(a, b, params) do
    mod = require_ecto_type!()

    if function_exported?(mod, :equal?, 3) do
      apply(mod, :equal?, [a, b, params])
    else
      apply(mod, :equal?, [a, b])
    end
  end

  defp compile_ecto_schema_module!(schema) do
    require_ecto_validators!()
    uniq = System.unique_integer([:positive])
    mod_name = "ProsemirrorEx.E2E.Tier2EctoDoc#{uniq}"
    pt_key = {__MODULE__, :schema, uniq}
    :persistent_term.put(pt_key, schema)

    try do
      code = """
      defmodule #{mod_name} do
        use Ecto.Schema

        @pm_schema :persistent_term.get(#{inspect(pt_key)})

        embedded_schema do
          field :content, ProsemirrorEx.Ecto.Type, pm_schema: @pm_schema
        end
      end
      """

      [{compiled_mod, _}] = Code.compile_string(code)
      compiled_mod
    after
      :persistent_term.erase(pt_key)
    end
  end

  defp apply_doc_validator(changeset, field, schema) do
    mod = E2EHelper.require_module!(ProsemirrorEx.Ecto.Validators)

    cond do
      function_exported?(mod, :validate_document, 3) ->
        apply(mod, :validate_document, [changeset, field, [schema: schema]])

      function_exported?(mod, :validate_document, 2) ->
        apply(mod, :validate_document, [changeset, field])

      function_exported?(mod, :validate_prosemirror, 3) ->
        apply(mod, :validate_prosemirror, [changeset, field, [schema: schema]])

      function_exported?(mod, :validate_prosemirror, 2) ->
        apply(mod, :validate_prosemirror, [changeset, field])

      function_exported?(mod, :validate_schema, 3) ->
        apply(mod, :validate_schema, [changeset, field, schema])

      true ->
        flunk(
          "Expected #{inspect(mod)} to export validate_document/2-3, validate_prosemirror/2-3, or validate_schema/3"
        )
    end
  end

  defp apply_non_empty_validator(changeset, field) do
    mod = E2EHelper.require_module!(ProsemirrorEx.Ecto.Validators)

    cond do
      function_exported?(mod, :validate_not_empty, 2) ->
        apply(mod, :validate_not_empty, [changeset, field])

      function_exported?(mod, :validate_non_empty, 2) ->
        apply(mod, :validate_non_empty, [changeset, field])

      function_exported?(mod, :validate_document, 3) ->
        apply(mod, :validate_document, [changeset, field, [non_empty: true]])

      function_exported?(mod, :validate_prosemirror, 3) ->
        apply(mod, :validate_prosemirror, [changeset, field, [non_empty: true]])

      true ->
        flunk("Expected #{inspect(mod)} to export a non-empty document validator")
    end
  end

  # ── Dynamic Schema.List Transform Adapters ────────────────────────────

  defp assert_rejected_or_noop!(res, orig_doc) do
    case res do
      nil ->
        :ok

      {:error, _reason} ->
        :ok

      %Transform{} = tr ->
        E2EHelper.assert_valid_doc!(tr.doc)
        assert not Transform.doc_changed?(tr) or Node.eq(tr.doc, orig_doc)

      {:ok, %Transform{} = tr} ->
        E2EHelper.assert_valid_doc!(tr.doc)
        assert not Transform.doc_changed?(tr) or Node.eq(tr.doc, orig_doc)

      other ->
        flunk(
          "Expected rejection (nil / {:error, _} / unchanged Transform), got: #{inspect(other)}"
        )
    end
  end

  defp call_list_op!(fun, tr, pos_or_range, type) do
    E2EHelper.require_module!(SchemaList)

    unless function_exported?(SchemaList, fun, 3) do
      flunk("Expected ProsemirrorEx.Schema.List.#{fun}/3 to be exported")
    end

    apply(SchemaList, fun, [tr, pos_or_range, type])
  end

  defp normalize_tr_ok!({:ok, %Transform{} = tr}), do: tr
  defp normalize_tr_ok!(%Transform{} = tr), do: tr

  defp normalize_tr_ok!(other) do
    flunk("Expected %Transform{} or {:ok, %Transform{}}, got: #{inspect(other)}")
  end

  # ── Tests 1-4: R4.6 Optionality & Ecto Boundaries ─────────────────────

  describe "R4.6: Optional :ecto policy & Ecto boundaries" do
    test "optional :ecto dependency policy and runtime availability guard" do
      deps = Mix.Project.config()[:deps]

      # Zero required runtime dependencies; :ecto is optional: true
      runtime_deps =
        Enum.filter(deps, fn dep ->
          opts =
            case dep do
              {_name, _req, opts} when is_list(opts) -> opts
              {_name, opts} when is_list(opts) -> opts
              _ -> []
            end

          only = Keyword.get(opts, :only)
          optional = Keyword.get(opts, :optional, false)
          is_nil(only) and not optional
        end)

      assert Enum.map(runtime_deps, &elem(&1, 0)) == []

      case Enum.find(deps, &(elem(&1, 0) == :ecto)) do
        nil ->
          flunk("Expected {:ecto, _, optional: true} to be declared in mix.exs for v0.5.0")

        ecto_dep ->
          opts = elem(ecto_dep, tuple_size(ecto_dep) - 1)
          assert Keyword.get(opts, :optional) == true
      end

      # Core Model/Transform/Schema.List work completely independently of Ecto
      schema = E2EHelper.list_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "independent")])
        ])

      E2EHelper.assert_valid_doc!(doc)
      E2EHelper.assert_json_roundtrip!(schema, doc)

      # If :ecto is loaded in the environment, Ecto integration modules must also be loaded
      if Code.ensure_loaded?(Ecto.Type) do
        assert Code.ensure_loaded?(ProsemirrorEx.Ecto.Type)
        assert Code.ensure_loaded?(ProsemirrorEx.Ecto.Validators)
      end
    end

    @tag :requires_ecto
    test "Ecto.Type rejects malformed JSON, unknown nodes/marks, invalid attrs, and schema mismatch without raising" do
      schema = E2EHelper.list_schema()

      other_schema =
        Schema.new(%{
          "nodes" => [
            {"doc", %{"content" => "custom_block+"}},
            {"custom_block", %{"content" => "text*", "group" => "block"}},
            {"text", %{"group" => "inline"}}
          ],
          "marks" => []
        })

      params = ecto_init(schema)

      other_doc =
        Schema.node(other_schema, "doc", nil, [
          Schema.node(other_schema, "custom_block", nil, [Schema.text(other_schema, "alien")])
        ])

      # Standard Ecto.ParameterizedType nil handling (nullable columns) + allow_nil: false
      assert ecto_cast(nil, params) == {:ok, nil}
      assert ecto_load(nil, params) == {:ok, nil}
      assert ecto_dump(nil, params) == {:ok, nil}
      strict_params = apply(require_ecto_type!(), :init, [[schema: schema, allow_nil: false]])
      assert ecto_cast(nil, strict_params) == :error

      invalid_inputs = [
        123,
        "not_a_map",
        %{"type" => "nonexistent_node"},
        %{"type" => "doc", "content" => [%{"type" => "text", "text" => "illegal top text"}]},
        %{
          "type" => "doc",
          "content" => [
            %{
              "type" => "heading",
              "attrs" => %{"level" => "nan"},
              "content" => [%{"type" => "text", "text" => "bad"}]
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
              "content" => [
                %{
                  "type" => "text",
                  "text" => "disallowed_mark",
                  "marks" => [%{"type" => "em"}]
                }
              ]
            }
          ]
        },
        other_doc
      ]

      for bad <- invalid_inputs do
        result = ecto_cast(bad, params)
        assert result == :error or match?({:error, [_ | _]}, result)
      end

      for bad <- Enum.reject(invalid_inputs, &is_struct(&1, Node)) do
        assert ecto_load(bad, params) == :error
      end

      # Conflicting marks (schema where code excludes all other marks)
      excl_schema =
        Schema.new(%{
          "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
          "marks" =>
            Enum.map(Basic.marks(), fn
              {"code", spec} -> {"code", Map.put(spec, "excludes", "_")}
              other -> other
            end)
        })

      excl_params = ecto_init(excl_schema)

      conflicting_marks = %{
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

      assert match?({:error, [_ | _]}, ecto_cast(conflicting_marks, excl_params))
      assert ecto_load(conflicting_marks, excl_params) == :error

      assert ecto_dump("not_a_node", params) == :error
      assert ecto_dump(%{}, params) == :error
      assert ecto_dump(other_doc, params) == :error
    end

    @tag :requires_ecto
    test "Ecto.Changeset and Ecto.Validators reject invalid documents and empty content" do
      schema = E2EHelper.list_schema()
      ecto_mod = compile_ecto_schema_module!(schema)

      # (a) Malformed ProseMirror JSON in Ecto.Changeset.cast
      cs_bad_json =
        apply(Ecto.Changeset, :cast, [
          struct(ecto_mod),
          %{"content" => %{"type" => "unknown_node"}},
          [:content]
        ])

      assert cs_bad_json.valid? == false
      assert Keyword.has_key?(cs_bad_json.errors, :content)

      # (b) Manually constructed invalid %Node{} (empty blockquote violating "block+")
      invalid_bq = NodeType.create(Schema.node_type(schema, "blockquote"))
      invalid_doc = NodeType.create(Schema.node_type(schema, "doc"), nil, [invalid_bq])

      cs_invalid_node =
        apply(Ecto.Changeset, :cast, [
          struct(ecto_mod),
          %{"content" => invalid_doc},
          [:content]
        ])
        |> apply_doc_validator(:content, schema)

      assert cs_invalid_node.valid? == false
      assert Keyword.has_key?(cs_invalid_node.errors, :content)

      # (c) Empty paragraph document rejected by non-empty validator
      empty_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [])
        ])

      cs_empty =
        apply(Ecto.Changeset, :cast, [
          struct(ecto_mod),
          %{"content" => empty_doc},
          [:content]
        ])
        |> apply_non_empty_validator(:content)

      assert cs_empty.valid? == false
      assert Keyword.has_key?(cs_empty.errors, :content)
    end

    @tag :requires_ecto
    test "Ecto.Type.equal? handles nil, numeric attr equivalence (1 vs 1.0), and mark/attr diffs" do
      schema = E2EHelper.list_schema()
      params = ecto_init(schema)
      em = Schema.mark(schema, "em")

      doc_int =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Title")])
        ])

      doc_float =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 1.0}, [Schema.text(schema, "Title")])
        ])

      doc_marked =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Title", [em])])
        ])

      doc_h2 =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "Title")])
        ])

      assert ecto_equal?(nil, nil, params) == true
      assert ecto_equal?(doc_int, nil, params) == false
      assert ecto_equal?(nil, doc_int, params) == false
      assert ecto_equal?(doc_int, doc_float, params) == true
      assert ecto_equal?(doc_int, doc_marked, params) == false
      assert ecto_equal?(doc_int, doc_h2, params) == false
    end
  end

  # ── Tests 5-8: R5.1 Schema.List Boundary & Negative Cases ─────────────

  describe "R5.1: ProsemirrorEx.Schema.List boundary & negative cases" do
    test "sink_list_item rejects sinking first item and schemas where list_item disallows nested lists" do
      schema = E2EHelper.list_schema()
      list_item = Schema.node_type(schema, "list_item")

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "bullet_list", nil, [
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "first")])
            ]),
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "second")])
            ])
          ])
        ])

      # (a) First item cannot be sunk
      res_first = call_list_op!(:sink_list_item, Transform.new(doc), 4, list_item)
      assert_rejected_or_noop!(res_first, doc)

      # (b) Flat list schema where list_item allows only "paragraph" (no nested list)
      flat_schema =
        Schema.new(%{
          "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph", "block"),
          "marks" => Basic.marks()
        })

      flat_li = Schema.node_type(flat_schema, "list_item")

      flat_doc =
        Schema.node(flat_schema, "doc", nil, [
          Schema.node(flat_schema, "bullet_list", nil, [
            Schema.node(flat_schema, "list_item", nil, [
              Schema.node(flat_schema, "paragraph", nil, [Schema.text(flat_schema, "one")])
            ]),
            Schema.node(flat_schema, "list_item", nil, [
              Schema.node(flat_schema, "paragraph", nil, [Schema.text(flat_schema, "two")])
            ])
          ])
        ])

      res_flat = call_list_op!(:sink_list_item, Transform.new(flat_doc), 12, flat_li)
      assert_rejected_or_noop!(res_flat, flat_doc)
    end

    test "lift_list_item and split_list_item handle non-list positions and empty trailing list items" do
      schema = E2EHelper.list_schema()
      list_item = Schema.node_type(schema, "list_item")

      plain_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "plain text")]),
          Schema.node(schema, "code_block", nil, [Schema.text(schema, "code")])
        ])

      # (a) Outside a list: both lift_list_item and split_list_item reject/no-op cleanly
      assert_rejected_or_noop!(
        call_list_op!(:lift_list_item, Transform.new(plain_doc), 3, list_item),
        plain_doc
      )

      assert_rejected_or_noop!(
        call_list_op!(:split_list_item, Transform.new(plain_doc), 3, list_item),
        plain_doc
      )

      assert_rejected_or_noop!(
        call_list_op!(:split_list_item, Transform.new(plain_doc), 15, list_item),
        plain_doc
      )

      # (b) Splitting an empty trailing list item exits list to a valid paragraph (or valid split)
      doc_empty_tail =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "bullet_list", nil, [
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "keep")])
            ]),
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [])
            ])
          ])
        ])

      # Empty paragraph inside 2nd list_item:
      # doc -> ul(0..14) -> li1(1..9): p("keep")(2..8) -> li2(9..13): p(10..12) -> inside p is 11
      res_empty = call_list_op!(:split_list_item, Transform.new(doc_empty_tail), 11, list_item)
      tr_empty = normalize_tr_ok!(res_empty)
      E2EHelper.assert_valid_doc!(tr_empty.doc)
      assert Node.text_content(tr_empty.doc) == "keep"
    end

    test "wrap_in_list rejects disallowed content and schemas missing list_item" do
      # (a) Basic schema without list nodes
      basic = E2EHelper.basic_schema()

      p_doc =
        Schema.node(basic, "doc", nil, [
          Schema.node(basic, "paragraph", nil, [Schema.text(basic, "x")])
        ])

      bq_type = Schema.node_type(basic, "blockquote")

      # Even when passing a non-list wrapper or missing list_item in basic schema
      r_from = Node.resolve(p_doc, 2)
      r_to = Node.resolve(p_doc, 2)
      range = ResolvedPos.block_range(r_from, r_to)
      assert range != nil

      res_no_list =
        if function_exported?(SchemaList, :wrap_in_list, 4) do
          apply(SchemaList, :wrap_in_list, [Transform.new(p_doc), range, bq_type, nil])
        else
          call_list_op!(:wrap_in_list, Transform.new(p_doc), range, bq_type)
        end

      assert_rejected_or_noop!(res_no_list, p_doc)

      # (b) Schema where list_item requires "heading" or "paragraph" only: wrapping heading into list fails
      strict_schema =
        Schema.new(%{
          "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph", "block"),
          "marks" => Basic.marks()
        })

      bullet_list = Schema.node_type(strict_schema, "bullet_list")

      h_doc =
        Schema.node(strict_schema, "doc", nil, [
          Schema.node(strict_schema, "heading", %{"level" => 1}, [
            Schema.text(strict_schema, "Heading")
          ])
        ])

      hr_from = Node.resolve(h_doc, 2)
      hr_to = Node.resolve(h_doc, 5)
      h_range = ResolvedPos.block_range(hr_from, hr_to)
      assert h_range != nil

      res_disallowed =
        if function_exported?(SchemaList, :wrap_in_list, 4) do
          apply(SchemaList, :wrap_in_list, [Transform.new(h_doc), h_range, bullet_list, nil])
        else
          call_list_op!(:wrap_in_list, Transform.new(h_doc), h_range, bullet_list)
        end

      assert_rejected_or_noop!(res_disallowed, h_doc)
    end

    test "pure list transforms preserve UTF-16 emoji positions and produce invertible, JSON-serializable Steps" do
      schema = E2EHelper.list_schema()
      bullet_list = Schema.node_type(schema, "bullet_list")
      list_item = Schema.node_type(schema, "list_item")

      text = "a👋b c🚀d"
      # "a"(1) + "👋"(2) + "b"(1) = 4 UTF-16 units before " c🚀d"
      assert Utf16.length("a👋b") == 4

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, text)])
        ])

      r_from = Node.resolve(doc, 2)
      r_to = Node.resolve(doc, 2)
      range = ResolvedPos.block_range(r_from, r_to)
      assert range != nil

      tr1 =
        if function_exported?(SchemaList, :wrap_in_list, 4) do
          apply(SchemaList, :wrap_in_list, [Transform.new(doc), range, bullet_list, nil])
        else
          call_list_op!(:wrap_in_list, Transform.new(doc), range, bullet_list)
        end
        |> normalize_tr_ok!()

      E2EHelper.assert_valid_doc!(tr1.doc)

      # Split inside paragraph right after "a👋b"
      split_pos = find_text_start!(tr1.doc, text) + Utf16.length("a👋b")

      tr2 = call_list_op!(:split_list_item, tr1, split_pos, list_item) |> normalize_tr_ok!()
      E2EHelper.assert_valid_doc!(tr2.doc)

      bl = Node.child(tr2.doc, 0)
      assert Node.child_count(bl) == 2
      assert Node.text_content(Node.child(bl, 0)) == "a👋b"
      assert Node.text_content(Node.child(bl, 1)) == " c🚀d"

      # Sink 2nd item, then lift it back
      pos_second = find_text_start!(tr2.doc, " c🚀d") + 1

      tr3 = call_list_op!(:sink_list_item, tr2, pos_second, list_item) |> normalize_tr_ok!()
      E2EHelper.assert_valid_doc!(tr3.doc)

      pos_nested = find_text_start!(tr3.doc, " c🚀d") + 1

      tr4 = call_list_op!(:lift_list_item, tr3, pos_nested, list_item) |> normalize_tr_ok!()
      E2EHelper.assert_valid_doc!(tr4.doc)

      # Every step JSON-roundtrips and full step list inverts cleanly back to original doc
      assert Transform.steps(tr4) != []

      for step <- Transform.steps(tr4) do
        json = Step.to_json(step)
        rt = json |> JSON.encode!() |> JSON.decode!() |> then(&Step.from_json(schema, &1))
        assert Step.to_json(rt) == json
      end

      reverted_doc =
        Transform.steps(tr4)
        |> Enum.zip(Transform.docs(tr4))
        |> Enum.reverse()
        |> Enum.reduce(tr4.doc, fn {step, pre_doc}, cur_doc ->
          inv = Step.invert(step, pre_doc)
          res = Step.apply(inv, cur_doc)
          assert res.doc != nil
          res.doc
        end)

      assert Node.eq(reverted_doc, doc)
    end
  end

  defp find_text_start!(doc, target) do
    Node.nodes_between(doc, 0, doc.content.size, fn node, pos, _parent, _idx ->
      if node.text == target, do: throw({:found, pos})
      true
    end)

    flunk("Could not find text #{inspect(target)}")
  catch
    {:found, pos} -> pos
  end
end
