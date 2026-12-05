defmodule ProsemirrorEx.E2E.Tier2ChangesetMigrationTest do
  use ExUnit.Case, async: true

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.E2EHelper
  alias ProsemirrorEx.Model.{Node, Schema, Utf16}
  alias ProsemirrorEx.Transform.{Mapping, Transform}

  @moduletag :e2e
  @moduletag :tier2
  @moduletag :m4

  # ── Dynamic Adapters for R5.4 & R5.6 ──────────────────────────────────

  defp ensure_transform_diff_exported! do
    cond do
      Code.ensure_loaded?(ProsemirrorEx.Transform) and
          function_exported?(ProsemirrorEx.Transform, :diff, 2) ->
        {ProsemirrorEx.Transform, :diff}

      function_exported?(Transform, :diff, 2) ->
        {Transform, :diff}

      true ->
        flunk(
          "Expected Transform.diff/2 to be exported on ProsemirrorEx.Transform or Transform.Transform"
        )
    end
  end

  defp call_transform_diff!(doc_a, doc_b) do
    {mod, fun} = ensure_transform_diff_exported!()

    case apply(mod, fun, [doc_a, doc_b]) do
      {:ok, %Transform{} = tr} -> tr
      %Transform{} = tr -> tr
      other -> flunk("Expected Transform from diff/2, got: #{inspect(other)}")
    end
  end

  defp changeset_mod!, do: E2EHelper.require_module!(ProsemirrorEx.Changeset)

  defp create_changeset!(doc) do
    mod = changeset_mod!()

    cond do
      function_exported?(mod, :create, 1) -> apply(mod, :create, [doc])
      function_exported?(mod, :create, 2) -> apply(mod, :create, [doc, nil])
      function_exported?(mod, :new, 1) -> apply(mod, :new, [doc])
      true -> flunk("Expected #{inspect(mod)}.create/1-2 or new/1 to be exported")
    end
  end

  defp add_changeset_steps!(cs, %Transform{} = tr, data) do
    mod = changeset_mod!()
    maps = Mapping.maps(tr.mapping)
    step_data = Elixir.List.duplicate(data, length(maps))

    cond do
      function_exported?(mod, :add_steps, 4) ->
        apply(mod, :add_steps, [cs, tr.doc, maps, step_data])

      function_exported?(mod, :add_steps, 3) ->
        apply(mod, :add_steps, [cs, tr, data])

      true ->
        flunk("Expected #{inspect(mod)}.add_steps/3-4 to be exported")
    end
  end

  defp change_bounds(change) do
    from_a = Map.get(change, :from_a) || Map.get(change, :fromA)
    to_a = Map.get(change, :to_a) || Map.get(change, :toA)
    from_b = Map.get(change, :from_b) || Map.get(change, :fromB)
    to_b = Map.get(change, :to_b) || Map.get(change, :toB)
    {from_a, to_a, from_b, to_b}
  end

  defp stream_cursor_mod! do
    candidates = [
      ProsemirrorEx.Changeset.StreamCursor,
      ProsemirrorEx.Transform.StreamCursor,
      ProsemirrorEx.StreamCursor,
      ProsemirrorEx.Changeset.AICursor
    ]

    Enum.find(candidates, &Code.ensure_loaded?/1) ||
      flunk(
        "Expected streaming AI cursor module (one of #{inspect(candidates)}) to be implemented and loaded"
      )
  end

  defp cursor_new!(doc, pos) do
    mod = stream_cursor_mod!()

    cond do
      function_exported?(mod, :new, 2) -> apply(mod, :new, [doc, pos])
      function_exported?(mod, :create, 2) -> apply(mod, :create, [doc, pos])
      true -> flunk("Expected #{inspect(mod)}.new/2 or create/2 to be exported")
    end
  end

  defp cursor_insert!(cursor, doc, chunk) do
    mod = stream_cursor_mod!()

    cond do
      function_exported?(mod, :insert, 3) -> apply(mod, :insert, [cursor, doc, chunk])
      function_exported?(mod, :push, 3) -> apply(mod, :push, [cursor, doc, chunk])
      function_exported?(mod, :append, 3) -> apply(mod, :append, [cursor, doc, chunk])
      function_exported?(mod, :insert_chunk, 3) -> apply(mod, :insert_chunk, [cursor, doc, chunk])
      true -> flunk("Expected #{inspect(mod)}.insert/3, push/3, append/3, or insert_chunk/3")
    end
  end

  defp cursor_map!(cursor, mapping) do
    mod = stream_cursor_mod!()
    E2EHelper.call_or_fail!(mod, :map, [cursor, mapping])
  end

  defp extract_cursor_doc_and_next({:ok, %Transform{} = tr, next_cursor}),
    do: {tr.doc, next_cursor}

  defp extract_cursor_doc_and_next({%Transform{} = tr, next_cursor}), do: {tr.doc, next_cursor}
  defp extract_cursor_doc_and_next({%Node{} = doc, next_cursor, _steps}), do: {doc, next_cursor}
  defp extract_cursor_doc_and_next(%{doc: doc, cursor: next_cursor}), do: {doc, next_cursor}

  defp migration_mod!, do: E2EHelper.require_module!(ProsemirrorEx.Migration)

  defp run_migration!(json, steps, schema) do
    mod = migration_mod!()

    cond do
      function_exported?(mod, :migrate, 3) -> apply(mod, :migrate, [json, steps, schema])
      function_exported?(mod, :upcast, 3) -> apply(mod, :upcast, [json, steps, schema])
      function_exported?(mod, :run, 3) -> apply(mod, :run, [json, steps, schema])
      true -> flunk("Expected #{inspect(mod)}.migrate/3, upcast/3, or run/3 to be exported")
    end
  end

  # ── Tests 1-5: R5.4 Boundary & Negative Cases (M4) ────────────────────

  describe "R5.4: Transform.diff/2, Changeset & Streaming AI Cursor boundaries" do
    test "Transform.diff/2 on identical documents emits zero steps; handles empty-to-rich deep structural diffs" do
      schema = E2EHelper.list_schema()

      empty_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [])
        ])

      tr_same = call_transform_diff!(empty_doc, empty_doc)
      assert Transform.steps(tr_same) == []
      assert Transform.doc_changed?(tr_same) == false
      assert Node.eq(tr_same.doc, empty_doc)

      rich_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "blockquote", nil, [
            Schema.node(schema, "bullet_list", nil, [
              Schema.node(schema, "list_item", nil, [
                Schema.node(schema, "paragraph", nil, [Schema.text(schema, "deep nested")])
              ])
            ])
          ]),
          Schema.node(schema, "heading", %{"level" => 3}, [Schema.text(schema, "End")])
        ])

      tr_forward = call_transform_diff!(empty_doc, rich_doc)
      E2EHelper.assert_valid_doc!(tr_forward.doc)
      assert Node.eq(tr_forward.doc, rich_doc)

      tr_backward = call_transform_diff!(rich_doc, empty_doc)
      E2EHelper.assert_valid_doc!(tr_backward.doc)
      assert Node.eq(tr_backward.doc, empty_doc)
    end

    test "Transform.diff/2 captures mark-only diffs and UTF-16 emoji diffs without splitting surrogate pairs" do
      schema = E2EHelper.basic_schema()
      em = Schema.mark(schema, "em")
      strong = Schema.mark(schema, "strong")

      # Case A: identical text, different marks
      plain =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hello world")])
        ])

      marked =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "hello "),
            Schema.text(schema, "world", [em, strong])
          ])
        ])

      tr_marks = call_transform_diff!(plain, marked)
      E2EHelper.assert_valid_doc!(tr_marks.doc)
      assert Node.eq(tr_marks.doc, marked)

      # Case B: UTF-16 emoji diff
      emoji_a =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Hi 👋🏻 world")])
        ])

      emoji_b =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Hi 🚀 world")])
        ])

      tr_emoji = call_transform_diff!(emoji_a, emoji_b)
      E2EHelper.assert_valid_doc!(tr_emoji.doc)
      assert Node.eq(tr_emoji.doc, emoji_b)
      assert Node.text_content(tr_emoji.doc) == "Hi 🚀 world"
    end

    test "Changeset handles overlapping edits, insert-then-delete cancellations, and empty steps" do
      schema = E2EHelper.basic_schema()

      doc0 =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "abcdef")])
        ])

      # Empty transform -> no changes
      tr_noop = Transform.new(doc0)
      cs_noop = create_changeset!(doc0) |> add_changeset_steps!(tr_noop, %{author: "alice"})
      assert cs_noop.changes == []

      # Insert "TEMP" at pos 3, then delete exact "TEMP" (3..7) -> net zero delta
      tr_insert = Transform.new(doc0) |> Transform.insert(3, Schema.text(schema, "TEMP"))
      tr_delete = Transform.new(tr_insert.doc) |> Transform.delete(3, 7)

      cs_cancel =
        create_changeset!(doc0)
        |> add_changeset_steps!(tr_insert, %{author: "alice"})
        |> add_changeset_steps!(tr_delete, %{author: "alice"})

      assert Node.eq(cs_cancel.doc, doc0)

      for change <- cs_cancel.changes do
        {fa, ta, fb, tb} = change_bounds(change)
        assert fa <= ta
        assert fb <= tb
      end

      # Overlapping edit by another author leaves valid non-inverted bounds
      tr_bob =
        Transform.new(cs_cancel.doc) |> Transform.replace_with(2, 5, Schema.text(schema, "XYZ"))

      cs_bob = add_changeset_steps!(cs_cancel, tr_bob, %{author: "bob"})
      assert Node.text_content(cs_bob.doc) == "aXYZef"
      assert cs_bob.changes != []

      for change <- cs_bob.changes do
        {fa, ta, fb, tb} = change_bounds(change)
        assert fa <= ta
        assert fb <= tb
      end
    end

    test "Streaming AI cursor handles empty chunks, UTF-16 emoji chunks, and deletion of cursor region" do
      schema = E2EHelper.basic_schema()

      doc0 =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Keep")]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Target region")])
        ])

      # Cursor inside 2nd paragraph ("Target region" starts at pos 7)
      cursor0 = cursor_new!(doc0, 10)

      # Empty chunk is a clean no-op
      {doc1, cursor1} = cursor_insert!(cursor0, doc0, "") |> extract_cursor_doc_and_next()
      assert Node.eq(doc1, doc0)

      # UTF-16 emoji chunk ("🎉🚀" has length 4 in UTF-16)
      assert Utf16.length("🎉🚀") == 4
      {doc2, cursor2} = cursor_insert!(cursor1, doc1, "🎉🚀") |> extract_cursor_doc_and_next()
      E2EHelper.assert_valid_doc!(doc2)
      assert Node.text_content(Node.child(doc2, 1)) == "Tar🎉🚀get region"

      # Concurrent user deletes the entire 2nd paragraph enclosing the cursor
      p2_start = 6
      p2_end = doc2.content.size
      del_tr = Transform.new(doc2) |> Transform.delete(p2_start, p2_end)
      E2EHelper.assert_valid_doc!(del_tr.doc)

      mapped_cursor = cursor_map!(cursor2, del_tr.mapping)

      # Subsequent insert either maps cleanly to a valid boundary or returns an explicit deleted error without crashing
      res = cursor_insert!(mapped_cursor, del_tr.doc, "more")

      case res do
        {:error, _} ->
          :ok

        {:deleted, _} ->
          :ok

        other ->
          {doc3, _c3} = extract_cursor_doc_and_next(other)
          E2EHelper.assert_valid_doc!(doc3)
      end
    end

    test "Transform.diff/2 rejects mismatched schemas or non-Node arguments cleanly" do
      {diff_mod, diff_fun} = ensure_transform_diff_exported!()
      basic = E2EHelper.basic_schema()
      list_s = E2EHelper.list_schema()

      doc_basic =
        Schema.node(basic, "doc", nil, [
          Schema.node(basic, "paragraph", nil, [Schema.text(basic, "hello")])
        ])

      doc_list =
        Schema.node(list_s, "doc", nil, [
          Schema.node(list_s, "bullet_list", nil, [
            Schema.node(list_s, "list_item", nil, [
              Schema.node(list_s, "paragraph", nil, [Schema.text(list_s, "item")])
            ])
          ])
        ])

      res_mismatch =
        try do
          apply(diff_mod, diff_fun, [doc_basic, doc_list])
        rescue
          e in [ArgumentError, ProsemirrorEx.Transform.TransformError] ->
            {:error, Exception.message(e)}
        end

      assert match?({:error, _}, res_mismatch)

      res_invalid =
        try do
          apply(diff_mod, diff_fun, [doc_basic, "not_a_node"])
        rescue
          e in [ArgumentError, ProsemirrorEx.Transform.TransformError] ->
            {:error, Exception.message(e)}
        end

      assert match?({:error, _}, res_invalid)
    end
  end

  # ── Tests 6-7: R5.6 Migration Boundary & Negative Cases (@tag :m5) ────

  describe "R5.6: ProsemirrorEx.Migration boundaries & negative cases" do
    @tag :m5
    test "Migration returns {:error, _} on malformed, non-map, or unmigratable JSON without crashing" do
      schema = E2EHelper.basic_schema()
      identity = [fn doc -> doc end]

      bad_inputs = [
        nil,
        42,
        "raw string",
        %{"type" => "unknown_unhandled_node"},
        %{"type" => "doc", "content" => []},
        %{
          "type" => "doc",
          "content" => [
            %{"type" => "heading", "attrs" => %{"level" => "still_not_int"}, "content" => []}
          ]
        }
      ]

      for bad <- bad_inputs do
        assert match?({:error, _}, run_migration!(bad, identity, schema))
      end
    end

    @tag :m5
    test "Migration preserves UTF-16 text, marks, and nested structures when upcasting across schema versions" do
      schema = E2EHelper.list_schema()

      legacy = %{
        "type" => "doc",
        "content" => [
          %{
            "type" => "old_list",
            "content" => [
              %{
                "type" => "old_item",
                "content" => [
                  %{
                    "type" => "paragraph",
                    "content" => [
                      %{
                        "type" => "text",
                        "text" => "Hi 👋 ",
                        "marks" => [%{"type" => "italic"}]
                      },
                      %{
                        "type" => "text",
                        "text" => "link",
                        "marks" => [
                          %{"type" => "link", "attrs" => %{"href" => "https://example.com"}}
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
            "content" => [%{"type" => "text", "text" => "IO.puts(\"🚀\")"}]
          }
        ]
      }

      upcasters = [
        fn json ->
          rewrite_tree(json, fn
            %{"type" => "old_list"} = n -> %{n | "type" => "bullet_list"}
            %{"type" => "old_item"} = n -> %{n | "type" => "list_item"}
            %{"type" => "italic"} = m -> %{m | "type" => "em"}
            other -> other
          end)
        end
      ]

      assert {:ok, migrated} = run_migration!(legacy, upcasters, schema)

      doc =
        if is_struct(migrated, Node),
          do: migrated,
          else: E2EHelper.doc_from_json!(schema, migrated)

      E2EHelper.assert_valid_doc!(doc)
      E2EHelper.assert_json_roundtrip!(schema, doc)
      assert Node.text_content(doc) == "Hi 👋 linkIO.puts(\"🚀\")"
    end
  end

  defp rewrite_tree(map, fun) when is_map(map) do
    updated = fun.(map)

    updated =
      case Map.get(updated, "marks") do
        marks when is_list(marks) -> Map.put(updated, "marks", Enum.map(marks, fun))
        _ -> updated
      end

    case Map.get(updated, "content") do
      children when is_list(children) ->
        Map.put(updated, "content", Enum.map(children, &rewrite_tree(&1, fun)))

      _ ->
        updated
    end
  end
end
