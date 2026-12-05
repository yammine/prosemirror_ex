defmodule ProsemirrorEx.E2E.Tier3PairwiseTest do
  use ExUnit.Case, async: false

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.{Authority, E2EHelper}
  alias ProsemirrorEx.Authority.Server
  alias ProsemirrorEx.Model.{Fragment, Node, NodeRange, ResolvedPos, Schema, Slice, Utf16}
  alias ProsemirrorEx.Schema.Basic
  alias ProsemirrorEx.Schema.List, as: SchemaList
  alias ProsemirrorEx.Transform.{AddMarkStep, Mapping, ReplaceStep, Step, Structure, Transform}

  @moduletag :e2e
  @moduletag :tier3

  @ordered_map ProsemirrorEx.Schema.OrderedMap
  @tiptap ProsemirrorEx.Schema.Tiptap
  @builder ProsemirrorEx.Builder
  @testing ProsemirrorEx.Testing
  @text_mod ProsemirrorEx.Text
  @extract_mod ProsemirrorEx.Extract
  @html_mod ProsemirrorEx.HTML
  @markdown_mod ProsemirrorEx.Markdown
  @tables_mod ProsemirrorEx.Tables
  @table_map_mod ProsemirrorEx.Tables.TableMap
  @search_mod ProsemirrorEx.Search
  @changeset_mod ProsemirrorEx.Changeset
  @migration_mod ProsemirrorEx.Migration
  @broadcaster_mod ProsemirrorEx.Authority.Broadcaster
  @ecto_type_mod ProsemirrorEx.Ecto.Type
  @ecto_validators_mod ProsemirrorEx.Ecto.Validators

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

  defp unwrap_doc!({:ok, %Node{} = doc}), do: doc
  defp unwrap_doc!(%Node{} = doc), do: doc

  defp unwrap_doc!(other),
    do: flunk("Expected %Node{} or {:ok, %Node{}}, got: #{inspect(other)}")

  defp unwrap_binary!({:safe, io}), do: IO.iodata_to_binary(io)
  defp unwrap_binary!({:ok, io}), do: IO.iodata_to_binary(io)
  defp unwrap_binary!(io) when is_binary(io) or is_list(io), do: IO.iodata_to_binary(io)

  defp normalize_tr!({:ok, %Transform{} = tr}), do: tr
  defp normalize_tr!(%Transform{} = tr), do: tr
  defp normalize_tr!(other), do: flunk("Expected Transform result, got: #{inspect(other)}")

  defp get_field(entry, keys) when is_map(entry) do
    Enum.find_value(keys, fn k ->
      case Map.fetch(entry, k) do
        {:ok, v} -> v
        :error -> nil
      end
    end)
  end

  defp find_type_name!(type_map, candidates) do
    Enum.find(candidates, &Map.has_key?(type_map, &1)) ||
      flunk(
        "Expected schema types #{inspect(Map.keys(type_map))} to include one of #{inspect(candidates)}"
      )
  end

  defp find_text_pos!(doc, target) do
    found =
      Node.nodes_between(doc, 0, doc.content.size, fn node, pos, _parent, _idx ->
        if is_binary(node.text) and String.contains?(node.text, target) do
          {offset, _len} = :binary.match(node.text, target)
          utf16_offset = Utf16.byte_offset_to_utf16(node.text, offset)
          throw({:found, pos + utf16_offset})
        end

        true
      end)

    flunk("Could not find text #{inspect(target)} in doc: #{inspect(found)}")
  catch
    {:found, pos} -> pos
  end

  defp doc_cell_positions(doc) do
    Node.nodes_between(doc, 0, doc.content.size, fn node, pos, _p, _i ->
      if node.type.name in ["table_cell", "table_header"] do
        send(self(), {:doc_cell_pos, pos})
        false
      else
        true
      end
    end)

    drain_messages(:doc_cell_pos)
  end

  defp drain_messages(tag) do
    receive do
      {^tag, val} -> [val | drain_messages(tag)]
    after
      0 -> []
    end
  end

  # ── F4: OrderedMap, Tiptap, Builder, Testing ─────────────────────────

  defp om_from!(entries), do: call_first!(@ordered_map, [{:from, [entries]}, {:new, [entries]}])

  defp om_to_list!(om) do
    E2EHelper.require_module!(@ordered_map)

    if function_exported?(@ordered_map, :to_list, 1) do
      apply(@ordered_map, :to_list, [om])
    else
      Enum.to_list(om)
    end
  end

  defp om_add_before!(om, target, key, val) do
    call_first!(@ordered_map, [
      {:add_before, [om, target, key, val]},
      {:add_before, [om, target, [{key, val}]]},
      {:add_before, [om, target, {key, val}]},
      {:add_before, [om, target, %{key => val}]}
    ])
  end

  defp tiptap_schema!(opts \\ nil) do
    if opts == nil do
      call_first!(@tiptap, [{:schema, []}, {:schema, [[]]}, {:schema, [%{}]}])
    else
      call_first!(@tiptap, [{:schema, [opts]}, {:schema, [Map.new(opts)]}])
    end
  end

  defp b_node!(schema, type_name, attrs, children) do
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

  defp b_mark!(schema, mark_name, attrs, children) do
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

  defp invoke_dsl_mark!(dsl, name, attrs, children) when is_map(dsl) do
    fun = Map.get(dsl, name) || Map.get(dsl, String.to_atom(name))
    unless is_function(fun), do: flunk("Missing builder function for mark #{inspect(name)}")

    cond do
      is_function(fun, 2) -> fun.(attrs || %{}, children)
      is_function(fun, 1) and attrs in [nil, %{}] -> fun.(children)
      true -> flunk("Unexpected arity for mark builder #{inspect(name)}")
    end
  end

  defp t_node!(built), do: E2EHelper.call_or_fail!(@testing, :node, [built])
  defp t_tag!(built, name), do: E2EHelper.call_or_fail!(@testing, :tag, [built, name])
  defp t_eq!(a, b), do: E2EHelper.call_or_fail!(@testing, :eq, [a, b])

  # ── F5: Authority Broadcaster & Server.transform ─────────────────────

  defp compile_test_broadcaster! do
    broadcaster_mod = E2EHelper.require_module!(@broadcaster_mod)
    callbacks = broadcaster_mod.behaviour_info(:callbacks)
    uniq = System.unique_integer([:positive])
    mod = Module.concat([ProsemirrorEx.E2E, "Tier3Broadcaster#{uniq}"])

    init_clause =
      if {:init, 1} in callbacks do
        "def init(opts), do: {:ok, opts}\n"
      else
        ""
      end

    broadcast_clause =
      cond do
        {:broadcast, 2} in callbacks ->
          """
          def broadcast(opts, payload) do
            target = Keyword.fetch!(opts, :target)
            send(target, {:broadcaster_event, opts, payload})
            :ok
          end
          """

        {:broadcast, 3} in callbacks ->
          """
          def broadcast(opts, _topic, payload) do
            target = Keyword.fetch!(opts, :target)
            send(target, {:broadcaster_event, opts, payload})
            :ok
          end
          """

        true ->
          flunk("Unexpected Broadcaster callbacks: #{inspect(callbacks)}")
      end

    Code.compile_string("""
    defmodule #{inspect(mod)} do
      @behaviour #{inspect(broadcaster_mod)}
      #{init_clause}
      #{broadcast_clause}
    end
    """)

    mod
  end

  defp server_transform!(server, client_id, fun) do
    cond do
      function_exported?(Server, :transform, 3) ->
        apply(Server, :transform, [server, client_id, fun])

      function_exported?(Server, :transform, 4) ->
        apply(Server, :transform, [server, client_id, fun, []])

      true ->
        flunk("Expected #{inspect(Server)}.transform/3 or /4 to be exported")
    end
  end

  # ── F6: Text, Extract, HTML, Markdown ────────────────────────────────

  defp text_plain!(doc) do
    call_first!(@text_mod, [
      {:to_text, [doc]},
      {:plain_text, [doc]},
      {:text, [doc]},
      {:extract, [doc]}
    ])
  end

  defp text_char_count!(doc) do
    E2EHelper.require_module!(@text_mod)

    cond do
      function_exported?(@text_mod, :char_count, 1) ->
        apply(@text_mod, :char_count, [doc])

      function_exported?(@text_mod, :count_chars, 1) ->
        apply(@text_mod, :count_chars, [doc])

      function_exported?(@text_mod, :stats, 1) ->
        stats = apply(@text_mod, :stats, [doc])
        get_field(stats, [:chars, :char_count, "chars", "char_count"])

      true ->
        flunk("Expected #{inspect(@text_mod)} to export char_count/1, count_chars/1, or stats/1")
    end
  end

  defp extract_toc!(doc), do: call_first!(@extract_mod, [{:toc, [doc]}, {:headings, [doc]}])
  defp extract_links!(doc), do: E2EHelper.call_or_fail!(@extract_mod, :links, [doc])
  defp extract_mentions!(doc), do: E2EHelper.call_or_fail!(@extract_mod, :mentions, [doc])

  defp html_to_html!(doc),
    do: call_first!(@html_mod, [{:to_html, [doc]}]) |> unwrap_binary!()

  defp html_parse!(schema, html) do
    call_first!(@html_mod, [{:parse, [schema, html]}, {:parse, [html, schema]}])
    |> unwrap_doc!()
  end

  defp md_parse!(schema, md) do
    call_first!(@markdown_mod, [{:parse, [schema, md]}, {:parse, [md, schema]}])
    |> unwrap_doc!()
  end

  defp md_serialize!(doc, schema) do
    call_first!(@markdown_mod, [{:serialize, [doc]}, {:serialize, [doc, schema]}])
    |> unwrap_binary!()
  end

  # ── F7: Ecto & Schema.List ───────────────────────────────────────────

  defp require_ecto_validators! do
    E2EHelper.require_module!(Ecto.Schema)
    E2EHelper.require_module!(Ecto.Changeset)
    E2EHelper.require_module!(@ecto_type_mod)
    E2EHelper.require_module!(@ecto_validators_mod)
  end

  defp ecto_init(schema) do
    mod =
      E2EHelper.require_module!(Ecto.Type)
      |> then(fn _ -> E2EHelper.require_module!(@ecto_type_mod) end)

    if function_exported?(mod, :init, 1), do: apply(mod, :init, [[schema: schema]]), else: schema
  end

  defp ecto_cast(value, params) do
    mod = E2EHelper.require_module!(@ecto_type_mod)
    call_first!(mod, [{:cast, [value, params]}, {:cast, [value]}])
  end

  defp ecto_dump(value, params) do
    mod = E2EHelper.require_module!(@ecto_type_mod)
    call_first!(mod, [{:dump, [value, nil, params]}, {:dump, [value, params]}])
  end

  defp ecto_load(value, params) do
    mod = E2EHelper.require_module!(@ecto_type_mod)
    call_first!(mod, [{:load, [value, nil, params]}, {:load, [value, params]}])
  end

  defp ecto_equal?(a, b, params) do
    mod = E2EHelper.require_module!(@ecto_type_mod)
    call_first!(mod, [{:equal?, [a, b, params]}, {:equal?, [a, b]}])
  end

  defp compile_ecto_schema_module!(schema) do
    require_ecto_validators!()
    uniq = System.unique_integer([:positive])
    mod_name = "ProsemirrorEx.E2E.Tier3EctoDoc#{uniq}"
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
    mod = E2EHelper.require_module!(@ecto_validators_mod)

    call_first!(mod, [
      {:validate_document, [changeset, field, [schema: schema]]},
      {:validate_document, [changeset, field]},
      {:validate_prosemirror, [changeset, field, [schema: schema]]},
      {:validate_prosemirror, [changeset, field]},
      {:validate_schema, [changeset, field, schema]}
    ])
  end

  defp call_split_list_item!(%Transform{} = tr, pos, item_type) do
    E2EHelper.require_module!(SchemaList)

    call_first!(SchemaList, [
      {:split_list_item, [tr, pos, item_type]},
      {:split_list_item, [tr, pos, item_type, nil]}
    ])
    |> normalize_tr!()
  end

  defp call_sink_list_item!(%Transform{} = tr, pos, item_type) do
    E2EHelper.call_or_fail!(SchemaList, :sink_list_item, [tr, pos, item_type])
    |> normalize_tr!()
  end

  defp call_lift_list_item!(%Transform{} = tr, pos, item_type) do
    E2EHelper.call_or_fail!(SchemaList, :lift_list_item, [tr, pos, item_type])
    |> normalize_tr!()
  end

  # ── F8: Tables & Search ──────────────────────────────────────────────

  defp table_list_schema do
    E2EHelper.require_module!(@tables_mod)
    opts = %{table_group: "block", cell_content: "block+"}

    raw_nodes =
      call_first!(@tables_mod, [{:table_nodes, [opts]}, {:table_nodes, []}])

    table_entries = if is_list(raw_nodes), do: raw_nodes, else: Map.to_list(raw_nodes)

    nodes =
      Basic.nodes()
      |> SchemaList.add_list_nodes("paragraph block*", "block")
      |> Kernel.++(table_entries)

    Schema.new(%{"nodes" => nodes, "marks" => Basic.marks()})
  end

  defp get_table_map!(table_node) do
    call_first!(@table_map_mod, [{:get, [table_node]}, {:compute, [table_node]}])
  end

  defp call_table_op!(fun, args) do
    E2EHelper.call_or_fail!(@tables_mod, fun, args) |> normalize_tr!()
  end

  defp call_fix_tables!(doc) do
    E2EHelper.require_module!(@tables_mod)

    cond do
      function_exported?(@tables_mod, :fix_tables, 1) ->
        case apply(@tables_mod, :fix_tables, [doc]) do
          %Transform{} = tr -> tr.doc
          {:ok, %Transform{} = tr} -> tr.doc
          %Node{} = fixed_doc -> fixed_doc
          {:ok, %Node{} = fixed_doc} -> fixed_doc
          nil -> doc
        end

      function_exported?(@tables_mod, :fix_tables, 2) ->
        case apply(@tables_mod, :fix_tables, [Transform.new(doc), doc]) do
          %Transform{} = tr -> tr.doc
          {:ok, %Transform{} = tr} -> tr.doc
          nil -> doc
        end

      true ->
        flunk("Expected #{inspect(@tables_mod)}.fix_tables/1-2 to be exported")
    end
  end

  defp run_search!(doc, query, opts) do
    call_first!(@search_mod, [{:find, [doc, query, opts]}, {:search, [doc, query, opts]}])
  end

  defp run_replace_all!(tr, query, replacement, opts) do
    call_first!(@search_mod, [{:replace_all, [tr, query, replacement, opts]}])
    |> normalize_tr!()
  end

  # ── F9: Changeset, Transform.diff, StreamCursor, Migration ───────────

  defp call_transform_diff!(doc_a, doc_b) do
    res =
      cond do
        Code.ensure_loaded?(ProsemirrorEx.Transform) and
            function_exported?(ProsemirrorEx.Transform, :diff, 2) ->
          apply(ProsemirrorEx.Transform, :diff, [doc_a, doc_b])

        function_exported?(Transform, :diff, 2) ->
          apply(Transform, :diff, [doc_a, doc_b])

        true ->
          flunk("Expected Transform.diff/2 to be exported")
      end

    normalize_tr!(res)
  end

  defp create_changeset!(doc) do
    call_first!(@changeset_mod, [{:create, [doc]}, {:create, [doc, nil]}, {:new, [doc]}])
  end

  defp add_changeset_steps!(cs, %Transform{} = tr, data) do
    maps = Mapping.maps(tr.mapping)
    step_data = Elixir.List.duplicate(data, length(maps))

    call_first!(@changeset_mod, [
      {:add_steps, [cs, tr.doc, maps, step_data]},
      {:add_steps, [cs, tr, data]}
    ])
  end

  defp simplify_changeset!(cs) do
    call_first!(@changeset_mod, [
      {:simplify_changes, [cs.changes, cs.doc]},
      {:simplify_changes, [cs]},
      {:simplify, [cs]}
    ])
  end

  defp stream_cursor_mod! do
    candidates = [
      ProsemirrorEx.Changeset.StreamCursor,
      ProsemirrorEx.Transform.StreamCursor,
      ProsemirrorEx.StreamCursor,
      ProsemirrorEx.Changeset.AICursor
    ]

    Enum.find(candidates, &Code.ensure_loaded?/1) ||
      flunk("Expected streaming AI cursor module (#{inspect(candidates)}) to be loaded")
  end

  defp cursor_new!(doc, pos) do
    call_first!(stream_cursor_mod!(), [{:new, [doc, pos]}, {:create, [doc, pos]}])
  end

  defp cursor_insert!(cursor, doc, chunk) do
    call_first!(stream_cursor_mod!(), [
      {:insert, [cursor, doc, chunk]},
      {:push, [cursor, doc, chunk]},
      {:append, [cursor, doc, chunk]},
      {:insert_chunk, [cursor, doc, chunk]}
    ])
  end

  defp cursor_map!(cursor, mapping) do
    E2EHelper.call_or_fail!(stream_cursor_mod!(), :map, [cursor, mapping])
  end

  defp run_migration!(json, upcasters, schema) do
    call_first!(@migration_mod, [
      {:migrate, [json, upcasters, schema]},
      {:upcast, [json, upcasters, schema]},
      {:run, [json, upcasters, schema]}
    ])
  end

  defp transform_nodes(map, fun) when is_map(map) do
    updated = fun.(map)

    case Map.get(updated, "content") do
      list when is_list(list) ->
        Map.put(updated, "content", Enum.map(list, &transform_nodes(&1, fun)))

      _ ->
        updated
    end
  end

  defp transform_marks(map, fun) when is_map(map) do
    updated =
      case Map.get(map, "marks") do
        marks when is_list(marks) -> Map.put(map, "marks", Enum.map(marks, fun))
        _ -> map
      end

    case Map.get(updated, "content") do
      list when is_list(list) ->
        Map.put(updated, "content", Enum.map(list, &transform_marks(&1, fun)))

      _ ->
        updated
    end
  end

  # ── Tier 3 Pairwise Tests (16 cross-feature pairs) ───────────────────

  @tag :m1_base
  test "Pair 1 (F1 x F2 baseline): Model ResolvedPos/Slice/Utf16 + Transform Structure/Mapping inversion" do
    schema = E2EHelper.basic_schema()

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "a👋b")]),
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "second")])
      ])

    E2EHelper.assert_valid_doc!(doc)

    # <0><p><1> a(1..2) 👋(2..4) b(4..5) </5></6><p><7>second</13></14>
    slice = Node.slice(doc, 2, 4)
    assert Slice.size(slice) == 2
    assert Node.text_between(doc, 2, 4) == "👋"

    r_from = Node.resolve(doc, 2)
    r_to = Node.resolve(doc, 4)
    range = ResolvedPos.block_range(r_from, r_to)
    assert range != nil

    # Wrap first paragraph in blockquote, split at "👋|b" (mapped pos), then change block type to heading
    tr =
      doc
      |> Transform.new()
      |> Structure.wrap(range, [%{type: schema.nodes["blockquote"], attrs: nil}])

    split_pos = Mapping.map(tr.mapping, 4)
    tr = Structure.split(tr, split_pos)

    heading_pos = Mapping.map(tr.mapping, 7)
    r_h = Node.resolve(tr.doc, heading_pos)
    h_range = ResolvedPos.block_range(r_h, r_h)

    tr =
      Structure.set_block_type(
        tr,
        NodeRange.start(h_range),
        NodeRange.end_pos(h_range),
        schema.nodes["heading"],
        %{"level" => 2}
      )

    E2EHelper.assert_valid_doc!(tr.doc)
    assert Node.child(tr.doc, 0).type.name == "blockquote"
    assert Node.child(tr.doc, 1).type.name == "heading"
    assert Node.text_content(tr.doc) == "a👋bsecond"

    # Invert all steps in reverse order back to original doc
    reverted =
      Transform.steps(tr)
      |> Enum.zip(Transform.docs(tr))
      |> Enum.reverse()
      |> Enum.reduce(tr.doc, fn {step, pre_doc}, cur ->
        inv = Step.invert(step, pre_doc)
        res = Step.apply(inv, cur)
        assert res.doc != nil
        res.doc
      end)

    assert Node.eq(reverted, doc)
    E2EHelper.assert_json_roundtrip!(schema, tr.doc)
  end

  @tag :m1_fix
  test "Pair 2 (F1 x F2 deep): 4-level deep list_schema + UTF-16 emoji + Structure & Mapping inversion" do
    schema = E2EHelper.list_schema()

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "blockquote", nil, [
          Schema.node(schema, "bullet_list", nil, [
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "top")]),
              Schema.node(schema, "bullet_list", nil, [
                Schema.node(schema, "list_item", nil, [
                  Schema.node(schema, "paragraph", nil, [Schema.text(schema, "a👋b")])
                ])
              ])
            ])
          ])
        ])
      ])

    E2EHelper.assert_valid_doc!(doc)
    split_pos = find_text_pos!(doc, "b")

    # Split deep paragraph, then set second paragraph to heading
    tr1 =
      doc
      |> Transform.new()
      |> Structure.split(split_pos)

    E2EHelper.assert_valid_doc!(tr1.doc)

    pos_b = find_text_pos!(tr1.doc, "b")
    r_b = Node.resolve(tr1.doc, pos_b)
    range_b = ResolvedPos.block_range(r_b, r_b)

    tr2 =
      Structure.set_block_type(
        tr1,
        NodeRange.start(range_b),
        NodeRange.end_pos(range_b),
        schema.nodes["heading"],
        %{"level" => 3}
      )

    E2EHelper.assert_valid_doc!(tr2.doc)
    assert Mapping.map(tr2.mapping, split_pos, 1) > split_pos

    reverted =
      Transform.steps(tr2)
      |> Enum.zip(Transform.docs(tr2))
      |> Enum.reverse()
      |> Enum.reduce(tr2.doc, fn {step, pre_doc}, cur ->
        res = Step.apply(Step.invert(step, pre_doc), cur)
        assert res.doc != nil
        res.doc
      end)

    assert Node.eq(reverted, doc)
    E2EHelper.assert_json_roundtrip!(schema, tr2.doc)
  end

  @tag :m1_fix
  test "Pair 3 (F2 x F3): Transform mixed steps -> Jason.encode! -> Step.decode/2 -> Node.decode/2 & validate/1" do
    schema = E2EHelper.basic_schema()
    em = Schema.mark(schema, "em")

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Init")]),
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hello")])
      ])

    # <0><h1><1>Init</5></h1><6><p><7>hello</12></p><13>
    tr_clean =
      doc
      |> Transform.new()
      |> Transform.set_node_attribute(0, "level", 2)
      |> Transform.add_mark(7, 12, em)
      |> Transform.insert(12, Schema.text(schema, " 👋"))

    p_pos = find_text_pos!(tr_clean.doc, "hello")
    r_p = Node.resolve(tr_clean.doc, p_pos)
    p_range = ResolvedPos.block_range(r_p, r_p)

    tr_final =
      Structure.wrap(tr_clean, p_range, [%{type: schema.nodes["blockquote"], attrs: nil}])

    steps = Transform.steps(tr_final)
    assert Enum.any?(steps, &(&1.__struct__ == ProsemirrorEx.Transform.AttrStep))
    assert Enum.any?(steps, &(&1.__struct__ == AddMarkStep))
    assert Enum.any?(steps, &(&1.__struct__ == ReplaceStep))

    assert Enum.any?(
             steps,
             &(&1.__struct__ == ProsemirrorEx.Transform.ReplaceAroundStep)
           )

    assert {:ok, %Node{} = decoded_base} =
             E2EHelper.call_or_fail!(Node, :decode, [schema, Node.to_json(doc)])

    replayed =
      Enum.reduce(steps, decoded_base, fn step, cur_doc ->
        encoded = Jason.encode!(step)
        decoded_json = Jason.decode!(encoded)

        assert {:ok, decoded_step} =
                 E2EHelper.call_or_fail!(Step, :decode, [schema, decoded_json])

        assert decoded_step == step
        res = Step.apply(decoded_step, cur_doc)
        assert res.doc != nil
        res.doc
      end)

    validate_res = E2EHelper.call_or_fail!(Node, :validate, [replayed])
    assert validate_res == :ok or match?({:ok, %Node{}}, validate_res)
    assert Node.eq(replayed, tr_final.doc)
    refute Node.eq(tr_final.doc, doc)
  end

  @tag :m1_fix
  @tag :m2
  test "Pair 4 (F1 x F5): 2-level auto-fill schema on Authority.Server + Server.transform/4 + Node.decode/2" do
    auto_schema =
      Schema.new(%{
        "nodes" => [
          {"doc", %{"content" => "bullet_list+"}},
          {"bullet_list", %{"content" => "list_item+", "group" => "block"}},
          {"list_item", %{"content" => "paragraph+", "defining" => true}},
          {"paragraph", %{"content" => "inline*", "group" => "block"}},
          {"text", %{"group" => "inline"}}
        ],
        "marks" => Basic.marks()
      })

    server = start_supervised!({Server, schema: auto_schema})

    res =
      server_transform!(server, "editor-1", fn current_doc ->
        E2EHelper.assert_valid_doc!(current_doc)
        Transform.new(current_doc) |> Transform.insert(3, Schema.text(auto_schema, "AutoFilled"))
      end)

    assert match?({:ok, 1}, res) or match?({:ok, 1, _}, res)

    {doc_json, 1} = Server.get_doc(server)

    assert {:ok, %Node{} = decoded} =
             E2EHelper.call_or_fail!(Node, :decode, [auto_schema, doc_json])

    E2EHelper.assert_valid_doc!(decoded)
    assert Node.text_content(decoded) == "AutoFilled"
  end

  @tag :m1_fix
  @tag :m2
  test "Pair 5 (F3 x F5): Authority.Server guardrails reject malformed Slice, duplicate marks, and invalid AttrStep" do
    schema = E2EHelper.basic_schema()

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Title")]),
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "safe")])
      ])

    server =
      start_supervised!(
        {Server,
         schema: schema,
         doc: doc,
         max_steps_per_batch: 2,
         max_step_bytes: 2_048,
         before_receive: fn ctx ->
           cid = if is_map(ctx), do: Map.get(ctx, :client_id), else: ctx
           if cid == "blocked", do: {:error, :forbidden}, else: :ok
         end}
      )

    assert :ok = Server.subscribe(server)

    # Blocked by before_receive
    valid_step =
      Step.to_json(
        ReplaceStep.new(8, 8, Slice.new(Fragment.from(Schema.text(schema, "!")), 0, 0))
      )

    assert {:error, :forbidden} = Server.receive_steps(server, "blocked", 0, [valid_step])

    # Blocked by batch size
    assert {:error, :batch_too_large} =
             Server.receive_steps(server, "allowed", 0, [valid_step, valid_step, valid_step])

    # Blocked by max_step_bytes
    big_step = %{
      "stepType" => "replace",
      "from" => 8,
      "to" => 8,
      "slice" => %{"content" => [%{"type" => "text", "text" => String.duplicate("z", 3_000)}]}
    }

    assert {:error, size_err} = Server.receive_steps(server, "allowed", 0, [big_step])
    assert size_err in [:step_too_large, :payload_too_large, :batch_too_large]

    # Duplicate marks in Slice JSON rejected
    dup_mark_step = %{
      "stepType" => "replace",
      "from" => 8,
      "to" => 8,
      "slice" => %{
        "content" => [
          %{"type" => "text", "text" => "bad", "marks" => [%{"type" => "em"}, %{"type" => "em"}]}
        ]
      }
    }

    assert {:error, reason1, _} = Server.receive_steps(server, "allowed", 0, [dup_mark_step])
    assert reason1 in [:invalid_step, :step_failed]

    # Invalid AttrStep type rejected ("level" expects number)
    bad_attr_step = %{"stepType" => "attr", "pos" => 0, "attr" => "level", "value" => "two"}
    assert {:error, reason2, _} = Server.receive_steps(server, "allowed", 0, [bad_attr_step])
    assert reason2 in [:invalid_step, :step_failed]

    assert Server.get_version(server) == 0
    refute_receive {:authority_update, _}, 50

    # Valid step succeeds afterwards
    assert {:ok, 1} = Server.receive_steps(server, "allowed", 0, [valid_step])
    assert_receive {:authority_update, %{version: 1}}, 500
    {doc_json, 1} = Server.get_doc(server)
    E2EHelper.assert_valid_doc!(E2EHelper.doc_from_json!(schema, doc_json))
  end

  @tag :m3
  test "Pair 6 (F4 x F6): OrderedMap + Tiptap + Builder/Testing DSL round-trips through HTML and Markdown" do
    tiptap_default = tiptap_schema!()
    assert %Schema{} = tiptap_default

    # Customize Basic marks with OrderedMap and compose with list nodes
    marks_om =
      Basic.marks()
      |> om_from!()
      |> om_add_before!("code", "strike", %{})

    nodes =
      Basic.nodes()
      |> SchemaList.add_list_nodes("paragraph block*", "block")

    schema = Schema.new(%{"nodes" => nodes, "marks" => om_to_list!(marks_om)})

    built =
      b_node!(schema, "doc", nil, [
        b_node!(schema, "heading", %{"level" => 1}, ["Tiptap & Builder"]),
        b_node!(schema, "paragraph", nil, [
          "Hello ",
          b_mark!(schema, "strong", nil, ["bold"]),
          " and ",
          b_mark!(schema, "em", nil, ["italic"]),
          " and ",
          b_mark!(schema, "link", %{"href" => "https://elixir-lang.org"}, ["Elixir"])
        ]),
        b_node!(schema, "bullet_list", nil, [
          b_node!(schema, "list_item", nil, [
            b_node!(schema, "paragraph", nil, ["Item 1"])
          ])
        ])
      ])

    doc = t_node!(built)
    E2EHelper.assert_valid_doc!(doc)

    # Round-trip through HTML
    html = html_to_html!(doc)
    from_html = html_parse!(schema, html)
    E2EHelper.assert_valid_doc!(from_html)
    assert t_eq!(doc, from_html)

    # Round-trip through Markdown
    md = md_serialize!(doc, schema)
    from_md = md_parse!(schema, md)
    E2EHelper.assert_valid_doc!(from_md)
    assert t_eq!(doc, from_md)

    # Also verify Tiptap StarterKit works directly with Builder + HTML
    bold_name = find_type_name!(tiptap_default.marks, ["bold", "strong"])
    ul_name = find_type_name!(tiptap_default.nodes, ["bulletList", "bullet_list"])
    li_name = find_type_name!(tiptap_default.nodes, ["listItem", "list_item"])

    tt_doc =
      b_node!(tiptap_default, "doc", nil, [
        b_node!(tiptap_default, "paragraph", nil, [
          b_mark!(tiptap_default, bold_name, nil, ["StarterKit"])
        ]),
        b_node!(tiptap_default, ul_name, nil, [
          b_node!(tiptap_default, li_name, nil, [
            b_node!(tiptap_default, "paragraph", nil, ["bullet"])
          ])
        ])
      ])
      |> t_node!()

    E2EHelper.assert_valid_doc!(tt_doc)
    tt_html = html_to_html!(tt_doc)
    assert tt_html =~ "StarterKit"
    assert t_eq!(tt_doc, html_parse!(tiptap_default, tt_html))
  end

  @tag :m3
  test "Pair 7 (F6 x F6): HTML <-> Markdown cross-pipeline equivalence preserves structure, links, and emoji" do
    schema = E2EHelper.list_schema()

    md_input = """
    # Release 🚀

    Plain *em* and **strong** and `code` with [docs](https://elixir-lang.org "Elixir").

    > Quoted note

    1. First
    2. Second
    """

    doc_from_md = md_parse!(schema, md_input)
    E2EHelper.assert_valid_doc!(doc_from_md)

    html = html_to_html!(doc_from_md)
    doc_from_html = html_parse!(schema, html)
    E2EHelper.assert_valid_doc!(doc_from_html)
    assert Node.eq(doc_from_md, doc_from_html)

    md_roundtrip = md_serialize!(doc_from_html, schema)
    doc_final = md_parse!(schema, md_roundtrip)
    E2EHelper.assert_valid_doc!(doc_final)
    assert Node.eq(doc_from_md, doc_final)
  end

  @tag :m3
  test "Pair 8 (F6 x F2): HTML.parse sanitization + Text/Extract + Transform UTF-16 offset consistency" do
    schema =
      Schema.new(%{
        "nodes" => Basic.nodes(),
        "marks" => Basic.marks()
      })

    dirty_html =
      "<script>alert(1)</script>" <>
        "<h1>Overview</h1>" <>
        "<p>a😀b <a href=\"https://example.com/ok\">safe</a> <a href=\"javascript:alert(1)\">bad</a></p>"

    doc0 = html_parse!(schema, dirty_html)
    E2EHelper.assert_valid_doc!(doc0)

    refute text_plain!(doc0) =~ "alert(1)"
    assert text_char_count!(doc0) > 0

    [toc0] = extract_toc!(doc0)
    assert get_field(toc0, [:text, "text"]) == "Overview"

    links0 = extract_links!(doc0)
    assert length(links0) == 1
    [safe_link0] = links0
    assert get_field(safe_link0, [:href, "href"]) == "https://example.com/ok"
    link0_from = get_field(safe_link0, [:from, :pos, "from", "pos"])
    link0_to = get_field(safe_link0, [:to, "to"])
    assert Node.text_between(doc0, link0_from, link0_to) == "safe"

    # Insert supplementary emoji "🚀" (2 UTF-16 units) + CJK "中" (1 UTF-16 unit) before link
    ins_pos = find_text_pos!(doc0, "b ")

    tr =
      doc0
      |> Transform.new()
      |> Transform.insert(ins_pos, Schema.text(schema, "🚀中"))

    E2EHelper.assert_valid_doc!(tr.doc)

    [safe_link1] = extract_links!(tr.doc)
    link1_from = get_field(safe_link1, [:from, :pos, "from", "pos"])
    link1_to = get_field(safe_link1, [:to, "to"])

    assert link1_from == Mapping.map(tr.mapping, link0_from)
    assert link1_to == Mapping.map(tr.mapping, link0_to)
    assert link1_from - link0_from == 3
    assert Node.text_between(tr.doc, link1_from, link1_to) == "safe"
    assert extract_mentions!(tr.doc) == []
  end

  @tag :m3
  @tag :m4
  test "Pair 9 (F4 x F7): Builder UTF-16 tags drive Schema.List split/sink/lift + Mapping + JSON roundtrip" do
    schema = E2EHelper.list_schema()
    list_item = Schema.node_type(schema, "list_item")

    built =
      b_node!(schema, "doc", nil, [
        b_node!(schema, "bullet_list", nil, [
          b_node!(schema, "list_item", nil, [
            b_node!(schema, "paragraph", nil, ["Alpha 😀<a>Beta<b>"])
          ])
        ])
      ])

    doc0 = t_node!(built)
    E2EHelper.assert_valid_doc!(doc0)

    split_pos = t_tag!(built, "a")
    end_b = t_tag!(built, "b")
    assert Node.text_between(doc0, split_pos, end_b) == "Beta"

    tr1 = Transform.new(doc0) |> call_split_list_item!(split_pos, list_item)
    E2EHelper.assert_valid_doc!(tr1.doc)

    mapped_b = Mapping.map(tr1.mapping, end_b)
    tr2 = tr1 |> call_sink_list_item!(mapped_b, list_item)
    E2EHelper.assert_valid_doc!(tr2.doc)

    mapped_b2 = Mapping.map(tr2.mapping, end_b)
    tr3 = tr2 |> call_lift_list_item!(mapped_b2, list_item)
    E2EHelper.assert_valid_doc!(tr3.doc)

    ul = Node.child(tr3.doc, 0)
    assert Node.child_count(ul) == 2
    assert Node.text_content(Node.child(ul, 0)) == "Alpha 😀"
    assert Node.text_content(Node.child(ul, 1)) == "Beta"
    E2EHelper.assert_json_roundtrip!(schema, tr3.doc)
  end

  @tag :m4
  test "Pair 10 (F7 x F8): Schema.List pure transforms inside Table cell + Tables ops + fix_tables + TableMap" do
    schema = table_list_schema()
    list_item = Schema.node_type(schema, "list_item")

    doc0 =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "table", nil, [
          Schema.node(schema, "table_row", nil, [
            Schema.node(schema, "table_cell", nil, [
              Schema.node(schema, "bullet_list", nil, [
                Schema.node(schema, "list_item", nil, [
                  Schema.node(schema, "paragraph", nil, [Schema.text(schema, "OneTwo")])
                ])
              ])
            ]),
            Schema.node(schema, "table_cell", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "R1C2")])
            ])
          ]),
          Schema.node(schema, "table_row", nil, [
            Schema.node(schema, "table_cell", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "R2C1")])
            ]),
            Schema.node(schema, "table_cell", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "R2C2")])
            ])
          ])
        ])
      ])

    E2EHelper.assert_valid_doc!(doc0)

    # Split and sink list_item inside cell (0,0)
    split_pos = find_text_pos!(doc0, "Two")
    tr1 = Transform.new(doc0) |> call_split_list_item!(split_pos, list_item)
    E2EHelper.assert_valid_doc!(tr1.doc)

    pos_two = find_text_pos!(tr1.doc, "Two")
    tr2 = tr1 |> call_sink_list_item!(pos_two, list_item)
    E2EHelper.assert_valid_doc!(tr2.doc)

    # Add a row, merge cells in row 2, and run fix_tables
    [c00 | _] = doc_cell_positions(tr2.doc)
    tr3 = call_table_op!(:add_row_after, [tr2, c00])
    E2EHelper.assert_valid_doc!(tr3.doc)

    cells_after_row = doc_cell_positions(tr3.doc)
    # Row 1 has cells 0, 1; newly added Row 2 has cells 2, 3
    tr4 =
      call_table_op!(:merge_cells, [tr3, Enum.at(cells_after_row, 2), Enum.at(cells_after_row, 3)])

    fixed_doc = call_fix_tables!(tr4.doc)
    E2EHelper.assert_valid_doc!(fixed_doc)

    tmap = get_table_map!(Node.child(fixed_doc, 0))
    assert {tmap.width, tmap.height} == {2, 3}
    assert Map.get(tmap, :problems, []) in [nil, []]
    assert Node.text_content(fixed_doc) =~ "One"
    assert Node.text_content(fixed_doc) =~ "Two"
  end

  @tag :m3
  @tag :m4
  test "Pair 11 (F8 x F2/F6): Search/replace across rich marks & UTF-16 emoji inside Tables -> Text & HTML" do
    schema = table_list_schema()
    em = Schema.mark(schema, "em")
    link = Schema.mark(schema, "link", %{"href" => "https://example.com"})

    doc0 =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "table", nil, [
          Schema.node(schema, "table_row", nil, [
            Schema.node(schema, "table_header", %{"colspan" => 2}, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Report 😀 foo")])
            ])
          ]),
          Schema.node(schema, "table_row", nil, [
            Schema.node(schema, "table_cell", nil, [
              Schema.node(schema, "paragraph", nil, [
                Schema.text(schema, "中文 "),
                Schema.text(schema, "foo", [em])
              ])
            ]),
            Schema.node(schema, "table_cell", nil, [
              Schema.node(schema, "paragraph", nil, [
                Schema.text(schema, "link foo", [link])
              ])
            ])
          ])
        ])
      ])

    matches = run_search!(doc0, ~r/\bfoo\b/, regexp: true)
    assert length(matches) == 3

    for m <- matches do
      assert Node.text_between(doc0, m.from, m.to) == "foo"
    end

    # Track position after second match across replace_all
    last_match = Elixir.List.last(matches)
    tr = Transform.new(doc0) |> run_replace_all!(~r/\bfoo\b/, "BAR_🚀", regexp: true)
    E2EHelper.assert_valid_doc!(tr.doc)

    mapped_to = Mapping.map(tr.mapping, last_match.to, 1)
    assert mapped_to > last_match.to

    plain = text_plain!(tr.doc)
    assert plain =~ "Report 😀 BAR_🚀"
    assert plain =~ "中文 BAR_🚀"

    html = html_to_html!(tr.doc)
    assert html =~ "<table"
    assert html =~ "colspan=\"2\""
    assert html =~ "BAR_🚀"
    assert html =~ "https://example.com"
  end

  @tag :m4
  test "Pair 12 (F9 x F2/F5): Authority convergence -> Transform.diff/2 -> Changeset track changes & replay" do
    schema = E2EHelper.basic_schema()

    doc0 =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hello world")])
      ])

    auth0 = Authority.new(schema, doc0)
    s_a = ReplaceStep.new(12, 12, Slice.new(Fragment.from(Schema.text(schema, "!")), 0, 0))
    {:ok, auth1} = Authority.receive_steps(auth0, "alice", 0, [s_a])

    s_b = ReplaceStep.new(7, 12, Slice.new(Fragment.from(Schema.text(schema, "Elixir")), 0, 0))
    {:ok, auth2} = Authority.receive_steps(auth1, "bob", 1, [s_b])

    final_doc = Authority.doc(auth2)
    E2EHelper.assert_valid_doc!(final_doc)

    diff_tr = call_transform_diff!(doc0, final_doc)
    assert Node.eq(diff_tr.doc, final_doc)

    cs =
      create_changeset!(doc0)
      |> add_changeset_steps!(diff_tr, %{source: "diff"})

    assert Node.eq(cs.doc, final_doc)
    assert is_list(cs.changes) and cs.changes != []

    simplified = simplify_changeset!(cs)
    changes = if is_list(simplified), do: simplified, else: simplified.changes
    assert changes != []

    # Replaying diff_tr steps via JSON round-trip reproduces Authority final_doc
    replayed =
      Enum.reduce(Transform.steps(diff_tr), doc0, fn step, cur ->
        rt_step = Step.from_json(schema, Step.to_json(step))
        res = Step.apply(rt_step, cur)
        assert res.doc != nil
        res.doc
      end)

    assert Node.eq(replayed, final_doc)
  end

  @tag :m3
  @tag :m4
  @tag :requires_ecto
  test "Pair 13 (F7 x F4): Ecto.Type + Validators validate Schema.Tiptap and list_schema docs" do
    list_schema = E2EHelper.list_schema()
    tiptap_schema = tiptap_schema!()
    bold_name = find_type_name!(tiptap_schema.marks, ["bold", "strong"])

    for {schema, doc} <- [
          {list_schema,
           Schema.node(list_schema, "doc", nil, [
             Schema.node(list_schema, "bullet_list", nil, [
               Schema.node(list_schema, "list_item", nil, [
                 Schema.node(list_schema, "paragraph", nil, [
                   Schema.text(list_schema, "List Ecto")
                 ])
               ])
             ])
           ])},
          {tiptap_schema,
           Schema.node(tiptap_schema, "doc", nil, [
             Schema.node(tiptap_schema, "paragraph", nil, [
               Schema.text(tiptap_schema, "Tiptap Ecto", [Schema.mark(tiptap_schema, bold_name)])
             ])
           ])}
        ] do
      params = ecto_init(schema)
      json = Node.to_json(doc)

      assert {:ok, %Node{} = cast_doc} = ecto_cast(json, params)
      assert {:ok, dumped} = ecto_dump(cast_doc, params)
      assert dumped == json
      assert {:ok, %Node{} = loaded} = ecto_load(dumped, params)
      assert ecto_equal?(doc, loaded, params) == true

      ecto_mod = compile_ecto_schema_module!(schema)

      cs =
        apply(Ecto.Changeset, :cast, [struct(ecto_mod), %{"content" => json}, [:content]])
        |> apply_doc_validator(:content, schema)

      assert cs.valid? == true
      assert cs.errors == []
    end
  end

  @tag :m4
  @tag :m5
  @tag :requires_ecto
  test "Pair 14 (F7 x F9): Migration upcaster -> Node.validate/1 -> Ecto.Type.cast + Validators" do
    schema = E2EHelper.list_schema()

    legacy_json = %{
      "type" => "doc",
      "content" => [
        %{
          "type" => "legacy_h",
          "attrs" => %{"level" => "2"},
          "content" => [%{"type" => "text", "text" => "Upcasted"}]
        },
        %{
          "type" => "legacy_p",
          "content" => [
            %{"type" => "text", "text" => "Body", "marks" => [%{"type" => "bold"}]}
          ]
        }
      ]
    }

    upcasters = [
      fn json ->
        transform_nodes(json, fn
          %{"type" => "legacy_h", "attrs" => %{"level" => lvl} = attrs} = n ->
            %{n | "type" => "heading", "attrs" => %{attrs | "level" => String.to_integer(lvl)}}

          %{"type" => "legacy_p"} = n ->
            %{n | "type" => "paragraph"}

          other ->
            other
        end)
      end,
      fn json ->
        transform_marks(json, fn
          %{"type" => "bold"} = m -> %{m | "type" => "strong"}
          other -> other
        end)
      end
    ]

    assert {:ok, migrated} = run_migration!(legacy_json, upcasters, schema)
    migrated_json = if is_struct(migrated, Node), do: Node.to_json(migrated), else: migrated

    params = ecto_init(schema)
    assert {:ok, %Node{} = cast_doc} = ecto_cast(migrated_json, params)
    E2EHelper.assert_valid_doc!(cast_doc)

    ecto_mod = compile_ecto_schema_module!(schema)

    cs =
      apply(Ecto.Changeset, :cast, [struct(ecto_mod), %{"content" => migrated_json}, [:content]])
      |> apply_doc_validator(:content, schema)

    assert cs.valid? == true
    assert Node.text_content(cast_doc) == "UpcastedBody"
  end

  @tag :m2
  @tag :m4
  @tag :m5
  test "Pair 15 (F9 x F5): Streaming AI Cursor + Authority.mapping_since/2 + idempotency_key" do
    schema = E2EHelper.basic_schema()

    doc0 =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Hello  world")])
      ])

    server = start_supervised!({Server, schema: schema, doc: doc0})
    cursor0 = cursor_new!(doc0, 7)

    # User concurrently inserts "PREFIX " at pos 1 on Authority.Server
    user_step =
      ReplaceStep.new(1, 1, Slice.new(Fragment.from(Schema.text(schema, "PREFIX ")), 0, 0))

    assert {:ok, 1} =
             E2EHelper.call_or_fail!(Server, :receive_steps, [
               server,
               "human",
               0,
               [Step.to_json(user_step)],
               [idempotency_key: "human-1"]
             ])

    # Build equivalent Authority mapping_since/2 from steps_since/2
    {:ok, [s1_json], ["human"]} = Server.steps_since(server, 0)
    auth_shadow = Authority.new(schema, doc0)

    {:ok, auth_shadow} =
      Authority.receive_steps(auth_shadow, "human", 0, [Step.from_json(schema, s1_json)])

    mapping =
      case E2EHelper.call_or_fail!(Authority, :mapping_since, [auth_shadow, 0]) do
        {:ok, %Mapping{} = m} -> m
        %Mapping{} = m -> m
      end

    mapped_cursor = cursor_map!(cursor0, mapping)
    {srv_doc_json, 1} = Server.get_doc(server)
    srv_doc = E2EHelper.doc_from_json!(schema, srv_doc_json)

    {ai_doc, _next_cursor, ai_steps} =
      case cursor_insert!(mapped_cursor, srv_doc, "AI") do
        {:ok, %Transform{} = tr, next_c} ->
          {tr.doc, next_c, Transform.steps(tr)}

        {%Transform{} = tr, next_c} ->
          {tr.doc, next_c, Transform.steps(tr)}

        {next_d, next_c, step_or_steps} ->
          {next_d, next_c, Elixir.List.wrap(step_or_steps)}

        %{doc: next_d, cursor: next_c} = res ->
          {next_d, next_c, Map.get(res, :steps) || Transform.steps(Map.get(res, :transform))}
      end

    E2EHelper.assert_valid_doc!(ai_doc)
    ai_steps_json = Enum.map(ai_steps, &Step.to_json/1)

    assert {:ok, 2} =
             E2EHelper.call_or_fail!(Server, :receive_steps, [
               server,
               "ai-bot",
               1,
               ai_steps_json,
               [idempotency_key: "ai-chunk-1"]
             ])

    # Idempotent retry at version 1 returns {:ok, 2} without duplicating "AI"
    assert {:ok, 2} =
             E2EHelper.call_or_fail!(Server, :receive_steps, [
               server,
               "ai-bot",
               1,
               ai_steps_json,
               [idempotency_key: "ai-chunk-1"]
             ])

    {final_json, 2} = Server.get_doc(server)
    final_doc = E2EHelper.doc_from_json!(schema, final_json)
    assert Node.text_content(final_doc) == "PREFIX Hello AI world"
  end

  @tag :m1_fix
  @tag :m2
  @tag :m3
  test "Pair 16 (F5 x F6/F3): Authority broadcaster/before_receive/rebase + HTML sanitization & Slice guard" do
    schema = E2EHelper.basic_schema()
    broadcaster = compile_test_broadcaster!()

    doc0 =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Base ")])
      ])

    server =
      start_supervised!(
        {Server,
         schema: schema,
         doc: doc0,
         catch_up_on_mismatch: true,
         broadcaster: {broadcaster, target: self()},
         before_receive: fn ctx ->
           cid = if is_map(ctx), do: Map.get(ctx, :client_id), else: ctx
           if cid in ["alice", "bob"], do: :ok, else: {:error, :unauthorized}
         end}
      )

    # Parse untrusted HTML snippet, extract sanitized paragraph slice, and submit from alice
    parsed = html_parse!(schema, "<script>evil()</script><p> safe</p>")
    E2EHelper.assert_valid_doc!(parsed)
    sanitized_frag = Node.child(parsed, 0).content
    alice_step = ReplaceStep.new(6, 6, Slice.new(sanitized_frag, 0, 0))
    alice_json = Step.to_json(alice_step)

    assert {:ok, 1} = Server.receive_steps(server, "alice", 0, [alice_json])
    assert_receive {:broadcaster_event, _, %{version: 1, client_ids: ["alice"]}}, 500

    # Stale client bob catches up and rebases
    bob_step = ReplaceStep.new(1, 1, Slice.new(Fragment.from(Schema.text(schema, ">> ")), 0, 0))

    assert {:error,
            {:version_mismatch, %{version: 1, steps: [missed_json], client_ids: ["alice"]}}} =
             Server.receive_steps(server, "bob", 0, [Step.to_json(bob_step)])

    auth_tmp = Authority.new(schema, doc0)

    {:ok, auth_tmp} =
      Authority.receive_steps(auth_tmp, "alice", 0, [Step.from_json(schema, missed_json)])

    rebased =
      case E2EHelper.call_or_fail!(Authority, :rebase_steps, [auth_tmp, 0, [bob_step]]) do
        {:ok, steps} -> steps
        {:ok, steps, %Mapping{}} -> steps
      end

    assert {:ok, 2} = Server.receive_steps(server, "bob", 1, Enum.map(rebased, &Step.to_json/1))
    assert_receive {:broadcaster_event, _, %{version: 2, client_ids: ["bob"]}}, 500

    # Unauthorized client & invalid Slice JSON both rejected cleanly
    assert {:error, :unauthorized} = Server.receive_steps(server, "mallory", 2, [alice_json])

    bad_slice_step = %{
      "stepType" => "replace",
      "from" => 1,
      "to" => 1,
      "slice" => %{
        "content" => [%{"type" => "paragraph", "content" => [%{"type" => "paragraph"}]}]
      }
    }

    assert {:error, reason, _} = Server.receive_steps(server, "alice", 2, [bad_slice_step])
    assert reason in [:invalid_step, :step_failed]

    {final_json, 2} = Server.get_doc(server)
    final_doc = E2EHelper.doc_from_json!(schema, final_json)
    E2EHelper.assert_valid_doc!(final_doc)
    assert Node.text_content(final_doc) == ">> Base safe"
    refute Node.text_content(final_doc) =~ "evil"
  end
end
