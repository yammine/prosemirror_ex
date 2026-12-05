defmodule ProsemirrorEx.E2E.Tier2TablesSearchTest do
  use ExUnit.Case, async: true

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.E2EHelper
  alias ProsemirrorEx.Model.{Node, Schema, Utf16}
  alias ProsemirrorEx.Schema.Basic
  alias ProsemirrorEx.Transform.Transform

  @moduletag :e2e
  @moduletag :tier2
  @moduletag :m4

  defp tables_mod!, do: E2EHelper.require_module!(ProsemirrorEx.Tables)
  defp table_map_mod!, do: E2EHelper.require_module!(ProsemirrorEx.Tables.TableMap)
  defp search_mod!, do: E2EHelper.require_module!(ProsemirrorEx.Search)

  defp table_schema(opts \\ %{table_group: "block", cell_content: "block+"}) do
    mod = tables_mod!()

    raw_nodes =
      if function_exported?(mod, :table_nodes, 1) do
        apply(mod, :table_nodes, [opts])
      else
        E2EHelper.call_or_fail!(mod, :table_nodes, [])
      end

    entries = if is_list(raw_nodes), do: raw_nodes, else: Map.to_list(raw_nodes)

    Schema.new(%{
      "nodes" => Basic.nodes() ++ entries,
      "marks" => Basic.marks()
    })
  end

  defp get_table_map!(table_node) do
    mod = table_map_mod!()

    if function_exported?(mod, :get, 1) do
      apply(mod, :get, [table_node])
    else
      E2EHelper.call_or_fail!(mod, :compute, [table_node])
    end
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

  defp cell_positions_in_table(table_node) do
    Node.nodes_between(table_node, 0, table_node.content.size, fn node, pos, _p, _i ->
      if node.type.name in ["table_cell", "table_header"] do
        send(self(), {:cell_rel_pos, pos})
        false
      else
        true
      end
    end)

    drain_messages(:cell_rel_pos)
  end

  defp drain_messages(tag) do
    receive do
      {^tag, val} -> [val | drain_messages(tag)]
    after
      0 -> []
    end
  end

  defp run_search!(doc, query, opts \\ []) do
    mod = search_mod!()

    cond do
      function_exported?(mod, :find, 3) ->
        apply(mod, :find, [doc, query, opts])

      function_exported?(mod, :search, 3) ->
        apply(mod, :search, [doc, query, opts])

      function_exported?(mod, :find, 2) and opts == [] ->
        apply(mod, :find, [doc, query])

      function_exported?(mod, :search, 2) and opts == [] ->
        apply(mod, :search, [doc, query])

      true ->
        flunk("Expected #{inspect(mod)}.find/2-3 or search/2-3 to be exported")
    end
  end

  defp run_replace_all!(tr, query, replacement, opts \\ []) do
    mod = search_mod!()

    res =
      cond do
        function_exported?(mod, :replace_all, 4) ->
          apply(mod, :replace_all, [tr, query, replacement, opts])

        function_exported?(mod, :replace_all, 3) and opts == [] ->
          apply(mod, :replace_all, [tr, query, replacement])

        true ->
          flunk("Expected #{inspect(mod)}.replace_all/3-4 to be exported")
      end

    case res do
      {:ok, %Transform{} = out} -> out
      %Transform{} = out -> out
      other -> flunk("Expected Transform from replace_all, got: #{inspect(other)}")
    end
  end

  defp assert_table_op_rejected!(fun, args, orig_doc) do
    mod = tables_mod!()
    arity = length(args)

    unless function_exported?(mod, fun, arity) do
      flunk("Expected #{inspect(mod)}.#{fun}/#{arity} to be exported")
    end

    case apply(mod, fun, args) do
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
        flunk("Expected clean rejection/no-op from #{fun}, got: #{inspect(other)}")
    end
  end

  defp call_fix_tables!(doc) do
    mod = tables_mod!()

    cond do
      function_exported?(mod, :fix_tables, 1) ->
        case apply(mod, :fix_tables, [doc]) do
          %Transform{} = tr -> tr.doc
          {:ok, %Transform{} = tr} -> tr.doc
          %Node{} = fixed_doc -> fixed_doc
          {:ok, %Node{} = fixed_doc} -> fixed_doc
          nil -> doc
        end

      function_exported?(mod, :fix_tables, 2) ->
        case apply(mod, :fix_tables, [Transform.new(doc), doc]) do
          %Transform{} = tr -> tr.doc
          {:ok, %Transform{} = tr} -> tr.doc
          nil -> doc
        end

      true ->
        flunk("Expected #{inspect(mod)}.fix_tables/1-2 to be exported")
    end
  end

  defp cell(schema, text, attrs \\ nil) do
    Schema.node(schema, "table_cell", attrs, [
      Schema.node(schema, "paragraph", nil, [Schema.text(schema, text)])
    ])
  end

  defp header(schema, text, attrs) do
    Schema.node(schema, "table_header", attrs, [
      Schema.node(schema, "paragraph", nil, [Schema.text(schema, text)])
    ])
  end

  # ── Tests 1-3: R5.2 Tables Boundaries & Negatives ─────────────────────

  describe "R5.2: Tables boundaries & negative cases" do
    test "TableMap handles colspan > 1 and rowspan > 1 multi-span grids without double-counting" do
      schema = table_schema()

      # 3x3 table with top-left 2x2 spanned cell + 5 remaining 1x1 cells
      table_node =
        Schema.node(schema, "table", nil, [
          Schema.node(schema, "table_row", nil, [
            cell(schema, "Big 2x2", %{"colspan" => 2, "rowspan" => 2}),
            cell(schema, "R1C3")
          ]),
          Schema.node(schema, "table_row", nil, [
            cell(schema, "R2C3")
          ]),
          Schema.node(schema, "table_row", nil, [
            cell(schema, "R3C1"),
            cell(schema, "R3C2"),
            cell(schema, "R3C3")
          ])
        ])

      doc = Schema.node(schema, "doc", nil, [table_node])
      E2EHelper.assert_valid_doc!(doc)

      map = get_table_map!(table_node)
      assert map.width == 3
      assert map.height == 3
      assert length(map.map) == 9
      assert Map.get(map, :problems, []) in [nil, []]

      [big_pos | _] = cell_positions_in_table(table_node)
      # Spanned cell occupies slots (0,0), (1,0), (0,1), (1,1) -> indices 0, 1, 3, 4
      assert Enum.at(map.map, 0) == big_pos
      assert Enum.at(map.map, 1) == big_pos
      assert Enum.at(map.map, 3) == big_pos
      assert Enum.at(map.map, 4) == big_pos

      tm_mod = table_map_mod!()
      rect = E2EHelper.call_or_fail!(tm_mod, :find_cell, [map, big_pos])
      assert {rect.left, rect.top, rect.right, rect.bottom} == {0, 0, 2, 2}

      unique_cells =
        E2EHelper.call_or_fail!(tm_mod, :cells_in_rect, [
          map,
          %{left: 0, top: 0, right: 3, bottom: 3}
        ])

      assert length(unique_cells) == 6
      assert length(Enum.uniq(unique_cells)) == 6
    end

    test "fix_tables repairs ragged rows and excessive rowspan into a clean rectangular grid" do
      schema = table_schema()

      # Row 1 has 3 cells, Row 2 has only 1 cell, and a rowspan=5 extends past bottom row
      ragged_table =
        Schema.node(schema, "table", nil, [
          Schema.node(schema, "table_row", nil, [
            cell(schema, "R1C1", %{"rowspan" => 5}),
            cell(schema, "R1C2"),
            cell(schema, "R1C3")
          ]),
          Schema.node(schema, "table_row", nil, [
            cell(schema, "R2C2")
          ])
        ])

      ragged_doc = Schema.node(schema, "doc", nil, [ragged_table])
      E2EHelper.assert_valid_doc!(ragged_doc)

      broken_map = get_table_map!(ragged_table)
      assert is_list(broken_map.problems) and broken_map.problems != []

      fixed_doc = call_fix_tables!(ragged_doc)
      E2EHelper.assert_valid_doc!(fixed_doc)

      fixed_table = Node.child(fixed_doc, 0)
      fixed_map = get_table_map!(fixed_table)
      assert fixed_map.width == 3
      assert fixed_map.height == 2
      assert Map.get(fixed_map, :problems, []) in [nil, []]
      E2EHelper.assert_json_roundtrip!(schema, fixed_doc)
    end

    test "invalid merge_cells, split_cell, last-row delete, and out-of-bounds positions fail cleanly" do
      schema = table_schema()

      # 1x1 single-cell table
      tiny_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "table", nil, [
            Schema.node(schema, "table_row", nil, [
              cell(schema, "only")
            ])
          ])
        ])

      [only_cell_pos] = doc_cell_positions(tiny_doc)

      # Merging single cell with itself -> no-op / rejection
      assert_table_op_rejected!(
        :merge_cells,
        [Transform.new(tiny_doc), only_cell_pos, only_cell_pos],
        tiny_doc
      )

      # Splitting unspanned 1x1 cell -> no-op / rejection
      assert_table_op_rejected!(
        :split_cell,
        [Transform.new(tiny_doc), only_cell_pos],
        tiny_doc
      )

      # Deleting the sole remaining row or column -> no-op / rejection (or preserves valid table)
      assert_table_op_rejected!(
        :delete_row,
        [Transform.new(tiny_doc), only_cell_pos],
        tiny_doc
      )

      assert_table_op_rejected!(
        :delete_column,
        [Transform.new(tiny_doc), only_cell_pos],
        tiny_doc
      )

      # Out-of-bounds / non-table position
      plain_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "not a table")])
        ])

      assert_table_op_rejected!(:add_row_after, [Transform.new(plain_doc), 3], plain_doc)
      assert_table_op_rejected!(:add_column_after, [Transform.new(tiny_doc), 9999], tiny_doc)
    end
  end

  # ── Tests 4-6: R5.3 Search Boundaries ─────────────────────────────────

  describe "R5.3: Search boundaries & UTF-16 safety" do
    test "Search handles empty query, zero-length regex, empty paragraph, and zero-match queries safely" do
      schema = E2EHelper.basic_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "some text")])
        ])

      empty_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [])
        ])

      assert run_search!(doc, "") == []
      assert run_search!(doc, ~r//, regexp: true) == []
      assert run_search!(doc, ~r/a*/, regexp: true) == []
      assert run_search!(empty_doc, "anything") == []
      assert run_search!(doc, "missing_token") == []

      tr = Transform.new(doc) |> run_replace_all!("", "X")
      assert Node.eq(tr.doc, doc)

      tr_missing = Transform.new(doc) |> run_replace_all!("missing_token", "X")
      assert Node.eq(tr_missing.doc, doc)
    end

    test "Search treats regex metacharacters literally when regexp: false and rejects invalid regex patterns cleanly" do
      schema = E2EHelper.basic_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "literal a+b (c). vs aaab x")
          ])
        ])

      matches = run_search!(doc, "a+b (c).", regexp: false)
      assert length(matches) == 1
      [m] = matches
      assert Node.text_between(doc, m.from, m.to) == "a+b (c)."

      # Invalid regex string when regexp: true must fail cleanly (error tuple or ArgumentError/Regex.CompileError), never hang
      mod = search_mod!()

      res =
        try do
          cond do
            function_exported?(mod, :find, 3) ->
              apply(mod, :find, [doc, "[unclosed(", [regexp: true]])

            function_exported?(mod, :search, 3) ->
              apply(mod, :search, [doc, "[unclosed(", [regexp: true]])

            true ->
              flunk("Expected Search.find/3 or Search.search/3")
          end
        rescue
          e in [ArgumentError, Regex.CompileError] -> {:error, Exception.message(e)}
        end

      assert res == [] or match?({:error, _}, res)
    end

    test "Search and replace preserve exact UTF-16 positions around emoji surrogate pairs and CJK text" do
      schema = E2EHelper.basic_schema()
      text = "a😀b hello 👋 世界"

      # UTF-16 positions inside doc(p(text)):
      # p starts at 0, text starts at 1
      # "a" (1) + "😀" (2) + "b " (2) => "hello" starts at 1 + 5 = 6, ends at 11
      assert Utf16.length("a😀b ") == 5

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, text)])
        ])

      [m_hello] = run_search!(doc, "hello")
      assert {m_hello.from, m_hello.to} == {6, 11}
      assert Node.text_between(doc, m_hello.from, m_hello.to) == "hello"

      [m_cjk] = run_search!(doc, "世界")
      assert Node.text_between(doc, m_cjk.from, m_cjk.to) == "世界"

      tr = Transform.new(doc) |> run_replace_all!("👋", "🎉")
      E2EHelper.assert_valid_doc!(tr.doc)
      assert Node.text_content(tr.doc) == "a😀b hello 🎉 世界"
      assert tr.doc.content.size == doc.content.size
    end
  end

  # ── Test 7: Combined R5.2 + R5.3 Boundary ─────────────────────────────

  describe "R5.2 + R5.3: Search & replace inside spanned tables" do
    test "search and replace_all inside tables with colspan > 1 and table_header preserves TableMap integrity" do
      schema = table_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "table", nil, [
            Schema.node(schema, "table_row", nil, [
              header(schema, "TODO Header", %{"colspan" => 2})
            ]),
            Schema.node(schema, "table_row", nil, [
              cell(schema, "TODO Cell 1"),
              cell(schema, "Keep Cell 2")
            ])
          ])
        ])

      E2EHelper.assert_valid_doc!(doc)

      matches = run_search!(doc, "TODO")
      assert length(matches) == 2

      tr = Transform.new(doc) |> run_replace_all!("TODO", "DONE")
      E2EHelper.assert_valid_doc!(tr.doc)
      assert run_search!(tr.doc, "TODO") == []
      assert length(run_search!(tr.doc, "DONE")) == 2

      table_after = Node.child(tr.doc, 0)
      map_after = get_table_map!(table_after)
      assert {map_after.width, map_after.height} == {2, 2}
      assert Node.child(Node.child(table_after, 0), 0).type.name == "table_header"
      assert Node.child(Node.child(table_after, 0), 0).attrs["colspan"] == 2
      E2EHelper.assert_json_roundtrip!(schema, tr.doc)
    end
  end
end
