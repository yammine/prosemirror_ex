defmodule ProsemirrorEx.Changeset.Diff do
  @moduledoc """
  UTF-16-safe Myers O(ND) sequence diff and fragment diff helpers used by
  `ProsemirrorEx.Changeset` and `ProsemirrorEx.Transform.Diff`.
  """

  alias ProsemirrorEx.Changeset.{Change, Span}
  alias ProsemirrorEx.Model.{Diff, Fragment, Mark, Node, Utf16}

  @type token ::
          {:open, Node.t(), non_neg_integer()}
          | {:close, String.t(), non_neg_integer()}
          | {:leaf, Node.t(), non_neg_integer()}
          | {:text, String.t(), non_neg_integer(), [term()]}

  @type diff_op :: {:equal, term(), term()} | {:delete, term()} | {:insert, term()}

  @max_myers_d 600

  @doc """
  Run Myers O(ND) diff over two lists `a` and `b` using optional equality function `eq_fn`.

  Returns a list of `{:equal, elem_a, elem_b}`, `{:delete, elem_a}`, or `{:insert, elem_b}`
  operations in forward order. Falls back cleanly to block replacement if edit distance
  exceeds `@max_myers_d`.
  """
  @spec myers_diff([term()], [term()], (term(), term() -> boolean())) :: [diff_op()]
  def myers_diff(a, b, eq_fn \\ &(&1 == &2)) when is_list(a) and is_list(b) do
    {prefix, mid_a, mid_b, suffix} = trim_common(a, b, eq_fn)
    mid_ops = diff_middle(mid_a, mid_b, eq_fn)
    prefix ++ mid_ops ++ suffix
  end

  defp trim_common(a, b, eq_fn) do
    {prefix_rev, rem_a, rem_b} = trim_prefix(a, b, eq_fn, [])
    {suffix, mid_a, mid_b} = trim_suffix(rem_a, rem_b, eq_fn)
    {Enum.reverse(prefix_rev), mid_a, mid_b, suffix}
  end

  defp trim_prefix([ha | ta], [hb | tb], eq_fn, acc) do
    if eq_fn.(ha, hb) do
      trim_prefix(ta, tb, eq_fn, [{:equal, ha, hb} | acc])
    else
      {acc, [ha | ta], [hb | tb]}
    end
  end

  defp trim_prefix(a, b, _eq_fn, acc), do: {acc, a, b}

  defp trim_suffix(a, b, eq_fn) do
    {suf_rev, rev_mid_a, rev_mid_b} = trim_prefix(Enum.reverse(a), Enum.reverse(b), eq_fn, [])
    {suf_rev, Enum.reverse(rev_mid_a), Enum.reverse(rev_mid_b)}
  end

  defp diff_middle([], [], _eq_fn), do: []
  defp diff_middle([], b, _eq_fn), do: Enum.map(b, &{:insert, &1})
  defp diff_middle(a, [], _eq_fn), do: Enum.map(a, &{:delete, &1})

  defp diff_middle(a, b, eq_fn) do
    a_tup = List.to_tuple(a)
    b_tup = List.to_tuple(b)
    n = tuple_size(a_tup)
    m = tuple_size(b_tup)
    max_d = min(n + m, @max_myers_d)
    ctx = {a_tup, b_tup, n, m, eq_fn}

    case run_myers(0, max_d, %{1 => 0}, [], ctx) do
      {:ok, d, final_x, final_y, trace} ->
        backtrack(d, final_x, final_y, trace, a_tup, b_tup, [])

      :too_far ->
        Enum.map(a, &{:delete, &1}) ++ Enum.map(b, &{:insert, &1})
    end
  end

  defp run_myers(d, max_d, _v, _trace, _ctx) when d > max_d, do: :too_far

  defp run_myers(d, max_d, v, trace, ctx) do
    case step_diagonals(-d, d, d, v, %{}, ctx) do
      {:done, x, y} -> {:ok, d, x, y, [v | trace]}
      {:cont, next_v} -> run_myers(d + 1, max_d, next_v, [v | trace], ctx)
    end
  end

  defp step_diagonals(k, max_k, _d, _prev_v, next_v, _ctx) when k > max_k do
    {:cont, next_v}
  end

  defp step_diagonals(k, max_k, d, prev_v, next_v, {a_tup, b_tup, n, m, eq_fn} = ctx) do
    x_start =
      if k == -d or (k != d and Map.get(prev_v, k - 1, -1) < Map.get(prev_v, k + 1, -1)) do
        Map.get(prev_v, k + 1, 0)
      else
        Map.get(prev_v, k - 1, 0) + 1
      end

    y_start = x_start - k
    {x, y} = advance_snake(a_tup, b_tup, x_start, y_start, n, m, eq_fn)

    if x == n and y == m do
      {:done, x, y}
    else
      step_diagonals(k + 2, max_k, d, prev_v, Map.put(next_v, k, x), ctx)
    end
  end

  defp advance_snake(a_tup, b_tup, x, y, n, m, eq_fn)
       when x < n and y < m and x >= 0 and y >= 0 do
    if eq_fn.(elem(a_tup, x), elem(b_tup, y)) do
      advance_snake(a_tup, b_tup, x + 1, y + 1, n, m, eq_fn)
    else
      {x, y}
    end
  end

  defp advance_snake(_a_tup, _b_tup, x, y, _n, _m, _eq_fn), do: {x, y}

  defp backtrack(0, x, y, _trace, a_tup, b_tup, acc) do
    prepend_snake(0, 0, x, y, a_tup, b_tup, acc)
  end

  defp backtrack(d, x, y, [prev_v | rest_trace], a_tup, b_tup, acc) do
    k = x - y

    down? = k == -d or (k != d and Map.get(prev_v, k - 1, -1) < Map.get(prev_v, k + 1, -1))
    prev_k = if down?, do: k + 1, else: k - 1
    prev_x = Map.get(prev_v, prev_k, 0)
    prev_y = prev_x - prev_k

    {x_mid, y_mid} = if down?, do: {prev_x, prev_y + 1}, else: {prev_x + 1, prev_y}

    acc = prepend_snake(x_mid, y_mid, x, y, a_tup, b_tup, acc)

    op =
      if down? do
        {:insert, elem(b_tup, prev_y)}
      else
        {:delete, elem(a_tup, prev_x)}
      end

    backtrack(d - 1, prev_x, prev_y, rest_trace, a_tup, b_tup, [op | acc])
  end

  defp prepend_snake(xs, ys, x, y, a_tup, b_tup, acc) when x > xs and y > ys do
    op = {:equal, elem(a_tup, x - 1), elem(b_tup, y - 1)}
    prepend_snake(xs, ys, x - 1, y - 1, a_tup, b_tup, [op | acc])
  end

  defp prepend_snake(_xs, _ys, _x, _y, _a_tup, _b_tup, acc), do: acc

  @doc """
  Compute a list of `Change` structs directly comparing two fragments or document nodes `a` and `b`.
  """
  @spec compute_diff(Fragment.t() | Node.t(), Fragment.t() | Node.t(), term()) :: [Change.t()]
  def compute_diff(%Node{content: frag_a}, %Node{content: frag_b}, data) do
    compute_diff(frag_a || Fragment.empty(), frag_b || Fragment.empty(), data)
  end

  def compute_diff(%Fragment{} = frag_a, %Fragment{} = frag_b, data) do
    case Diff.find_diff_start(frag_a, frag_b) do
      nil ->
        []

      start ->
        %{a: end_a, b: end_b} = Diff.find_diff_end(frag_a, frag_b) || %{a: start, b: start}

        # Shift both end positions together so neither crosses start while preserving end_b - end_a
        shift = max(0, max(start - end_a, start - end_b))
        end_a = end_a + shift
        end_b = end_b + shift

        tokens_a = tokenize_range(frag_a, start, end_a)
        tokens_b = tokenize_range(frag_b, start, end_b)

        ops = myers_diff(tokens_a, tokens_b, &tokens_equal?/2)
        ops_to_changes(ops, start, start, data)
    end
  end

  @doc false
  @spec tokenize_fragment(Fragment.t()) :: [token()]
  def tokenize_fragment(%Fragment{content: children}) do
    Enum.flat_map(children, &tokenize_node/1)
  end

  defp tokenize_range(%Fragment{content: children}, from, to) do
    if to <= from do
      []
    else
      children
      |> tokenize_range_nodes(0, from, to, [])
      |> Enum.reverse()
    end
  end

  defp tokenize_range_nodes([], _pos, _from, _to, acc), do: acc

  defp tokenize_range_nodes([child | rest], pos, from, to, acc) do
    size = Node.node_size(child)
    child_end = pos + size

    cond do
      pos >= to ->
        acc

      child_end <= from ->
        tokenize_range_nodes(rest, child_end, from, to, acc)

      Node.is_text(child) ->
        marks = child.marks || []
        slice_from = max(0, from - pos)
        slice_to = min(size, to - pos)
        sliced = Utf16.slice(child.text, slice_from, slice_to)

        acc =
          sliced
          |> String.graphemes()
          |> Enum.reduce(acc, fn g, a -> [{:text, g, Utf16.length(g), marks} | a] end)

        tokenize_range_nodes(rest, child_end, from, to, acc)

      Node.is_leaf(child) ->
        tokenize_range_nodes(rest, child_end, from, to, [{:leaf, child, size} | acc])

      true ->
        acc = if from <= pos, do: [{:open, child, 1} | acc], else: acc
        inner = (child.content || Fragment.empty()).content
        acc = tokenize_range_nodes(inner, pos + 1, from, to, acc)
        acc = if to >= child_end, do: [{:close, child.type.name, 1} | acc], else: acc
        tokenize_range_nodes(rest, child_end, from, to, acc)
    end
  end

  defp tokenize_node(%Node{text: text} = node) when is_binary(text) do
    marks = node.marks || []

    text
    |> String.graphemes()
    |> Enum.map(fn g -> {:text, g, Utf16.length(g), marks} end)
  end

  defp tokenize_node(%Node{} = node) do
    if Node.is_leaf(node) do
      [{:leaf, node, Node.node_size(node)}]
    else
      inner = tokenize_fragment(node.content || Fragment.empty())
      [{:open, node, 1}] ++ inner ++ [{:close, node.type.name, 1}]
    end
  end

  defp tokens_equal?({:text, g, _len_a, marks_a}, {:text, g, _len_b, marks_b}) do
    Mark.same_set(marks_a, marks_b)
  end

  defp tokens_equal?({:leaf, a, _}, {:leaf, b, _}), do: Node.eq(a, b)

  defp tokens_equal?({:open, a, _}, {:open, b, _}), do: Node.same_markup(a, b)
  defp tokens_equal?({:close, name, _}, {:close, name, _}), do: true
  defp tokens_equal?(_, _), do: false

  defp token_size({:text, _g, len, _marks}), do: len
  defp token_size({:leaf, _n, len}), do: len
  defp token_size({:open, _n, len}), do: len
  defp token_size({:close, _name, len}), do: len

  defp ops_to_changes(ops, pos_a, pos_b, data) do
    {rev_changes, current} =
      Enum.reduce(ops, {[], {:cursor, pos_a, pos_b}}, fn op, {acc, cur} ->
        handle_op(op, acc, cur, data)
      end)

    final_rev =
      case current do
        %Change{} = ch -> [ch | rev_changes]
        _ -> rev_changes
      end

    Enum.reverse(final_rev)
  end

  # Track coordinates cleanly via recursive pass with explicit pos_a/pos_b
  defp handle_op(op, acc, cur, data) do
    case op do
      {:equal, tok_a, tok_b} ->
        len_a = token_size(tok_a)
        len_b = token_size(tok_b)

        case cur do
          nil ->
            {acc, {:cursor, len_a, len_b}}

          {:cursor, pa, pb} ->
            {acc, {:cursor, pa + len_a, pb + len_b}}

          %Change{} = ch ->
            {[ch | acc], {:cursor, ch.to_a + len_a, ch.to_b + len_b}}
        end

      {:delete, tok_a} ->
        len_a = token_size(tok_a)

        case cur do
          nil ->
            {acc, Change.new(0, len_a, 0, 0, [Span.new(len_a, data)], [])}

          {:cursor, pa, pb} ->
            {acc, Change.new(pa, pa + len_a, pb, pb, [Span.new(len_a, data)], [])}

          %Change{} = ch ->
            del = Span.join(ch.deleted, [Span.new(len_a, data)])
            {acc, %{ch | to_a: ch.to_a + len_a, deleted: del}}
        end

      {:insert, tok_b} ->
        len_b = token_size(tok_b)

        case cur do
          nil ->
            {acc, Change.new(0, 0, 0, len_b, [], [Span.new(len_b, data)])}

          {:cursor, pa, pb} ->
            {acc, Change.new(pa, pa, pb, pb + len_b, [], [Span.new(len_b, data)])}

          %Change{} = ch ->
            ins = Span.join(ch.inserted, [Span.new(len_b, data)])
            {acc, %{ch | to_b: ch.to_b + len_b, inserted: ins}}
        end
    end
  end
end
