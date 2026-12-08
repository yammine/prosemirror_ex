defmodule ProsemirrorEx.Tables.Cells do
  @moduledoc """
  Cell-level operations (`merge_cells`, `split_cell`, `split_cell_with_type`,
  `set_cell_attr`, `toggle_header`, `toggle_header_row`, `toggle_header_column`,
  `toggle_header_cell`, and `create_table`) for `ProsemirrorEx.Tables`, ported
  from `prosemirror-tables`.
  """

  alias ProsemirrorEx.Model.{Fragment, Node, NodeType, ResolvedPos, Schema, Slice}
  alias ProsemirrorEx.Tables.Schema, as: TablesSchema
  alias ProsemirrorEx.Tables.{TableMap, Util}
  alias ProsemirrorEx.Transform
  alias ProsemirrorEx.Transform.Mapping

  @type pos_or_range :: integer() | {integer(), integer()}
  @type tr_input :: Transform.t() | Transform.transform_like()
  @type transform_result :: {:ok, tr_input()} | {:error, term()}
  @type cell_type_fn :: (map() -> NodeType.t())

  @doc """
  Merge the rectangular range of cells spanned by `pos_a` and `pos_b`.
  """
  @spec merge_cells(tr_input(), integer(), integer()) :: transform_result()
  def merge_cells(tr, pos_a, pos_b) do
    merge_cells(tr, {pos_a, pos_b})
  end

  @doc """
  Merge the rectangular range of cells covered by `pos_or_range` (`{from_pos, to_pos}`).
  """
  @spec merge_cells(tr_input(), pos_or_range()) :: transform_result()
  def merge_cells(tr, pos_or_range) do
    with :ok <- Util.check_transform_like(tr),
         {:ok, ctx} <- Util.resolve_rect(tr.doc, pos_or_range) do
      Util.safe_run(fn -> do_merge_cells(tr, ctx) end)
    end
  end

  @doc "Raising variant of `merge_cells/3`."
  @spec merge_cells!(tr_input(), integer(), integer()) ::
          tr_input()
  def merge_cells!(tr, pos_a, pos_b) do
    Util.unwrap_or_raise!(merge_cells(tr, pos_a, pos_b))
  end

  @doc "Raising variant of `merge_cells/2`."
  @spec merge_cells!(tr_input(), pos_or_range()) :: tr_input()
  def merge_cells!(tr, pos_or_range) do
    Util.unwrap_or_raise!(merge_cells(tr, pos_or_range))
  end

  @doc """
  Split a merged cell (with `colspan > 1` or `rowspan > 1`) into `1x1` cells.
  """
  @spec split_cell(tr_input(), pos_or_range()) :: transform_result()
  def split_cell(tr, pos_or_range) do
    split_cell_with_type(tr, pos_or_range, fn %{node: node} -> node.type end)
  end

  @doc "Raising variant of `split_cell/2`."
  @spec split_cell!(tr_input(), pos_or_range()) :: tr_input()
  def split_cell!(tr, pos_or_range), do: Util.unwrap_or_raise!(split_cell(tr, pos_or_range))

  @doc """
  Split a merged cell into `1x1` cells, selecting the `NodeType` for each newly
  created cell via `get_cell_type.(%{row: row, col: col, node: orig_cell})`.
  """
  @spec split_cell_with_type(tr_input(), pos_or_range(), cell_type_fn()) ::
          transform_result()
  def split_cell_with_type(tr, pos_or_range, get_cell_type) when is_function(get_cell_type, 1) do
    with :ok <- Util.check_transform_like(tr),
         {:ok, ctx} <- Util.resolve_rect(tr.doc, pos_or_range) do
      Util.safe_run(fn -> do_split_cell(tr, ctx, get_cell_type) end)
    end
  end

  @doc "Raising variant of `split_cell_with_type/3`."
  @spec split_cell_with_type!(tr_input(), pos_or_range(), cell_type_fn()) ::
          tr_input()
  def split_cell_with_type!(tr, pos_or_range, get_cell_type) do
    Util.unwrap_or_raise!(split_cell_with_type(tr, pos_or_range, get_cell_type))
  end

  @doc """
  Set attribute `attr_name` to `value` on all cells covered by `pos_or_range`.
  """
  @spec set_cell_attr(tr_input(), pos_or_range(), String.t(), any()) ::
          transform_result()
  def set_cell_attr(tr, pos_or_range, attr_name, value) when is_binary(attr_name) do
    with :ok <- Util.check_transform_like(tr),
         {:ok, ctx} <- Util.resolve_rect(tr.doc, pos_or_range) do
      Util.safe_run(fn -> do_set_cell_attr(tr, ctx, attr_name, value) end)
    end
  end

  def set_cell_attr(_tr, _pos_or_range, _attr_name, _value), do: {:error, :invalid_attr}

  @doc "Raising variant of `set_cell_attr/4`."
  @spec set_cell_attr!(tr_input(), pos_or_range(), String.t(), any()) ::
          tr_input()
  def set_cell_attr!(tr, pos_or_range, attr_name, value) do
    Util.unwrap_or_raise!(set_cell_attr(tr, pos_or_range, attr_name, value))
  end

  @doc """
  Toggle header state for `:row`, `:column`, or `:cell`.
  """
  @spec toggle_header(tr_input(), pos_or_range(), :row | :column | :cell) ::
          transform_result()
  def toggle_header(tr, pos_or_range, kind) when kind in [:row, :column, :cell] do
    with :ok <- Util.check_transform_like(tr),
         {:ok, ctx} <- Util.resolve_rect(tr.doc, pos_or_range) do
      types = TablesSchema.table_node_types(tr.doc.type.schema)

      if types["cell"] == nil or types["header_cell"] == nil do
        {:error, :missing_header_cell_type}
      else
        Util.safe_run(fn -> do_toggle_header(tr, ctx, kind, types) end)
      end
    end
  end

  def toggle_header(_tr, _pos_or_range, _kind), do: {:error, :invalid_header_kind}

  @doc "Raising variant of `toggle_header/3`."
  @spec toggle_header!(tr_input(), pos_or_range(), :row | :column | :cell) ::
          tr_input()
  def toggle_header!(tr, pos_or_range, kind) do
    Util.unwrap_or_raise!(toggle_header(tr, pos_or_range, kind))
  end

  @doc "Toggle header state on row 0 of the table containing `pos_or_range`."
  @spec toggle_header_row(tr_input(), pos_or_range()) :: transform_result()
  def toggle_header_row(tr, pos_or_range), do: toggle_header(tr, pos_or_range, :row)

  @doc "Raising variant of `toggle_header_row/2`."
  @spec toggle_header_row!(tr_input(), pos_or_range()) ::
          tr_input()
  def toggle_header_row!(tr, pos_or_range) do
    Util.unwrap_or_raise!(toggle_header_row(tr, pos_or_range))
  end

  @doc "Toggle header state on column 0 of the table containing `pos_or_range`."
  @spec toggle_header_column(tr_input(), pos_or_range()) :: transform_result()
  def toggle_header_column(tr, pos_or_range), do: toggle_header(tr, pos_or_range, :column)

  @doc "Raising variant of `toggle_header_column/2`."
  @spec toggle_header_column!(tr_input(), pos_or_range()) ::
          tr_input()
  def toggle_header_column!(tr, pos_or_range) do
    Util.unwrap_or_raise!(toggle_header_column(tr, pos_or_range))
  end

  @doc "Toggle header state on the cell(s) covered by `pos_or_range`."
  @spec toggle_header_cell(tr_input(), pos_or_range()) :: transform_result()
  def toggle_header_cell(tr, pos_or_range), do: toggle_header(tr, pos_or_range, :cell)

  @doc "Raising variant of `toggle_header_cell/2`."
  @spec toggle_header_cell!(tr_input(), pos_or_range()) ::
          tr_input()
  def toggle_header_cell!(tr, pos_or_range) do
    Util.unwrap_or_raise!(toggle_header_cell(tr, pos_or_range))
  end

  @doc """
  Build a valid `rows x cols` table node using `schema`.

  Options:
  - `:with_header_row` (`boolean()`, default `false`) — uses `header_cell` for row 0
  """
  @spec create_table(Schema.t(), pos_integer(), pos_integer(), keyword()) :: Node.t()
  def create_table(%Schema{} = schema, rows, cols, opts \\ [])
      when is_integer(rows) and rows > 0 and is_integer(cols) and cols > 0 and is_list(opts) do
    opts = Keyword.validate!(opts, with_header_row: false)
    types = TablesSchema.table_node_types(schema)
    with_header? = Keyword.fetch!(opts, :with_header_row)
    empty_cell = NodeType.create_and_fill_with_lookup(types["cell"], nil, nil, nil, schema)

    empty_header =
      if with_header? and types["header_cell"] != nil do
        NodeType.create_and_fill_with_lookup(types["header_cell"], nil, nil, nil, schema)
      else
        empty_cell
      end

    row_nodes =
      Enum.map(0..(rows - 1), fn r ->
        cell = if r == 0 and with_header?, do: empty_header, else: empty_cell
        NodeType.create(types["row"], nil, List.duplicate(cell, cols))
      end)

    NodeType.create(types["table"], nil, row_nodes)
  end

  # ── Private Merge ────────────────────────────────────────────────────

  defp do_merge_cells(tr, ctx) do
    %{map: map, rect: rect} = ctx
    cells = TableMap.cells_in_rect(map, rect)

    cond do
      length(cells) <= 1 ->
        {:error, :cannot_merge_single_cell}

      rect_has_nil_slot?(map, rect) ->
        {:error, :invalid_table}

      cells_overlap_rect?(map, cells, rect) ->
        {:error, :overlapping_cells}

      true ->
        apply_merge(tr, ctx, cells)
    end
  end

  defp rect_has_nil_slot?(map, rect) do
    Enum.any?(rect.top..(rect.bottom - 1), fn r ->
      Enum.any?(rect.left..(rect.right - 1), fn c ->
        TableMap.at(map, r, c) == nil
      end)
    end)
  end

  defp cells_overlap_rect?(map, cells, rect) do
    Enum.any?(cells, fn rel_pos ->
      c_rect = TableMap.find_cell!(map, rel_pos)

      c_rect.left < rect.left or c_rect.right > rect.right or
        c_rect.top < rect.top or c_rect.bottom > rect.bottom
    end)
  end

  defp apply_merge(tr, ctx, [first_rel | rest_rels]) do
    %{
      map: map,
      table: table,
      table_start: table_start,
      table_pos: table_pos,
      table_depth: table_depth,
      rect: rect
    } = ctx

    schema = tr.doc.type.schema
    first_cell = Node.node_at(table, first_rel)
    first_empty? = Util.cell_empty?(first_cell)
    extra_content = gather_extra_content(table, rest_rels)
    merged_fragment = compute_merged_fragment(first_cell, first_empty?, extra_content)
    first_type = Util.hydrate_type(first_cell.type, schema)

    if NodeType.valid_content(first_type, merged_fragment) do
      merged_cw = compute_merged_colwidth(map, table, rect)

      next_tr =
        rest_rels
        |> Enum.sort(:desc)
        |> Enum.reduce(tr, fn rel_pos, acc_tr ->
          cell = Node.node_at(table, rel_pos)

          Transform.delete(
            acc_tr,
            table_start + rel_pos,
            table_start + rel_pos + Node.node_size(cell)
          )
        end)

      next_tr =
        append_merged_content(
          next_tr,
          table_start + first_rel,
          first_cell,
          first_empty?,
          extra_content
        )

      first_abs = table_start + first_rel
      new_cs = rect.right - rect.left
      new_rs = rect.bottom - rect.top

      next_tr =
        next_tr
        |> Transform.set_node_attribute(first_abs, "colspan", new_cs)
        |> Transform.set_node_attribute(first_abs, "rowspan", new_rs)
        |> Transform.set_node_attribute(first_abs, "colwidth", merged_cw)

      if same_single_table?(tr.doc, next_tr.doc, table_pos, table_depth, Node.child_count(table)) do
        {:ok, next_tr}
      else
        {:error, :invalid_cell_content}
      end
    else
      {:error, :invalid_cell_content}
    end
  end

  defp compute_merged_fragment(first_cell, _first_empty?, %Fragment{size: 0}) do
    first_cell.content || Fragment.empty()
  end

  defp compute_merged_fragment(_first_cell, true, extra_content) do
    extra_content
  end

  defp compute_merged_fragment(first_cell, false, extra_content) do
    Fragment.append(first_cell.content || Fragment.empty(), extra_content)
  end

  defp same_single_table?(orig_doc, new_doc, _table_pos, 0, orig_row_count) do
    Util.table_role(new_doc) == "table" and
      Node.child_count(new_doc) == orig_row_count and
      Node.child_count(orig_doc) == orig_row_count
  end

  defp same_single_table?(orig_doc, new_doc, table_pos, _table_depth, orig_row_count) do
    orig_parent = ResolvedPos.parent(Node.resolve(orig_doc, table_pos))
    new_parent = ResolvedPos.parent(Node.resolve(new_doc, table_pos))
    new_table = Node.node_at(new_doc, table_pos)

    Node.child_count(new_parent) == Node.child_count(orig_parent) and
      new_table != nil and
      Util.table_role(new_table) == "table" and
      Node.child_count(new_table) == orig_row_count
  end

  defp gather_extra_content(table, rest_rels) do
    Enum.reduce(rest_rels, Fragment.empty(), fn rel_pos, acc ->
      cell = Node.node_at(table, rel_pos)

      if Util.cell_empty?(cell) do
        acc
      else
        Fragment.append(acc, cell.content || Fragment.empty())
      end
    end)
  end

  defp append_merged_content(tr, _first_abs, _first_cell, _first_empty?, %Fragment{size: 0}),
    do: tr

  defp append_merged_content(tr, first_abs, first_cell, true, extra_content) do
    start_pos = first_abs + 1
    end_pos = start_pos + (first_cell.content || Fragment.empty()).size
    Transform.replace(tr, start_pos, end_pos, Slice.new(extra_content, 0, 0))
  end

  defp append_merged_content(tr, first_abs, first_cell, false, extra_content) do
    end_pos = first_abs + 1 + (first_cell.content || Fragment.empty()).size
    Transform.insert(tr, end_pos, extra_content)
  end

  defp compute_merged_colwidth(map, table, rect) do
    Enum.reduce_while(rect.left..(rect.right - 1), [], fn col, acc ->
      rel_pos = TableMap.at(map, rect.top, col)
      prev_rel = if col > rect.left, do: TableMap.at(map, rect.top, col - 1), else: nil

      if col > rect.left and rel_pos == prev_rel do
        {:cont, acc}
      else
        cell = Node.node_at(table, rel_pos)

        case Map.get(cell.attrs || %{}, "colwidth") do
          widths when is_list(widths) -> {:cont, [widths | acc]}
          _ -> {:halt, nil}
        end
      end
    end)
    |> case do
      nil -> nil
      chunks -> chunks |> Enum.reverse() |> List.flatten()
    end
  end

  # ── Private Split ────────────────────────────────────────────────────

  defp do_split_cell(tr, ctx, get_cell_type) do
    %{map: map, table: table, rect: rect} = ctx
    cells = TableMap.cells_in_rect(map, rect)

    if length(cells) != 1 do
      {:error, :multiple_cells_selected}
    else
      [cell_rel] = cells
      cell = Node.node_at(table, cell_rel)
      cs = Util.normalize_span(cell.attrs, "colspan")
      rs = Util.normalize_span(cell.attrs, "rowspan")

      if cs <= 1 and rs <= 1 do
        {:error, :cannot_split_unspanned_cell}
      else
        apply_split_cell(tr, ctx, cell_rel, cell, get_cell_type)
      end
    end
  end

  defp apply_split_cell(tr, ctx, cell_rel, cell, get_cell_type) do
    %{map: map, table: table, table_start: table_start, table_pos: table_pos, table_depth: depth} =
      ctx

    cell_rect = TableMap.find_cell!(map, cell_rel)
    colwidth = Map.get(cell.attrs || %{}, "colwidth")
    first_cw = if is_list(colwidth) and colwidth != [], do: [hd(colwidth)], else: nil
    map_from = length(tr.steps)
    cell_abs = table_start + cell_rel

    next_tr =
      tr
      |> Transform.set_node_attribute(cell_abs, "colspan", 1)
      |> Transform.set_node_attribute(cell_abs, "rowspan", 1)
      |> Transform.set_node_attribute(cell_abs, "colwidth", first_cw)

    schema = next_tr.doc.type.schema

    split_ctx = %{
      map: map,
      table: table,
      table_start: table_start,
      map_from: map_from,
      cell_rel: cell_rel,
      cell: cell,
      cell_rect: cell_rect,
      colwidth: colwidth,
      schema: schema,
      get_cell_type: get_cell_type
    }

    with {:ok, split_tr} <-
           Enum.reduce_while(cell_rect.top..(cell_rect.bottom - 1), {:ok, next_tr}, fn row,
                                                                                       {:ok,
                                                                                        acc_tr} ->
             insert_split_row_cells(acc_tr, row, split_ctx)
           end) do
      if same_single_table?(tr.doc, split_tr.doc, table_pos, depth, Node.child_count(table)) do
        {:ok, split_tr}
      else
        {:error, :invalid_cell_type}
      end
    end
  end

  defp insert_split_row_cells(tr, row, sctx) do
    %{
      map: map,
      table: table,
      table_start: table_start,
      map_from: map_from,
      cell_rel: cell_rel,
      cell: cell,
      cell_rect: cell_rect,
      colwidth: colwidth,
      schema: schema,
      get_cell_type: get_cell_type
    } = sctx

    {insert_rel, start_col} =
      if row == cell_rect.top do
        {cell_rel + Node.node_size(cell), cell_rect.left + 1}
      else
        {TableMap.position_at(map, row, cell_rect.left, table), cell_rect.left}
      end

    if start_col >= cell_rect.right do
      {:cont, {:ok, tr}}
    else
      case build_split_cells(row, start_col, cell_rect, cell, colwidth, schema, get_cell_type) do
        {:ok, new_cells} ->
          mapped_pos =
            Mapping.map(Mapping.slice(tr.mapping, map_from), table_start + insert_rel, 1)

          {:cont, {:ok, Transform.insert(tr, mapped_pos, new_cells)}}

        {:error, _} = err ->
          {:halt, err}
      end
    end
  end

  defp build_split_cells(row, start_col, cell_rect, orig_cell, colwidth, schema, get_cell_type) do
    start_col..(cell_rect.right - 1)
    |> Enum.reduce_while({:ok, []}, fn col, {:ok, acc} ->
      raw_type = get_cell_type.(%{row: row, col: col, node: orig_cell})

      with {:ok, cell_type} <- validate_split_cell_type(raw_type, schema),
           cw_val = if(is_list(colwidth), do: Enum.at(colwidth, col - cell_rect.left), else: nil),
           attrs =
             Map.merge(orig_cell.attrs || %{}, %{
               "colspan" => 1,
               "rowspan" => 1,
               "colwidth" => if(cw_val, do: [cw_val], else: nil)
             }),
           %Node{} = created <-
             NodeType.create_and_fill_with_lookup(cell_type, attrs, nil, nil, schema) do
        {:cont, {:ok, [created | acc]}}
      else
        nil -> {:halt, {:error, :cannot_create_cell}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      {:error, _} = err -> err
    end
  end

  defp validate_split_cell_type(
         %NodeType{is_text: text?} = raw_type,
         %Schema{nodes: nodes} = schema
       )
       when text? != true do
    hydrated = Util.hydrate_type(raw_type, schema)

    case Map.get(nodes, hydrated.name) do
      %NodeType{} = schema_type ->
        if Util.cell_type?(schema_type) do
          {:ok, schema_type}
        else
          {:error, :invalid_cell_type}
        end

      nil ->
        {:error, :invalid_cell_type}
    end
  end

  defp validate_split_cell_type(_other, _schema), do: {:error, :invalid_cell_type}

  # ── Private Set Attr & Toggle Header ─────────────────────────────────

  defp do_set_cell_attr(tr, ctx, attr_name, value) do
    cells = TableMap.cells_in_rect(ctx.map, ctx.rect)

    next_tr =
      Enum.reduce(cells, tr, fn rel_pos, acc_tr ->
        cell = Node.node_at(ctx.table, rel_pos)

        if Map.get(cell.attrs || %{}, attr_name) == value do
          acc_tr
        else
          Transform.set_node_attribute(acc_tr, ctx.table_start + rel_pos, attr_name, value)
        end
      end)

    {:ok, next_tr}
  end

  defp do_toggle_header(tr, ctx, :cell, types) do
    cells = TableMap.cells_in_rect(ctx.map, ctx.rect)

    all_header? =
      Enum.all?(cells, fn rel_pos ->
        Util.table_role(Node.node_at(ctx.table, rel_pos)) == "header_cell"
      end)

    target_type = if all_header?, do: types["cell"], else: types["header_cell"]
    {:ok, convert_cells_type(tr, ctx.table, ctx.table_start, cells, target_type)}
  end

  defp do_toggle_header(tr, ctx, :row, types) do
    %{map: map, table: table, table_start: table_start} = ctx
    row_header? = Util.header_row?(map, table, 0)
    col_header? = Util.header_column?(map, table, 0)
    target_type = if row_header?, do: types["cell"], else: types["header_cell"]

    cells = TableMap.cells_in_rect(map, %{left: 0, top: 0, right: map.width, bottom: 1})
    corner_pos = TableMap.at(map, 0, 0)

    filtered =
      if row_header? and map.height > 1 and col_header? do
        Enum.reject(cells, &(&1 == corner_pos))
      else
        cells
      end

    {:ok, convert_cells_type(tr, table, table_start, filtered, target_type)}
  end

  defp do_toggle_header(tr, ctx, :column, types) do
    %{map: map, table: table, table_start: table_start} = ctx
    col_header? = Util.header_column?(map, table, 0)
    row_header? = Util.header_row?(map, table, 0)
    target_type = if col_header?, do: types["cell"], else: types["header_cell"]

    cells = TableMap.cells_in_rect(map, %{left: 0, top: 0, right: 1, bottom: map.height})
    corner_pos = TableMap.at(map, 0, 0)

    filtered =
      if col_header? and map.width > 1 and row_header? do
        Enum.reject(cells, &(&1 == corner_pos))
      else
        cells
      end

    {:ok, convert_cells_type(tr, table, table_start, filtered, target_type)}
  end

  defp convert_cells_type(tr, table, table_start, cell_rels, target_type) do
    map_from = length(tr.steps)

    Enum.reduce(cell_rels, tr, fn rel_pos, acc_tr ->
      cell = Node.node_at(table, rel_pos)

      if cell.type.name == target_type.name do
        acc_tr
      else
        mapped_pos =
          Mapping.map(Mapping.slice(acc_tr.mapping, map_from), table_start + rel_pos, 1)

        Transform.set_node_markup(acc_tr, mapped_pos, target_type, cell.attrs, cell.marks)
      end
    end)
  end
end
