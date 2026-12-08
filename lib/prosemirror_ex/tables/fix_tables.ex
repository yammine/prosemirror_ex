defmodule ProsemirrorEx.Tables.FixTables do
  @moduledoc """
  Table structure inspection and repair (`fix_tables/1-2`, `fix_table/3`),
  ported from `prosemirror-tables`.

  Repairs:
  - `:bad_span` (non-integer or `<= 0` `colspan` / `rowspan` attributes)
  - `:collision` (cells overlapping cells from earlier rows)
  - `:overlong_rowspan` (`rowspan` extending past the last row of the table)
  - `:colwidth_mismatch` (`colwidth` array length or element mismatch)
  - `:missing` (ragged rows missing trailing cells)
  """

  alias ProsemirrorEx.Model.{Node, NodeType}
  alias ProsemirrorEx.Tables.Schema, as: TablesSchema
  alias ProsemirrorEx.Tables.{TableMap, Util}
  alias ProsemirrorEx.Transform
  alias ProsemirrorEx.Transform.Mapping

  @type tr_input :: Transform.t() | Transform.transform_like()
  @type fix_result :: {:ok, tr_input()} | {:error, term()}

  @doc """
  Inspect all tables in `doc_or_tr` and apply steps to repair any structural
  problems (`:bad_span`, `:collision`, `:overlong_rowspan`, `:colwidth_mismatch`,
  `:missing`).

  Accepts either a `%Node{}` (wrapping it in `Transform.new(doc)`) or a
  transform-like struct/map. Valid documents return `{:ok, tr}` with `steps == []`.
  """
  @spec fix_tables(Node.t() | tr_input()) :: fix_result()
  def fix_tables(%Node{} = doc) do
    doc |> Transform.new() |> run_fix_tables()
  end

  def fix_tables(tr) do
    run_fix_tables(tr)
  end

  defp run_fix_tables(tr) do
    with :ok <- Util.check_transform_like(tr) do
      Util.safe_run(fn -> do_fix_tables(tr) end)
    end
  end

  @doc """
  Two-argument form supporting `fix_tables(tr, old_doc)` (matching
  `prosemirror-tables`' `fixTables(state, oldState)` convention) as well as
  `fix_tables(doc_or_tr, opts)`.
  """
  @spec fix_tables(Node.t() | tr_input(), Node.t() | keyword()) ::
          fix_result()
  def fix_tables(%Node{} = doc, opts) when is_list(opts) do
    Keyword.validate!(opts, [])
    fix_tables(doc)
  end

  def fix_tables(%Node{} = doc, %Node{} = _old_doc), do: fix_tables(doc)
  def fix_tables(tr, %Node{} = _old_doc), do: run_fix_tables(tr)

  def fix_tables(tr, opts) when is_list(opts) do
    Keyword.validate!(opts, [])
    run_fix_tables(tr)
  end

  def fix_tables(_doc_or_tr, opts) do
    raise ArgumentError, "Expected keyword options or %Node{}, got: #{inspect(opts)}"
  end

  @doc """
  Raising variant of `fix_tables/1`. Raises `ProsemirrorEx.Transform.TransformError`
  on failure.
  """
  @spec fix_tables!(Node.t() | tr_input()) :: tr_input()
  def fix_tables!(doc_or_tr) do
    Util.unwrap_or_raise!(fix_tables(doc_or_tr))
  end

  @doc """
  Raising variant of `fix_tables/2`. Raises `ProsemirrorEx.Transform.TransformError`
  on failure.
  """
  @spec fix_tables!(Node.t() | tr_input(), Node.t() | keyword() | map()) ::
          tr_input()
  def fix_tables!(doc_or_tr, second) do
    Util.unwrap_or_raise!(fix_tables(doc_or_tr, second))
  end

  @doc """
  Repair a single `table` node located at `table_pos` in `tr.doc`.
  """
  @spec fix_table(tr_input(), Node.t(), non_neg_integer()) :: fix_result()
  def fix_table(tr, %Node{} = _table, table_pos) when is_integer(table_pos) do
    with :ok <- Util.check_transform_like(tr) do
      Util.safe_run(fn ->
        case Node.node_at(tr.doc, table_pos) do
          %Node{} = cur_table ->
            max_passes = max(Node.child_count(cur_table) * 4, 8)
            fix_table_loop(tr, table_pos, max_passes)

          nil ->
            {:error, :invalid_position}
        end
      end)
    end
  end

  @doc """
  Raising variant of `fix_table/3`. Raises `ProsemirrorEx.Transform.TransformError`
  on failure.
  """
  @spec fix_table!(tr_input(), Node.t(), non_neg_integer()) :: tr_input()
  def fix_table!(tr, %Node{} = table, table_pos) do
    Util.unwrap_or_raise!(fix_table(tr, table, table_pos))
  end

  # ── Private Implementation ───────────────────────────────────────────

  defp do_fix_tables(tr) do
    table_positions = collect_table_positions(tr.doc)
    map_from = length(tr.steps)

    # Reverse order fixes inner/later tables before outer/earlier tables.
    Enum.reduce_while(Enum.reverse(table_positions), {:ok, tr}, fn orig_pos, {:ok, acc_tr} ->
      cur_pos = Mapping.map(Mapping.slice(acc_tr.mapping, map_from), orig_pos, 1)

      case Node.node_at(acc_tr.doc, cur_pos) do
        %Node{} = cur_table ->
          case fix_table(acc_tr, cur_table, cur_pos) do
            {:ok, next_tr} -> {:cont, {:ok, next_tr}}
            {:error, _} = err -> {:halt, err}
          end

        nil ->
          {:cont, {:ok, acc_tr}}
      end
    end)
  end

  defp collect_table_positions(doc) do
    Node.fold_descendants(doc, [], fn node, pos, _parent, _idx, acc ->
      if Util.table_role(node) == "table" do
        [pos | acc]
      else
        acc
      end
    end)
    |> Enum.reverse()
  end

  defp fix_table_loop(tr, _table_pos, 0), do: {:ok, tr}

  defp fix_table_loop(tr, table_pos, passes_left) do
    cur_table = Node.node_at(tr.doc, table_pos)

    case TableMap.fetch(cur_table) do
      {:error, _} = err ->
        err

      {:ok, %{problems: nil}} ->
        {:ok, tr}

      {:ok, %{problems: []}} ->
        {:ok, tr}

      {:ok, %TableMap{problems: problems} = map} ->
        case apply_fix_pass(tr, cur_table, table_pos, map, problems) do
          {:ok, next_tr, :continue} -> fix_table_loop(next_tr, table_pos, passes_left - 1)
          {:ok, next_tr, :done} -> {:ok, next_tr}
          {:error, _} = err -> err
        end
    end
  end

  defp apply_fix_pass(tr, cur_table, table_pos, map, problems) do
    bad_spans = Enum.filter(problems, &(&1.type == :bad_span))
    collisions = Enum.filter(problems, &(&1.type == :collision))

    cond do
      bad_spans != [] ->
        {:ok, fix_bad_spans(tr, table_pos + 1, bad_spans), :continue}

      collisions != [] ->
        {:ok, fix_collisions(tr, cur_table, table_pos + 1, map, collisions), :continue}

      true ->
        with {:ok, next_tr} <-
               fix_structural_problems(tr, cur_table, table_pos + 1, map, problems) do
          {:ok, next_tr, :continue}
        end
    end
  end

  defp fix_bad_spans(tr, table_start, bad_spans) do
    map_from = length(tr.steps)

    bad_spans
    |> Enum.group_by(& &1.pos, & &1.attr)
    |> Enum.sort_by(fn {pos, _attrs} -> pos end)
    |> Enum.reduce(tr, fn {cell_pos, attrs}, acc_tr ->
      mapped_pos = Mapping.map(Mapping.slice(acc_tr.mapping, map_from), table_start + cell_pos, 1)
      unique_attrs = Enum.uniq(attrs)

      case {unique_attrs, Node.node_at(acc_tr.doc, mapped_pos)} do
        {[single_attr], _node} ->
          Transform.set_node_attribute(acc_tr, mapped_pos, single_attr, 1)

        {multi_attrs, %Node{} = cell} ->
          fixed_attrs =
            Enum.reduce(multi_attrs, cell.attrs || %{}, fn attr, acc ->
              Map.put(acc, attr, 1)
            end)

          Transform.set_node_markup(acc_tr, mapped_pos, nil, fixed_attrs)

        _ ->
          acc_tr
      end
    end)
  end

  defp fix_collisions(tr, table, table_start, map, collisions) do
    map_from = length(tr.steps)

    # Group collisions by cell_pos, keeping the earliest colliding column.
    by_cell =
      Enum.reduce(collisions, %{}, fn prob, acc ->
        Map.update(acc, prob.pos, prob, fn existing ->
          if prob.col < existing.col, do: prob, else: existing
        end)
      end)

    by_cell
    |> Map.values()
    |> Enum.sort_by(& &1.pos, :desc)
    |> Enum.reduce(tr, fn prob, acc_tr ->
      mapped_pos = Mapping.map(Mapping.slice(acc_tr.mapping, map_from), table_start + prob.pos, 1)
      cell = Node.node_at(table, prob.pos)
      start_col = find_cell_start_col_in_row(map, prob.row, prob.pos)

      if start_col != nil and prob.col > start_col do
        new_cs = prob.col - start_col
        next_tr = Transform.set_node_attribute(acc_tr, mapped_pos, "colspan", new_cs)
        maybe_trim_colwidth(next_tr, mapped_pos, cell, new_cs)
      else
        Transform.delete(acc_tr, mapped_pos, mapped_pos + Node.node_size(cell))
      end
    end)
  end

  defp maybe_trim_colwidth(tr, mapped_pos, cell, new_cs) do
    case Map.get(cell.attrs || %{}, "colwidth") do
      widths when is_list(widths) and length(widths) != new_cs ->
        trimmed =
          case Enum.take(widths, new_cs) do
            list when length(list) == new_cs -> list
            _ -> nil
          end

        Transform.set_node_attribute(tr, mapped_pos, "colwidth", trimmed)

      _ ->
        tr
    end
  end

  defp find_cell_start_col_in_row(%TableMap{width: width} = map, row, cell_pos) do
    Enum.find(0..(width - 1), fn col -> TableMap.at(map, row, col) == cell_pos end)
  end

  defp fix_structural_problems(tr, cur_table, table_start, map, problems) do
    map_from = length(tr.steps)
    tr = fix_overlong_rowspans(tr, cur_table, table_start, map_from, problems)
    tr = fix_colwidth_mismatches(tr, table_start, map_from, problems)
    fix_missing_cells(tr, cur_table, table_start, map, map_from, problems)
  end

  defp fix_overlong_rowspans(tr, cur_table, table_start, map_from, problems) do
    problems
    |> Enum.filter(&(&1.type == :overlong_rowspan))
    |> Enum.reduce(tr, fn prob, acc_tr ->
      cell = Node.node_at(cur_table, prob.pos)
      cur_rs = Util.normalize_span(cell.attrs, "rowspan")
      new_rs = max(1, cur_rs - prob.n)
      mapped_pos = Mapping.map(Mapping.slice(acc_tr.mapping, map_from), table_start + prob.pos, 1)
      Transform.set_node_attribute(acc_tr, mapped_pos, "rowspan", new_rs)
    end)
  end

  defp fix_colwidth_mismatches(tr, table_start, map_from, problems) do
    problems
    |> Enum.filter(&(&1.type == :colwidth_mismatch))
    |> Enum.reduce(tr, fn prob, acc_tr ->
      mapped_pos = Mapping.map(Mapping.slice(acc_tr.mapping, map_from), table_start + prob.pos, 1)
      Transform.set_node_attribute(acc_tr, mapped_pos, "colwidth", nil)
    end)
  end

  defp fix_missing_cells(tr, cur_table, table_start, map, map_from, problems) do
    missing = Enum.filter(problems, &(&1.type == :missing))

    if missing == [] do
      {:ok, tr}
    else
      types = TablesSchema.table_node_types(tr.doc.type.schema)
      do_insert_missing_cells(tr, cur_table, table_start, map, map_from, missing, types)
    end
  end

  defp do_insert_missing_cells(tr, cur_table, table_start, map, map_from, missing, types) do
    Enum.reduce_while(missing, {:ok, tr}, fn prob, {:ok, acc_tr} ->
      cell_type =
        if present_header_row?(map, cur_table, prob.row) and types["header_cell"] != nil do
          types["header_cell"]
        else
          types["cell"]
        end

      case build_cells(cell_type, prob.n, acc_tr.doc.type.schema) do
        {:ok, cells} ->
          {_row_start, row_end} = Util.row_bounds(cur_table, prob.row)
          row_content_end = row_end - 1

          mapped_pos =
            Mapping.map(Mapping.slice(acc_tr.mapping, map_from), table_start + row_content_end, 1)

          {:cont, {:ok, Transform.insert(acc_tr, mapped_pos, cells)}}

        {:error, _} = err ->
          {:halt, err}
      end
    end)
  end

  defp present_header_row?(%TableMap{width: width} = map, table, row) when width > 0 do
    present =
      for col <- 0..(width - 1),
          rel_pos = TableMap.at(map, row, col),
          rel_pos != nil,
          do: Util.table_role(Node.node_at(table, rel_pos))

    present != [] and Enum.all?(present, &(&1 == "header_cell"))
  end

  defp present_header_row?(_map, _table, _row), do: false

  defp build_cells(nil, _count, _schema), do: {:error, :missing_cell_type}

  defp build_cells(%NodeType{} = cell_type, count, schema) do
    cells =
      Enum.reduce_while(1..count, [], fn _idx, acc ->
        case NodeType.create_and_fill_with_lookup(cell_type, nil, nil, nil, schema) do
          %Node{} = cell -> {:cont, [cell | acc]}
          nil -> {:halt, nil}
        end
      end)

    case cells do
      nil -> {:error, :cannot_create_cell}
      list -> {:ok, Enum.reverse(list)}
    end
  end
end
