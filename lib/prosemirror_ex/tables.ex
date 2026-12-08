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

  alias ProsemirrorEx.Model.{Node, NodeType}
  alias ProsemirrorEx.Model.Schema, as: ModelSchema
  alias ProsemirrorEx.Tables.{Cells, FixTables, RowCol, Schema, Util}
  alias ProsemirrorEx.Transform

  @type schema_entry :: Schema.schema_entry()
  @type options :: Schema.options()
  @type pos_or_range :: integer() | {integer(), integer()}
  @type tr_input :: Transform.t() | Transform.transform_like()
  @type transform_result :: {:ok, tr_input()} | {:error, term()}
  @type cell_type_fn :: Cells.cell_type_fn()

  @spec table_nodes() :: [schema_entry()]
  defdelegate table_nodes(), to: Schema

  @spec table_nodes(options()) :: [schema_entry()]
  defdelegate table_nodes(opts), to: Schema

  @spec add_table_nodes(Enumerable.t()) :: [schema_entry()]
  defdelegate add_table_nodes(nodes), to: Schema

  @spec add_table_nodes(Enumerable.t(), options()) :: [schema_entry()]
  defdelegate add_table_nodes(nodes, opts), to: Schema

  @spec table_node_types(ModelSchema.t()) :: %{String.t() => NodeType.t()}
  defdelegate table_node_types(schema), to: Schema

  @spec to_dom() :: %{nodes: %{String.t() => term()}, marks: %{}}
  defdelegate to_dom(), to: Schema

  @spec parse_dom() :: %{nodes: %{String.t() => [map()]}, marks: %{}}
  defdelegate parse_dom(), to: Schema

  @spec dom_nodes() :: %{String.t() => map()}
  defdelegate dom_nodes(), to: Schema

  @spec in_table?(Node.t(), integer()) :: boolean()
  defdelegate in_table?(doc, pos), to: Util

  @spec fix_tables(Node.t() | tr_input()) :: transform_result()
  defdelegate fix_tables(doc_or_tr), to: FixTables

  @spec fix_tables(Node.t() | tr_input(), Node.t() | keyword() | map()) :: transform_result()
  defdelegate fix_tables(doc_or_tr, old_doc_or_opts), to: FixTables

  @spec fix_tables!(Node.t() | tr_input()) :: tr_input()
  defdelegate fix_tables!(doc_or_tr), to: FixTables

  @spec fix_tables!(Node.t() | tr_input(), Node.t() | keyword() | map()) :: tr_input()
  defdelegate fix_tables!(doc_or_tr, old_doc_or_opts), to: FixTables

  @spec fix_table(tr_input(), Node.t(), non_neg_integer()) :: transform_result()
  defdelegate fix_table(tr, table, table_pos), to: FixTables

  @spec fix_table!(tr_input(), Node.t(), non_neg_integer()) :: tr_input()
  defdelegate fix_table!(tr, table, table_pos), to: FixTables

  @spec add_row_before(tr_input(), pos_or_range()) :: transform_result()
  defdelegate add_row_before(tr, pos_or_range), to: RowCol

  @spec add_row_before!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate add_row_before!(tr, pos_or_range), to: RowCol

  @spec add_row_after(tr_input(), pos_or_range()) :: transform_result()
  defdelegate add_row_after(tr, pos_or_range), to: RowCol

  @spec add_row_after!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate add_row_after!(tr, pos_or_range), to: RowCol

  @spec delete_row(tr_input(), pos_or_range()) :: transform_result()
  defdelegate delete_row(tr, pos_or_range), to: RowCol

  @spec delete_row!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate delete_row!(tr, pos_or_range), to: RowCol

  @spec add_column_before(tr_input(), pos_or_range()) :: transform_result()
  defdelegate add_column_before(tr, pos_or_range), to: RowCol

  @spec add_column_before!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate add_column_before!(tr, pos_or_range), to: RowCol

  @spec add_column_after(tr_input(), pos_or_range()) :: transform_result()
  defdelegate add_column_after(tr, pos_or_range), to: RowCol

  @spec add_column_after!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate add_column_after!(tr, pos_or_range), to: RowCol

  @spec delete_column(tr_input(), pos_or_range()) :: transform_result()
  defdelegate delete_column(tr, pos_or_range), to: RowCol

  @spec delete_column!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate delete_column!(tr, pos_or_range), to: RowCol

  @spec merge_cells(tr_input(), pos_or_range()) :: transform_result()
  defdelegate merge_cells(tr, pos_or_range), to: Cells

  @spec merge_cells(tr_input(), integer(), integer()) :: transform_result()
  defdelegate merge_cells(tr, pos_a, pos_b), to: Cells

  @spec merge_cells!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate merge_cells!(tr, pos_or_range), to: Cells

  @spec merge_cells!(tr_input(), integer(), integer()) :: tr_input()
  defdelegate merge_cells!(tr, pos_a, pos_b), to: Cells

  @spec split_cell(tr_input(), pos_or_range()) :: transform_result()
  defdelegate split_cell(tr, pos_or_range), to: Cells

  @spec split_cell!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate split_cell!(tr, pos_or_range), to: Cells

  @spec split_cell_with_type(tr_input(), pos_or_range(), cell_type_fn()) :: transform_result()
  defdelegate split_cell_with_type(tr, pos_or_range, get_cell_type), to: Cells

  @spec split_cell_with_type!(tr_input(), pos_or_range(), cell_type_fn()) :: tr_input()
  defdelegate split_cell_with_type!(tr, pos_or_range, get_cell_type), to: Cells

  @spec set_cell_attr(tr_input(), pos_or_range(), String.t(), any()) :: transform_result()
  defdelegate set_cell_attr(tr, pos_or_range, attr_name, value), to: Cells

  @spec set_cell_attr!(tr_input(), pos_or_range(), String.t(), any()) :: tr_input()
  defdelegate set_cell_attr!(tr, pos_or_range, attr_name, value), to: Cells

  @spec toggle_header(tr_input(), pos_or_range(), :row | :column | :cell) :: transform_result()
  defdelegate toggle_header(tr, pos_or_range, kind), to: Cells

  @spec toggle_header!(tr_input(), pos_or_range(), :row | :column | :cell) :: tr_input()
  defdelegate toggle_header!(tr, pos_or_range, kind), to: Cells

  @spec toggle_header_row(tr_input(), pos_or_range()) :: transform_result()
  defdelegate toggle_header_row(tr, pos_or_range), to: Cells

  @spec toggle_header_row!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate toggle_header_row!(tr, pos_or_range), to: Cells

  @spec toggle_header_column(tr_input(), pos_or_range()) :: transform_result()
  defdelegate toggle_header_column(tr, pos_or_range), to: Cells

  @spec toggle_header_column!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate toggle_header_column!(tr, pos_or_range), to: Cells

  @spec toggle_header_cell(tr_input(), pos_or_range()) :: transform_result()
  defdelegate toggle_header_cell(tr, pos_or_range), to: Cells

  @spec toggle_header_cell!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate toggle_header_cell!(tr, pos_or_range), to: Cells

  @spec create_table(ModelSchema.t(), pos_integer(), pos_integer()) :: Node.t()
  defdelegate create_table(schema, rows, cols), to: Cells

  @spec create_table(ModelSchema.t(), pos_integer(), pos_integer(), keyword()) :: Node.t()
  defdelegate create_table(schema, rows, cols, opts), to: Cells
end
