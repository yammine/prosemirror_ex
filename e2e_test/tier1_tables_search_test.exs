defmodule ProsemirrorEx.E2E.Tier1TablesSearchTest do
  use ExUnit.Case, async: true

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.E2EHelper
  alias ProsemirrorEx.Model.{Node, Schema}
  alias ProsemirrorEx.Schema.Basic
  alias ProsemirrorEx.Transform.{Mapping, Transform}

  @moduletag :e2e
  @moduletag :tier1
  @moduletag :m4

  # ── Dynamic Tables Adapters ───────────────────────────────────────────

  defp tables_mod!, do: E2EHelper.require_module!(ProsemirrorEx.Tables)
  defp table_map_mod!, do: E2EHelper.require_module!(ProsemirrorEx.Tables.TableMap)
  defp search_mod!, do: E2EHelper.require_module!(ProsemirrorEx.Search)

  defp table_schema(opts \\ %{table_group: "block", cell_content: "block+"}) do
    mod = tables_mod!()

    raw_nodes =
      cond do
        function_exported?(mod, :table_nodes, 1) ->
          apply(mod, :table_nodes, [opts])

        function_exported?(mod, :table_nodes, 0) ->
          apply(mod, :table_nodes, [])

        true ->
          flunk("Expected #{inspect(mod)}.table_nodes/0-1 to be exported")
      end

    table_entries =
      cond do
        is_list(raw_nodes) ->
          raw_nodes

        is_map(raw_nodes) ->
          Map.to_list(raw_nodes)

        true ->
          flunk("Expected table_nodes to return list or map, got: #{inspect(raw_nodes)}")
      end

    Schema.new(%{
      "nodes" => Basic.nodes() ++ table_entries,
      "marks" => Basic.marks()
    })
  end

  defp get_table_map!(table_node) do
    mod = table_map_mod!()

    cond do
      function_exported?(mod, :get, 1) ->
        apply(mod, :get, [table_node])

      function_exported?(mod, :compute, 1) ->
        apply(mod, :compute, [table_node])

      true ->
        flunk("Expected #{inspect(mod)}.get/1 or compute/1 to be exported")
    end
  end

  defp normalize_tr!({:ok, %Transform{} = tr}), do: tr
  defp normalize_tr!(%Transform{} = tr), do: tr
  defp normalize_tr!(other), do: flunk("Expected Transform result, got: #{inspect(other)}")

  defp call_table_op!(fun, args) do
    mod = tables_mod!()
    arity = length(args)

    unless function_exported?(mod, fun, arity) do
      flunk("Expected #{inspect(mod)}.#{fun}/#{arity} to be exported")
    end

    apply(mod, fun, args) |> normalize_tr!()
  end

  defp build_table_doc(schema, rows_spec) do
    rows =
      Enum.map(rows_spec, fn cells ->
        cell_nodes =
          Enum.map(cells, fn
            {type_name, attrs, text} ->
              Schema.node(schema, type_name, attrs, [
                Schema.node(schema, "paragraph", nil, [Schema.text(schema, text)])
              ])

            {type_name, text} ->
              Schema.node(schema, type_name, nil, [
                Schema.node(schema, "paragraph", nil, [Schema.text(schema, text)])
              ])
          end)

        Schema.node(schema, "table_row", nil, cell_nodes)
      end)

    Schema.node(schema, "doc", nil, [
      Schema.node(schema, "table", nil, rows)
    ])
  end

  defp cell_positions_in_table(table_node) do
    # Positions relative to table_node.content (for TableMap APIs)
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

  defp run_replace_next!(tr, query, replacement, opts \\ []) do
    mod = search_mod!()

    cond do
      function_exported?(mod, :replace_next, 4) ->
        apply(mod, :replace_next, [tr, query, replacement, opts]) |> normalize_tr!()

      function_exported?(mod, :replace_next, 3) and opts == [] ->
        apply(mod, :replace_next, [tr, query, replacement]) |> normalize_tr!()

      true ->
        flunk("Expected #{inspect(mod)}.replace_next/3-4 to be exported")
    end
  end

  defp run_replace_all!(tr, query, replacement, opts \\ []) do
    mod = search_mod!()

    cond do
      function_exported?(mod, :replace_all, 4) ->
        apply(mod, :replace_all, [tr, query, replacement, opts]) |> normalize_tr!()

      function_exported?(mod, :replace_all, 3) and opts == [] ->
        apply(mod, :replace_all, [tr, query, replacement]) |> normalize_tr!()

      true ->
        flunk("Expected #{inspect(mod)}.replace_all/3-4 to be exported")
    end
  end

  # ── Tests 1-4: R5.2 ProsemirrorEx.Tables ──────────────────────────────

  describe "R5.2: ProsemirrorEx.Tables" do
    test "table_nodes/1 builds a valid table schema and round-trips table documents through JSON" do
      schema = table_schema()

      for name <- ["table", "table_row", "table_cell", "table_header"] do
        assert Map.has_key?(schema.nodes, name), "Missing table node #{name} in schema"
      end

      doc =
        build_table_doc(schema, [
          [{"table_header", "Col A"}, {"table_header", "Col B"}],
          [{"table_cell", "Val 1"}, {"table_cell", "Val 2"}]
        ])

      E2EHelper.assert_valid_doc!(doc)
      E2EHelper.assert_json_roundtrip!(schema, doc)
    end

    test "TableMap computes grid dimensions, cell positions, find_cell, rect_between, and cells_in_rect" do
      schema = table_schema()

      doc =
        build_table_doc(schema, [
          [{"table_header", "H1"}, {"table_header", "H2"}, {"table_header", "H3"}],
          [{"table_cell", "C1"}, {"table_cell", "C2"}, {"table_cell", "C3"}]
        ])

      E2EHelper.assert_valid_doc!(doc)
      table_node = Node.child(doc, 0)
      map = get_table_map!(table_node)

      assert map.width == 3
      assert map.height == 2
      assert length(map.map) == 6

      rel_cells = cell_positions_in_table(table_node)
      assert length(rel_cells) == 6
      [h1, _h2, _h3, _c1, c2, _c3] = rel_cells

      tm_mod = table_map_mod!()
      rect_h1 = E2EHelper.call_or_fail!(tm_mod, :find_cell, [map, h1])
      assert rect_h1.left == 0 and rect_h1.top == 0
      assert rect_h1.right == 1 and rect_h1.bottom == 1

      rect_c2 = E2EHelper.call_or_fail!(tm_mod, :find_cell, [map, c2])
      assert rect_c2.left == 1 and rect_c2.top == 1
      assert rect_c2.right == 2 and rect_c2.bottom == 2

      between = E2EHelper.call_or_fail!(tm_mod, :rect_between, [map, h1, c2])
      assert between.left == 0 and between.top == 0
      assert between.right == 2 and between.bottom == 2

      in_rect = E2EHelper.call_or_fail!(tm_mod, :cells_in_rect, [map, between])
      assert length(in_rect) == 4
      assert h1 in in_rect
      assert c2 in in_rect
    end

    test "row and column transforms (add_row_before/after, delete_row, add_column_before/after, delete_column)" do
      schema = table_schema()

      doc =
        build_table_doc(schema, [
          [{"table_cell", "A1"}, {"table_cell", "B1"}],
          [{"table_cell", "A2"}, {"table_cell", "B2"}]
        ])

      [cell0 | _] = doc_cell_positions(doc)

      tr1 = Transform.new(doc) |> then(&call_table_op!(:add_row_after, [&1, cell0]))
      E2EHelper.assert_valid_doc!(tr1.doc)
      m1 = get_table_map!(Node.child(tr1.doc, 0))
      assert {m1.width, m1.height} == {2, 3}

      [c1 | _] = doc_cell_positions(tr1.doc)
      tr2 = call_table_op!(:add_column_after, [tr1, c1])
      E2EHelper.assert_valid_doc!(tr2.doc)
      m2 = get_table_map!(Node.child(tr2.doc, 0))
      assert {m2.width, m2.height} == {3, 3}

      [c2 | _] = doc_cell_positions(tr2.doc)
      tr3 = call_table_op!(:add_row_before, [tr2, c2])
      E2EHelper.assert_valid_doc!(tr3.doc)
      m3 = get_table_map!(Node.child(tr3.doc, 0))
      assert {m3.width, m3.height} == {3, 4}

      [c3 | _] = doc_cell_positions(tr3.doc)
      tr4 = call_table_op!(:add_column_before, [tr3, c3])
      E2EHelper.assert_valid_doc!(tr4.doc)
      m4 = get_table_map!(Node.child(tr4.doc, 0))
      assert {m4.width, m4.height} == {4, 4}

      [c4 | _] = doc_cell_positions(tr4.doc)
      tr5 = call_table_op!(:delete_row, [tr4, c4])
      E2EHelper.assert_valid_doc!(tr5.doc)
      m5 = get_table_map!(Node.child(tr5.doc, 0))
      assert {m5.width, m5.height} == {4, 3}

      [c5 | _] = doc_cell_positions(tr5.doc)
      tr6 = call_table_op!(:delete_column, [tr5, c5])
      E2EHelper.assert_valid_doc!(tr6.doc)
      m6 = get_table_map!(Node.child(tr6.doc, 0))
      assert {m6.width, m6.height} == {3, 3}

      E2EHelper.assert_json_roundtrip!(schema, tr6.doc)
    end

    test "merge_cells, split_cell, set_cell_attr, and toggle_header_* produce valid tables" do
      schema =
        table_schema(%{
          table_group: "block",
          cell_content: "block+",
          cell_attributes: %{
            "background" => %{"default" => nil}
          }
        })

      doc =
        build_table_doc(schema, [
          [{"table_cell", "A1"}, {"table_cell", "B1"}],
          [{"table_cell", "A2"}, {"table_cell", "B2"}]
        ])

      [cell_a1, cell_b1, _a2, _b2] = doc_cell_positions(doc)

      # Merge A1 and B1 horizontally -> colspan == 2
      tr_merged = call_table_op!(:merge_cells, [Transform.new(doc), cell_a1, cell_b1])
      E2EHelper.assert_valid_doc!(tr_merged.doc)

      merged_table = Node.child(tr_merged.doc, 0)
      merged_map = get_table_map!(merged_table)
      assert {merged_map.width, merged_map.height} == {2, 2}

      merged_first_cell = Node.child(Node.child(merged_table, 0), 0)
      assert merged_first_cell.attrs["colspan"] == 2

      # Split cell back into two 1x1 cells
      [merged_pos | _] = doc_cell_positions(tr_merged.doc)
      tr_split = call_table_op!(:split_cell, [tr_merged, merged_pos])
      E2EHelper.assert_valid_doc!(tr_split.doc)
      split_row0 = Node.child(Node.child(tr_split.doc, 0), 0)
      assert Node.child_count(split_row0) == 2
      assert Node.child(split_row0, 0).attrs["colspan"] == 1

      # set_cell_attr on first cell
      [first_pos | _] = doc_cell_positions(tr_split.doc)

      tr_attr =
        call_table_op!(:set_cell_attr, [tr_split, first_pos, "background", "#eef"])

      E2EHelper.assert_valid_doc!(tr_attr.doc)
      updated_cell = Node.node_at(tr_attr.doc, first_pos)
      assert updated_cell.attrs["background"] == "#eef"

      # toggle_header_row / toggle_header_column / toggle_header_cell
      [p_hdr | _] = doc_cell_positions(tr_attr.doc)
      tr_hrow = call_table_op!(:toggle_header_row, [tr_attr, p_hdr])
      E2EHelper.assert_valid_doc!(tr_hrow.doc)
      row0_after = Node.child(Node.child(tr_hrow.doc, 0), 0)
      assert Node.child(row0_after, 0).type.name == "table_header"
      assert Node.child(row0_after, 1).type.name == "table_header"

      [p_col | _] = doc_cell_positions(tr_hrow.doc)
      tr_hcol = call_table_op!(:toggle_header_column, [tr_hrow, p_col])
      E2EHelper.assert_valid_doc!(tr_hcol.doc)

      [p_cell | _] = doc_cell_positions(tr_hcol.doc)
      tr_hcell = call_table_op!(:toggle_header_cell, [tr_hcol, p_cell])
      E2EHelper.assert_valid_doc!(tr_hcell.doc)
      E2EHelper.assert_json_roundtrip!(schema, tr_hcell.doc)
    end
  end

  # ── Tests 5-7: R5.3 ProsemirrorEx.Search ──────────────────────────────

  describe "R5.3: ProsemirrorEx.Search" do
    test "literal case-insensitive and case-sensitive queries return exact ProseMirror positions" do
      schema = E2EHelper.basic_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Hello world")]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hello Elixir")])
        ])

      insensitive = run_search!(doc, "hello", case_sensitive: false)
      assert length(insensitive) == 2

      [m1, m2] = insensitive
      assert Node.text_between(doc, m1.from, m1.to) == "Hello"
      assert Node.text_between(doc, m2.from, m2.to) == "hello"
      assert {m1.from, m1.to} == {1, 6}
      assert {m2.from, m2.to} == {14, 19}

      sensitive = run_search!(doc, "hello", case_sensitive: true)
      assert length(sensitive) == 1
      [only] = sensitive
      assert {only.from, only.to} == {14, 19}
      assert Node.text_between(doc, only.from, only.to) == "hello"
    end

    test "regex and whole-word queries match across inline mark boundaries" do
      schema = E2EHelper.basic_schema()
      em = Schema.mark(schema, "em")

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "foo "),
            Schema.text(schema, "bar", [em]),
            Schema.text(schema, " bazfoobar")
          ])
        ])

      regex_matches = run_search!(doc, ~r/foo\s+bar/, regexp: true)
      assert length(regex_matches) == 1
      [rm] = regex_matches
      assert {rm.from, rm.to} == {1, 8}
      assert Node.text_between(doc, rm.from, rm.to) == "foo bar"

      whole_word_bar = run_search!(doc, "bar", whole_word: true, case_sensitive: true)
      assert length(whole_word_bar) == 1
      [wm] = whole_word_bar
      assert {wm.from, wm.to} == {5, 8}
      assert Node.text_between(doc, wm.from, wm.to) == "bar"

      whole_word_foo = run_search!(doc, "foo", whole_word: true, case_sensitive: true)
      assert length(whole_word_foo) == 1
      [wf] = whole_word_foo
      assert {wf.from, wf.to} == {1, 4}
    end

    test "replace_next, replace_all, and Mapping tracking across concurrent transforms" do
      schema = E2EHelper.basic_schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "cat and cat and cat")])
        ])

      # replace_next replaces only the first occurrence
      tr_next = Transform.new(doc) |> run_replace_next!("cat", "dog")
      E2EHelper.assert_valid_doc!(tr_next.doc)
      assert Node.text_content(tr_next.doc) == "dog and cat and cat"

      # replace_all replaces all remaining occurrences
      tr_all = tr_next |> run_replace_all!("cat", "fox")
      E2EHelper.assert_valid_doc!(tr_all.doc)
      assert Node.text_content(tr_all.doc) == "dog and fox and fox"

      # Search match ranges map accurately through concurrent earlier insertions
      matches = run_search!(doc, "cat")
      last_match = List.last(matches)
      assert Node.text_between(doc, last_match.from, last_match.to) == "cat"

      concurrent_tr = Transform.new(doc) |> Transform.insert(1, Schema.text(schema, "PREFIX "))
      mapped_from = Mapping.map(concurrent_tr.mapping, last_match.from)
      mapped_to = Mapping.map(concurrent_tr.mapping, last_match.to)
      assert Node.text_between(concurrent_tr.doc, mapped_from, mapped_to) == "cat"
    end
  end
end
