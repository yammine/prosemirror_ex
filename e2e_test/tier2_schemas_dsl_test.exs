defmodule ProsemirrorEx.E2E.Tier2SchemasDslTest do
  use ExUnit.Case, async: true

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.E2EHelper
  alias ProsemirrorEx.Model.{Fragment, Mark, Node, NodeType, Schema}
  alias ProsemirrorEx.Schema.Basic
  alias ProsemirrorEx.Transform.{Structure, Transform}

  @moduletag :e2e
  @moduletag :tier2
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

  defp assert_raises_any!(exceptions, fun) when is_list(exceptions) and is_function(fun, 0) do
    outcome =
      try do
        {:no_raise, fun.()}
      rescue
        e ->
          if e.__struct__ in exceptions do
            {:raised, e}
          else
            reraise e, __STACKTRACE__
          end
      end

    case outcome do
      {:raised, e} ->
        e

      {:no_raise, result} ->
        flunk(
          "Expected one of #{inspect(exceptions)} to be raised, got return value: #{inspect(result)}"
        )
    end
  end

  # ── Tests (7 boundary / negative tests) ─────────────────────────────

  test "R4.1: OrderedMap handles empty maps, missing keys, boundary insertions, and duplicate key overwrites without duplicates" do
    empty = om_from!([])
    assert om_to_list!(empty) == []
    assert om_get!(empty, "missing") == nil
    assert om_to_list!(om_remove!(empty, "missing")) == []

    # Duplicate keys in input overwrite without duplicating keys in to_list/1
    deduped = om_from!([{"a", 1}, {"b", 2}, {"a", 3}])
    dedup_list = om_to_list!(deduped)
    assert Enum.map(dedup_list, &elem(&1, 0)) |> Enum.uniq() == Enum.map(dedup_list, &elem(&1, 0))
    assert om_get!(deduped, "a") == 3
    assert om_get!(deduped, "b") == 2

    # append / prepend overwrite existing keys cleanly without duplicates
    overwritten =
      deduped
      |> om_append!([{"b", 20}, {"c", 30}])
      |> om_prepend!([{"a", 10}, {"z", 0}])

    keys = overwritten |> om_to_list!() |> Enum.map(&elem(&1, 0))
    assert Enum.uniq(keys) == keys
    assert om_get!(overwritten, "a") == 10
    assert om_get!(overwritten, "b") == 20
    assert om_get!(overwritten, "c") == 30
    assert om_get!(overwritten, "z") == 0

    # Boundary add_before at index 0 and add_after at last index
    base = om_from!([{"first", 1}, {"last", 2}])
    bounded = base |> om_add_before!("first", "head", 0) |> om_add_after!("last", "tail", 3)
    assert Enum.map(om_to_list!(bounded), &elem(&1, 0)) == ["head", "first", "last", "tail"]
  end

  test "R4.1: OrderedMap missing-target mutations and removing doc/text from schema fail cleanly" do
    om = om_from!([{"a", 1}, {"b", 2}])

    for op <- [
          fn -> om_add_before!(om, "nonexistent", "x", 9) end,
          fn -> om_add_after!(om, "nonexistent", "x", 9) end,
          fn -> om_update!(om, "nonexistent", 9) end
        ] do
      outcome =
        try do
          {:ok, op.()}
        rescue
          e in [ArgumentError, KeyError, RuntimeError] -> {:raised, e}
        end

      case outcome do
        {:raised, _} ->
          :ok

        {:ok, {:error, _}} ->
          :ok

        {:ok, result_om} ->
          list = om_to_list!(result_om)
          keys = Enum.map(list, &elem(&1, 0))
          assert Enum.uniq(keys) == keys
      end
    end

    # Removing required "doc" or "text" causes Schema.new/1 (and Schema.validate/1) to reject
    for required <- ["doc", "text"] do
      broken_nodes = Basic.nodes() |> om_from!() |> om_remove!(required) |> om_to_list!()

      assert_raise RuntimeError, fn ->
        Schema.new(%{"nodes" => broken_nodes, "marks" => Basic.marks()})
      end

      if function_exported?(Schema, :validate, 1) do
        assert {:error, _} =
                 Schema.validate(%{"nodes" => broken_nodes, "marks" => Basic.marks()})
      end
    end
  end

  test "R4.1: OrderedMap mark reordering changes MarkType.rank and canonical Mark.set_from/1 order" do
    basic_marks = Basic.marks() |> om_from!()
    code_spec = om_get!(basic_marks, "code")

    reordered =
      basic_marks
      |> om_remove!("code")
      |> om_prepend!([{"code", code_spec}])

    schema = Schema.new(%{"nodes" => Basic.nodes(), "marks" => om_to_list!(reordered)})

    assert schema.marks["code"].rank == 0
    assert schema.marks["code"].rank < schema.marks["link"].rank
    assert schema.marks["link"].rank < schema.marks["em"].rank
    assert schema.marks["em"].rank < schema.marks["strong"].rank

    em = Schema.mark(schema, "em")
    strong = Schema.mark(schema, "strong")
    code = Schema.mark(schema, "code")

    canonical = Mark.set_from([strong, em, code])
    assert Enum.map(canonical, & &1.type.name) == ["code", "em", "strong"]
  end

  test "R4.1: Schema.Tiptap enforces codeBlock mark exclusion, hardBreak linebreakReplacement, attr validation, and required doc/text" do
    schema = tiptap_schema!()
    cb_name = find_type_name!(schema.nodes, ["codeBlock", "code_block"])
    br_name = find_type_name!(schema.nodes, ["hardBreak", "hard_break"])
    bold_name = find_type_name!(schema.marks, ["bold", "strong"])

    bold = Schema.mark(schema, bold_name)

    cb_doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, cb_name, nil, [Schema.text(schema, "line1\nline2")])
      ])

    E2EHelper.assert_valid_doc!(cb_doc)

    # Marks cannot be applied inside codeBlock (marks: "")
    marked_tr = cb_doc |> Transform.new() |> Transform.add_mark(1, 6, bold)
    refute Node.range_has_mark(marked_tr.doc, 1, 6, bold)

    # hardBreak linebreakReplacement converts codeBlock -> paragraph -> codeBlock
    assert schema.linebreak_replacement != nil
    assert schema.linebreak_replacement.name == br_name

    to_para =
      cb_doc
      |> Transform.new()
      |> Structure.set_block_type(0, cb_doc.content.size, schema.nodes["paragraph"])

    E2EHelper.assert_valid_doc!(to_para.doc)
    para = Node.child(to_para.doc, 0)
    assert para.type.name == "paragraph"

    has_br =
      Enum.any?(para.content.content, fn child ->
        child.type.name == br_name
      end)

    assert has_br

    back_to_cb =
      to_para.doc
      |> Transform.new()
      |> Structure.set_block_type(0, to_para.doc.content.size, schema.nodes[cb_name])

    E2EHelper.assert_valid_doc!(back_to_cb.doc)
    assert Node.text_content(back_to_cb.doc) == "line1\nline2"

    # Invalid heading attrs fail validation
    assert_raise RuntimeError, fn ->
      NodeType.check_attrs(schema.nodes["heading"], %{"level" => "not_a_number"})
    end

    # Disabling doc or text cannot silently yield a broken schema lacking doc/text
    for required_opt <- [[doc: false], [text: false]] do
      outcome =
        try do
          {:ok, tiptap_schema!(required_opt)}
        rescue
          e in [RuntimeError, ArgumentError] -> {:raised, e}
        end

      case outcome do
        {:raised, _} ->
          :ok

        {:ok, %Schema{} = s} ->
          assert Map.has_key?(s.nodes, "doc")
          assert Map.has_key?(s.nodes, "text")
      end
    end
  end

  test "R4.2: Builder rejects unknown node/mark types, missing required Basic attrs, and invalid child content" do
    basic = E2EHelper.basic_schema()
    list = E2EHelper.list_schema()

    # Unknown node type
    assert_raises_any!([RuntimeError, ArgumentError], fn ->
      b_node!(basic, "nonexistent_node", [])
    end)

    # Unknown mark type
    assert_raises_any!([RuntimeError, ArgumentError], fn ->
      b_mark!(basic, "nonexistent_mark", ["hi"])
    end)

    # Missing required "src" on Basic "image" and missing required "href" on Basic "link"
    assert_raises_any!([RuntimeError, ArgumentError], fn ->
      b_leaf!(basic, "image", %{})
    end)

    assert_raises_any!([RuntimeError, ArgumentError], fn ->
      b_mark!(basic, "link", %{}, ["broken"])
    end)

    # Invalid child content: text directly under doc, or paragraph directly under bullet_list
    E2EHelper.require_module!(@builder)
    E2EHelper.require_module!(@testing)
    invalid_li_child = b_node!(list, "paragraph", ["not list_item"])

    for bad_builder <- [
          fn -> b_node!(basic, "doc", ["orphan text"]) end,
          fn -> b_node!(list, "bullet_list", [invalid_li_child]) end
        ] do
      assert_raises_any!(
        [RuntimeError, ArgumentError, ProsemirrorEx.Model.ReplaceError],
        fn ->
          res = bad_builder.()
          doc = t_node!(res)
          Node.check(doc)
        end
      )
    end
  end

  test "R4.2: Builder & Testing handle empty paragraphs, adjacent/multiple/leaf tags, UTF-16 emoji offsets, and missing tag lookup" do
    schema = E2EHelper.list_schema()

    built =
      b_node!(schema, "doc", [
        b_node!(schema, "paragraph", []),
        b_node!(schema, "paragraph", [
          "<a><b>x<c>",
          b_mark!(schema, "em", ["a👋<d>c"]),
          "<e>",
          b_leaf!(schema, "hard_break"),
          "<f>end"
        ])
      ])

    doc = t_node!(built)
    E2EHelper.assert_valid_doc!(doc)

    # First paragraph: <0><p></p><2>
    # Second paragraph opens at 2, content starts at 3:
    # <a> = 3, <b> = 3, "x" (1) -> <c> = 4
    # inside em: "a"(1) + "👋"(2) = 3 -> <d> = 4 + 3 = 7
    # "c"(1) -> <e> = 8
    # hard_break(1) -> <f> = 9
    assert t_tag!(built, "a") == 3
    assert t_tag!(built, "b") == 3
    assert t_tag!(built, "c") == 4
    assert t_tag!(built, "d") == 7
    assert t_tag!(built, "e") == 8
    assert t_tag!(built, "f") == 9

    assert Node.text_between(doc, t_tag!(built, "c"), t_tag!(built, "d")) == "a👋"
    assert Node.text_between(doc, t_tag!(built, "d"), t_tag!(built, "e")) == "c"

    assert_raise KeyError, fn ->
      t_tag!(built, "nonexistent_tag")
    end
  end

  test "R4.2: ProsemirrorEx.Testing detects attr, mark, and mark-attr structural mismatches" do
    schema = E2EHelper.basic_schema()

    h1 = t_node!(b_node!(schema, "doc", [b_node!(schema, "heading", %{"level" => 1}, ["Head"])]))
    h2 = t_node!(b_node!(schema, "doc", [b_node!(schema, "heading", %{"level" => 2}, ["Head"])]))

    p_em =
      t_node!(
        b_node!(schema, "doc", [b_node!(schema, "paragraph", [b_mark!(schema, "em", ["x"])])])
      )

    p_strong =
      t_node!(
        b_node!(schema, "doc", [b_node!(schema, "paragraph", [b_mark!(schema, "strong", ["x"])])])
      )

    p_link_a =
      t_node!(
        b_node!(schema, "doc", [
          b_node!(schema, "paragraph", [
            b_mark!(schema, "link", %{"href" => "https://a.example"}, ["x"])
          ])
        ])
      )

    p_link_b =
      t_node!(
        b_node!(schema, "doc", [
          b_node!(schema, "paragraph", [
            b_mark!(schema, "link", %{"href" => "https://b.example"}, ["x"])
          ])
        ])
      )

    refute t_eq!(h1, h2)
    refute t_eq!(p_em, p_strong)
    refute t_eq!(p_link_a, p_link_b)

    E2EHelper.require_module!(@testing)

    has_assertion_helper =
      Enum.any?(
        [{:assert_eq, 2}, {:assert_valid, 1}, {:assert_doc_valid, 1}],
        fn {fun, arity} -> function_exported?(@testing, fun, arity) end
      )

    assert has_assertion_helper,
           "Expected #{inspect(@testing)} to export at least one of assert_eq/2, assert_valid/1, assert_doc_valid/1"

    if function_exported?(@testing, :assert_eq, 2) do
      assert_raise ExUnit.AssertionError, fn ->
        apply(@testing, :assert_eq, [h1, h2])
      end
    end

    invalid_doc = %Node{
      type: schema.nodes["doc"],
      attrs: %{},
      content: Fragment.empty()
    }

    for assert_fun <- [:assert_valid, :assert_doc_valid] do
      if function_exported?(@testing, assert_fun, 1) do
        assert_raises_any!([ExUnit.AssertionError, RuntimeError], fn ->
          apply(@testing, assert_fun, [invalid_doc])
        end)
      end
    end
  end
end
