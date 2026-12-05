defmodule ProsemirrorEx.E2E.Tier1SchemasDslTest do
  use ExUnit.Case, async: true

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.E2EHelper
  alias ProsemirrorEx.Model.{Node, ResolvedPos, Schema}
  alias ProsemirrorEx.Schema.{Basic, List}
  alias ProsemirrorEx.Transform.Transform

  @moduletag :e2e
  @moduletag :tier1
  @moduletag :m3

  @ordered_map ProsemirrorEx.Schema.OrderedMap
  @tiptap ProsemirrorEx.Schema.Tiptap
  @builder ProsemirrorEx.Builder
  @testing ProsemirrorEx.Testing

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

  defp om_from!(entries) do
    call_first!(@ordered_map, [{:from, [entries]}, {:new, [entries]}])
  end

  defp om_to_list!(om) do
    E2EHelper.require_module!(@ordered_map)

    if function_exported?(@ordered_map, :to_list, 1) do
      apply(@ordered_map, :to_list, [om])
    else
      Enum.to_list(om)
    end
  end

  defp om_get!(om, key) do
    E2EHelper.call_or_fail!(@ordered_map, :get, [om, key])
  end

  defp om_update!(om, key, val) do
    call_first!(@ordered_map, [
      {:update, [om, key, val]},
      {:update, [om, key, val, key]},
      {:put, [om, key, val]}
    ])
  end

  defp om_add_before!(om, target, key, val) do
    call_first!(@ordered_map, [
      {:add_before, [om, target, key, val]},
      {:add_before, [om, target, [{key, val}]]},
      {:add_before, [om, target, {key, val}]},
      {:add_before, [om, target, %{key => val}]}
    ])
  end

  defp om_add_after!(om, target, key, val) do
    call_first!(@ordered_map, [
      {:add_after, [om, target, key, val]},
      {:add_after, [om, target, [{key, val}]]},
      {:add_after, [om, target, {key, val}]},
      {:add_after, [om, target, %{key => val}]}
    ])
  end

  defp om_remove!(om, key) do
    E2EHelper.call_or_fail!(@ordered_map, :remove, [om, key])
  end

  defp om_append!(om, entries) do
    E2EHelper.call_or_fail!(@ordered_map, :append, [om, entries])
  end

  defp om_prepend!(om, entries) do
    E2EHelper.call_or_fail!(@ordered_map, :prepend, [om, entries])
  end

  defp tiptap_schema!(opts \\ nil) do
    if opts == nil do
      call_first!(@tiptap, [{:schema, []}, {:schema, [[]]}, {:schema, [%{}]}])
    else
      call_first!(@tiptap, [{:schema, [opts]}, {:schema, [Map.new(opts)]}])
    end
  end

  defp tiptap_nodes!(opts \\ nil) do
    if opts == nil do
      call_first!(@tiptap, [{:nodes, []}, {:nodes, [[]]}, {:nodes, [%{}]}])
    else
      call_first!(@tiptap, [{:nodes, [opts]}, {:nodes, [Map.new(opts)]}])
    end
  end

  defp tiptap_marks!(opts \\ nil) do
    if opts == nil do
      call_first!(@tiptap, [{:marks, []}, {:marks, [[]]}, {:marks, [%{}]}])
    else
      call_first!(@tiptap, [{:marks, [opts]}, {:marks, [Map.new(opts)]}])
    end
  end

  defp find_type_name!(type_map, candidates) do
    Enum.find(candidates, &Map.has_key?(type_map, &1)) ||
      flunk(
        "Expected schema types #{inspect(Map.keys(type_map))} to include one of #{inspect(candidates)}"
      )
  end

  defp b_node!(schema, type_name, attrs \\ nil, children) do
    E2EHelper.require_module!(@builder)

    cond do
      function_exported?(@builder, :node, 4) ->
        apply(@builder, :node, [schema, type_name, attrs, children])

      attrs in [nil, %{}] and function_exported?(@builder, :node, 3) ->
        apply(@builder, :node, [schema, type_name, children])

      function_exported?(@builder, :for_schema, 1) ->
        dsl = apply(@builder, :for_schema, [schema])
        invoke_dsl_node!(dsl, type_name, attrs, children)

      function_exported?(@builder, :builders, 1) ->
        dsl = apply(@builder, :builders, [schema])
        invoke_dsl_node!(dsl, type_name, attrs, children)

      true ->
        flunk(
          "Expected #{inspect(@builder)} to export node/4, node/3, for_schema/1, or builders/1"
        )
    end
  end

  defp b_leaf!(schema, type_name, attrs \\ nil) do
    E2EHelper.require_module!(@builder)

    cond do
      function_exported?(@builder, :leaf, 3) ->
        apply(@builder, :leaf, [schema, type_name, attrs])

      attrs in [nil, %{}] and function_exported?(@builder, :leaf, 2) ->
        apply(@builder, :leaf, [schema, type_name])

      function_exported?(@builder, :node, 4) ->
        apply(@builder, :node, [schema, type_name, attrs, []])

      attrs in [nil, %{}] and function_exported?(@builder, :node, 3) ->
        apply(@builder, :node, [schema, type_name, []])

      function_exported?(@builder, :for_schema, 1) ->
        dsl = apply(@builder, :for_schema, [schema])
        invoke_dsl_leaf!(dsl, type_name, attrs)

      function_exported?(@builder, :builders, 1) ->
        dsl = apply(@builder, :builders, [schema])
        invoke_dsl_leaf!(dsl, type_name, attrs)

      true ->
        flunk("Expected #{inspect(@builder)} to export leaf/3, node/4, or for_schema/1")
    end
  end

  defp b_mark!(schema, mark_name, attrs \\ nil, children) do
    E2EHelper.require_module!(@builder)

    cond do
      function_exported?(@builder, :mark, 4) ->
        apply(@builder, :mark, [schema, mark_name, attrs, children])

      attrs in [nil, %{}] and function_exported?(@builder, :mark, 3) ->
        apply(@builder, :mark, [schema, mark_name, children])

      function_exported?(@builder, :for_schema, 1) ->
        dsl = apply(@builder, :for_schema, [schema])
        invoke_dsl_mark!(dsl, mark_name, attrs, children)

      function_exported?(@builder, :builders, 1) ->
        dsl = apply(@builder, :builders, [schema])
        invoke_dsl_mark!(dsl, mark_name, attrs, children)

      true ->
        flunk(
          "Expected #{inspect(@builder)} to export mark/4, mark/3, for_schema/1, or builders/1"
        )
    end
  end

  defp invoke_dsl_node!(dsl, name, attrs, children) when is_map(dsl) do
    fun = Map.get(dsl, name) || Map.get(dsl, String.to_atom(name))
    unless is_function(fun), do: flunk("Missing builder function for node #{inspect(name)}")

    cond do
      is_function(fun, 2) -> fun.(attrs || %{}, children)
      is_function(fun, 1) and attrs in [nil, %{}] -> fun.(children)
      true -> flunk("Unexpected arity for node builder #{inspect(name)}")
    end
  end

  defp invoke_dsl_leaf!(dsl, name, attrs) when is_map(dsl) do
    fun = Map.get(dsl, name) || Map.get(dsl, String.to_atom(name))
    unless is_function(fun), do: flunk("Missing builder function for leaf #{inspect(name)}")

    cond do
      is_function(fun, 1) -> fun.(attrs || %{})
      is_function(fun, 0) and attrs in [nil, %{}] -> fun.()
      true -> flunk("Unexpected arity for leaf builder #{inspect(name)}")
    end
  end

  defp invoke_dsl_mark!(dsl, name, attrs, children) when is_map(dsl) do
    fun = Map.get(dsl, name) || Map.get(dsl, String.to_atom(name))
    unless is_function(fun), do: flunk("Missing builder function for mark #{inspect(name)}")

    cond do
      is_function(fun, 2) -> fun.(attrs || %{}, children)
      is_function(fun, 1) and attrs in [nil, %{}] -> fun.(children)
      true -> flunk("Unexpected arity for mark builder #{inspect(name)}")
    end
  end

  defp t_node!(built) do
    E2EHelper.call_or_fail!(@testing, :node, [built])
  end

  defp t_tag!(built, name) do
    E2EHelper.call_or_fail!(@testing, :tag, [built, name])
  end

  defp t_eq!(a, b) do
    E2EHelper.call_or_fail!(@testing, :eq, [a, b])
  end

  # ── Tests (7 isolated happy-path tests) ─────────────────────────────

  test "R4.1: OrderedMap CRUD, positional ordering, and Schema.new/1 compilation" do
    callout_spec = %{"content" => "block+", "group" => "block", "defining" => true}
    aside_spec = %{"content" => "inline*", "group" => "block"}
    epigraph_spec = %{"content" => "paragraph+", "group" => "block"}
    footer_spec = %{"content" => "inline*", "group" => "block"}

    updated_heading = %{
      "attrs" => %{"level" => %{"default" => 2, "validate" => "number"}},
      "content" => "inline*",
      "group" => "block",
      "defining" => true
    }

    om =
      Basic.nodes()
      |> om_from!()
      |> om_update!("heading", updated_heading)
      |> om_add_before!("blockquote", "callout", callout_spec)
      |> om_add_after!("paragraph", "aside", aside_spec)
      |> om_remove!("horizontal_rule")
      |> om_prepend!([{"epigraph", epigraph_spec}])
      |> om_append!([{"footer", footer_spec}])

    assert om_get!(om, "callout") == callout_spec
    assert om_get!(om, "aside") == aside_spec
    assert om_get!(om, "heading")["attrs"]["level"]["default"] == 2
    assert om_get!(om, "horizontal_rule") == nil

    keys = om |> om_to_list!() |> Enum.map(&elem(&1, 0))
    assert hd(keys) == "epigraph"
    assert Elixir.List.last(keys) == "footer"
    refute "horizontal_rule" in keys

    idx_paragraph = Enum.find_index(keys, &(&1 == "paragraph"))
    idx_aside = Enum.find_index(keys, &(&1 == "aside"))
    idx_callout = Enum.find_index(keys, &(&1 == "callout"))
    idx_blockquote = Enum.find_index(keys, &(&1 == "blockquote"))

    assert idx_aside == idx_paragraph + 1
    assert idx_callout + 1 == idx_blockquote

    schema = Schema.new(%{"nodes" => om_to_list!(om), "marks" => Basic.marks()})
    assert Map.has_key?(schema.nodes, "callout")
    assert Map.has_key?(schema.nodes, "aside")
    refute Map.has_key?(schema.nodes, "horizontal_rule")

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "heading", nil, [Schema.text(schema, "H2")]),
        Schema.node(schema, "callout", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "note")])
        ]),
        Schema.node(schema, "aside", nil, [Schema.text(schema, "margin")]),
        Schema.node(schema, "footer", nil, [Schema.text(schema, "end")])
      ])

    E2EHelper.assert_valid_doc!(doc)
    assert Node.child(doc, 0).attrs == %{"level" => 2}
    E2EHelper.assert_json_roundtrip!(schema, doc)
  end

  test "R4.1: OrderedMap composes with Basic.marks() and List.add_list_nodes/3 preserving mark rank" do
    highlight_spec = %{"attrs" => %{"color" => %{"default" => "yellow", "validate" => "string"}}}

    updated_link_spec = %{
      "attrs" => %{
        "href" => %{"validate" => "string"},
        "title" => %{"default" => nil, "validate" => "string|null"},
        "rel" => %{"default" => "noopener", "validate" => "string|null"}
      },
      "inclusive" => false
    }

    marks_om =
      Basic.marks()
      |> om_from!()
      |> om_add_before!("code", "highlight", highlight_spec)
      |> om_update!("link", updated_link_spec)

    mark_keys = marks_om |> om_to_list!() |> Enum.map(&elem(&1, 0))
    assert mark_keys == ["link", "em", "strong", "highlight", "code"]

    nodes =
      Basic.nodes()
      |> om_from!()
      |> om_to_list!()
      |> List.add_list_nodes("paragraph block*", "block")

    schema = Schema.new(%{"nodes" => nodes, "marks" => om_to_list!(marks_om)})

    assert schema.marks["link"].rank < schema.marks["em"].rank
    assert schema.marks["em"].rank < schema.marks["strong"].rank
    assert schema.marks["strong"].rank < schema.marks["highlight"].rank
    assert schema.marks["highlight"].rank < schema.marks["code"].rank

    highlight = Schema.mark(schema, "highlight", %{"color" => "cyan"})
    strong = Schema.mark(schema, "strong")
    link = Schema.mark(schema, "link", %{"href" => "https://elixir-lang.org"})

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "bullet_list", nil, [
          Schema.node(schema, "list_item", nil, [
            Schema.node(schema, "paragraph", nil, [
              Schema.text(schema, "Marked ", [highlight, strong]),
              Schema.text(schema, "site", [link])
            ])
          ])
        ])
      ])

    E2EHelper.assert_valid_doc!(doc)
    roundtripped = E2EHelper.assert_json_roundtrip!(schema, doc)

    p = roundtripped |> Node.child(0) |> Node.child(0) |> Node.child(0)
    first_marks = p |> Node.child(0) |> Map.fetch!(:marks)
    assert Enum.map(first_marks, & &1.type.name) == ["strong", "highlight"]
  end

  test "R4.1: Schema.Tiptap StarterKit exposes nodes, marks, schema, valid doc creation, and JSON round-trip" do
    nodes = tiptap_nodes!()
    marks = tiptap_marks!()
    schema = tiptap_schema!()

    assert is_list(nodes) or is_map(nodes)
    assert is_list(marks) or is_map(marks)
    assert %Schema{} = schema

    p_name = find_type_name!(schema.nodes, ["paragraph"])
    h_name = find_type_name!(schema.nodes, ["heading"])
    bq_name = find_type_name!(schema.nodes, ["blockquote"])
    cb_name = find_type_name!(schema.nodes, ["codeBlock", "code_block"])
    ul_name = find_type_name!(schema.nodes, ["bulletList", "bullet_list"])
    ol_name = find_type_name!(schema.nodes, ["orderedList", "ordered_list"])
    li_name = find_type_name!(schema.nodes, ["listItem", "list_item"])
    hr_name = find_type_name!(schema.nodes, ["horizontalRule", "horizontal_rule"])
    br_name = find_type_name!(schema.nodes, ["hardBreak", "hard_break"])
    _text_name = find_type_name!(schema.nodes, ["text"])

    bold_name = find_type_name!(schema.marks, ["bold", "strong"])
    italic_name = find_type_name!(schema.marks, ["italic", "em"])
    strike_name = find_type_name!(schema.marks, ["strike"])
    code_name = find_type_name!(schema.marks, ["code"])

    bold = Schema.mark(schema, bold_name)
    italic = Schema.mark(schema, italic_name)
    strike = Schema.mark(schema, strike_name)
    code_m = Schema.mark(schema, code_name)

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, h_name, %{"level" => 1}, [Schema.text(schema, "StarterKit")]),
        Schema.node(schema, p_name, nil, [
          Schema.text(schema, "bold ", [bold]),
          Schema.text(schema, "italic ", [italic]),
          Schema.text(schema, "strike ", [strike]),
          Schema.text(schema, "code", [code_m]),
          Schema.node(schema, br_name),
          Schema.text(schema, "after break")
        ]),
        Schema.node(schema, bq_name, nil, [
          Schema.node(schema, p_name, nil, [Schema.text(schema, "quote")])
        ]),
        Schema.node(schema, ul_name, nil, [
          Schema.node(schema, li_name, nil, [
            Schema.node(schema, p_name, nil, [Schema.text(schema, "bullet")])
          ])
        ]),
        Schema.node(schema, ol_name, nil, [
          Schema.node(schema, li_name, nil, [
            Schema.node(schema, p_name, nil, [Schema.text(schema, "first")])
          ])
        ]),
        Schema.node(schema, cb_name, nil, [Schema.text(schema, "IO.puts(:ok)")]),
        Schema.node(schema, hr_name)
      ])

    E2EHelper.assert_valid_doc!(doc)
    E2EHelper.assert_json_roundtrip!(schema, doc)
  end

  test "R4.1: Schema.Tiptap supports toggling/customizing extensions via schema options" do
    default_schema = tiptap_schema!()
    assert Map.has_key?(default_schema.nodes, "blockquote")
    assert Map.has_key?(default_schema.marks, "strike")

    custom_schema = tiptap_schema!(blockquote: false, strike: false)
    refute Map.has_key?(custom_schema.nodes, "blockquote")
    refute Map.has_key?(custom_schema.marks, "strike")
    assert Map.has_key?(custom_schema.nodes, "doc")
    assert Map.has_key?(custom_schema.nodes, "paragraph")
    assert Map.has_key?(custom_schema.nodes, "text")

    custom_nodes = tiptap_nodes!(blockquote: false)
    custom_marks = tiptap_marks!(strike: false)
    rebuilt = Schema.new(%{"nodes" => custom_nodes, "marks" => custom_marks})
    refute Map.has_key?(rebuilt.nodes, "blockquote")
    refute Map.has_key?(rebuilt.marks, "strike")

    doc =
      Schema.node(custom_schema, "doc", nil, [
        Schema.node(custom_schema, "paragraph", nil, [Schema.text(custom_schema, "clean")])
      ])

    E2EHelper.assert_valid_doc!(doc)
    E2EHelper.assert_json_roundtrip!(custom_schema, doc)
  end

  test "R4.2: ProsemirrorEx.Builder builds parameterized documents across both list_schema and Tiptap.schema" do
    list_schema = E2EHelper.list_schema()
    tiptap_schema = tiptap_schema!()

    built_list =
      b_node!(list_schema, "doc", [
        b_node!(list_schema, "heading", %{"level" => 2}, ["Guide"]),
        b_node!(list_schema, "paragraph", [
          "Read ",
          b_mark!(list_schema, "strong", ["carefully"]),
          " and see ",
          b_mark!(
            list_schema,
            "link",
            %{"href" => "https://elixir-lang.org", "title" => "Elixir"},
            [
              "docs"
            ]
          ),
          b_leaf!(list_schema, "hard_break"),
          b_leaf!(list_schema, "image", %{"src" => "https://example.com/pic.png", "alt" => "Pic"})
        ]),
        b_node!(list_schema, "ordered_list", %{"order" => 3}, [
          b_node!(list_schema, "list_item", [
            b_node!(list_schema, "paragraph", ["Step three"])
          ])
        ]),
        b_leaf!(list_schema, "horizontal_rule")
      ])

    list_doc = t_node!(built_list)
    E2EHelper.assert_valid_doc!(list_doc)

    manual_list_doc =
      Schema.node(list_schema, "doc", nil, [
        Schema.node(list_schema, "heading", %{"level" => 2}, [Schema.text(list_schema, "Guide")]),
        Schema.node(list_schema, "paragraph", nil, [
          Schema.text(list_schema, "Read "),
          Schema.text(list_schema, "carefully", [Schema.mark(list_schema, "strong")]),
          Schema.text(list_schema, " and see "),
          Schema.text(list_schema, "docs", [
            Schema.mark(list_schema, "link", %{
              "href" => "https://elixir-lang.org",
              "title" => "Elixir"
            })
          ]),
          Schema.node(list_schema, "hard_break"),
          Schema.node(list_schema, "image", %{
            "src" => "https://example.com/pic.png",
            "alt" => "Pic"
          })
        ]),
        Schema.node(list_schema, "ordered_list", %{"order" => 3}, [
          Schema.node(list_schema, "list_item", nil, [
            Schema.node(list_schema, "paragraph", nil, [Schema.text(list_schema, "Step three")])
          ])
        ]),
        Schema.node(list_schema, "horizontal_rule")
      ])

    assert Node.eq(list_doc, manual_list_doc)

    # Now build with Tiptap StarterKit schema (different node/mark names)
    ul_name = find_type_name!(tiptap_schema.nodes, ["bulletList", "bullet_list"])
    li_name = find_type_name!(tiptap_schema.nodes, ["listItem", "list_item"])
    bold_name = find_type_name!(tiptap_schema.marks, ["bold", "strong"])
    italic_name = find_type_name!(tiptap_schema.marks, ["italic", "em"])

    built_tiptap =
      b_node!(tiptap_schema, "doc", [
        b_node!(tiptap_schema, "heading", %{"level" => 1}, ["Tiptap Doc"]),
        b_node!(tiptap_schema, "paragraph", [
          b_mark!(tiptap_schema, bold_name, [b_mark!(tiptap_schema, italic_name, ["nested"])])
        ]),
        b_node!(tiptap_schema, ul_name, [
          b_node!(tiptap_schema, li_name, [
            b_node!(tiptap_schema, "paragraph", ["item"])
          ])
        ])
      ])

    tiptap_doc = t_node!(built_tiptap)
    E2EHelper.assert_valid_doc!(tiptap_doc)
    E2EHelper.assert_json_roundtrip!(tiptap_schema, tiptap_doc)
  end

  test "R4.2: ProsemirrorEx.Builder extracts UTF-16 position tags accurately with emoji and works with Transform" do
    list_schema = E2EHelper.list_schema()
    tiptap_schema = tiptap_schema!()
    italic_name = find_type_name!(tiptap_schema.marks, ["italic", "em"])

    for {schema, mark_name} <- [{list_schema, "em"}, {tiptap_schema, italic_name}] do
      built =
        b_node!(schema, "doc", [
          b_node!(schema, "heading", %{"level" => 1}, ["Title"]),
          b_node!(schema, "paragraph", [
            "hi ",
            b_mark!(schema, mark_name, ["<a>👋"]),
            "<b>!"
          ])
        ])

      doc = t_node!(built)
      E2EHelper.assert_valid_doc!(doc)

      # <0><h1>Title</h1><7><p><8>hi (3) 👋(2) !(1)</14></15>
      # "<a>" is after "Title"(5)+2=7 + p_open(1) + "hi "(3) = 11
      # "<b>" is after "👋" (2 UTF-16 units) = 13
      tag_a = t_tag!(built, "a")
      tag_b = t_tag!(built, "b")

      assert tag_a == 11
      assert tag_b == 13
      assert Node.text_between(doc, tag_a, tag_b) == "👋"
      assert Node.text_content(doc) == "Titlehi 👋!"

      rpos = Node.resolve(doc, tag_a)
      assert ResolvedPos.parent(rpos).type.name == "paragraph"

      tr =
        doc
        |> Transform.new()
        |> Transform.insert(tag_b, Schema.text(schema, " world"))

      E2EHelper.assert_valid_doc!(tr.doc)
      assert Node.text_content(tr.doc) == "Titlehi 👋 world!"
    end
  end

  test "R4.2: ProsemirrorEx.Testing provides structural eq/2, node/1, tag/2, and assertion helpers" do
    schema = E2EHelper.list_schema()

    built_a =
      b_node!(schema, "doc", [
        b_node!(schema, "paragraph", ["alpha <a>beta<b>"])
      ])

    built_b =
      b_node!(schema, "doc", [
        b_node!(schema, "paragraph", ["alpha beta"])
      ])

    built_c =
      b_node!(schema, "doc", [
        b_node!(schema, "paragraph", [b_mark!(schema, "strong", ["alpha beta"])])
      ])

    doc_a = t_node!(built_a)
    doc_b = t_node!(built_b)
    doc_c = t_node!(built_c)

    assert t_tag!(built_a, "a") == 7
    assert t_tag!(built_a, "b") == 11
    assert t_eq!(doc_a, doc_b)
    refute t_eq!(doc_a, doc_c)

    E2EHelper.require_module!(@testing)

    has_assertion_helper =
      Enum.any?(
        [{:assert_eq, 2}, {:assert_valid, 1}, {:assert_doc_valid, 1}],
        fn {fun, arity} -> function_exported?(@testing, fun, arity) end
      )

    assert has_assertion_helper,
           "Expected #{inspect(@testing)} to export at least one of assert_eq/2, assert_valid/1, assert_doc_valid/1"

    if function_exported?(@testing, :assert_eq, 2) do
      apply(@testing, :assert_eq, [doc_a, doc_b])
    end

    if function_exported?(@testing, :assert_valid, 1) do
      apply(@testing, :assert_valid, [doc_a])
    end

    if function_exported?(@testing, :assert_doc_valid, 1) do
      apply(@testing, :assert_doc_valid, [doc_a])
    end
  end
end
