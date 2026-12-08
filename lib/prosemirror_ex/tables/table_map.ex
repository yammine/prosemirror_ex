defmodule ProsemirrorEx.Tables.TableMap do
  @moduledoc """
  Grid representation of a ProseMirror table node, ported from
  `prosemirror-tables`' `TableMap`.

  A `TableMap` maps every `(row, col)` cell slot in a table to the
  table-content-relative offset of the cell occupying that slot, accounting for
  `colspan` and `rowspan`, and records any structural `:problems` found
  (`:bad_span`, `:overlong_rowspan`, `:colwidth_mismatch`, `:collision`,
  `:missing`).
  """

  alias ProsemirrorEx.Model.{Fragment, Node}

  # HTML5 colspan specification upper bound; prevents memory/CPU amplification
  # from untrusted cells with extreme colspan/rowspan values.
  @max_span 1_000
  @default_max_cells 10_000

  defmodule Rect do
    @moduledoc """
    Rectangular cell range within a `TableMap` (`left`, `top`, `right`, `bottom`),
    with exclusive `right` and `bottom` coordinates.
    """

    @enforce_keys [:left, :top, :right, :bottom]
    defstruct [:left, :top, :right, :bottom]

    @type t :: %__MODULE__{
            left: non_neg_integer(),
            top: non_neg_integer(),
            right: non_neg_integer(),
            bottom: non_neg_integer()
          }
  end

  defstruct width: 0, height: 0, map: [], problems: nil

  @type rect ::
          Rect.t()
          | %{
              left: integer(),
              top: integer(),
              right: integer(),
              bottom: integer()
            }

  @type problem ::
          %{
            type: :bad_span,
            row: non_neg_integer(),
            col: non_neg_integer(),
            pos: non_neg_integer(),
            attr: String.t(),
            value: term()
          }
          | %{type: :overlong_rowspan, pos: non_neg_integer(), n: pos_integer()}
          | %{
              type: :colwidth_mismatch,
              pos: non_neg_integer(),
              expected: pos_integer(),
              actual: term()
            }
          | %{
              type: :collision,
              row: non_neg_integer(),
              col: non_neg_integer(),
              pos: non_neg_integer()
            }
          | %{type: :missing, row: non_neg_integer(), n: pos_integer()}

  @type t :: %__MODULE__{
          width: non_neg_integer(),
          height: non_neg_integer(),
          map: [non_neg_integer() | nil],
          problems: [problem()] | nil
        }

  @doc """
  Compute the `TableMap` for a `table` node, returning `{:ok, map}` or
  `{:error, :table_too_large}` if the table grid exceeds `:max_cells`
  (default: `#{@default_max_cells}`).

  ## Options
  - `:max_cells` — positive integer cap on total grid cells (`width * height`,
    default: `#{@default_max_cells}`).
  """
  @spec fetch(Node.t(), keyword()) :: {:ok, t()} | {:error, :table_too_large}
  def fetch(%Node{} = table, opts \\ []) when is_list(opts) do
    opts = Keyword.validate!(opts, max_cells: @default_max_cells)
    max_cells = Keyword.fetch!(opts, :max_cells)

    unless is_integer(max_cells) and max_cells > 0 do
      raise ArgumentError,
            "Expected positive integer for :max_cells, got: #{inspect(max_cells)}"
    end

    height = Node.child_count(table)

    if height == 0 do
      {:ok, %__MODULE__{width: 0, height: 0, map: [], problems: nil}}
    else
      compute_non_empty(table, height, max_cells)
    end
  end

  @doc """
  Compute the `TableMap` for a `table` node.

  Raises `ArgumentError` if the computed grid exceeds the default cell cap
  (`#{@default_max_cells}`). Use `fetch/2` for non-raising error handling
  or to customize `:max_cells`.
  """
  @spec get(Node.t()) :: t()
  def get(%Node{} = table) do
    case fetch(table) do
      {:ok, map} ->
        map

      {:error, :table_too_large} ->
        raise ArgumentError,
              "Table too large: grid exceeds maximum cell limit (#{@default_max_cells})"
    end
  end

  @doc """
  Return the table-content-relative cell position at `(row, col)`, or `nil`
  if the slot is out of bounds or missing.
  """
  @spec at(t(), integer(), integer()) :: non_neg_integer() | nil
  def at(%__MODULE__{width: width, height: height, map: map}, row, col)
      when row >= 0 and row < height and col >= 0 and col < width do
    Enum.at(map, row * width + col)
  end

  def at(_map, _row, _col), do: nil

  @doc """
  Find the bounding `Rect` for the cell at table-content-relative `pos`,
  returning `nil` if `pos` is not found in the map.
  """
  @spec find_cell(t(), non_neg_integer()) :: Rect.t() | nil
  def find_cell(%__MODULE__{width: width, map: map}, pos) when width > 0 do
    bounds =
      map
      |> Enum.with_index()
      |> Enum.reduce(nil, fn
        {^pos, idx}, acc ->
          r = div(idx, width)
          c = rem(idx, width)
          merge_bounds(acc, r, c)

        _, acc ->
          acc
      end)

    case bounds do
      nil ->
        nil

      {min_r, min_c, max_r, max_c} ->
        %Rect{left: min_c, top: min_r, right: max_c + 1, bottom: max_r + 1}
    end
  end

  def find_cell(%__MODULE__{}, _pos), do: nil

  @doc """
  Same as `find_cell/2`, but raises `ArgumentError` if `pos` is not in the map.
  """
  @spec find_cell!(t(), non_neg_integer()) :: Rect.t()
  def find_cell!(%__MODULE__{} = map, pos) do
    case find_cell(map, pos) do
      nil -> raise ArgumentError, "No cell with offset #{inspect(pos)} found in table map"
      rect -> rect
    end
  end

  @doc """
  Compute the minimal `Rect` covering the cells at table-content-relative
  positions `pos_a` and `pos_b`.
  """
  @spec rect_between(t(), non_neg_integer(), non_neg_integer()) :: Rect.t()
  def rect_between(%__MODULE__{} = map, pos_a, pos_b) do
    rect_a = find_cell!(map, pos_a)
    rect_b = find_cell!(map, pos_b)

    %Rect{
      left: min(rect_a.left, rect_b.left),
      top: min(rect_a.top, rect_b.top),
      right: max(rect_a.right, rect_b.right),
      bottom: max(rect_a.bottom, rect_b.bottom)
    }
  end

  @doc """
  Return a deduplicated list of table-content-relative cell positions inside
  `rect` (accepts both `%Rect{}` and plain maps `%{left: _, top: _, right: _, bottom: _}`)
  in row-major order.
  """
  @spec cells_in_rect(t(), rect()) :: [non_neg_integer()]
  def cells_in_rect(
        %__MODULE__{width: width, height: height, map: map},
        %{left: left, top: top, right: right, bottom: bottom}
      ) do
    r_from = max(0, top)
    r_to = min(height, bottom) - 1
    c_from = max(0, left)
    c_to = min(width, right) - 1

    if r_from > r_to or c_from > c_to do
      []
    else
      collect_rect_cells(map, width, r_from, r_to, c_from, c_to)
    end
  end

  @doc """
  Return the starting column index (`0..width-1`) for the cell at `pos`.
  """
  @spec col_count(t(), non_neg_integer()) :: non_neg_integer()
  def col_count(%__MODULE__{} = map, pos) do
    find_cell!(map, pos).left
  end

  @doc """
  Return the table-content-relative position where the cell at `(row, col)`
  starts, or the end of `row`'s content if no cell starts at or after `col`
  in `row`.
  """
  @spec position_at(t(), non_neg_integer(), non_neg_integer(), Node.t()) :: non_neg_integer()
  def position_at(%__MODULE__{width: width, height: height} = map, row, col, %Node{} = table) do
    row_count = Node.child_count(table)

    if not is_integer(row) or row < 0 or row >= height or row >= row_count do
      raise ArgumentError,
            "Row index #{inspect(row)} out of bounds for table with height #{height} (row count #{row_count})"
    end

    {row_start, row_end} = row_content_bounds(table, row)

    found =
      if col < width do
        Enum.find_value(col..(width - 1), fn c ->
          cell_pos = at(map, row, c)

          if cell_pos != nil and cell_pos >= row_start and cell_pos < row_end do
            cell_pos
          else
            nil
          end
        end)
      else
        nil
      end

    found || row_end
  end

  @doc """
  Find the adjacent cell position from `pos` along `:horiz` or `:vert` in
  direction `dir` (`-1` or `1`), returning `nil` at table boundaries.
  """
  @spec next_cell(t(), non_neg_integer(), :horiz | :vert, integer()) :: non_neg_integer() | nil
  def next_cell(%__MODULE__{} = map, pos, axis, dir) when axis in [:horiz, :vert] do
    case find_cell(map, pos) do
      nil ->
        nil

      rect ->
        case axis do
          :horiz ->
            moved = if dir < 0, do: rect.left - 1, else: rect.right
            if moved < 0 or moved >= map.width, do: nil, else: at(map, rect.top, moved)

          :vert ->
            moved = if dir < 0, do: rect.top - 1, else: rect.bottom
            if moved < 0 or moved >= map.height, do: nil, else: at(map, moved, rect.left)
        end
    end
  end

  # ── Private Grid Builder ─────────────────────────────────────────────

  defp compute_non_empty(table, height, max_cells) do
    rows = (table.content || Fragment.empty()).content

    case scan_rows(rows, height, max_cells) do
      {:ok, grid, problems, max_col} ->
        width = if max_col >= 0, do: max_col + 1, else: 0

        if width * height > max_cells do
          {:error, :table_too_large}
        else
          {flat_map, final_probs} = build_flat_map(grid, width, height, problems)

          {:ok,
           %__MODULE__{
             width: width,
             height: height,
             map: flat_map,
             problems: if(final_probs == [], do: nil, else: Enum.reverse(final_probs))
           }}
        end

      {:error, :table_too_large} = err ->
        err
    end
  end

  defp scan_rows(rows, height, max_cells) do
    rows
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, %{}, [], -1, 0}, fn {row_node, r},
                                                   {:ok, grid_acc, prob_acc, max_c, row_off} ->
      case scan_row(row_node, r, {height, max_cells}, {grid_acc, prob_acc, max_c, row_off + 1}) do
        {:ok, next_grid, next_probs, next_max_c} ->
          {:cont, {:ok, next_grid, next_probs, next_max_c, row_off + Node.node_size(row_node)}}

        {:error, :table_too_large} = err ->
          {:halt, err}
      end
    end)
    |> case do
      {:ok, grid, problems, max_col, _row_offset} -> {:ok, grid, problems, max_col}
      {:error, :table_too_large} = err -> err
    end
  end

  defp scan_row(row_node, r, {height, max_cells}, {grid, problems, max_col, first_cell_pos}) do
    cells = (row_node.content || Fragment.empty()).content
    init_state = {grid, problems, max_col, 0, first_cell_pos}

    Enum.reduce_while(cells, {:ok, init_state}, fn cell, {:ok, state} ->
      case place_cell(cell, r, height, max_cells, state) do
        {:ok, next_state} -> {:cont, {:ok, next_state}}
        {:error, :table_too_large} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, {final_grid, final_probs, final_max_col, _col, _cell_pos}} ->
        {:ok, final_grid, final_probs, final_max_col}

      {:error, :table_too_large} = err ->
        err
    end
  end

  defp place_cell(cell, r, height, max_cells, {grid, probs, max_col, col, cell_pos}) do
    col = skip_occupied(grid, r, col)
    attrs = cell.attrs || %{}
    {cs, probs} = parse_span(Map.get(attrs, "colspan", 1), "colspan", r, col, cell_pos, probs)
    {rs, probs} = parse_span(Map.get(attrs, "rowspan", 1), "rowspan", r, col, cell_pos, probs)
    next_max = max(max_col, col + cs - 1)

    if (next_max + 1) * height > max_cells do
      {:error, :table_too_large}
    else
      {rs_eff, probs} =
        if r + rs > height do
          prob = %{type: :overlong_rowspan, pos: cell_pos, n: r + rs - height}
          {height - r, [prob | probs]}
        else
          {rs, probs}
        end

      probs = check_colwidth(Map.get(attrs, "colwidth"), cs, cell_pos, probs)
      {grid, probs} = fill_rect(grid, probs, r, col, rs_eff, cs, cell_pos)
      {:ok, {grid, probs, next_max, col + cs, cell_pos + Node.node_size(cell)}}
    end
  end

  defp skip_occupied(grid, r, col) do
    if Map.has_key?(grid, {r, col}) do
      skip_occupied(grid, r, col + 1)
    else
      col
    end
  end

  defp parse_span(val, _attr, _r, _col, _pos, probs)
       when is_integer(val) and val >= 1 and val <= @max_span do
    {val, probs}
  end

  defp parse_span(val, attr, r, col, pos, probs) do
    prob = %{type: :bad_span, row: r, col: col, pos: pos, attr: attr, value: val}
    {1, [prob | probs]}
  end

  defp check_colwidth(nil, _cs, _pos, probs), do: probs

  defp check_colwidth(widths, cs, pos, probs)
       when is_list(widths) and length(widths) == cs do
    if Enum.all?(widths, &(is_nil(&1) or (is_number(&1) and &1 >= 0))) do
      probs
    else
      [%{type: :colwidth_mismatch, pos: pos, expected: cs, actual: widths} | probs]
    end
  end

  defp check_colwidth(widths, cs, pos, probs) do
    [%{type: :colwidth_mismatch, pos: pos, expected: cs, actual: widths} | probs]
  end

  defp fill_rect(grid, probs, r, col, rs_eff, cs, cell_pos) do
    coords =
      for rr <- r..(r + rs_eff - 1),
          cc <- col..(col + cs - 1),
          do: {rr, cc}

    Enum.reduce(coords, {grid, probs}, fn {rr, cc}, {g, p} ->
      if Map.has_key?(g, {rr, cc}) do
        {g, [%{type: :collision, row: rr, col: cc, pos: cell_pos} | p]}
      else
        {Map.put(g, {rr, cc}, cell_pos), p}
      end
    end)
  end

  defp build_flat_map(_grid, 0, _height, problems), do: {[], problems}

  defp build_flat_map(grid, width, height, problems) do
    {rev_rows, final_probs} =
      Enum.reduce(0..(height - 1), {[], problems}, fn r, {rows_acc, prob_acc} ->
        {row_vals, missing} =
          Enum.reduce(0..(width - 1), {[], 0}, fn c, {vals, miss} ->
            case Map.get(grid, {r, c}) do
              nil -> {[nil | vals], miss + 1}
              pos -> {[pos | vals], miss}
            end
          end)

        next_probs =
          if missing > 0 do
            [%{type: :missing, row: r, n: missing} | prob_acc]
          else
            prob_acc
          end

        {[Enum.reverse(row_vals) | rows_acc], next_probs}
      end)

    flat = rev_rows |> Enum.reverse() |> List.flatten()
    {flat, final_probs}
  end

  defp merge_bounds(nil, r, c), do: {r, c, r, c}

  defp merge_bounds({min_r, min_c, max_r, max_c}, r, c) do
    {min(min_r, r), min(min_c, c), max(max_r, r), max(max_c, c)}
  end

  defp collect_rect_cells(map, width, r_from, r_to, c_from, c_to) do
    {rev_cells, _seen} =
      Enum.reduce(r_from..r_to, {[], MapSet.new()}, fn r, acc ->
        Enum.reduce(c_from..c_to, acc, fn c, {list, seen} ->
          case Enum.at(map, r * width + c) do
            nil ->
              {list, seen}

            pos ->
              if MapSet.member?(seen, pos) do
                {list, seen}
              else
                {[pos | list], MapSet.put(seen, pos)}
              end
          end
        end)
      end)

    Enum.reverse(rev_cells)
  end

  defp row_content_bounds(table, target_row) do
    rows = (table.content || Fragment.empty()).content

    case rows
         |> Enum.with_index()
         |> Enum.reduce_while(0, fn {row_node, idx}, offset ->
           if idx == target_row do
             row_start = offset + 1
             row_end = row_start + (row_node.content || Fragment.empty()).size
             {:halt, {:found, row_start, row_end}}
           else
             {:cont, offset + Node.node_size(row_node)}
           end
         end) do
      {:found, row_start, row_end} ->
        {row_start, row_end}

      _ ->
        raise ArgumentError, "Row index #{inspect(target_row)} out of bounds for table"
    end
  end
end
