defmodule ProsemirrorEx.E2E.Tier1EctoListsTest do
  use ExUnit.Case, async: true

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.E2EHelper
  alias ProsemirrorEx.Model.{Node, ResolvedPos, Schema}
  alias ProsemirrorEx.Schema.List, as: SchemaList
  alias ProsemirrorEx.Transform.Transform

  @moduletag :e2e
  @moduletag :tier1
  @moduletag :m4

  # ── Dynamic Ecto Adapters (zero compile-time warnings without :ecto) ──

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

  defp ecto_type(params) do
    mod = require_ecto_type!()

    if function_exported?(mod, :type, 1) do
      apply(mod, :type, [params])
    else
      E2EHelper.call_or_fail!(mod, :type, [])
    end
  end

  defp ecto_embed_as(params, format) do
    mod = require_ecto_type!()

    if function_exported?(mod, :embed_as, 2) do
      apply(mod, :embed_as, [format, params])
    else
      E2EHelper.call_or_fail!(mod, :embed_as, [format])
    end
  end

  defp ecto_cast(value, params) do
    mod = require_ecto_type!()

    cond do
      function_exported?(mod, :cast, 2) ->
        apply(mod, :cast, [value, params])

      function_exported?(mod, :cast, 1) ->
        apply(mod, :cast, [value])

      true ->
        flunk("Expected #{inspect(mod)}.cast/2 to be exported")
    end
  end

  defp ecto_dump(value, params) do
    mod = require_ecto_type!()

    cond do
      function_exported?(mod, :dump, 3) ->
        apply(mod, :dump, [value, nil, params])

      function_exported?(mod, :dump, 2) ->
        apply(mod, :dump, [value, params])

      true ->
        flunk("Expected #{inspect(mod)}.dump/3 or dump/2 to be exported")
    end
  end

  defp ecto_load(value, params) do
    mod = require_ecto_type!()

    cond do
      function_exported?(mod, :load, 3) ->
        apply(mod, :load, [value, nil, params])

      function_exported?(mod, :load, 2) ->
        apply(mod, :load, [value, params])

      true ->
        flunk("Expected #{inspect(mod)}.load/3 or load/2 to be exported")
    end
  end

  defp ecto_equal?(a, b, params) do
    mod = require_ecto_type!()

    cond do
      function_exported?(mod, :equal?, 3) ->
        apply(mod, :equal?, [a, b, params])

      function_exported?(mod, :equal?, 2) ->
        apply(mod, :equal?, [a, b])

      true ->
        flunk("Expected #{inspect(mod)}.equal?/3 or equal?/2 to be exported")
    end
  end

  defp compile_ecto_schema_module!(schema) do
    require_ecto_validators!()
    uniq = System.unique_integer([:positive])
    mod_name = "ProsemirrorEx.E2E.EctoDoc#{uniq}"

    # Store schema temporarily in persistent_term for compile-time field option lookup,
    # then clean up after compilation.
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

  # ── Dynamic Schema.List Transform Adapters ────────────────────────────

  defp normalize_tr_result({:ok, %Transform{} = tr}), do: tr
  defp normalize_tr_result(%Transform{} = tr), do: tr

  defp normalize_tr_result(other) do
    flunk(
      "Expected list transform to succeed with %Transform{} or {:ok, %Transform{}}, got: #{inspect(other)}"
    )
  end

  defp call_wrap_in_list!(%Transform{} = tr, from_pos, to_pos, list_type, attrs \\ nil) do
    E2EHelper.require_module!(SchemaList)
    r_from = Node.resolve(tr.doc, from_pos)
    r_to = Node.resolve(tr.doc, to_pos)
    range = ResolvedPos.block_range(r_from, r_to)
    assert range != nil

    cond do
      function_exported?(SchemaList, :wrap_in_list, 4) ->
        apply(SchemaList, :wrap_in_list, [tr, range, list_type, attrs]) |> normalize_tr_result()

      function_exported?(SchemaList, :wrap_in_list, 3) ->
        if attrs do
          flunk("Schema.List.wrap_in_list/4 required when attrs are provided")
        else
          apply(SchemaList, :wrap_in_list, [tr, range, list_type]) |> normalize_tr_result()
        end

      function_exported?(SchemaList, :wrap_in_list, 5) ->
        apply(SchemaList, :wrap_in_list, [tr, from_pos, to_pos, list_type, attrs])
        |> normalize_tr_result()

      true ->
        flunk("Expected ProsemirrorEx.Schema.List.wrap_in_list/3-5 to be exported")
    end
  end

  defp call_split_list_item!(%Transform{} = tr, pos, item_type) do
    E2EHelper.require_module!(SchemaList)

    cond do
      function_exported?(SchemaList, :split_list_item, 3) ->
        apply(SchemaList, :split_list_item, [tr, pos, item_type]) |> normalize_tr_result()

      function_exported?(SchemaList, :split_list_item, 4) ->
        apply(SchemaList, :split_list_item, [tr, pos, item_type, nil]) |> normalize_tr_result()

      true ->
        flunk("Expected ProsemirrorEx.Schema.List.split_list_item/3-4 to be exported")
    end
  end

  defp call_sink_list_item!(%Transform{} = tr, pos, item_type) do
    E2EHelper.require_module!(SchemaList)

    if function_exported?(SchemaList, :sink_list_item, 3) do
      apply(SchemaList, :sink_list_item, [tr, pos, item_type]) |> normalize_tr_result()
    else
      flunk("Expected ProsemirrorEx.Schema.List.sink_list_item/3 to be exported")
    end
  end

  defp call_lift_list_item!(%Transform{} = tr, pos, item_type) do
    E2EHelper.require_module!(SchemaList)

    if function_exported?(SchemaList, :lift_list_item, 3) do
      apply(SchemaList, :lift_list_item, [tr, pos, item_type]) |> normalize_tr_result()
    else
      flunk("Expected ProsemirrorEx.Schema.List.lift_list_item/3 to be exported")
    end
  end

  defp sample_list_doc(schema) do
    em = Schema.mark(schema, "em")

    link =
      Schema.mark(schema, "link", %{"href" => "https://elixir-lang.org", "title" => "Elixir"})

    Schema.node(schema, "doc", nil, [
      Schema.node(schema, "heading", %{"level" => 1}, [
        Schema.text(schema, "Guide")
      ]),
      Schema.node(schema, "paragraph", nil, [
        Schema.text(schema, "Read "),
        Schema.text(schema, "docs", [em, link])
      ]),
      Schema.node(schema, "bullet_list", nil, [
        Schema.node(schema, "list_item", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Item A")])
        ]),
        Schema.node(schema, "list_item", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Item B")])
        ])
      ])
    ])
  end

  # ── Tests 1-4: R4.6 Ecto.Type & Ecto.Validators ───────────────────────

  describe "R4.6: ProsemirrorEx.Ecto.Type & Validators" do
    @tag :requires_ecto
    test "Ecto.Type init, type, embed_as, cast, dump, load, and equal? with Node and JSON map" do
      schema = E2EHelper.list_schema()
      params = ecto_init(schema)
      doc = sample_list_doc(schema)
      json = Node.to_json(doc)

      assert ecto_type(params) == :map
      assert ecto_embed_as(params, :json) in [:self, :dump]

      assert {:ok, %Node{} = cast_from_node} = ecto_cast(doc, params)
      E2EHelper.assert_valid_doc!(cast_from_node)
      assert Node.eq(cast_from_node, doc)

      assert {:ok, %Node{} = cast_from_json} = ecto_cast(json, params)
      E2EHelper.assert_valid_doc!(cast_from_json)
      assert Node.eq(cast_from_json, doc)

      assert {:ok, dumped} = ecto_dump(doc, params)
      assert dumped == json

      assert {:ok, %Node{} = loaded} = ecto_load(dumped, params)
      E2EHelper.assert_valid_doc!(loaded)
      assert Node.eq(loaded, doc)

      assert ecto_equal?(doc, loaded, params) == true
    end

    @tag :requires_ecto
    test "Ecto.Schema and Ecto.Changeset cast JSON map and validate via Ecto.Validators" do
      schema = E2EHelper.list_schema()
      ecto_mod = compile_ecto_schema_module!(schema)
      doc = sample_list_doc(schema)
      json = Node.to_json(doc)

      struct_val = struct(ecto_mod)
      changeset = apply(Ecto.Changeset, :cast, [struct_val, %{"content" => json}, [:content]])
      changeset = apply_doc_validator(changeset, :content, schema)

      assert changeset.valid? == true
      assert changeset.errors == []

      applied = apply(Ecto.Changeset, :apply_changes, [changeset])
      assert %Node{} = applied.content
      E2EHelper.assert_valid_doc!(applied.content)
      assert Node.eq(applied.content, doc)
    end

    @tag :requires_ecto
    test "Ecto.Type JSON wire round-trip with Jason preserves UTF-16 emoji, attrs, and lists" do
      schema = E2EHelper.list_schema()
      params = ecto_init(schema)

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 2}, [
            Schema.text(schema, "hi 👋"),
            Schema.node(schema, "image", %{"src" => "https://example.com/a.png", "alt" => "pic"})
          ]),
          Schema.node(schema, "ordered_list", %{"order" => 5}, [
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "step five 🚀")])
            ])
          ])
        ])

      assert {:ok, dumped} = ecto_dump(doc, params)
      wire_decoded = dumped |> Jason.encode!() |> Jason.decode!()
      assert {:ok, %Node{} = loaded} = ecto_load(wire_decoded, params)

      E2EHelper.assert_valid_doc!(loaded)
      assert Node.eq(loaded, doc)
      assert Node.text_content(loaded) == "hi 👋step five 🚀"
    end

    @tag :requires_ecto
    test "Ecto.Validators accepts valid multi-block documents under schema rules" do
      schema = E2EHelper.list_schema()
      ecto_mod = compile_ecto_schema_module!(schema)

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "First paragraph")]),
          Schema.node(schema, "blockquote", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Quoted insight")])
          ])
        ])

      changeset =
        apply(Ecto.Changeset, :cast, [struct(ecto_mod), %{"content" => doc}, [:content]])
        |> apply_doc_validator(:content, schema)

      assert changeset.valid? == true
      assert changeset.errors == []
    end
  end

  # ── Tests 5-8: R5.1 Schema.List Pure Transforms ────────────────────────

  describe "R5.1: ProsemirrorEx.Schema.List pure transforms" do
    test "wrap_in_list wraps single and multiple paragraphs into bullet_list and ordered_list" do
      schema = E2EHelper.list_schema()
      bullet_list = Schema.node_type(schema, "bullet_list")
      ordered_list = Schema.node_type(schema, "ordered_list")

      # (a) Single paragraph wrapped in bullet_list
      # doc(0) -> p("one")(1..6)
      doc1 =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "one")])
        ])

      tr1 = Transform.new(doc1) |> call_wrap_in_list!(2, 4, bullet_list)
      E2EHelper.assert_valid_doc!(tr1.doc)
      E2EHelper.assert_json_roundtrip!(schema, tr1.doc)

      assert Node.child_count(tr1.doc) == 1
      bl = Node.child(tr1.doc, 0)
      assert bl.type.name == "bullet_list"
      assert Node.child_count(bl) == 1
      assert Node.child(bl, 0).type.name == "list_item"
      assert Node.text_content(bl) == "one"

      # (b) Two adjacent paragraphs wrapped in ordered_list with order: 3
      # p("one") = 0..5, p("two") = 5..10
      doc2 =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "one")]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "two")])
        ])

      tr2 = Transform.new(doc2) |> call_wrap_in_list!(2, 8, ordered_list, %{"order" => 3})
      E2EHelper.assert_valid_doc!(tr2.doc)
      E2EHelper.assert_json_roundtrip!(schema, tr2.doc)

      ol = Node.child(tr2.doc, 0)
      assert ol.type.name == "ordered_list"
      assert ol.attrs["order"] == 3
      assert Node.child_count(ol) == 2
      assert Node.text_content(Node.child(ol, 0)) == "one"
      assert Node.text_content(Node.child(ol, 1)) == "two"
    end

    test "split_list_item splits a list_item at interior position preserving marks" do
      schema = E2EHelper.list_schema()
      list_item = Schema.node_type(schema, "list_item")
      em = Schema.mark(schema, "em")

      # doc:0 -> ul:1 -> li:2 -> p:3 -> "hello "(3..9) + em("world")(9..14) -> /p:14 -> /li:15 -> /ul:16
      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "bullet_list", nil, [
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [
                Schema.text(schema, "hello "),
                Schema.text(schema, "world", [em])
              ])
            ])
          ])
        ])

      tr = Transform.new(doc) |> call_split_list_item!(9, list_item)
      E2EHelper.assert_valid_doc!(tr.doc)
      E2EHelper.assert_json_roundtrip!(schema, tr.doc)

      bl = Node.child(tr.doc, 0)
      assert bl.type.name == "bullet_list"
      assert Node.child_count(bl) == 2

      first_li = Node.child(bl, 0)
      second_li = Node.child(bl, 1)
      assert Node.text_content(first_li) == "hello "
      assert Node.text_content(second_li) == "world"

      second_p = Node.child(second_li, 0)
      second_text = Node.child(second_p, 0)
      assert Enum.any?(second_text.marks, &(&1.type.name == "em"))
    end

    test "sink_list_item indents a list_item into previous sibling and joins existing nested list" do
      schema = E2EHelper.list_schema()
      list_item = Schema.node_type(schema, "list_item")

      # doc:0 -> ul:1 ->
      #   li1(2..11): p("first")(3..10)
      #   li2(11..21): p("second")(12..20)
      #   li3(21..30): p("third")(22..29)
      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "bullet_list", nil, [
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "first")])
            ]),
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "second")])
            ]),
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "third")])
            ])
          ])
        ])

      # Sink "second" (inside p("second") at pos 14)
      tr1 = Transform.new(doc) |> call_sink_list_item!(14, list_item)
      E2EHelper.assert_valid_doc!(tr1.doc)

      ul1 = Node.child(tr1.doc, 0)
      assert Node.child_count(ul1) == 2
      first_li = Node.child(ul1, 0)
      assert Node.child_count(first_li) == 2
      nested_ul = Node.child(first_li, 1)
      assert nested_ul.type.name == "bullet_list"
      assert Node.child_count(nested_ul) == 1
      assert Node.text_content(Node.child(nested_ul, 0)) == "second"

      # Sink "third" (now at second top-level item; map pos 24 through tr1.mapping)
      pos_third = ProsemirrorEx.Transform.Mapping.map(tr1.mapping, 24)
      tr2 = tr1 |> call_sink_list_item!(pos_third, list_item)
      E2EHelper.assert_valid_doc!(tr2.doc)
      E2EHelper.assert_json_roundtrip!(schema, tr2.doc)

      ul2 = Node.child(tr2.doc, 0)
      assert Node.child_count(ul2) == 1
      joined_nested_ul = Node.child(Node.child(ul2, 0), 1)
      assert joined_nested_ul.type.name == "bullet_list"
      assert Node.child_count(joined_nested_ul) == 2
      assert Node.text_content(Node.child(joined_nested_ul, 0)) == "second"
      assert Node.text_content(Node.child(joined_nested_ul, 1)) == "third"
    end

    test "lift_list_item promotes nested list_item to outer list and lifts top-level item out to doc" do
      schema = E2EHelper.list_schema()
      list_item = Schema.node_type(schema, "list_item")

      # (a) Nested list_item "b" promoted to outer list while keeping "c" valid
      doc_nested =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "bullet_list", nil, [
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "a")]),
              Schema.node(schema, "bullet_list", nil, [
                Schema.node(schema, "list_item", nil, [
                  Schema.node(schema, "paragraph", nil, [Schema.text(schema, "b")])
                ]),
                Schema.node(schema, "list_item", nil, [
                  Schema.node(schema, "paragraph", nil, [Schema.text(schema, "c")])
                ])
              ])
            ])
          ])
        ])

      # Find position inside "b" paragraph dynamically via Node.nodes_between
      pos_b = find_text_pos!(doc_nested, "b")
      tr_nested = Transform.new(doc_nested) |> call_lift_list_item!(pos_b, list_item)
      E2EHelper.assert_valid_doc!(tr_nested.doc)
      E2EHelper.assert_json_roundtrip!(schema, tr_nested.doc)

      outer_ul = Node.child(tr_nested.doc, 0)
      assert outer_ul.type.name == "bullet_list"
      assert Node.child_count(outer_ul) >= 2
      assert Node.text_content(tr_nested.doc) == "abc"

      # (b) Top-level middle item "b" lifted out of bullet_list into doc
      doc_flat =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "bullet_list", nil, [
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "a")])
            ]),
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "b")])
            ]),
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "c")])
            ])
          ])
        ])

      pos_flat_b = find_text_pos!(doc_flat, "b")
      tr_flat = Transform.new(doc_flat) |> call_lift_list_item!(pos_flat_b, list_item)
      E2EHelper.assert_valid_doc!(tr_flat.doc)
      E2EHelper.assert_json_roundtrip!(schema, tr_flat.doc)

      assert Node.child_count(tr_flat.doc) == 3
      assert Node.child(tr_flat.doc, 0).type.name == "bullet_list"
      assert Node.child(tr_flat.doc, 1).type.name == "paragraph"
      assert Node.text_content(Node.child(tr_flat.doc, 1)) == "b"
      assert Node.child(tr_flat.doc, 2).type.name == "bullet_list"
    end
  end

  defp find_text_pos!(doc, target) do
    found =
      Node.nodes_between(doc, 0, doc.content.size, fn node, pos, _parent, _idx ->
        if node.text == target, do: throw({:found, pos + 1})
        true
      end)

    flunk("Could not find text #{inspect(target)} in doc: #{inspect(found)}")
  catch
    {:found, pos} -> pos
  end
end
