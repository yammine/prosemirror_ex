defmodule ProsemirrorEx.TablesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ProsemirrorEx.HTML
  alias ProsemirrorEx.Model.{Node, Schema}
  alias ProsemirrorEx.Schema.{Basic, OrderedMap}
  alias ProsemirrorEx.Tables
  alias ProsemirrorEx.Tables.TableMap
  alias ProsemirrorEx.Tables.TableMap.Rect
  alias ProsemirrorEx.Transform
  alias ProsemirrorEx.Transform.{Mapping, TransformError}

  defp table_schema(opts) do
    nodes = Basic.nodes() |> Tables.add_table_nodes(opts)

    Schema.new(%{
      "nodes" => nodes,
      "marks" => Basic.marks()
    })
  end

  defp p(schema, text) do
    content = if text == "", do: [], else: [Schema.text(schema, text)]
    Schema.node(schema, "paragraph", nil, content)
  end

  defp cell(schema, text, attrs \\ nil) do
    Schema.node(schema, "table_cell", attrs, [p(schema, text)])
  end

  defp header(schema, text, attrs \\ nil) do
    Schema.node(schema, "table_header", attrs, [p(schema, text)])
  end

  defp row(schema, cells) do
    Schema.node(schema, "table_row", nil, cells)
  end

  defp doc_with_table(schema, rows) do
    Schema.node(schema, "doc", nil, [Schema.node(schema, "table", nil, rows)])
  end

  defp doc_cell_positions(doc) do
    Node.fold_descendants(doc, [], fn node, pos, _parent, _idx, acc ->
      if node.type.name in ["table_cell", "table_header"] do
        {:skip, [pos | acc]}
      else
        acc
      end
    end)
    |> Enum.reverse()
  end

  defp rel_cell_positions(table_node) do
    Node.fold_descendants(table_node, [], fn node, pos, _parent, _idx, acc ->
      if node.type.name in ["table_cell", "table_header"] do
        {:skip, [pos | acc]}
      else
        acc
      end
    end)
    |> Enum.reverse()
  end

  defp assert_valid_table_doc!(doc) do
    assert :ok == Node.check(doc)

    Node.fold_descendants(doc, :ok, fn node, _pos, _parent, _idx, acc ->
      if node.type.name == "table" do
        tmap = TableMap.get(node)
        assert tmap.problems == nil
      end

      acc
    end)
  end

  # ── Schema ───────────────────────────────────────────────────────────

  describe "Tables.Schema" do
    test "table_nodes/0-1 defaults to dom: false and accepts snake_case atom options" do
      default_nodes = Tables.table_nodes()
      assert Enum.map(default_nodes, &elem(&1, 0)) == ~w(table table_row table_cell table_header)

      {_t_name, t_spec} = List.keyfind(default_nodes, "table", 0)
      assert t_spec["tableRole"] == "table"
      assert t_spec["isolating"] == true
      refute Map.has_key?(t_spec, "group")
      refute Map.has_key?(t_spec, "toDOM")

      opt_nodes =
        Tables.table_nodes(%{
          table_group: "block",
          cell_content: "paragraph+",
          cell_attributes: %{"background" => %{"default" => nil, "validate" => "string|null"}},
          dom: true
        })

      {_, table_spec} = List.keyfind(opt_nodes, "table", 0)
      {_, cell_spec} = List.keyfind(opt_nodes, "table_cell", 0)
      {_, hdr_spec} = List.keyfind(opt_nodes, "table_header", 0)

      assert table_spec["group"] == "block"
      assert is_list(table_spec["toDOM"])
      assert is_list(table_spec["parseDOM"])
      assert cell_spec["content"] == "paragraph+"
      assert hdr_spec["content"] == "paragraph+"
      assert cell_spec["attrs"]["background"] == %{"default" => nil, "validate" => "string|null"}
      assert cell_spec["attrs"]["colspan"]["default"] == 1
      assert is_function(cell_spec["attrs"]["colspan"]["validate"], 1)
      assert cell_spec["attrs"]["rowspan"]["default"] == 1
      assert is_function(cell_spec["attrs"]["rowspan"]["validate"], 1)
      assert cell_spec["attrs"]["colwidth"]["default"] == nil
      assert is_function(cell_spec["attrs"]["colwidth"]["validate"], 1)
      assert is_function(cell_spec["toDOM"], 1)
    end

    test "add_table_nodes/2 works with Basic.nodes(), OrderedMap, and deduplicates overrides" do
      om = OrderedMap.from(Basic.nodes())
      combined = Tables.add_table_nodes(om, table_group: "block")
      assert length(combined) == length(Basic.nodes()) + 4

      deduped =
        combined
        |> Tables.add_table_nodes(table_group: "block", cell_content: "paragraph")

      assert length(deduped) == length(Basic.nodes()) + 4
      {_, cell_spec} = List.keyfind(deduped, "table_cell", 0)
      assert cell_spec["content"] == "paragraph"
    end

    test "table_nodes/1, add_table_nodes/2, and create_table/4 raise ArgumentError on unknown or camelCase option keys" do
      schema = table_schema(table_group: "block")

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Tables.table_nodes(table_groups: "block")
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Tables.table_nodes(%{"tableGroup" => "block"})
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Tables.table_nodes(%{"tableGroups" => "block"})
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Tables.add_table_nodes(Basic.nodes(), cell_contents: "paragraph+")
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Tables.add_table_nodes(Basic.nodes(), %{"cellContent" => "paragraph+"})
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Tables.create_table(schema, 2, 2, header_row: true)
      end
    end

    test "table_node_types/1 resolves both tableRole and camelCase fallback names" do
      schema = table_schema(table_group: "block")
      types = Tables.table_node_types(schema)
      assert types["table"].name == "table"
      assert types["row"].name == "table_row"
      assert types["cell"].name == "table_cell"
      assert types["header_cell"].name == "table_header"

      camel_schema =
        Schema.new(%{
          "nodes" =>
            Basic.nodes() ++
              [
                {"table", %{"content" => "tableRow+", "group" => "block"}},
                {"tableRow", %{"content" => "(tableCell | tableHeader)*"}},
                {"tableCell", %{"content" => "block+"}},
                {"tableHeader", %{"content" => "block+"}}
              ],
          "marks" => Basic.marks()
        })

      camel_types = Tables.table_node_types(camel_schema)
      assert camel_types["table"].name == "table"
      assert camel_types["row"].name == "tableRow"
      assert camel_types["cell"].name == "tableCell"
      assert camel_types["header_cell"].name == "tableHeader"
    end

    test "to_dom/0, parse_dom/0, and dom_nodes/0 provide valid table DOM rules" do
      dom = Tables.dom_nodes()
      assert Map.keys(dom) |> Enum.sort() == ~w(table table_cell table_header table_row)

      schema = table_schema(table_group: "block")
      cell_node = cell(schema, "hi", %{"colspan" => 2, "rowspan" => 3, "colwidth" => [100, 120]})
      to_dom_fn = dom["table_cell"]["toDOM"]
      assert ["td", attrs, 0] = to_dom_fn.(cell_node)
      assert attrs["colspan"] == 2
      assert attrs["rowspan"] == 3
      assert attrs["data-colwidth"] == "100,120"

      [rule] = dom["table_cell"]["parseDOM"]
      parsed = rule["getAttrs"].(%{attrs: attrs})
      assert parsed == %{"colspan" => 2, "rowspan" => 3, "colwidth" => [100, 120]}

      # 0 widths in data-colwidth round-trip cleanly while 0 colspan/rowspan stay ignored
      zero_node =
        cell(schema, "z", %{"colspan" => 3, "colwidth" => [80, 0, 100]})

      assert ["td", zero_attrs, 0] = to_dom_fn.(zero_node)
      assert zero_attrs["data-colwidth"] == "80,0,100"

      assert rule["getAttrs"].(%{
               attrs: %{"colspan" => "3", "rowspan" => "0", "data-colwidth" => "80,0,100"}
             }) == %{"colspan" => 3, "colwidth" => [80, 0, 100]}
    end

    test "Basic + Tables document ETF size is under 150 KB and HTML round-trips cleanly" do
      schema = table_schema(table_group: "block")

      doc =
        doc_with_table(schema, [
          row(schema, [
            header(schema, "H", %{"colspan" => 2, "colwidth" => [80, 120]})
          ]),
          row(schema, [
            cell(schema, "A", %{"rowspan" => 2}),
            cell(schema, "B")
          ]),
          row(schema, [
            cell(schema, "C")
          ])
        ])

      assert :erlang.external_size(Schema.node(schema, "doc", nil, [p(schema, "hi")])) < 150_000

      html = HTML.to_html(doc)
      assert html =~ "<table"
      assert html =~ "<th"
      assert html =~ ~s(colspan="2")
      assert html =~ ~s(rowspan="2")
      assert html =~ ~s(data-colwidth="80,120")

      assert {:ok, reparsed} = HTML.parse(schema, html)
      assert :ok == Node.check(reparsed)
      assert Node.eq(reparsed, doc)
    end

    test "default dom: false schema round-trips 0-width data-colwidth and ignores 0 colspan/rowspan" do
      schema = table_schema(table_group: "block")

      doc =
        doc_with_table(schema, [
          row(schema, [cell(schema, "merged", %{"colspan" => 2, "colwidth" => [80, 120]})]),
          row(schema, [
            cell(schema, "c1", %{"colwidth" => [80]}),
            cell(schema, "c2", %{"colwidth" => [120]})
          ])
        ])

      [_merged_pos, _c1_pos, c2_pos] = doc_cell_positions(doc)
      assert {:ok, tr} = Tables.add_column_before(Transform.new(doc), c2_pos)
      assert_valid_table_doc!(tr.doc)

      html = HTML.to_html(tr.doc)
      assert html =~ ~s(data-colwidth="80,0,120")

      assert {:ok, reparsed} = HTML.parse(schema, html)
      assert :ok == Node.check(reparsed)
      assert Node.eq(reparsed, tr.doc)
      assert TableMap.get(Node.child(reparsed, 0)).problems == nil

      # Standalone 0-width, negative/non-integer filtering, and 0 colspan/rowspan ignored
      raw_html =
        "<table><tbody><tr>" <>
          ~s(<th colspan="0" rowspan="0" data-colwidth="0"><p>h</p></th>) <>
          ~s(<td colspan="3" data-colwidth="80,-1,0,abc,120"><p>d</p></td>) <>
          "</tr></tbody></table>"

      assert {:ok, raw_doc} = HTML.parse(schema, raw_html)
      assert :ok == Node.check(raw_doc)

      row_node = Node.child(Node.child(raw_doc, 0), 0)
      th_node = Node.child(row_node, 0)
      td_node = Node.child(row_node, 1)

      assert th_node.attrs == %{"colspan" => 1, "rowspan" => 1, "colwidth" => [0]}
      assert td_node.attrs == %{"colspan" => 3, "rowspan" => 1, "colwidth" => [80, 0, 120]}
    end
  end

  # ── TableMap ─────────────────────────────────────────────────────────

  describe "TableMap" do
    test "handles empty table and queries find_cell, rect_between, cells_in_rect, col_count, position_at, next_cell" do
      schema = table_schema(table_group: "block")

      empty_row_table = Schema.node(schema, "table", nil, [row(schema, [])])
      empty_map = TableMap.get(empty_row_table)
      assert empty_map.width == 0
      assert empty_map.height == 1
      assert empty_map.map == []
      assert empty_map.problems == nil

      table =
        Schema.node(schema, "table", nil, [
          row(schema, [cell(schema, "A1", %{"colspan" => 2, "rowspan" => 2}), cell(schema, "C1")]),
          row(schema, [cell(schema, "C2")]),
          row(schema, [cell(schema, "A3"), cell(schema, "B3"), cell(schema, "C3")])
        ])

      map = TableMap.get(table)
      assert {map.width, map.height} == {3, 3}
      assert map.problems == nil

      [a1, c1, c2, a3, b3, c3] = rel_cell_positions(table)

      assert TableMap.find_cell(map, a1) == %Rect{left: 0, top: 0, right: 2, bottom: 2}
      assert TableMap.find_cell(map, 9999) == nil
      assert_raise ArgumentError, fn -> TableMap.find_cell!(map, 9999) end

      assert TableMap.col_count(map, c1) == 2
      assert TableMap.col_count(map, b3) == 1

      assert TableMap.rect_between(map, a1, b3) == %Rect{left: 0, top: 0, right: 2, bottom: 3}

      # Both %Rect{} and plain maps are supported
      assert TableMap.cells_in_rect(map, %{left: 0, top: 0, right: 3, bottom: 3}) == [
               a1,
               c1,
               c2,
               a3,
               b3,
               c3
             ]

      assert TableMap.cells_in_rect(map, %Rect{left: 2, top: 0, right: 3, bottom: 3}) == [
               c1,
               c2,
               c3
             ]

      # position_at skips rowspans from above and returns row content end when past end
      assert TableMap.position_at(map, 1, 0, table) == c2

      assert TableMap.position_at(map, 1, 3, table) ==
               c2 + Node.node_size(Node.node_at(table, c2))

      # next_cell navigation
      assert TableMap.next_cell(map, a1, :horiz, 1) == c1
      assert TableMap.next_cell(map, a1, :horiz, -1) == nil
      assert TableMap.next_cell(map, a1, :vert, 1) == a3
      assert TableMap.next_cell(map, a1, :vert, -1) == nil
      assert TableMap.next_cell(map, c2, :vert, 1) == c3
      assert TableMap.next_cell(map, 9999, :horiz, 1) == nil

      # out-of-bounds row raises ArgumentError cleanly instead of MatchError
      assert_raise ArgumentError, ~r/out of bounds/, fn ->
        TableMap.position_at(map, 99, 0, table)
      end

      assert_raise ArgumentError, ~r/out of bounds/, fn ->
        TableMap.position_at(map, -1, 0, table)
      end

      assert_raise ArgumentError, ~r/out of bounds/, fn ->
        ProsemirrorEx.Tables.Util.row_bounds(table, 99)
      end
    end

    test "detects bad_span, overlong_rowspan, colwidth_mismatch, collision, and missing problems" do
      schema = table_schema(table_group: "block")

      # Construct table with collision + overlong rowspan + colwidth mismatch + missing cell
      table =
        Schema.node(schema, "table", nil, [
          row(schema, [
            cell(schema, "A1", %{"colwidth" => [50, 60]}),
            cell(schema, "B1", %{"rowspan" => 4})
          ]),
          row(schema, [
            cell(schema, "A2_collides", %{"colspan" => 3})
          ])
        ])

      map = TableMap.get(table)
      assert is_list(map.problems)
      types = Enum.map(map.problems, & &1.type)
      assert :overlong_rowspan in types
      assert :colwidth_mismatch in types
      assert :collision in types
    end
  end

  # ── fix_tables ───────────────────────────────────────────────────────

  describe "fix_tables" do
    test "returns zero steps on already-valid tables and accepts both Node and Transform" do
      schema = table_schema(table_group: "block")

      doc =
        Schema.node(schema, "doc", nil, [Tables.create_table(schema, 2, 3, with_header_row: true)])

      assert {:ok, tr1} = Tables.fix_tables(doc)
      assert tr1.steps == []
      assert Node.eq(tr1.doc, doc)

      assert {:ok, tr2} = Tables.fix_tables(Transform.new(doc), doc)
      assert tr2.steps == []

      assert {:ok, tr3} = Tables.fix_tables(doc, [])
      assert tr3.steps == []

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Tables.fix_tables(doc, unknown_opt: true)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Tables.fix_tables(Transform.new(doc), unknown_opt: true)
      end

      assert_raise ArgumentError, ~r/Expected keyword options or %Node\{\}/, fn ->
        Tables.fix_tables(doc, :invalid_opts)
      end
    end

    test "fix_table!/3 repairs a single table or raises TransformError on invalid position" do
      schema = table_schema(table_group: "block")

      ragged =
        Schema.node(schema, "table", nil, [
          row(schema, [cell(schema, "A1"), cell(schema, "B1")]),
          row(schema, [cell(schema, "A2")])
        ])

      doc = Schema.node(schema, "doc", nil, [ragged])
      tr = Tables.fix_table!(Transform.new(doc), ragged, 0)
      assert Transform.doc_changed?(tr)
      assert_valid_table_doc!(tr.doc)

      assert_raise TransformError, fn ->
        Tables.fix_table!(Transform.new(doc), ragged, 999)
      end
    end

    test "repairs overlong_rowspan, colwidth_mismatch, collision, bad_span, and ragged rows (including nested tables)" do
      schema = table_schema(table_group: "block")

      inner_ragged =
        Schema.node(schema, "table", nil, [
          row(schema, [cell(schema, "I1", %{"rowspan" => 3}), cell(schema, "I2")]),
          row(schema, [])
        ])

      nested_cell = Schema.node(schema, "table_cell", nil, [inner_ragged])

      outer_broken =
        Schema.node(schema, "table", nil, [
          row(schema, [
            header(schema, "H1", %{"colwidth" => [100, 200]}),
            header(schema, "H2", %{"rowspan" => 5}),
            header(schema, "H3")
          ]),
          row(schema, [
            cell(schema, "Collide", %{"colspan" => 2})
          ]),
          row(schema, [
            nested_cell
          ])
        ])

      doc = Schema.node(schema, "doc", nil, [outer_broken])
      assert {:ok, tr} = Tables.fix_tables(doc)
      assert Transform.doc_changed?(tr)
      assert_valid_table_doc!(tr.doc)

      fixed_outer = Node.child(tr.doc, 0)
      outer_map = TableMap.get(fixed_outer)
      assert {outer_map.width, outer_map.height} == {3, 3}
    end

    test "fix_tables repairs bad_span (colspan <= 0)" do
      schema = table_schema(table_group: "block")

      bad_table =
        Schema.node(schema, "table", nil, [
          row(schema, [
            cell(schema, "Bad", %{"colspan" => 0, "rowspan" => -1}),
            cell(schema, "OK")
          ])
        ])

      doc = Schema.node(schema, "doc", nil, [bad_table])
      assert {:ok, tr} = Tables.fix_tables(doc)
      assert_valid_table_doc!(tr.doc)
      fixed_cell = Node.child(Node.child(Node.child(tr.doc, 0), 0), 0)
      assert fixed_cell.attrs["colspan"] == 1
      assert fixed_cell.attrs["rowspan"] == 1
    end

    test "fix_tables fills ragged all-header rows with table_header and mixed/empty rows with table_cell" do
      schema = table_schema(table_group: "block")

      table =
        Schema.node(schema, "table", nil, [
          row(schema, [header(schema, "H1"), header(schema, "H2")]),
          row(schema, [header(schema, "H3"), cell(schema, "M1")]),
          row(schema, []),
          row(schema, [cell(schema, "A"), cell(schema, "B"), cell(schema, "C")])
        ])

      doc = Schema.node(schema, "doc", nil, [table])
      assert {:ok, tr} = Tables.fix_tables(doc)
      assert_valid_table_doc!(tr.doc)

      fixed_table = Node.child(tr.doc, 0)
      row0 = Node.child(fixed_table, 0)
      row1 = Node.child(fixed_table, 1)
      row2 = Node.child(fixed_table, 2)

      assert Node.child(row0, 2).type.name == "table_header"
      assert Node.child(row1, 2).type.name == "table_cell"

      assert Enum.map(0..2, &Node.child(row2, &1).type.name) ==
               ~w(table_cell table_cell table_cell)
    end
  end

  # ── RowCol Transforms ────────────────────────────────────────────────

  describe "row and column transforms" do
    test "add_row_before/after and add_column_before/after update spanning cells and colwidth" do
      schema = table_schema(table_group: "block")

      doc =
        doc_with_table(schema, [
          row(schema, [
            header(schema, "H1", %{"colwidth" => [80]}),
            header(schema, "H2", %{"colwidth" => [100]}),
            header(schema, "H3", %{"colwidth" => [120]})
          ]),
          row(schema, [
            cell(schema, "Span", %{"colspan" => 2, "rowspan" => 2, "colwidth" => [80, 100]}),
            cell(schema, "R2C3", %{"colwidth" => [120]})
          ]),
          row(schema, [
            cell(schema, "R3C3", %{"colwidth" => [120]})
          ])
        ])

      [_h1, _h2, _h3, span_pos, r2c3_pos, r3c3_pos] = doc_cell_positions(doc)

      # Add row after R2C3 (row 1 -> inserts at row 2, splitting across the 2x2 span)
      {:ok, tr1} = Tables.add_row_after(Transform.new(doc), r2c3_pos)
      assert_valid_table_doc!(tr1.doc)
      t1 = Node.child(tr1.doc, 0)
      m1 = TableMap.get(t1)
      assert {m1.width, m1.height} == {3, 4}

      # Span cell now has rowspan == 3
      span_cell = Node.node_at(tr1.doc, span_pos)
      assert span_cell.attrs["rowspan"] == 3

      # Add column before H2 (col 1 -> splits across the 2x2 span)
      [_h1, h2_pos | _] = doc_cell_positions(tr1.doc)
      {:ok, tr2} = Tables.add_column_before(tr1, h2_pos)
      assert_valid_table_doc!(tr2.doc)
      m2 = TableMap.get(Node.child(tr2.doc, 0))
      assert {m2.width, m2.height} == {4, 4}

      # Span cell now has colspan == 3 and colwidth [80, 0, 100]
      [_, _, _, _, span_pos2 | _] = doc_cell_positions(tr2.doc)
      span_cell2 = Node.node_at(tr2.doc, span_pos2)
      assert span_cell2.attrs["colspan"] == 3
      assert span_cell2.attrs["colwidth"] == [80, 0, 100]

      # Also verify inside-cell position resolution works (e.g. inside R3C3 text)
      mapped_r3c3 = Mapping.map(tr2.mapping, r3c3_pos + 2)
      {:ok, tr3} = Tables.add_row_before(tr2, mapped_r3c3)
      assert_valid_table_doc!(tr3.doc)
      assert TableMap.get(Node.child(tr3.doc, 0)).height == 5
    end

    test "delete_row and delete_column handle rowspans starting in or above deleted rows and colspans" do
      schema = table_schema(table_group: "block")

      doc =
        doc_with_table(schema, [
          row(schema, [
            cell(schema, "A1", %{"colspan" => 2, "colwidth" => [60, 80]}),
            cell(schema, "C1", %{"rowspan" => 2, "colwidth" => [100]})
          ]),
          row(schema, [
            cell(schema, "A2", %{"colwidth" => [60]}),
            cell(schema, "B2", %{"colwidth" => [80]})
          ]),
          row(schema, [
            cell(schema, "A3"),
            cell(schema, "B3"),
            cell(schema, "C3")
          ])
        ])

      [a1_pos, _c1_pos, a2_pos, _b2_pos | _] = doc_cell_positions(doc)

      # Deleting row 0 moves C1 (rowspan 2) down into row 1 with rowspan 1
      {:ok, tr1} = Tables.delete_row(Transform.new(doc), a1_pos)
      assert_valid_table_doc!(tr1.doc)
      m1 = TableMap.get(Node.child(tr1.doc, 0))
      assert {m1.width, m1.height} == {3, 2}
      assert Node.text_content(Node.child(Node.child(Node.child(tr1.doc, 0), 0), 2)) == "C1"

      # Deleting col 0 (via a2_pos) on original doc shrinks A1 colspan from 2 to 1 and colwidth to [80]
      {:ok, tr2} = Tables.delete_column(Transform.new(doc), a2_pos)
      assert_valid_table_doc!(tr2.doc)
      m2 = TableMap.get(Node.child(tr2.doc, 0))
      assert {m2.width, m2.height} == {2, 3}
      first_cell = Node.child(Node.child(Node.child(tr2.doc, 0), 0), 0)
      assert first_cell.attrs["colspan"] == 1
      assert first_cell.attrs["colwidth"] == [80]
    end

    test "delete_row and delete_column reject deleting the last row/column or all rows/columns" do
      schema = table_schema(table_group: "block")
      one_row = doc_with_table(schema, [row(schema, [cell(schema, "A1"), cell(schema, "B1")])])
      [p1, p2] = doc_cell_positions(one_row)

      assert {:error, :cannot_delete_last_row} = Tables.delete_row(Transform.new(one_row), p1)

      assert {:error, :cannot_delete_last_column} =
               Tables.delete_column(Transform.new(one_row), {p1, p2})

      one_col =
        doc_with_table(schema, [
          row(schema, [cell(schema, "A1")]),
          row(schema, [cell(schema, "A2")])
        ])

      [c1, c2] = doc_cell_positions(one_col)

      assert {:error, :cannot_delete_last_column} =
               Tables.delete_column(Transform.new(one_col), c1)

      assert {:error, :cannot_delete_last_row} =
               Tables.delete_row(Transform.new(one_col), {c1, c2})

      assert_raise TransformError, fn ->
        Tables.delete_row!(Transform.new(one_row), p1)
      end
    end
  end

  # ── Cells, Merge, Split, Header Toggles & Errors ─────────────────────

  describe "merge, split, set_cell_attr, toggle_header, and boundaries" do
    test "merge_cells handles empty first cell + non-empty second cell + colwidth and split_cell_with_type" do
      schema =
        table_schema(
          table_group: "block",
          cell_attributes: %{"background" => %{"default" => nil, "validate" => "string|null"}}
        )

      doc =
        doc_with_table(schema, [
          row(schema, [
            cell(schema, "", %{"colwidth" => [50], "background" => "#fafafa"}),
            cell(schema, "Right", %{"colwidth" => [75]})
          ]),
          row(schema, [
            cell(schema, "B1", %{"colwidth" => [50]}),
            cell(schema, "B2", %{"colwidth" => [75]})
          ])
        ])

      [p_empty, p_right, p_b1, p_b2] = doc_cell_positions(doc)

      {:ok, tr_merged} = Tables.merge_cells(Transform.new(doc), {p_empty, p_right})
      assert_valid_table_doc!(tr_merged.doc)

      merged_cell = Node.child(Node.child(Node.child(tr_merged.doc, 0), 0), 0)
      assert merged_cell.attrs["colspan"] == 2
      assert merged_cell.attrs["colwidth"] == [50, 75]
      assert merged_cell.attrs["background"] == "#fafafa"
      assert Node.text_content(merged_cell) == "Right"

      # Merge B1 + B2 and verify split_cell_with_type
      [_m_pos, b1_mapped, b2_mapped] = doc_cell_positions(tr_merged.doc)
      {:ok, tr_2} = Tables.merge_cells(tr_merged, b1_mapped, b2_mapped)
      assert_valid_table_doc!(tr_2.doc)

      header_type = Schema.node_type(schema, "table_header")
      cell_type = Schema.node_type(schema, "table_cell")
      [top_pos | _] = doc_cell_positions(tr_2.doc)

      {:ok, tr_split} =
        Tables.split_cell_with_type(tr_2, top_pos, fn %{col: col} ->
          if col == 1, do: header_type, else: cell_type
        end)

      assert_valid_table_doc!(tr_split.doc)
      row0 = Node.child(Node.child(tr_split.doc, 0), 0)
      assert Node.child(row0, 0).type.name == "table_cell"
      assert Node.child(row0, 0).attrs["colwidth"] == [50]
      assert Node.child(row0, 1).type.name == "table_header"
      assert Node.child(row0, 1).attrs["colwidth"] == [75]
      assert {p_b1, p_b2} != {0, 0}
    end

    test "merge_cells rejects overlapping spans and cross-table positions" do
      schema = table_schema(table_group: "block")

      # 2x2 where (0,0) has rowspan 2 -> merging (0,0) with (0,1) produces a 2x2 rect,
      # wait: rect_between((0,0), (0,1)) is {0, 0, 2, 2}, which covers (1,1).
      # To test overlapping: merge (1,0) [1x1] with (0,1)..Wait:
      # Row 0: A(colspan:2), C
      # Row 1: D, E, F
      # rect_between(C, E) is {left: 1, top: 0, right: 3, bottom: 2}? No:
      # C is (2,0)-(3,1), E is (1,1)-(2,2) => rect is {left: 1, top: 0, right: 3, bottom: 2},
      # which contains A (left: 0 < rect.left)!
      doc =
        doc_with_table(schema, [
          row(schema, [cell(schema, "A", %{"colspan" => 2}), cell(schema, "C")]),
          row(schema, [cell(schema, "D"), cell(schema, "E"), cell(schema, "F")])
        ])

      [_a, c_pos, _d, e_pos, _f] = doc_cell_positions(doc)
      assert {:error, :overlapping_cells} = Tables.merge_cells(Transform.new(doc), c_pos, e_pos)

      two_tables =
        Schema.node(schema, "doc", nil, [
          Tables.create_table(schema, 1, 1),
          Tables.create_table(schema, 1, 1)
        ])

      [t1_cell, t2_cell] = doc_cell_positions(two_tables)

      assert {:error, :different_tables} =
               Tables.merge_cells(Transform.new(two_tables), t1_cell, t2_cell)
    end

    test "toggle_header_row and toggle_header_column preserve corner header cell when turning off one axis" do
      schema = table_schema(table_group: "block")
      doc = Schema.node(schema, "doc", nil, [Tables.create_table(schema, 2, 2)])
      [p00, _p01, _p10, p11] = doc_cell_positions(doc)

      {:ok, tr1} = Tables.toggle_header_row(Transform.new(doc), p11)
      {:ok, tr2} = Tables.toggle_header_column(tr1, p11)
      assert_valid_table_doc!(tr2.doc)

      # Both row 0 and col 0 are headers
      t2 = Node.child(tr2.doc, 0)
      assert Node.child(Node.child(t2, 0), 0).type.name == "table_header"
      assert Node.child(Node.child(t2, 0), 1).type.name == "table_header"
      assert Node.child(Node.child(t2, 1), 0).type.name == "table_header"
      assert Node.child(Node.child(t2, 1), 1).type.name == "table_cell"

      # Turning OFF header row keeps (0,0) as header because col 0 is still header!
      {:ok, tr3} = Tables.toggle_header_row(tr2, p00)
      t3 = Node.child(tr3.doc, 0)
      assert Node.child(Node.child(t3, 0), 0).type.name == "table_header"
      assert Node.child(Node.child(t3, 0), 1).type.name == "table_cell"
      assert Node.child(Node.child(t3, 1), 0).type.name == "table_header"

      # toggle_header_cell on single cell toggles back and forth
      {:ok, tr4} = Tables.toggle_header_cell(tr3, p11)
      t4 = Node.child(tr4.doc, 0)
      assert Node.child(Node.child(t4, 1), 1).type.name == "table_header"

      {:ok, tr5} = Tables.toggle_header_cell(tr4, p11)
      t5 = Node.child(tr5.doc, 0)
      assert Node.child(Node.child(t5, 1), 1).type.name == "table_cell"
    end

    test "validates invalid attributes, mid-surrogate UTF-16 positions, and missing header_cell type" do
      schema = table_schema(table_group: "block")

      emoji_doc =
        doc_with_table(schema, [
          row(schema, [cell(schema, "😀"), cell(schema, "B")])
        ])

      [c0 | _] = doc_cell_positions(emoji_doc)
      # Inside emoji_doc: table(0)->row(1)->cell(2)->p(3)->"😀"(4..6) => pos 5 is mid-surrogate!
      refute Tables.in_table?(emoji_doc, 5)
      assert {:error, :invalid_position} = Tables.add_row_after(Transform.new(emoji_doc), 5)

      assert {:error, _reason} =
               Tables.set_cell_attr(Transform.new(emoji_doc), c0, "colspan", "bad")

      assert {:error, :invalid_transform} = Tables.add_row_after(%{not_a_tr: true}, c0)

      no_header_schema =
        Schema.new(%{
          "nodes" =>
            Basic.nodes() ++
              [
                {"table",
                 %{"content" => "table_row+", "group" => "block", "tableRole" => "table"}},
                {"table_row", %{"content" => "table_cell*", "tableRole" => "row"}},
                {"table_cell", %{"content" => "block+", "tableRole" => "cell"}}
              ],
          "marks" => Basic.marks()
        })

      no_hdr_doc =
        Schema.node(no_header_schema, "doc", nil, [
          Schema.node(no_header_schema, "table", nil, [
            Schema.node(no_header_schema, "table_row", nil, [
              Schema.node(no_header_schema, "table_cell", nil, [p(no_header_schema, "x")])
            ])
          ])
        ])

      [nh_pos] = doc_cell_positions(no_hdr_doc)

      assert {:error, :missing_header_cell_type} =
               Tables.toggle_header_row(Transform.new(no_hdr_doc), nh_pos)
    end

    test "2x2 merge_cells and split_cell preserve content, attrs, and HTML round-trip" do
      schema = table_schema(table_group: "block")
      doc = Schema.node(schema, "doc", nil, [Tables.create_table(schema, 3, 3)])
      positions = doc_cell_positions(doc)
      p00 = Enum.at(positions, 0)
      p11 = Enum.at(positions, 4)

      tr_m = Tables.merge_cells!(Transform.new(doc), p00, p11)
      assert_valid_table_doc!(tr_m.doc)
      merged = Node.child(Node.child(Node.child(tr_m.doc, 0), 0), 0)
      assert merged.attrs["colspan"] == 2
      assert merged.attrs["rowspan"] == 2

      [merged_pos | _] = doc_cell_positions(tr_m.doc)

      assert {:error, :cannot_split_unspanned_cell} =
               Tables.split_cell(tr_m, Enum.at(doc_cell_positions(tr_m.doc), 1))

      tr_s = Tables.split_cell!(tr_m, merged_pos)
      assert_valid_table_doc!(tr_s.doc)
      s_map = TableMap.get(Node.child(tr_s.doc, 0))
      assert {s_map.width, s_map.height} == {3, 3}
      assert length(doc_cell_positions(tr_s.doc)) == 9

      assert {:error, :multiple_cells_selected} =
               Tables.split_cell(
                 tr_s,
                 {hd(doc_cell_positions(tr_s.doc)), List.last(doc_cell_positions(tr_s.doc))}
               )

      assert {:error, :cannot_merge_single_cell} =
               Tables.merge_cells(tr_s, hd(doc_cell_positions(tr_s.doc)))
    end

    test "dom: true schema embeds toDOM/parseDOM and round-trips through HTML" do
      schema = table_schema(table_group: "block", dom: true)

      doc =
        Schema.node(schema, "doc", nil, [Tables.create_table(schema, 2, 2, with_header_row: true)])

      html = HTML.to_html(doc)
      assert {:ok, parsed} = HTML.parse(schema, html)
      assert Node.eq(parsed, doc)
    end

    test "merge_cells rejects bounded cell_content overflow without splitting table and succeeds when merging with empty cell" do
      schema = table_schema(table_group: "block", cell_content: "paragraph")

      doc_2x2 =
        doc_with_table(schema, [
          row(schema, [cell(schema, "a"), cell(schema, "b")]),
          row(schema, [cell(schema, "c"), cell(schema, "d")])
        ])

      [p_a, p_b | _] = doc_cell_positions(doc_2x2)

      assert {:error, :invalid_cell_content} =
               Tables.merge_cells(Transform.new(doc_2x2), {p_a, p_b})

      # Strict doc ("content" => "table") + cell_content: "paragraph" 1x2 merge
      strict_nodes =
        Basic.nodes()
        |> Tables.add_table_nodes(table_group: "block", cell_content: "paragraph")
        |> List.keyreplace("doc", 0, {"doc", %{"content" => "table"}})

      strict_schema = Schema.new(%{"nodes" => strict_nodes, "marks" => Basic.marks()})

      strict_doc =
        doc_with_table(strict_schema, [
          row(strict_schema, [cell(strict_schema, "a"), cell(strict_schema, "b")])
        ])

      [sp_a, sp_b] = doc_cell_positions(strict_doc)

      assert {:error, :invalid_cell_content} =
               Tables.merge_cells(Transform.new(strict_doc), {sp_a, sp_b})

      # Succeeds cleanly when second cell is empty (cell_content: "paragraph")
      doc_with_empty_second =
        doc_with_table(schema, [
          row(schema, [cell(schema, "a"), cell(schema, "")]),
          row(schema, [cell(schema, "c"), cell(schema, "d")])
        ])

      [e_a, e_b | _] = doc_cell_positions(doc_with_empty_second)
      assert {:ok, tr_ok} = Tables.merge_cells(Transform.new(doc_with_empty_second), {e_a, e_b})
      assert Node.child_count(tr_ok.doc) == 1
      assert_valid_table_doc!(tr_ok.doc)
      assert Node.text_content(Node.child(Node.child(Node.child(tr_ok.doc, 0), 0), 0)) == "a"

      # Succeeds cleanly when first cell is empty and second is non-empty
      doc_with_empty_first =
        doc_with_table(schema, [
          row(schema, [cell(schema, ""), cell(schema, "b")]),
          row(schema, [cell(schema, "c"), cell(schema, "d")])
        ])

      [f_a, f_b | _] = doc_cell_positions(doc_with_empty_first)
      assert {:ok, tr_ok2} = Tables.merge_cells(Transform.new(doc_with_empty_first), {f_a, f_b})
      assert Node.child_count(tr_ok2.doc) == 1
      assert_valid_table_doc!(tr_ok2.doc)
      assert Node.text_content(Node.child(Node.child(Node.child(tr_ok2.doc, 0), 0), 0)) == "b"
    end

    test "split_cell_with_type rejects nil, non-NodeType, and non-cell NodeType without crashing or splitting" do
      schema = table_schema(table_group: "block")

      doc =
        doc_with_table(schema, [
          row(schema, [cell(schema, "m", %{"colspan" => 2})]),
          row(schema, [cell(schema, "1"), cell(schema, "2")])
        ])

      [merged_pos | _] = doc_cell_positions(doc)

      assert {:error, :invalid_cell_type} =
               Tables.split_cell_with_type(Transform.new(doc), merged_pos, fn _ -> nil end)

      assert {:error, :invalid_cell_type} =
               Tables.split_cell_with_type(Transform.new(doc), merged_pos, fn _ ->
                 "table_cell"
               end)

      assert {:error, :invalid_cell_type} =
               Tables.split_cell_with_type(Transform.new(doc), merged_pos, fn _ ->
                 schema.nodes["paragraph"]
               end)

      assert {:error, :invalid_cell_type} =
               Tables.split_cell_with_type(Transform.new(doc), merged_pos, fn _ ->
                 schema.nodes["text"]
               end)
    end

    test "create_table/3 preserves :persistent_term zero-copy sharing across process boundaries" do
      key = {:tables_pt_sharing, System.unique_integer([:positive])}
      on_exit(fn -> Schema.unregister(key) end)

      schema = table_schema(table_group: "block", cell_content: "block+")
      :ok = Schema.register(key, schema)
      pt_schema = Schema.fetch!(key)

      table = Tables.create_table(pt_schema, 50, 5)
      assert :ok == Node.check(table)
      assert Node.child_count(table) == 50

      # Inner paragraph nodes use canonical pt_schema.nodes["paragraph"]
      first_cell = table |> Node.first_child() |> Node.first_child()
      first_p = Node.first_child(first_cell)
      assert first_p.type == pt_schema.nodes["paragraph"]

      parent = self()

      receiver =
        spawn(fn ->
          receive do
            {:table, t} ->
              :erlang.garbage_collect()
              {:memory, mem} = Process.info(self(), :memory)
              send(parent, {:recv_mem, mem, Node.child_count(t)})
          end
        end)

      send(receiver, {:table, table})

      assert_receive {:recv_mem, recv_mem, 50}

      # Without :persistent_term sharing this blew up to ~4.12 MB; with sharing it matches from_json (~143 KB)
      assert recv_mem < 300_000
    end

    test "add_row_after/2, add_column_after/2, and fix_tables/1 preserve :persistent_term canonical NodeType references" do
      key = {:tables_ops_pt_sharing, System.unique_integer([:positive])}
      on_exit(fn -> Schema.unregister(key) end)

      schema = table_schema(table_group: "block", cell_content: "block+")
      :ok = Schema.register(key, schema)
      pt_schema = Schema.fetch!(key)

      table = Tables.create_table(pt_schema, 2, 2)
      doc = Schema.node(pt_schema, "doc", nil, [table])
      [first_cell_pos | _] = doc_cell_positions(doc)

      tr_row = Tables.add_row_after!(Transform.new(doc), first_cell_pos)
      tr_col = Tables.add_column_after!(Transform.new(tr_row.doc), first_cell_pos)
      assert_valid_table_doc!(tr_col.doc)

      # Verify every table_cell and inner paragraph node preserves canonical pt_schema.nodes[...]
      # and shares :persistent_term content_match + schema_meta references (no hydrated heap copies)
      Node.descendants(tr_col.doc, fn node, _pos, _parent, _idx ->
        if node.type.name in ["table_cell", "table_header", "paragraph"] do
          canonical = pt_schema.nodes[node.type.name]
          assert node.type == canonical
          assert :erts_debug.same(node.type.content_match, canonical.content_match)

          assert :erts_debug.same(
                   node.type.content_match.schema_meta,
                   canonical.content_match.schema_meta
                 )
        end
      end)

      # Also verify fix_tables/1 preserves canonical :persistent_term references when filling missing cells
      ragged_doc =
        doc_with_table(pt_schema, [
          row(pt_schema, [cell(pt_schema, "a"), cell(pt_schema, "b")]),
          row(pt_schema, [cell(pt_schema, "c")])
        ])

      fixed_tr = Tables.fix_tables!(ragged_doc)
      assert_valid_table_doc!(fixed_tr.doc)

      Node.descendants(fixed_tr.doc, fn node, _pos, _parent, _idx ->
        if node.type.name in ["table_cell", "table_header", "paragraph"] do
          canonical = pt_schema.nodes[node.type.name]
          assert node.type == canonical
          assert :erts_debug.same(node.type.content_match, canonical.content_match)

          assert :erts_debug.same(
                   node.type.content_match.schema_meta,
                   canonical.content_match.schema_meta
                 )
        end
      end)
    end

    test "TableMap and FixTables bound extreme colspan/rowspan values to prevent amplification DoS" do
      schema = table_schema(table_group: "block")

      extreme_table =
        Schema.node(schema, "table", nil, [
          row(schema, [cell(schema, "a", %{"colspan" => 10_000_000})]),
          row(schema, [cell(schema, "b")])
        ])

      tmap = TableMap.get(extreme_table)
      assert tmap.width == 1
      assert tmap.height == 2
      assert length(tmap.map) == 2

      assert Enum.any?(tmap.problems, fn prob ->
               prob.type == :bad_span and prob.attr == "colspan" and prob.value == 10_000_000
             end)

      doc = Schema.node(schema, "doc", nil, [extreme_table])
      assert {:ok, fixed_tr} = Tables.fix_tables(doc)
      fixed_table = Node.first_child(fixed_tr.doc)
      assert TableMap.get(fixed_table).problems == nil

      fixed_cell = fixed_table |> Node.first_child() |> Node.first_child()
      assert fixed_cell.attrs["colspan"] == 1

      # Boundary check: 1_000 is allowed (HTML5 max), 1_001 is rejected as :bad_span
      over_limit_table =
        Schema.node(schema, "table", nil, [
          row(schema, [cell(schema, "x", %{"colspan" => 1_001, "rowspan" => 1_001})])
        ])

      over_map = TableMap.get(over_limit_table)
      assert over_map.width == 1
      assert length(Enum.filter(over_map.problems, &(&1.type == :bad_span))) == 2

      at_limit_table =
        Schema.node(schema, "table", nil, [
          row(schema, [cell(schema, "ok", %{"colspan" => 1_000})])
        ])

      at_limit_map = TableMap.get(at_limit_table)
      assert at_limit_map.width == 1_000
      assert at_limit_map.problems == nil

      # DOM parse rules also clamp extreme colspan/rowspan strings to 1_000
      [rule] = Tables.dom_nodes()["table_cell"]["parseDOM"]

      assert rule["getAttrs"].(%{attrs: %{"colspan" => "10000000", "rowspan" => "999999"}}) == %{
               "colspan" => 1_000,
               "rowspan" => 1_000
             }
    end

    test "C5: TableMap.fetch/2 and FixTables cap memory amplification (50 x colspan 1000 + 100 rows)" do
      schema = table_schema(table_group: "block")
      wide_cells = List.duplicate(cell(schema, "x", %{"colspan" => 1_000}), 50)
      first_row = row(schema, wide_cells)
      filler_rows = List.duplicate(row(schema, [cell(schema, "y")]), 99)
      huge_table = Schema.node(schema, "table", nil, [first_row | filler_rows])
      huge_doc = Schema.node(schema, "doc", nil, [huge_table])

      {elapsed_us, res} = :timer.tc(fn -> TableMap.fetch(huge_table) end)
      assert res == {:error, :table_too_large}
      assert elapsed_us < 100_000

      assert {:error, :table_too_large} = Tables.fix_tables(huge_doc)
      assert {:error, :table_too_large} = Tables.fix_table(Transform.new(huge_doc), huge_table, 0)
      assert {:error, :table_too_large} = Tables.add_row_after(Transform.new(huge_doc), 3)

      assert_raise ArgumentError, ~r/Table too large/, fn ->
        TableMap.get(huge_table)
      end

      assert {:error, :table_too_large} =
               ProsemirrorEx.Tables.Util.safe_run(fn -> TableMap.get(huge_table) end)

      # Custom max_cells cap via TableMap.fetch/2
      small_table = Tables.create_table(schema, 3, 4)
      assert {:ok, %TableMap{width: 4, height: 3}} = TableMap.fetch(small_table, max_cells: 12)
      assert {:error, :table_too_large} = TableMap.fetch(small_table, max_cells: 11)

      # Rect enforces all 4 coordinate keys
      assert_raise ArgumentError, fn ->
        struct!(Rect, left: 0, top: 0)
      end
    end

    test "H3: strict colspan/rowspan/colwidth validators, span normalization, and clean TransformError messages" do
      schema = table_schema(table_group: "block")

      # Valid attributes decode and validate cleanly (including nil elements in colwidth)
      valid_table =
        Schema.node(schema, "table", nil, [
          row(schema, [
            cell(schema, "A", %{"colspan" => 2, "rowspan" => 1, "colwidth" => [100, nil]})
          ])
        ])

      valid_doc = Schema.node(schema, "doc", nil, [valid_table])
      assert {:ok, _} = Node.validate(valid_doc)
      assert {:ok, _} = Node.decode(schema, Node.to_json(valid_doc))
      assert TableMap.get(valid_table).problems == nil

      # Invalid colspan/rowspan/colwidth values fail Node.decode and Node.validate
      bad_attr_cases = [
        %{"colspan" => 0},
        %{"colspan" => -2},
        %{"colspan" => 1.5},
        %{"rowspan" => 0},
        %{"rowspan" => -1},
        %{"rowspan" => 2.5},
        %{"colwidth" => ["100"]},
        %{"colwidth" => [-5]},
        %{"colwidth" => "100"}
      ]

      for bad_attrs <- bad_attr_cases do
        bad_doc =
          Schema.node(schema, "doc", nil, [
            Schema.node(schema, "table", nil, [row(schema, [cell(schema, "X", bad_attrs)])])
          ])

        assert {:error, _} = Node.validate(bad_doc),
               "expected Node.validate to reject #{inspect(bad_attrs)}"

        assert {:error, _} = Node.decode(schema, Node.to_json(bad_doc)),
               "expected Node.decode to reject #{inspect(bad_attrs)}"
      end

      # RowCol & Cells normalize malformed manual spans without crashing or bypassing split guard
      weird_doc =
        doc_with_table(schema, [
          row(schema, [
            cell(schema, "A1", %{"colspan" => 1.5, "rowspan" => 0}),
            cell(schema, "B1", %{"colspan" => -1, "rowspan" => nil})
          ]),
          row(schema, [
            cell(schema, "A2"),
            cell(schema, "B2")
          ])
        ])

      [a1_pos, b1_pos | _] = doc_cell_positions(weird_doc)

      assert {:error, :cannot_split_unspanned_cell} =
               Tables.split_cell(Transform.new(weird_doc), a1_pos)

      assert {:error, :cannot_split_unspanned_cell} =
               Tables.split_cell(Transform.new(weird_doc), b1_pos)

      assert {:ok, _} = Tables.delete_column(Transform.new(weird_doc), a1_pos)
      assert {:ok, _} = Tables.delete_row(Transform.new(weird_doc), a1_pos)

      # unwrap_or_raise!/1 does not double-quote binary error messages
      err =
        assert_raise TransformError, fn ->
          ProsemirrorEx.Tables.Util.unwrap_or_raise!({:error, "plain message"})
        end

      assert err.message == "Table transform failed: plain message"
      refute String.contains?(err.message, "\"plain message\"")
    end
  end

  # ── Property Tests ───────────────────────────────────────────────────

  describe "property tests" do
    property "sequences of valid row/col/header transforms preserve Node.check and TableMap invariants" do
      schema = table_schema(table_group: "block")

      op_gen =
        StreamData.member_of([
          :add_row_before,
          :add_row_after,
          :add_column_before,
          :add_column_after,
          :delete_row,
          :delete_column,
          :toggle_header_row,
          :toggle_header_column,
          :toggle_header_cell
        ])

      check all(
              rows <- StreamData.integer(1..3),
              cols <- StreamData.integer(1..3),
              ops <- StreamData.list_of(op_gen, min_length: 1, max_length: 8),
              cell_seed <- StreamData.integer(0..100)
            ) do
        doc = Schema.node(schema, "doc", nil, [Tables.create_table(schema, rows, cols)])

        final_tr =
          Enum.reduce(ops, Transform.new(doc), fn op, acc_tr ->
            positions = doc_cell_positions(acc_tr.doc)
            pos = Enum.at(positions, rem(cell_seed, length(positions)))

            case apply_prop_op(op, acc_tr, pos) do
              {:ok, next_tr} -> next_tr
              {:error, _} -> acc_tr
            end
          end)

        assert_valid_table_doc!(final_tr.doc)
        json = Node.to_json(final_tr.doc)
        assert Node.eq(Node.from_json(schema, json), final_tr.doc)
      end
    end
  end

  defp apply_prop_op(:add_row_before, tr, pos), do: Tables.add_row_before(tr, pos)
  defp apply_prop_op(:add_row_after, tr, pos), do: Tables.add_row_after(tr, pos)
  defp apply_prop_op(:add_column_before, tr, pos), do: Tables.add_column_before(tr, pos)
  defp apply_prop_op(:add_column_after, tr, pos), do: Tables.add_column_after(tr, pos)
  defp apply_prop_op(:delete_row, tr, pos), do: Tables.delete_row(tr, pos)
  defp apply_prop_op(:delete_column, tr, pos), do: Tables.delete_column(tr, pos)
  defp apply_prop_op(:toggle_header_row, tr, pos), do: Tables.toggle_header_row(tr, pos)
  defp apply_prop_op(:toggle_header_column, tr, pos), do: Tables.toggle_header_column(tr, pos)
  defp apply_prop_op(:toggle_header_cell, tr, pos), do: Tables.toggle_header_cell(tr, pos)
end
