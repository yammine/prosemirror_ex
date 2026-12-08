defmodule ProsemirrorEx.Tables do
  @moduledoc """
  Server-side port of [`prosemirror-tables`](https://github.com/ProseMirror/prosemirror-tables)
  for `ProsemirrorEx`.

  Provides:
  - Schema helpers (`table_nodes/0-1`, `add_table_nodes/1-2`, `table_node_types/1`,
    `to_dom/0`, `parse_dom/0`, `dom_nodes/0`) supporting both snake_case
    (`"table_row"`, `"table_cell"`, `"table_header"`) and Tiptap camelCase
    (`naming: :camel_case`)
  - Table grid computation (`ProsemirrorEx.Tables.TableMap`)
  - Structural repair (`fix_tables/1-2`, `fix_tables!/1-2`, `fix_table/3`, `fix_table!/3`)
  - Pure server-side `ProsemirrorEx.Transform` commands returning
    `{:ok, tr} | {:error, reason}` (plus `!` variants raising
    `ProsemirrorEx.Transform.TransformError`):
    - Rows & columns: `add_row_before/2`, `add_row_after/2`, `delete_row/2`,
      `add_column_before/2`, `add_column_after/2`, `delete_column/2`
    - Cells & headers: `merge_cells/2-3`, `split_cell/2`,
      `split_cell_with_type/3`, `set_cell_attr/4`, `toggle_header/3`,
      `toggle_header_row/2`, `toggle_header_column/2`, `toggle_header_cell/2`,
      `create_table/3-4`

  ## Examples

      iex> alias ProsemirrorEx.{Tables, Transform}
      iex> alias ProsemirrorEx.Model.Schema
      iex> alias ProsemirrorEx.Schema.Tiptap
      iex> schema = Tiptap.full_schema()
      iex> table = Tables.create_table(schema, 2, 3, with_header_row: true)
      iex> doc = Schema.node(schema, "doc", nil, [table])
      iex> Tables.in_table?(doc, 4)
      true
      iex> {:ok, tr} = Tables.add_row_after(Transform.new(doc), 4)
      iex> Tables.TableMap.get(ProsemirrorEx.Model.Node.child(tr.doc, 0)).height
      3
  """

  alias ProsemirrorEx.Model.{Node, NodeType}
  alias ProsemirrorEx.Model.Schema, as: ModelSchema
  alias ProsemirrorEx.Tables.{Cells, FixTables, RowCol, Schema, Util}
  alias ProsemirrorEx.Transform

  @type schema_entry :: {String.t(), map()}
  @type options :: keyword() | map()
  @type pos_or_range :: integer() | {integer(), integer()}
  @type tr_input :: Transform.t() | Transform.transform_like()
  @type transform_result :: {:ok, tr_input()} | {:error, term()}
  @type cell_type_fn :: (map() -> NodeType.t())

  @doc """
  Return table node specifications with default options (`naming: :snake_case`).
  See `table_nodes/1` for supported options.
  """
  @spec table_nodes() :: [schema_entry()]
  defdelegate table_nodes(), to: Schema

  @doc """
  Return table node specifications as `[{name, spec}]` tuples.

  Accepted options (keyword list or map with snake_case atom keys):
  - `:table_group` — optional `"group"` string on `"table"` (default `nil`)
  - `:cell_content` — content expression for cells and headers (default `"block+"`)
  - `:cell_attributes` — map of extra attribute specs merged into cell attrs (default `%{}`)
  - `:dom` — when `true`, embeds `"toDOM"` and `"parseDOM"` in node specs (default `false`)
  - `:naming` — `:snake_case` (default) or `:camel_case` (for Tiptap schemas)
  """
  @spec table_nodes(options()) :: [schema_entry()]
  defdelegate table_nodes(opts), to: Schema

  @doc """
  Append table node specifications with default options to an existing node spec
  list or `OrderedMap`. See `add_table_nodes/2` for options.
  """
  @spec add_table_nodes(Enumerable.t()) :: [schema_entry()]
  defdelegate add_table_nodes(nodes), to: Schema

  @doc """
  Append table node specifications to an existing node spec list or `OrderedMap`,
  deduplicating by node name while keeping the latest definition.

  Accepts the same options as `table_nodes/1`.
  """
  @spec add_table_nodes(Enumerable.t(), options()) :: [schema_entry()]
  defdelegate add_table_nodes(nodes, opts), to: Schema

  @doc """
  Resolve the table role map (`%{"table" => ..., "row" => ..., "cell" => ...,
  "header_cell" => ...}`) from a compiled `ProsemirrorEx.Model.Schema`.
  """
  @spec table_node_types(ModelSchema.t()) :: %{String.t() => NodeType.t()}
  defdelegate table_node_types(schema), to: Schema

  @doc """
  Return `toDOM` serialization rules for table nodes.
  """
  @spec to_dom() :: %{nodes: %{String.t() => term()}, marks: %{}}
  defdelegate to_dom(), to: Schema

  @doc """
  Return `parseDOM` parsing rules for table nodes.
  """
  @spec parse_dom() :: %{nodes: %{String.t() => [map()]}, marks: %{}}
  defdelegate parse_dom(), to: Schema

  @doc """
  Return combined `%{"toDOM" => ..., "parseDOM" => ...}` DOM rule maps keyed by table node name.
  """
  @spec dom_nodes() :: %{String.t() => map()}
  defdelegate dom_nodes(), to: Schema

  @doc """
  Return `true` if UTF-16 position `pos` lies inside a table cell within `doc`.
  """
  @spec in_table?(Node.t(), integer()) :: boolean()
  defdelegate in_table?(doc, pos), to: Util

  @doc """
  Inspect all tables in `doc_or_tr` and repair structural inconsistencies
  (`:bad_span`, `:collision`, `:overlong_rowspan`, `:colwidth_mismatch`, `:missing`).

  Returns `{:ok, updated_tr}` (which may have zero steps if already valid) or
  `{:error, reason}`.
  """
  @spec fix_tables(Node.t() | tr_input()) :: transform_result()
  defdelegate fix_tables(doc_or_tr), to: FixTables

  @doc """
  Inspect and repair tables in `doc_or_tr`, optionally skipping tables unchanged
  from `old_doc` or passing options such as `max_cells:`.
  """
  @spec fix_tables(Node.t() | tr_input(), Node.t() | keyword() | map()) :: transform_result()
  defdelegate fix_tables(doc_or_tr, old_doc_or_opts), to: FixTables

  @doc """
  Raising variant of `fix_tables/1`. Raises `ProsemirrorEx.Transform.TransformError` on failure.
  """
  @spec fix_tables!(Node.t() | tr_input()) :: tr_input()
  defdelegate fix_tables!(doc_or_tr), to: FixTables

  @doc """
  Raising variant of `fix_tables/2`. Raises `ProsemirrorEx.Transform.TransformError` on failure.
  """
  @spec fix_tables!(Node.t() | tr_input(), Node.t() | keyword() | map()) :: tr_input()
  defdelegate fix_tables!(doc_or_tr, old_doc_or_opts), to: FixTables

  @doc """
  Repair a single `table` node located at document offset `table_pos` in `tr`.
  """
  @spec fix_table(tr_input(), Node.t(), non_neg_integer()) :: transform_result()
  defdelegate fix_table(tr, table, table_pos), to: FixTables

  @doc """
  Raising variant of `fix_table/3`. Raises `ProsemirrorEx.Transform.TransformError` on failure.
  """
  @spec fix_table!(tr_input(), Node.t(), non_neg_integer()) :: tr_input()
  defdelegate fix_table!(tr, table, table_pos), to: FixTables

  @doc """
  Insert a new table row directly before the row containing `pos_or_range`.
  """
  @spec add_row_before(tr_input(), pos_or_range()) :: transform_result()
  defdelegate add_row_before(tr, pos_or_range), to: RowCol

  @doc """
  Raising variant of `add_row_before/2`.
  """
  @spec add_row_before!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate add_row_before!(tr, pos_or_range), to: RowCol

  @doc """
  Insert a new table row directly after the row containing `pos_or_range`.
  """
  @spec add_row_after(tr_input(), pos_or_range()) :: transform_result()
  defdelegate add_row_after(tr, pos_or_range), to: RowCol

  @doc """
  Raising variant of `add_row_after/2`.
  """
  @spec add_row_after!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate add_row_after!(tr, pos_or_range), to: RowCol

  @doc """
  Delete the table row(s) covered by `pos_or_range` (or the whole table if all rows are deleted).
  """
  @spec delete_row(tr_input(), pos_or_range()) :: transform_result()
  defdelegate delete_row(tr, pos_or_range), to: RowCol

  @doc """
  Raising variant of `delete_row/2`.
  """
  @spec delete_row!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate delete_row!(tr, pos_or_range), to: RowCol

  @doc """
  Insert a new table column directly before the column containing `pos_or_range`.
  """
  @spec add_column_before(tr_input(), pos_or_range()) :: transform_result()
  defdelegate add_column_before(tr, pos_or_range), to: RowCol

  @doc """
  Raising variant of `add_column_before/2`.
  """
  @spec add_column_before!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate add_column_before!(tr, pos_or_range), to: RowCol

  @doc """
  Insert a new table column directly after the column containing `pos_or_range`.
  """
  @spec add_column_after(tr_input(), pos_or_range()) :: transform_result()
  defdelegate add_column_after(tr, pos_or_range), to: RowCol

  @doc """
  Raising variant of `add_column_after/2`.
  """
  @spec add_column_after!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate add_column_after!(tr, pos_or_range), to: RowCol

  @doc """
  Delete the table column(s) covered by `pos_or_range` (or the whole table if all columns are deleted).
  """
  @spec delete_column(tr_input(), pos_or_range()) :: transform_result()
  defdelegate delete_column(tr, pos_or_range), to: RowCol

  @doc """
  Raising variant of `delete_column/2`.
  """
  @spec delete_column!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate delete_column!(tr, pos_or_range), to: RowCol

  @doc """
  Merge the rectangular range of table cells covered by `pos_or_range` (a `{pos_a, pos_b}`
  tuple) into a single cell with combined `colspan`/`rowspan` and concatenated content.
  """
  @spec merge_cells(tr_input(), pos_or_range()) :: transform_result()
  defdelegate merge_cells(tr, pos_or_range), to: Cells

  @doc """
  Merge the rectangular range of table cells spanning `pos_a` through `pos_b`.
  """
  @spec merge_cells(tr_input(), integer(), integer()) :: transform_result()
  defdelegate merge_cells(tr, pos_a, pos_b), to: Cells

  @doc """
  Raising variant of `merge_cells/2`.
  """
  @spec merge_cells!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate merge_cells!(tr, pos_or_range), to: Cells

  @doc """
  Raising variant of `merge_cells/3`.
  """
  @spec merge_cells!(tr_input(), integer(), integer()) :: tr_input()
  defdelegate merge_cells!(tr, pos_a, pos_b), to: Cells

  @doc """
  Split a merged cell (`colspan > 1` or `rowspan > 1`) at `pos_or_range` back
  into individual 1×1 cells.
  """
  @spec split_cell(tr_input(), pos_or_range()) :: transform_result()
  defdelegate split_cell(tr, pos_or_range), to: Cells

  @doc """
  Raising variant of `split_cell/2`.
  """
  @spec split_cell!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate split_cell!(tr, pos_or_range), to: Cells

  @doc """
  Split a merged cell at `pos_or_range`, choosing the `NodeType` for each newly
  created cell by calling `get_cell_type.(%{row: r, col: c, node: cell})`.
  """
  @spec split_cell_with_type(tr_input(), pos_or_range(), cell_type_fn()) :: transform_result()
  defdelegate split_cell_with_type(tr, pos_or_range, get_cell_type), to: Cells

  @doc """
  Raising variant of `split_cell_with_type/3`.
  """
  @spec split_cell_with_type!(tr_input(), pos_or_range(), cell_type_fn()) :: tr_input()
  defdelegate split_cell_with_type!(tr, pos_or_range, get_cell_type), to: Cells

  @doc """
  Set attribute `attr_name` to `value` on every table cell covered by `pos_or_range`.
  """
  @spec set_cell_attr(tr_input(), pos_or_range(), String.t(), any()) :: transform_result()
  defdelegate set_cell_attr(tr, pos_or_range, attr_name, value), to: Cells

  @doc """
  Raising variant of `set_cell_attr/4`.
  """
  @spec set_cell_attr!(tr_input(), pos_or_range(), String.t(), any()) :: tr_input()
  defdelegate set_cell_attr!(tr, pos_or_range, attr_name, value), to: Cells

  @doc """
  Toggle header cell types for `:row` (first row), `:column` (first column),
  or `:cell` (selected cell(s)) around `pos_or_range`.
  """
  @spec toggle_header(tr_input(), pos_or_range(), :row | :column | :cell) :: transform_result()
  defdelegate toggle_header(tr, pos_or_range, kind), to: Cells

  @doc """
  Raising variant of `toggle_header/3`.
  """
  @spec toggle_header!(tr_input(), pos_or_range(), :row | :column | :cell) :: tr_input()
  defdelegate toggle_header!(tr, pos_or_range, kind), to: Cells

  @doc """
  Toggle the header row of the table containing `pos_or_range`.
  """
  @spec toggle_header_row(tr_input(), pos_or_range()) :: transform_result()
  defdelegate toggle_header_row(tr, pos_or_range), to: Cells

  @doc """
  Raising variant of `toggle_header_row/2`.
  """
  @spec toggle_header_row!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate toggle_header_row!(tr, pos_or_range), to: Cells

  @doc """
  Toggle the header column of the table containing `pos_or_range`.
  """
  @spec toggle_header_column(tr_input(), pos_or_range()) :: transform_result()
  defdelegate toggle_header_column(tr, pos_or_range), to: Cells

  @doc """
  Raising variant of `toggle_header_column/2`.
  """
  @spec toggle_header_column!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate toggle_header_column!(tr, pos_or_range), to: Cells

  @doc """
  Toggle header status on the specific cell(s) covered by `pos_or_range`.
  """
  @spec toggle_header_cell(tr_input(), pos_or_range()) :: transform_result()
  defdelegate toggle_header_cell(tr, pos_or_range), to: Cells

  @doc """
  Raising variant of `toggle_header_cell/2`.
  """
  @spec toggle_header_cell!(tr_input(), pos_or_range()) :: tr_input()
  defdelegate toggle_header_cell!(tr, pos_or_range), to: Cells

  @doc """
  Construct a valid `rows` × `cols` table `%ProsemirrorEx.Model.Node{}` for `schema`
  with default options. See `create_table/4`.
  """
  @spec create_table(ModelSchema.t(), pos_integer(), pos_integer()) :: Node.t()
  defdelegate create_table(schema, rows, cols), to: Cells

  @doc """
  Construct a valid `rows` × `cols` table `%ProsemirrorEx.Model.Node{}` for `schema`.

  Options:
  - `:with_header_row` — when `true` (default), fills row 0 with header cells
  """
  @spec create_table(ModelSchema.t(), pos_integer(), pos_integer(), keyword()) :: Node.t()
  defdelegate create_table(schema, rows, cols, opts), to: Cells
end
