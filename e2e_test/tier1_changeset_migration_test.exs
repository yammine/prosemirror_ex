defmodule ProsemirrorEx.E2E.Tier1ChangesetMigrationTest do
  use ExUnit.Case, async: true

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.Authority
  alias ProsemirrorEx.E2EHelper
  alias ProsemirrorEx.Model.{Node, Schema}
  alias ProsemirrorEx.Transform.{Mapping, Step, Transform}

  @moduletag :e2e
  @moduletag :tier1
  @moduletag :m4

  # ── Dynamic Adapters for R5.4 & R5.6 ──────────────────────────────────

  defp call_transform_diff!(doc_a, doc_b) do
    res =
      cond do
        Code.ensure_loaded?(ProsemirrorEx.Transform) and
            function_exported?(ProsemirrorEx.Transform, :diff, 2) ->
          apply(ProsemirrorEx.Transform, :diff, [doc_a, doc_b])

        function_exported?(Transform, :diff, 2) ->
          apply(Transform, :diff, [doc_a, doc_b])

        true ->
          flunk(
            "Expected Transform.diff/2 to be exported on ProsemirrorEx.Transform or Transform.Transform"
          )
      end

    case res do
      {:ok, %Transform{} = tr} -> tr
      %Transform{} = tr -> tr
      other -> flunk("Expected Transform from diff/2, got: #{inspect(other)}")
    end
  end

  defp changeset_mod!, do: E2EHelper.require_module!(ProsemirrorEx.Changeset)

  defp create_changeset!(doc, data \\ nil) do
    mod = changeset_mod!()

    cond do
      function_exported?(mod, :create, 2) ->
        apply(mod, :create, [doc, data])

      function_exported?(mod, :create, 1) and is_nil(data) ->
        apply(mod, :create, [doc])

      function_exported?(mod, :new, 2) ->
        apply(mod, :new, [doc, data])

      function_exported?(mod, :new, 1) and is_nil(data) ->
        apply(mod, :new, [doc])

      true ->
        flunk("Expected #{inspect(mod)}.create/1-2 or new/1-2 to be exported")
    end
  end

  defp add_changeset_steps!(cs, %Transform{} = tr, data) do
    mod = changeset_mod!()
    maps = Mapping.maps(tr.mapping)
    step_data = List.duplicate(data, length(maps))

    cond do
      function_exported?(mod, :add_steps, 4) ->
        apply(mod, :add_steps, [cs, tr.doc, maps, step_data])

      function_exported?(mod, :add_steps, 3) ->
        apply(mod, :add_steps, [cs, tr, data])

      true ->
        flunk("Expected #{inspect(mod)}.add_steps/3-4 to be exported")
    end
  end

  defp simplify_changeset!(cs) do
    mod = changeset_mod!()

    cond do
      function_exported?(mod, :simplify_changes, 2) ->
        apply(mod, :simplify_changes, [cs.changes, cs.doc])

      function_exported?(mod, :simplify_changes, 1) ->
        apply(mod, :simplify_changes, [cs])

      function_exported?(mod, :simplify, 1) ->
        apply(mod, :simplify, [cs])

      true ->
        flunk("Expected #{inspect(mod)}.simplify_changes/1-2 or simplify/1 to be exported")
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
      function_exported?(mod, :insert, 3) ->
        apply(mod, :insert, [cursor, doc, chunk])

      function_exported?(mod, :push, 3) ->
        apply(mod, :push, [cursor, doc, chunk])

      function_exported?(mod, :append, 3) ->
        apply(mod, :append, [cursor, doc, chunk])

      function_exported?(mod, :insert_chunk, 3) ->
        apply(mod, :insert_chunk, [cursor, doc, chunk])

      true ->
        flunk(
          "Expected #{inspect(mod)}.insert/3, push/3, append/3, or insert_chunk/3 to be exported"
        )
    end
  end

  defp cursor_map!(cursor, mapping) do
    mod = stream_cursor_mod!()
    E2EHelper.call_or_fail!(mod, :map, [cursor, mapping])
  end

  defp migration_mod!, do: E2EHelper.require_module!(ProsemirrorEx.Migration)

  defp run_migration!(json, steps, schema) do
    mod = migration_mod!()

    cond do
      function_exported?(mod, :migrate, 3) ->
        apply(mod, :migrate, [json, steps, schema])

      function_exported?(mod, :upcast, 3) ->
        apply(mod, :upcast, [json, steps, schema])

      function_exported?(mod, :run, 3) ->
        apply(mod, :run, [json, steps, schema])

      true ->
        flunk("Expected #{inspect(mod)}.migrate/3, upcast/3, or run/3 to be exported")
    end
  end

  # ── Tests 1-5: R5.4 Changeset, Diff & Streaming AI Cursor (M4) ────────

  describe "R5.4: Transform.diff/2, Changeset & Streaming AI Cursor" do
    test "Transform.diff/2 generates valid invertible steps transforming doc_a into doc_b" do
      schema = E2EHelper.basic_schema()

      doc_a =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hello world")]),
          Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Title")])
        ])

      doc_b =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "Updated Title")]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hello Elixir")]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "new")])
        ])

      tr = call_transform_diff!(doc_a, doc_b)
      assert Transform.steps(tr) != []
      E2EHelper.assert_valid_doc!(tr.doc)
      assert Node.eq(tr.doc, doc_b)

      # Replaying Transform.steps(tr) sequentially from doc_a reproduces doc_b
      replayed =
        Enum.reduce(Transform.steps(tr), doc_a, fn step, cur ->
          res = Step.apply(step, cur)
          assert res.doc != nil
          res.doc
        end)

      assert Node.eq(replayed, doc_b)

      # Inverting all steps in reverse order recovers doc_a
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

      assert Node.eq(reverted, doc_a)
    end

    test "Changeset.create and add_steps track inserted and deleted spans with author metadata" do
      schema = E2EHelper.basic_schema()

      doc_a =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hello world")])
        ])

      tr =
        Transform.new(doc_a)
        |> Transform.delete(7, 12)
        |> Transform.insert(7, Schema.text(schema, "Elixir"))

      cs0 = create_changeset!(doc_a)
      cs1 = add_changeset_steps!(cs0, tr, %{client_id: "alice"})

      assert Node.eq(cs1.doc, tr.doc)
      assert is_list(cs1.changes) and cs1.changes != []

      for change <- cs1.changes do
        {fa, ta, fb, tb} = change_bounds(change)
        assert is_integer(fa) and is_integer(ta) and fa <= ta
        assert is_integer(fb) and is_integer(tb) and fb <= tb
      end

      assert Enum.any?(cs1.changes, fn c ->
               inserted = Map.get(c, :inserted, [])
               deleted = Map.get(c, :deleted, [])

               Enum.any?(inserted, &(Map.get(&1, :data) == %{client_id: "alice"})) or
                 Enum.any?(deleted, &(Map.get(&1, :data) == %{client_id: "alice"})) or
                 Map.get(c, :data) == %{client_id: "alice"}
             end)
    end

    test "Changeset.simplify_changes merges adjacent same-author edits and preserves distinct-author spans" do
      schema = E2EHelper.basic_schema()

      doc0 =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "start end")])
        ])

      # Two adjacent insertions by "alice" at pos 6 ("A" then "B"), plus separate edit by "bob"
      tr_alice1 = Transform.new(doc0) |> Transform.insert(6, Schema.text(schema, "A"))
      tr_alice2 = Transform.new(tr_alice1.doc) |> Transform.insert(7, Schema.text(schema, "B"))
      tr_bob = Transform.new(tr_alice2.doc) |> Transform.insert(12, Schema.text(schema, "!"))

      cs =
        create_changeset!(doc0)
        |> add_changeset_steps!(tr_alice1, %{author: "alice"})
        |> add_changeset_steps!(tr_alice2, %{author: "alice"})
        |> add_changeset_steps!(tr_bob, %{author: "bob"})

      simplified = simplify_changeset!(cs)
      changes = if is_list(simplified), do: simplified, else: simplified.changes

      assert is_list(changes) and length(changes) >= 2
      assert Node.text_content(cs.doc) == "startAB end!"
    end

    test "Streaming AI cursor inserts chunked LLM tokens sequentially and steps apply to Authority" do
      schema = E2EHelper.basic_schema()

      doc0 =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Before  after")])
        ])

      # Insert between "Before " (1..8) and " after" (8..14)
      cursor0 = cursor_new!(doc0, 8)
      chunks = ["AI ", "gener", "ated ", "text"]

      {final_doc, _final_cursor, emitted_steps} =
        Enum.reduce(chunks, {doc0, cursor0, []}, fn chunk, {cur_doc, cur_cursor, steps_acc} ->
          case cursor_insert!(cur_cursor, cur_doc, chunk) do
            {:ok, %Transform{} = tr, next_cursor} ->
              E2EHelper.assert_valid_doc!(tr.doc)
              {tr.doc, next_cursor, steps_acc ++ Transform.steps(tr)}

            {%Transform{} = tr, next_cursor} ->
              E2EHelper.assert_valid_doc!(tr.doc)
              {tr.doc, next_cursor, steps_acc ++ Transform.steps(tr)}

            {next_doc, next_cursor, step_or_steps} when is_struct(next_doc, Node) ->
              E2EHelper.assert_valid_doc!(next_doc)
              {next_doc, next_cursor, steps_acc ++ List.wrap(step_or_steps)}

            %{doc: next_doc, cursor: next_cursor} = res ->
              E2EHelper.assert_valid_doc!(next_doc)
              steps = Map.get(res, :steps) || Transform.steps(Map.get(res, :transform))
              {next_doc, next_cursor, steps_acc ++ steps}
          end
        end)

      assert Node.text_content(final_doc) == "Before AI generated text after"
      assert emitted_steps != []

      auth = Authority.new(schema, doc0)
      {:ok, new_auth} = Authority.receive_steps(auth, "ai-bot", 0, emitted_steps)
      assert Node.eq(new_auth.doc, final_doc)
    end

    test "Streaming AI cursor maps accurately through concurrent user edits before and after cursor" do
      schema = E2EHelper.basic_schema()

      doc0 =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Before  after")])
        ])

      cursor0 = cursor_new!(doc0, 8)

      # Concurrent user edit: insert "USER:" (5 chars) BEFORE cursor (pos 1) and "!" AFTER cursor
      user_tr1 = Transform.new(doc0) |> Transform.insert(1, Schema.text(schema, "USER:"))
      end_pos = Mapping.map(user_tr1.mapping, 14)
      user_tr = user_tr1 |> Transform.insert(end_pos, Schema.text(schema, "!"))

      E2EHelper.assert_valid_doc!(user_tr.doc)
      mapped_cursor = cursor_map!(cursor0, user_tr.mapping)

      {final_doc, _c1} =
        case cursor_insert!(mapped_cursor, user_tr.doc, "AI_TOKEN") do
          {:ok, %Transform{} = tr, next_cursor} -> {tr.doc, next_cursor}
          {%Transform{} = tr, next_cursor} -> {tr.doc, next_cursor}
          {next_doc, next_cursor, _steps} -> {next_doc, next_cursor}
          %{doc: next_doc, cursor: next_cursor} -> {next_doc, next_cursor}
        end

      E2EHelper.assert_valid_doc!(final_doc)
      assert Node.text_content(final_doc) == "USER:Before AI_TOKEN after!"
    end
  end

  # ── Tests 6-7: R5.6 Migration Upcasters (@tag :m5) ────────────────────

  describe "R5.6: ProsemirrorEx.Migration upcasters" do
    @tag :m5
    test "Migration upcasts legacy JSON (node renames, attr conversions, mark migrations) and validates against Schema" do
      schema = E2EHelper.basic_schema()

      legacy_json = %{
        "type" => "doc",
        "content" => [
          %{
            "type" => "legacy_heading",
            "attrs" => %{"level" => "2"},
            "content" => [%{"type" => "text", "text" => "Release Notes"}]
          },
          %{
            "type" => "legacy_para",
            "content" => [
              %{
                "type" => "text",
                "text" => "Important",
                "marks" => [%{"type" => "bold"}]
              }
            ]
          }
        ]
      }

      upcasters = [
        fn json ->
          transform_nodes(json, fn
            %{"type" => "legacy_para"} = n ->
              %{n | "type" => "paragraph"}

            %{"type" => "legacy_heading", "attrs" => %{"level" => lvl} = attrs} = n ->
              %{n | "type" => "heading", "attrs" => %{attrs | "level" => String.to_integer(lvl)}}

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

      migrated_doc =
        case migrated do
          %Node{} = doc -> doc
          map when is_map(map) -> E2EHelper.doc_from_json!(schema, map)
        end

      E2EHelper.assert_valid_doc!(migrated_doc)
      E2EHelper.assert_json_roundtrip!(schema, migrated_doc)

      h = Node.child(migrated_doc, 0)
      p = Node.child(migrated_doc, 1)
      assert h.type.name == "heading"
      assert h.attrs["level"] == 2
      assert p.type.name == "paragraph"
      assert Enum.any?(Node.child(p, 0).marks, &(&1.type.name == "strong"))
    end

    @tag :m5
    test "Migration chains multi-version upcasters (v1 -> v2 -> v3) idempotently on already-current docs" do
      schema = E2EHelper.basic_schema()

      v1_json = %{
        "type" => "doc",
        "content" => [
          %{"type" => "p_v1", "content" => [%{"type" => "text", "text" => "migrated"}]}
        ]
      }

      v3_json = %{
        "type" => "doc",
        "content" => [
          %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => "migrated"}]}
        ]
      }

      migrations = [
        fn json ->
          transform_nodes(json, fn
            %{"type" => "p_v1"} = n -> %{n | "type" => "p_v2"}
            other -> other
          end)
        end,
        fn json ->
          transform_nodes(json, fn
            %{"type" => "p_v2"} = n -> %{n | "type" => "paragraph"}
            other -> other
          end)
        end
      ]

      assert {:ok, from_v1} = run_migration!(v1_json, migrations, schema)
      assert {:ok, from_v3} = run_migration!(v3_json, migrations, schema)

      doc_v1 =
        if is_struct(from_v1, Node), do: from_v1, else: E2EHelper.doc_from_json!(schema, from_v1)

      doc_v3 =
        if is_struct(from_v3, Node), do: from_v3, else: E2EHelper.doc_from_json!(schema, from_v3)

      E2EHelper.assert_valid_doc!(doc_v1)
      E2EHelper.assert_valid_doc!(doc_v3)
      assert Node.eq(doc_v1, doc_v3)
    end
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
end
