defmodule ProsemirrorEx.Tables.Util do
  @moduledoc """
  Internal position, selection-rect, role, and transformation helpers for
  `ProsemirrorEx.Tables`.
  """

  alias ProsemirrorEx.Model.{ContentMatch, Fragment, Node, NodeType, ResolvedPos, Schema, Utf16}
  alias ProsemirrorEx.Tables.Schema, as: TablesSchema
  alias ProsemirrorEx.Tables.TableMap
  alias ProsemirrorEx.Tables.TableMap.Rect
  alias ProsemirrorEx.Transform
  alias ProsemirrorEx.Transform.{Mapping, TransformError}

  @type cell_context :: %{
          table: Node.t(),
          table_start: non_neg_integer(),
          table_pos: non_neg_integer(),
          table_depth: non_neg_integer(),
          map: TableMap.t(),
          cell_rel_pos: non_neg_integer(),
          rect: Rect.t()
        }

  @doc """
  Check whether `tr` satisfies `Transform.transform_like()`.
  """
  @spec check_transform_like(term()) :: :ok | {:error, :invalid_transform}
  def check_transform_like(%{doc: %Node{}, steps: steps, docs: docs, mapping: %Mapping{}})
      when is_list(steps) and is_list(docs),
      do: :ok

  def check_transform_like(_), do: {:error, :invalid_transform}

  @doc """
  Return the table role (`"table"`, `"row"`, `"cell"`, `"header_cell"`, or `nil`)
  for a `Node` or `NodeType`.
  """
  @spec table_role(Node.t() | NodeType.t() | nil) :: String.t() | nil
  def table_role(%Node{type: %NodeType{} = type}), do: TablesSchema.role_for_type(type)
  def table_role(%NodeType{} = type), do: TablesSchema.role_for_type(type)
  def table_role(_), do: nil

  @doc """
  Return `true` when `node_or_type` is a table cell or table header cell.
  """
  @spec cell_type?(Node.t() | NodeType.t() | nil) :: boolean()
  def cell_type?(node_or_type), do: table_role(node_or_type) in ["cell", "header_cell"]

  @doc """
  Return `true` when `pos` (in `doc`) points directly at or inside a table cell.
  """
  @spec in_table?(Node.t(), integer()) :: boolean()
  def in_table?(%Node{} = doc, pos) do
    case resolve_cell_context(doc, pos) do
      {:ok, _ctx} -> true
      {:error, _} -> false
    end
  end

  @doc """
  Return `true` if `rpos` points directly before a cell node inside a `row`.
  """
  @spec points_at_cell?(ResolvedPos.t()) :: boolean()
  def points_at_cell?(%ResolvedPos{} = rpos) do
    table_role(ResolvedPos.parent(rpos)) == "row" and cell_type?(ResolvedPos.node_after(rpos))
  end

  @doc """
  Find the `ResolvedPos` directly before the innermost enclosing cell around
  `rpos`, or `nil` if `rpos` is not inside (or directly before) a cell.
  """
  @spec cell_around(ResolvedPos.t()) :: ResolvedPos.t() | nil
  def cell_around(%ResolvedPos{} = rpos) do
    if points_at_cell?(rpos) do
      rpos
    else
      find_enclosing_cell(rpos, rpos.depth)
    end
  end

  @doc """
  Safely resolve `pos` in `doc`, verifying bounds and UTF-16 surrogate alignment.
  """
  @spec safe_resolve(Node.t(), integer()) :: {:ok, ResolvedPos.t()} | {:error, :invalid_position}
  def safe_resolve(%Node{} = doc, pos) when is_integer(pos) do
    size = (doc.content || Fragment.empty()).size

    if pos >= 0 and pos <= size do
      rpos = Node.resolve(doc, pos)

      if valid_utf16_boundary?(rpos) do
        {:ok, rpos}
      else
        {:error, :invalid_position}
      end
    else
      {:error, :invalid_position}
    end
  end

  def safe_resolve(_doc, _pos), do: {:error, :invalid_position}

  @doc """
  Resolve a single document position into a full cell context map.
  """
  @spec resolve_cell_context(Node.t(), integer()) ::
          {:ok, cell_context()} | {:error, atom()}
  def resolve_cell_context(%Node{} = doc, pos) do
    with {:ok, rpos} <- safe_resolve(doc, pos),
         %ResolvedPos{} = cell_rpos <- cell_around(rpos) || {:error, :not_in_table},
         {:ok, table_ctx} <- extract_table_coords(cell_rpos),
         {:ok, map} <- TableMap.fetch(table_ctx.table) do
      cell_rel_pos = cell_rpos.pos - table_ctx.table_start

      case TableMap.find_cell(map, cell_rel_pos) do
        nil ->
          {:error, :invalid_table}

        rect ->
          {:ok,
           Map.merge(table_ctx, %{
             map: map,
             cell_rel_pos: cell_rel_pos,
             rect: rect
           })}
      end
    end
  end

  @doc """
  Resolve either a single `pos` or a `{from_pos, to_pos}` selection tuple
  into a cell context map whose `:rect` covers the selected cell(s).
  """
  @spec resolve_rect(Node.t(), integer() | {integer(), integer()}) ::
          {:ok, cell_context()} | {:error, atom()}
  def resolve_rect(%Node{} = doc, {from_pos, to_pos}) do
    with {:ok, ctx_a} <- resolve_cell_context(doc, from_pos),
         {:ok, ctx_b} <- resolve_cell_context(doc, to_pos) do
      if ctx_a.table_start == ctx_b.table_start do
        rect = TableMap.rect_between(ctx_a.map, ctx_a.cell_rel_pos, ctx_b.cell_rel_pos)
        {:ok, %{ctx_a | rect: rect}}
      else
        {:error, :different_tables}
      end
    end
  end

  def resolve_rect(%Node{} = doc, pos) when is_integer(pos) do
    resolve_cell_context(doc, pos)
  end

  def resolve_rect(_doc, _other), do: {:error, :invalid_position}

  @doc """
  Return `true` when every cell in row `row` of `table` is a `"header_cell"`.
  """
  @spec header_row?(TableMap.t(), Node.t(), non_neg_integer()) :: boolean()
  def header_row?(%TableMap{width: width, height: height} = map, %Node{} = table, row)
      when width > 0 and row >= 0 and row < height do
    Enum.all?(0..(width - 1), fn col ->
      case TableMap.at(map, row, col) do
        nil -> false
        rel_pos -> table_role(Node.node_at(table, rel_pos)) == "header_cell"
      end
    end)
  end

  def header_row?(_map, _table, _row), do: false

  @doc """
  Return `true` when every cell in column `col` of `table` is a `"header_cell"`.
  """
  @spec header_column?(TableMap.t(), Node.t(), non_neg_integer()) :: boolean()
  def header_column?(%TableMap{width: width, height: height} = map, %Node{} = table, col)
      when height > 0 and col >= 0 and col < width do
    Enum.all?(0..(height - 1), fn row ->
      case TableMap.at(map, row, col) do
        nil -> false
        rel_pos -> table_role(Node.node_at(table, rel_pos)) == "header_cell"
      end
    end)
  end

  def header_column?(_map, _table, _col), do: false

  @doc """
  Return `true` if a cell has no meaningful content (empty fragment or a single
  empty textblock).
  """
  @spec cell_empty?(Node.t()) :: boolean()
  def cell_empty?(%Node{} = cell) do
    content = cell.content || Fragment.empty()

    cond do
      content.size == 0 ->
        true

      Fragment.child_count(content) == 1 ->
        first = Fragment.first_child(content)
        first.type.is_textblock == true and (first.content || Fragment.empty()).size == 0

      true ->
        false
    end
  end

  @doc """
  Hydrate a `NodeType` whose `:schema` is `nil` from `fallback_schema`.
  """
  @spec hydrate_type(NodeType.t(), Schema.t() | nil) :: NodeType.t()
  def hydrate_type(%NodeType{schema: nil, name: name} = type, %Schema{nodes: nodes} = schema) do
    case Map.get(nodes, name) do
      %NodeType{schema: s} = hydrated when not is_nil(s) ->
        hydrated

      _ ->
        %{
          type
          | schema: schema,
            content_match: ContentMatch.with_schema(type.content_match, schema)
        }
    end
  end

  def hydrate_type(type, _schema), do: type

  @type tr_input :: Transform.t() | Transform.transform_like()

  @doc """
  Normalize a `"colspan"` or `"rowspan"` attribute from `attrs` into a positive
  integer (`>= 1`), defaulting any missing, non-integer, or non-positive value
  to `1`.
  """
  @spec normalize_span(map() | nil, String.t()) :: pos_integer()
  def normalize_span(attrs, key) when is_map(attrs) do
    case Map.get(attrs, key, 1) do
      v when is_integer(v) and v >= 1 -> v
      _ -> 1
    end
  end

  def normalize_span(_attrs, _key), do: 1

  @doc """
  Unwrap `{:ok, tr}` or raise `TransformError` on `{:error, reason}`.
  """
  @spec unwrap_or_raise!({:ok, tr_input()} | {:error, term()}) :: tr_input()
  def unwrap_or_raise!({:ok, tr}), do: tr

  def unwrap_or_raise!({:error, reason}) when is_binary(reason) do
    raise TransformError, message: "Table transform failed: #{reason}"
  end

  def unwrap_or_raise!({:error, reason}) do
    raise TransformError, message: "Table transform failed: #{inspect(reason)}"
  end

  @doc """
  Execute a zero-arity transform builder, catching `TransformError`,
  `ArgumentError`, or `:table_too_large` into `{:error, reason}` tuples.
  """
  @spec safe_run((-> {:ok, tr_input()} | {:error, term()})) ::
          {:ok, tr_input()} | {:error, term()}
  def safe_run(fun) when is_function(fun, 0) do
    fun.()
  rescue
    e in ArgumentError ->
      msg = Exception.message(e)

      if String.contains?(msg, "Table too large") do
        {:error, :table_too_large}
      else
        {:error, msg}
      end

    e in TransformError ->
      {:error, Exception.message(e)}
  catch
    :throw, :table_too_large -> {:error, :table_too_large}
    :throw, {:table_too_large, _} -> {:error, :table_too_large}
  end

  @doc """
  Compute the table-content-relative `{start, end}` offsets of row `target_row`.
  """
  @spec row_bounds(Node.t(), non_neg_integer()) :: {non_neg_integer(), non_neg_integer()}
  def row_bounds(%Node{} = table, target_row) do
    row_count = Node.child_count(table)

    if not is_integer(target_row) or target_row < 0 or target_row >= row_count do
      raise ArgumentError,
            "Row index #{inspect(target_row)} out of bounds for table with #{row_count} rows"
    end

    rows = (table.content || Fragment.empty()).content

    case rows
         |> Enum.with_index()
         |> Enum.reduce_while(0, fn {row_node, idx}, offset ->
           size = Node.node_size(row_node)

           if idx == target_row do
             {:halt, {:found, offset, offset + size}}
           else
             {:cont, offset + size}
           end
         end) do
      {:found, row_start, row_end} ->
        {row_start, row_end}

      _ ->
        raise ArgumentError, "Row index #{inspect(target_row)} out of bounds for table"
    end
  end

  @doc """
  Insert `value` into `list` at `index` if `list` is a list, otherwise return `nil`.
  """
  @spec add_col_span([number()] | nil, non_neg_integer(), number()) :: [number()] | nil
  def add_col_span(nil, _index, _value), do: nil

  def add_col_span(widths, index, value) when is_list(widths) do
    List.insert_at(widths, index, value)
  end

  @doc """
  Remove the element at `index` from `widths`, returning `nil` if the resulting
  list is empty or `widths` was `nil`.
  """
  @spec remove_col_span([number()] | nil, non_neg_integer()) :: [number()] | nil
  def remove_col_span(nil, _index), do: nil

  def remove_col_span(widths, index) when is_list(widths) do
    case List.delete_at(widths, index) do
      [] -> nil
      remaining -> remaining
    end
  end

  # ── Private Helpers ──────────────────────────────────────────────────

  defp find_enclosing_cell(_rpos, depth) when depth < 0, do: nil

  defp find_enclosing_cell(rpos, depth) do
    node = ResolvedPos.node(rpos, depth)

    if cell_type?(node) do
      doc = ResolvedPos.doc(rpos)
      Node.resolve(doc, ResolvedPos.before(rpos, depth))
    else
      find_enclosing_cell(rpos, depth - 1)
    end
  end

  defp extract_table_coords(%ResolvedPos{depth: depth} = cell_rpos) when depth >= 1 do
    row_node = ResolvedPos.node(cell_rpos, depth)
    table_depth = depth - 1
    table_node = ResolvedPos.node(cell_rpos, table_depth)

    if table_role(row_node) == "row" and table_role(table_node) == "table" do
      table_start = ResolvedPos.start(cell_rpos, table_depth)
      table_pos = if table_depth == 0, do: 0, else: ResolvedPos.before(cell_rpos, table_depth)

      {:ok,
       %{
         table: table_node,
         table_start: table_start,
         table_pos: table_pos,
         table_depth: table_depth
       }}
    else
      {:error, :not_in_table}
    end
  end

  defp extract_table_coords(_cell_rpos), do: {:error, :not_in_table}

  defp valid_utf16_boundary?(%ResolvedPos{} = rpos) do
    offset = ResolvedPos.text_offset(rpos)

    if offset == 0 do
      true
    else
      parent = ResolvedPos.parent(rpos)
      child = Node.child(parent, ResolvedPos.index(rpos))
      not Utf16.splits_surrogate?(child.text, offset)
    end
  end
end
