defmodule ProsemirrorEx.Tables do
  @moduledoc """
  Server-side port of [`prosemirror-tables`](https://github.com/ProseMirror/prosemirror-tables)
  for `ProsemirrorEx`.

  Provides:
  - Schema helpers (`table_nodes/0-1`, `add_table_nodes/1-2`, `table_node_types/1`,
    `to_dom/0`, `parse_dom/0`, `dom_nodes/0`)
  - Table grid computation (`ProsemirrorEx.Tables.TableMap`)
  - Structural repair (`fix_tables/1-2`, `fix_tables!/1-2`, `fix_table/3`)
  - Pure server-side `Transform` commands returning `{:ok, tr} | {:error, reason}`
    (plus `!` variants raising `ProsemirrorEx.Transform.TransformError`):
    - Rows & columns: `add_row_before/2`, `add_row_after/2`, `delete_row/2`,
      `add_column_before/2`, `add_column_after/2`, `delete_column/2`
    - Cells & headers: `merge_cells/2-3`, `split_cell/2`,
      `split_cell_with_type/3`, `set_cell_attr/4`, `toggle_header/3`,
      `toggle_header_row/2`, `toggle_header_column/2`, `toggle_header_cell/2`,
      `create_table/3-4`
  """

  alias ProsemirrorEx.Tables.{Cells, FixTables, RowCol, Schema, Util}

  defdelegate table_nodes(), to: Schema
  defdelegate table_nodes(opts), to: Schema
  defdelegate add_table_nodes(nodes), to: Schema
  defdelegate add_table_nodes(nodes, opts), to: Schema
  defdelegate table_node_types(schema), to: Schema
  defdelegate to_dom(), to: Schema
  defdelegate parse_dom(), to: Schema
  defdelegate dom_nodes(), to: Schema

  defdelegate in_table?(doc, pos), to: Util

  defdelegate fix_tables(doc_or_tr), to: FixTables
  defdelegate fix_tables(doc_or_tr, old_doc_or_opts), to: FixTables
  defdelegate fix_tables!(doc_or_tr), to: FixTables
  defdelegate fix_tables!(doc_or_tr, old_doc_or_opts), to: FixTables
  defdelegate fix_table(tr, table, table_pos), to: FixTables

  defdelegate add_row_before(tr, pos_or_range), to: RowCol
  defdelegate add_row_before!(tr, pos_or_range), to: RowCol
  defdelegate add_row_after(tr, pos_or_range), to: RowCol
  defdelegate add_row_after!(tr, pos_or_range), to: RowCol
  defdelegate delete_row(tr, pos_or_range), to: RowCol
  defdelegate delete_row!(tr, pos_or_range), to: RowCol

  defdelegate add_column_before(tr, pos_or_range), to: RowCol
  defdelegate add_column_before!(tr, pos_or_range), to: RowCol
  defdelegate add_column_after(tr, pos_or_range), to: RowCol
  defdelegate add_column_after!(tr, pos_or_range), to: RowCol
  defdelegate delete_column(tr, pos_or_range), to: RowCol
  defdelegate delete_column!(tr, pos_or_range), to: RowCol

  defdelegate merge_cells(tr, pos_or_range), to: Cells
  defdelegate merge_cells(tr, pos_a, pos_b), to: Cells
  defdelegate merge_cells!(tr, pos_or_range), to: Cells
  defdelegate merge_cells!(tr, pos_a, pos_b), to: Cells

  defdelegate split_cell(tr, pos_or_range), to: Cells
  defdelegate split_cell!(tr, pos_or_range), to: Cells
  defdelegate split_cell_with_type(tr, pos_or_range, get_cell_type), to: Cells
  defdelegate split_cell_with_type!(tr, pos_or_range, get_cell_type), to: Cells

  defdelegate set_cell_attr(tr, pos_or_range, attr_name, value), to: Cells
  defdelegate set_cell_attr!(tr, pos_or_range, attr_name, value), to: Cells

  defdelegate toggle_header(tr, pos_or_range, kind), to: Cells
  defdelegate toggle_header!(tr, pos_or_range, kind), to: Cells
  defdelegate toggle_header_row(tr, pos_or_range), to: Cells
  defdelegate toggle_header_row!(tr, pos_or_range), to: Cells
  defdelegate toggle_header_column(tr, pos_or_range), to: Cells
  defdelegate toggle_header_column!(tr, pos_or_range), to: Cells
  defdelegate toggle_header_cell(tr, pos_or_range), to: Cells
  defdelegate toggle_header_cell!(tr, pos_or_range), to: Cells

  defdelegate create_table(schema, rows, cols), to: Cells
  defdelegate create_table(schema, rows, cols, opts), to: Cells
end
