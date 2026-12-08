defmodule ProsemirrorEx.Tables.RowCol do
  @moduledoc """
  Row and column manipulation transforms for `ProsemirrorEx.Tables`, ported
  from `prosemirror-tables`:

  - `add_row_before/2`, `add_row_after/2`, `delete_row/2`
  - `add_column_before/2`, `add_column_after/2`, `delete_column/2`

  All commands accept a document-level `pos` (either directly before a cell or
  anywhere inside a cell) or a `{from_pos, to_pos}` tuple, and return
  `{:ok, updated_tr} | {:error, reason}` (with `!` variants raising
  `ProsemirrorEx.Transform.TransformError`).
  """

  alias ProsemirrorEx.Model.{Node, NodeType}
  alias ProsemirrorEx.Tables.Schema, as: TablesSchema
  alias ProsemirrorEx.Tables.{TableMap, Util}
  alias ProsemirrorEx.Transform
  alias ProsemirrorEx.Transform.Mapping

  @type pos_or_range :: integer() | {integer(), integer()}
  @type tr_input :: Transform.t() | Transform.transform_like()
  @type transform_result :: {:ok, tr_input()} | {:error, term()}

  @doc "Add a new row before the row containing `pos_or_range`."
  @spec add_row_before(tr_input(), pos_or_range()) :: transform_result()
  def add_row_before(tr, pos_or_range) do
    with :ok <- Util.check_transform_like(tr),
         {:ok, ctx} <- Util.resolve_rect(tr.doc, pos_or_range) do
      Util.safe_run(fn -> add_row(tr, ctx, ctx.rect.top) end)
    end
  end

  @doc "Raising variant of `add_row_before/2`."
  @spec add_row_before!(tr_input(), pos_or_range()) :: tr_input()
  def add_row_before!(tr, pos_or_range),
    do: Util.unwrap_or_raise!(add_row_before(tr, pos_or_range))

  @doc "Add a new row after the row(s) covered by `pos_or_range`."
  @spec add_row_after(tr_input(), pos_or_range()) :: transform_result()
  def add_row_after(tr, pos_or_range) do
    with :ok <- Util.check_transform_like(tr),
         {:ok, ctx} <- Util.resolve_rect(tr.doc, pos_or_range) do
      Util.safe_run(fn -> add_row(tr, ctx, ctx.rect.bottom) end)
    end
  end

  @doc "Raising variant of `add_row_after/2`."
  @spec add_row_after!(tr_input(), pos_or_range()) :: tr_input()
  def add_row_after!(tr, pos_or_range), do: Util.unwrap_or_raise!(add_row_after(tr, pos_or_range))

  @doc """
  Delete the row(s) covered by `pos_or_range`.

  Returns `{:error, :cannot_delete_last_row}` when the table has only one row
  or the selection covers every row in the table.
  """
  @spec delete_row(tr_input(), pos_or_range()) :: transform_result()
  def delete_row(tr, pos_or_range) do
    with :ok <- Util.check_transform_like(tr),
         {:ok, ctx} <- Util.resolve_rect(tr.doc, pos_or_range) do
      if ctx.map.height <= 1 or (ctx.rect.top == 0 and ctx.rect.bottom == ctx.map.height) do
        {:error, :cannot_delete_last_row}
      else
        Util.safe_run(fn -> do_delete_rows(tr, ctx) end)
      end
    end
  end

  @doc "Raising variant of `delete_row/2`."
  @spec delete_row!(tr_input(), pos_or_range()) :: tr_input()
  def delete_row!(tr, pos_or_range), do: Util.unwrap_or_raise!(delete_row(tr, pos_or_range))

  @doc "Add a new column before the column containing `pos_or_range`."
  @spec add_column_before(tr_input(), pos_or_range()) :: transform_result()
  def add_column_before(tr, pos_or_range) do
    with :ok <- Util.check_transform_like(tr),
         {:ok, ctx} <- Util.resolve_rect(tr.doc, pos_or_range) do
      Util.safe_run(fn -> add_column(tr, ctx, ctx.rect.left) end)
    end
  end

  @doc "Raising variant of `add_column_before/2`."
  @spec add_column_before!(tr_input(), pos_or_range()) :: tr_input()
  def add_column_before!(tr, pos_or_range) do
    Util.unwrap_or_raise!(add_column_before(tr, pos_or_range))
  end

  @doc "Add a new column after the column(s) covered by `pos_or_range`."
  @spec add_column_after(tr_input(), pos_or_range()) :: transform_result()
  def add_column_after(tr, pos_or_range) do
    with :ok <- Util.check_transform_like(tr),
         {:ok, ctx} <- Util.resolve_rect(tr.doc, pos_or_range) do
      Util.safe_run(fn -> add_column(tr, ctx, ctx.rect.right) end)
    end
  end

  @doc "Raising variant of `add_column_after/2`."
  @spec add_column_after!(tr_input(), pos_or_range()) :: tr_input()
  def add_column_after!(tr, pos_or_range) do
    Util.unwrap_or_raise!(add_column_after(tr, pos_or_range))
  end

  @doc """
  Delete the column(s) covered by `pos_or_range`.

  Returns `{:error, :cannot_delete_last_column}` when the table has only one
  column or the selection covers every column in the table.
  """
  @spec delete_column(tr_input(), pos_or_range()) :: transform_result()
  def delete_column(tr, pos_or_range) do
    with :ok <- Util.check_transform_like(tr),
         {:ok, ctx} <- Util.resolve_rect(tr.doc, pos_or_range) do
      if ctx.map.width <= 1 or (ctx.rect.left == 0 and ctx.rect.right == ctx.map.width) do
        {:error, :cannot_delete_last_column}
      else
        Util.safe_run(fn -> do_delete_columns(tr, ctx) end)
      end
    end
  end

  @doc "Raising variant of `delete_column/2`."
  @spec delete_column!(tr_input(), pos_or_range()) :: tr_input()
  def delete_column!(tr, pos_or_range), do: Util.unwrap_or_raise!(delete_column(tr, pos_or_range))

  # ── Private Row Operations ───────────────────────────────────────────

  defp add_row(tr, ctx, row) do
    types = TablesSchema.table_node_types(tr.doc.type.schema)

    if types["row"] == nil or types["cell"] == nil do
      {:error, :invalid_table_schema}
    else
      do_add_row(tr, ctx, row, types)
    end
  end

  defp do_add_row(tr, ctx, row, types) do
    %{map: map, table: table, table_start: table_start} = ctx
    row_insert_rel = row_insert_offset(table, row)
    ref_row = resolve_ref_row(map, table, row)

    with {:ok, next_tr, cells} <-
           build_row_cells(tr, map, table, table_start, row, ref_row, types) do
      new_row = NodeType.create(types["row"], nil, cells)
      {:ok, Transform.insert(next_tr, table_start + row_insert_rel, new_row)}
    end
  end

  defp resolve_ref_row(map, table, row) do
    ref = if row > 0, do: -1, else: 0

    if Util.header_row?(map, table, row + ref) do
      if row == 0 or row == map.height, do: nil, else: 0
    else
      ref
    end
  end

  defp build_row_cells(tr, map, table, table_start, row, ref_row, types) do
    row_ctx = %{
      map: map,
      table: table,
      table_start: table_start,
      row: row,
      ref_row: ref_row,
      types: types
    }

    build_row_cells_loop(tr, row_ctx, 0, [])
  end

  defp build_row_cells_loop(tr, %{map: %TableMap{width: width}}, col, acc) when col >= width do
    {:ok, tr, Enum.reverse(acc)}
  end

  defp build_row_cells_loop(tr, rctx, col, acc) do
    %{map: map, table: table, table_start: table_start, row: row, ref_row: ref_row, types: types} =
      rctx

    cur_pos = if row > 0 and row < map.height, do: TableMap.at(map, row, col), else: nil

    if cur_pos != nil and cur_pos == TableMap.at(map, row - 1, col) do
      cell = Node.node_at(table, cur_pos)
      new_rs = Util.normalize_span(cell.attrs, "rowspan") + 1
      next_tr = Transform.set_node_attribute(tr, table_start + cur_pos, "rowspan", new_rs)
      colspan = Util.normalize_span(cell.attrs, "colspan")
      build_row_cells_loop(next_tr, rctx, col + colspan, acc)
    else
      cell_type = pick_row_cell_type(map, table, row, col, ref_row, types)

      case NodeType.create_and_fill_with_lookup(cell_type, nil, nil, nil, tr.doc.type.schema) do
        %Node{} = cell ->
          build_row_cells_loop(tr, rctx, col + 1, [cell | acc])

        nil ->
          {:error, :cannot_create_cell}
      end
    end
  end

  defp pick_row_cell_type(map, table, row, col, ref_row, types) do
    if ref_row != nil and types["header_cell"] != nil do
      case TableMap.at(map, row + ref_row, col) do
        nil ->
          types["cell"]

        ref_pos ->
          if Util.table_role(Node.node_at(table, ref_pos)) == "header_cell" do
            types["header_cell"]
          else
            types["cell"]
          end
      end
    else
      types["cell"]
    end
  end

  defp row_insert_offset(table, row) do
    if row >= Node.child_count(table) do
      table.content.size
    else
      {row_start, _row_end} = Util.row_bounds(table, row)
      row_start
    end
  end

  defp do_delete_rows(tr, ctx) do
    Enum.reduce_while(
      (ctx.rect.bottom - 1)..ctx.rect.top//-1,
      {:ok, tr},
      fn row, {:ok, acc_tr} ->
        case delete_single_row(acc_tr, ctx.table_pos, ctx.table_start, row) do
          {:ok, next_tr} -> {:cont, {:ok, next_tr}}
          {:error, _} = err -> {:halt, err}
        end
      end
    )
  end

  defp delete_single_row(tr, table_pos, table_start, row) do
    cur_table = Node.node_at(tr.doc, table_pos)

    case TableMap.fetch(cur_table) do
      {:ok, cur_map} ->
        apply_delete_single_row(tr, cur_table, cur_map, table_start, row)

      {:error, _} = err ->
        err
    end
  end

  defp apply_delete_single_row(tr, cur_table, cur_map, table_start, row) do
    {row_start, row_end} = Util.row_bounds(cur_table, row)
    map_from = length(tr.steps)

    tr_after_del = Transform.delete(tr, table_start + row_start, table_start + row_end)

    del_ctx = %{
      cur_table: cur_table,
      cur_map: cur_map,
      table_start: table_start,
      map_from: map_from,
      row: row,
      schema: tr_after_del.doc.type.schema
    }

    {final_tr, _seen} =
      Enum.reduce(0..(cur_map.width - 1), {tr_after_del, MapSet.new()}, fn col, {acc_tr, seen} ->
        cell_rel = TableMap.at(cur_map, row, col)

        if cell_rel == nil or MapSet.member?(seen, cell_rel) do
          {acc_tr, seen}
        else
          next_tr = adjust_row_span_on_delete(acc_tr, del_ctx, col, cell_rel)
          {next_tr, MapSet.put(seen, cell_rel)}
        end
      end)

    {:ok, final_tr}
  end

  defp adjust_row_span_on_delete(tr, del_ctx, col, cell_rel) do
    %{
      cur_table: cur_table,
      cur_map: cur_map,
      table_start: table_start,
      map_from: map_from,
      row: row,
      schema: schema
    } = del_ctx

    cell = Node.node_at(cur_table, cell_rel)
    cur_rs = Util.normalize_span(cell.attrs, "rowspan")

    cond do
      row > 0 and cell_rel == TableMap.at(cur_map, row - 1, col) ->
        mapped_pos = Mapping.map(Mapping.slice(tr.mapping, map_from), table_start + cell_rel, 1)
        Transform.set_node_attribute(tr, mapped_pos, "rowspan", max(1, cur_rs - 1))

      row + 1 < cur_map.height and cell_rel == TableMap.at(cur_map, row + 1, col) ->
        new_attrs = Map.put(cell.attrs || %{}, "rowspan", max(1, cur_rs - 1))
        cell_type = Util.hydrate_type(cell.type, schema)
        new_cell = NodeType.create(cell_type, new_attrs, cell.content, cell.marks)
        insert_rel = TableMap.position_at(cur_map, row + 1, col, cur_table)

        mapped_insert =
          Mapping.map(Mapping.slice(tr.mapping, map_from), table_start + insert_rel, 1)

        Transform.insert(tr, mapped_insert, new_cell)

      true ->
        tr
    end
  end

  # ── Private Column Operations ────────────────────────────────────────

  defp add_column(tr, ctx, col) do
    types = TablesSchema.table_node_types(tr.doc.type.schema)

    if types["cell"] == nil do
      {:error, :invalid_table_schema}
    else
      do_add_column(tr, ctx, col, types)
    end
  end

  defp do_add_column(tr, ctx, col, types) do
    %{map: map, table: table, table_start: table_start} = ctx
    ref_col = resolve_ref_col(map, table, col)
    map_from = length(tr.steps)

    col_ctx = %{
      map: map,
      table: table,
      table_start: table_start,
      map_from: map_from,
      col: col,
      ref_col: ref_col,
      types: types
    }

    add_column_rows(tr, col_ctx, 0)
  end

  defp resolve_ref_col(map, table, col) do
    ref = if col > 0, do: -1, else: 0

    if Util.header_column?(map, table, col + ref) do
      if col == 0 or col == map.width, do: nil, else: 0
    else
      ref
    end
  end

  defp add_column_rows(tr, %{map: %TableMap{height: height}}, row) when row >= height do
    {:ok, tr}
  end

  defp add_column_rows(tr, cctx, row) do
    %{
      map: map,
      table: table,
      table_start: table_start,
      map_from: map_from,
      col: col,
      ref_col: ref_col,
      types: types
    } = cctx

    cur_pos = if col > 0 and col < map.width, do: TableMap.at(map, row, col), else: nil

    if cur_pos != nil and cur_pos == TableMap.at(map, row, col - 1) do
      cell = Node.node_at(table, cur_pos)
      cell_rect = TableMap.find_cell!(map, cur_pos)
      mapped_pos = Mapping.map(Mapping.slice(tr.mapping, map_from), table_start + cur_pos, 1)
      new_cs = Util.normalize_span(cell.attrs, "colspan") + 1
      next_tr = Transform.set_node_attribute(tr, mapped_pos, "colspan", new_cs)

      next_tr =
        case Map.get(cell.attrs || %{}, "colwidth") do
          widths when is_list(widths) ->
            new_cw = Util.add_col_span(widths, col - cell_rect.left, 0)
            Transform.set_node_attribute(next_tr, mapped_pos, "colwidth", new_cw)

          _ ->
            next_tr
        end

      rowspan = Util.normalize_span(cell.attrs, "rowspan")
      add_column_rows(next_tr, cctx, row + rowspan)
    else
      cell_type = pick_col_cell_type(map, table, row, col, ref_col, types)

      case NodeType.create_and_fill_with_lookup(cell_type, nil, nil, nil, tr.doc.type.schema) do
        %Node{} = new_cell ->
          insert_rel = TableMap.position_at(map, row, col, table)

          mapped_pos =
            Mapping.map(Mapping.slice(tr.mapping, map_from), table_start + insert_rel, 1)

          next_tr = Transform.insert(tr, mapped_pos, new_cell)
          add_column_rows(next_tr, cctx, row + 1)

        nil ->
          {:error, :cannot_create_cell}
      end
    end
  end

  defp pick_col_cell_type(map, table, row, col, ref_col, types) do
    if ref_col != nil and types["header_cell"] != nil do
      case TableMap.at(map, row, col + ref_col) do
        nil ->
          types["cell"]

        ref_pos ->
          if Util.table_role(Node.node_at(table, ref_pos)) == "header_cell" do
            types["header_cell"]
          else
            types["cell"]
          end
      end
    else
      types["cell"]
    end
  end

  defp do_delete_columns(tr, ctx) do
    Enum.reduce_while(
      (ctx.rect.right - 1)..ctx.rect.left//-1,
      {:ok, tr},
      fn col, {:ok, acc_tr} ->
        case delete_single_column(acc_tr, ctx.table_pos, ctx.table_start, col) do
          {:ok, next_tr} -> {:cont, {:ok, next_tr}}
          {:error, _} = err -> {:halt, err}
        end
      end
    )
  end

  defp delete_single_column(tr, table_pos, table_start, col) do
    cur_table = Node.node_at(tr.doc, table_pos)

    case TableMap.fetch(cur_table) do
      {:ok, cur_map} ->
        apply_delete_single_column(tr, cur_table, cur_map, table_start, col)

      {:error, _} = err ->
        err
    end
  end

  defp apply_delete_single_column(tr, cur_table, cur_map, table_start, col) do
    map_from = length(tr.steps)

    {final_tr, _seen} =
      Enum.reduce(0..(cur_map.height - 1), {tr, MapSet.new()}, fn row, {acc_tr, seen} ->
        cell_rel = TableMap.at(cur_map, row, col)

        if cell_rel == nil or MapSet.member?(seen, cell_rel) do
          {acc_tr, seen}
        else
          next_tr =
            shrink_or_delete_col_cell(
              acc_tr,
              cur_table,
              cur_map,
              table_start,
              map_from,
              col,
              cell_rel
            )

          {next_tr, MapSet.put(seen, cell_rel)}
        end
      end)

    {:ok, final_tr}
  end

  defp shrink_or_delete_col_cell(tr, cur_table, cur_map, table_start, map_from, col, cell_rel) do
    cell = Node.node_at(cur_table, cell_rel)
    cell_rect = TableMap.find_cell!(cur_map, cell_rel)
    mapped_pos = Mapping.map(Mapping.slice(tr.mapping, map_from), table_start + cell_rel, 1)
    colspan = Util.normalize_span(cell.attrs, "colspan")

    if colspan > 1 do
      next_tr = Transform.set_node_attribute(tr, mapped_pos, "colspan", colspan - 1)

      case Map.get(cell.attrs || %{}, "colwidth") do
        widths when is_list(widths) ->
          new_cw = Util.remove_col_span(widths, col - cell_rect.left)
          Transform.set_node_attribute(next_tr, mapped_pos, "colwidth", new_cw)

        _ ->
          next_tr
      end
    else
      Transform.delete(tr, mapped_pos, mapped_pos + Node.node_size(cell))
    end
  end
end
