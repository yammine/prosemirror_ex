defmodule ProsemirrorEx.Transform.Diff do
  @moduledoc """
  Computes a minimal, valid, invertible `ProsemirrorEx.Transform`
  that transforms one ProseMirror document into another within the same schema.

  Uses hierarchical block alignment, attribute/node-mark synchronization,
  UTF-16-safe inline Myers O(ND) diffing, mark reconciliation, and an
  atomic `ReplaceStep` fallback when structural constraints require it.
  """

  alias ProsemirrorEx.Changeset.Diff, as: MyersDiff

  alias ProsemirrorEx.Model.{
    CompareDeep,
    ContentMatch,
    Diff,
    Fragment,
    Mark,
    MarkType,
    Node,
    NodeType,
    Schema,
    Slice,
    Utf16
  }

  alias ProsemirrorEx.Transform

  alias ProsemirrorEx.Transform.{
    AddMarkStep,
    AddNodeMarkStep,
    AttrStep,
    DocAttrStep,
    RemoveMarkStep,
    RemoveNodeMarkStep,
    ReplaceStep,
    TransformError
  }

  @max_dp_cells 4096

  @doc """
  Compute a minimal, valid, invertible `ProsemirrorEx.Transform` from `doc_a`
  to `doc_b` within the same schema.

  Returns `{:ok, %ProsemirrorEx.Transform{}}` or `{:error, reason}`.
  """
  @spec diff(term(), term(), keyword()) :: {:ok, Transform.t()} | {:error, String.t()}
  def diff(doc_a, doc_b, opts \\ []) do
    {:ok, diff!(doc_a, doc_b, opts)}
  rescue
    e in [ArgumentError, TransformError] -> {:error, Exception.message(e)}
  end

  @doc """
  Compute a `ProsemirrorEx.Transform` from `doc_a` to `doc_b`.

  Raises `ArgumentError` if either argument is not a `%Node{}`, if schemas are
  missing or incompatible, if root node types differ, or if `opts` contains
  unknown keys.
  """
  @spec diff!(Node.t(), Node.t(), keyword()) :: Transform.t()
  def diff!(doc_a, doc_b, opts \\ []) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError, "Transform.diff!/3 expects a keyword list of options"
    end

    Keyword.validate!(opts, [])
    doc_b = validate_and_rebind_docs!(doc_a, doc_b)

    if Node.eq(doc_a, doc_b) do
      Transform.new(doc_a)
    else
      schema = doc_a.type.schema
      tr = Transform.new(doc_a)
      tr = sync_doc_attrs(tr, doc_a, doc_b)
      tr = diff_container_children(tr, doc_a, doc_b, 0, schema)

      if Node.eq(tr.doc, doc_b) do
        tr
      else
        fallback_doc_replace(doc_a, doc_b)
      end
    end
  end

  # ── Validation ──────────────────────────────────────────────────────

  defp validate_and_rebind_docs!(%Node{} = doc_a, %Node{} = doc_b) do
    schema_a = doc_a.type && Map.get(doc_a.type, :schema)
    schema_b = doc_b.type && Map.get(doc_b.type, :schema)

    cond do
      is_nil(schema_a) or is_nil(schema_b) ->
        raise ArgumentError, "Transform.diff/2 requires documents with non-nil schemas"

      doc_a.type.name != doc_b.type.name ->
        raise ArgumentError,
              "Transform.diff/2 root node types mismatch: #{doc_a.type.name} vs #{doc_b.type.name}"

      not schemas_compatible?(schema_a, schema_b) ->
        raise ArgumentError, "Transform.diff/2 documents belong to incompatible schemas"

      schema_a == schema_b ->
        doc_b

      true ->
        rebind_doc_to_schema!(schema_a, doc_b)
    end
  end

  defp validate_and_rebind_docs!(a, b) do
    raise ArgumentError,
          "Transform.diff/2 expects two %Node{} documents, got: #{inspect(a)} and #{inspect(b)}"
  end

  defp rebind_doc_to_schema!(schema_a, doc_b) do
    decode_schema = build_decode_schema(schema_a)

    case Node.decode(decode_schema, Node.to_json(doc_b)) do
      {:ok, rebound} ->
        rebound

      {:error, reason} ->
        raise ArgumentError, "Transform.diff/2 failed to rebind target document: #{reason}"
    end
  end

  defp build_decode_schema(%Schema{nodes: nodes, marks: marks, top_node_type: top} = schema) do
    hydrated_nodes =
      Map.new(nodes, fn {name, nt} ->
        {name, %{nt | schema: nt.schema || schema}}
      end)

    hydrated_marks =
      Map.new(marks, fn {name, mt} ->
        excluded =
          case {mt.excluded, mt.excluded_names} do
            {[], %MapSet{} = names} -> Enum.map(names, &Map.fetch!(marks, &1))
            _ -> mt.excluded
          end

        {name, %{mt | excluded: excluded}}
      end)

    hydrated_top =
      case top do
        %NodeType{name: name} -> Map.get(hydrated_nodes, name, top)
        _ -> top
      end

    %{schema | nodes: hydrated_nodes, marks: hydrated_marks, top_node_type: hydrated_top}
  end

  defp schemas_compatible?(schema, schema), do: true

  defp schemas_compatible?(
         %Schema{nodes: nodes_a, marks: marks_a, top_node_type: top_a},
         %Schema{nodes: nodes_b, marks: marks_b, top_node_type: top_b}
       ) do
    node_keys_a = nodes_a |> Map.keys() |> Enum.sort()
    node_keys_b = nodes_b |> Map.keys() |> Enum.sort()
    mark_keys_a = marks_a |> Map.keys() |> Enum.sort()
    mark_keys_b = marks_b |> Map.keys() |> Enum.sort()
    all_marks = MapSet.new(mark_keys_a)

    top_name(top_a) == top_name(top_b) and
      node_keys_a == node_keys_b and
      mark_keys_a == mark_keys_b and
      Enum.all?(node_keys_a, fn key ->
        node_types_compatible?(Map.fetch!(nodes_a, key), Map.fetch!(nodes_b, key), all_marks)
      end) and
      Enum.all?(mark_keys_a, fn key ->
        mark_types_compatible?(Map.fetch!(marks_a, key), Map.fetch!(marks_b, key), all_marks)
      end)
  end

  defp schemas_compatible?(_, _), do: false

  defp top_name(%NodeType{name: name}), do: name
  defp top_name(%{name: name}), do: name
  defp top_name(_), do: nil

  defp node_types_compatible?(type_a, type_b, all_marks) do
    type_a.is_block == type_b.is_block and
      type_a.is_leaf == type_b.is_leaf and
      type_a.is_inline == type_b.is_inline and
      type_a.inline_content == type_b.inline_content and
      type_a.has_required_attrs == type_b.has_required_attrs and
      attrs_compatible?(type_a.attrs, type_b.attrs) and
      allowed_mark_names(type_a, all_marks) == allowed_mark_names(type_b, all_marks) and
      content_matches_equivalent?(type_a.content_match, type_b.content_match)
  end

  defp mark_types_compatible?(mt_a, mt_b, all_marks) do
    attrs_compatible?(mt_a.attrs, mt_b.attrs) and
      mark_excluded_names(mt_a, all_marks) == mark_excluded_names(mt_b, all_marks)
  end

  defp attrs_compatible?(attrs_a, attrs_b) do
    a = attrs_a || %{}
    b = attrs_b || %{}
    keys_a = a |> Map.keys() |> Enum.sort()
    keys_b = b |> Map.keys() |> Enum.sort()

    keys_a == keys_b and
      Enum.all?(keys_a, fn key ->
        spec_a = Map.fetch!(a, key)
        spec_b = Map.fetch!(b, key)

        Map.get(spec_a, :has_default) == Map.get(spec_b, :has_default) and
          attr_validate_compatible?(Map.get(spec_a, :validate), Map.get(spec_b, :validate))
      end)
  end

  defp attr_validate_compatible?(v_a, v_b) when is_binary(v_a) and is_binary(v_b), do: v_a == v_b
  defp attr_validate_compatible?(nil, nil), do: true

  defp attr_validate_compatible?(v_a, v_b) when is_function(v_a, 1) and is_function(v_b, 1),
    do: true

  defp attr_validate_compatible?(_, _), do: false

  defp allowed_mark_names(%NodeType{mark_set: nil}, all_marks), do: all_marks
  defp allowed_mark_names(%NodeType{mark_set_names: %MapSet{} = names}, _all_marks), do: names

  defp allowed_mark_names(%NodeType{mark_set: mark_set}, _all_marks) when is_list(mark_set) do
    MapSet.new(mark_set, & &1.name)
  end

  defp mark_excluded_names(%MarkType{excluded_names: :all}, all_marks), do: all_marks
  defp mark_excluded_names(%MarkType{excluded_names: %MapSet{} = names}, _all_marks), do: names
  defp mark_excluded_names(%MarkType{excluded: :all}, all_marks), do: all_marks

  defp mark_excluded_names(%MarkType{excluded: excluded}, _all_marks) when is_list(excluded) do
    MapSet.new(excluded, & &1.name)
  end

  defp mark_excluded_names(%MarkType{excluded: nil, name: name}, _all_marks) do
    MapSet.new([name])
  end

  defp content_matches_equivalent?(nil, nil), do: true

  defp content_matches_equivalent?(%ContentMatch{} = cm_a, %ContentMatch{} = cm_b) do
    start_a = dfa_ref(cm_a)
    start_b = dfa_ref(cm_b)
    queue = :queue.from_list([{start_a, start_b}])
    visited = MapSet.new([{dfa_key(start_a), dfa_key(start_b)}])
    bfs_dfa_equiv(queue, visited, cm_a.states, cm_b.states)
  end

  defp content_matches_equivalent?(_, _), do: false

  defp dfa_ref(%ContentMatch{states: nil} = cm), do: {:manual, cm}
  defp dfa_ref(%ContentMatch{state_id: id}), do: {:state, id}

  defp dfa_key({:state, id}), do: id
  defp dfa_key({:manual, cm}), do: cm

  defp dfa_node_info({:state, id}, states) do
    state = Map.fetch!(states, id)

    edges =
      Map.new(state.edges, fn
        {%NodeType{name: name}, tid} -> {name, {:state, tid}}
        {name, tid} when is_binary(name) -> {name, {:state, tid}}
      end)

    {state.valid_end, edges}
  end

  defp dfa_node_info({:manual, %ContentMatch{valid_end: valid_end, next: next}}, _states) do
    edges = Map.new(next, fn {%NodeType{name: name}, next_cm} -> {name, {:manual, next_cm}} end)
    {valid_end, edges}
  end

  defp bfs_dfa_equiv(queue, visited, states_a, states_b) do
    case :queue.out(queue) do
      {:empty, _} ->
        true

      {{:value, {ref_a, ref_b}}, rest_queue} ->
        {valid_a, edges_a} = dfa_node_info(ref_a, states_a)
        {valid_b, edges_b} = dfa_node_info(ref_b, states_b)

        with true <- valid_a == valid_b and map_size(edges_a) == map_size(edges_b),
             {:ok, next_queue, next_visited} <-
               enqueue_edge_pairs(edges_a, edges_b, rest_queue, visited) do
          bfs_dfa_equiv(next_queue, next_visited, states_a, states_b)
        else
          _ -> false
        end
    end
  end

  defp enqueue_edge_pairs(edges_a, edges_b, queue, visited) do
    Enum.reduce_while(edges_a, {:ok, queue, visited}, fn {name, next_a}, {:ok, q, vis} ->
      case Map.fetch(edges_b, name) do
        {:ok, next_b} ->
          pair_key = {dfa_key(next_a), dfa_key(next_b)}

          if MapSet.member?(vis, pair_key) do
            {:cont, {:ok, q, vis}}
          else
            {:cont, {:ok, :queue.in({next_a, next_b}, q), MapSet.put(vis, pair_key)}}
          end

        :error ->
          {:halt, :mismatch}
      end
    end)
  end

  # ── Root attributes & fallback ──────────────────────────────────────

  defp sync_doc_attrs(tr, doc_a, doc_b) do
    attrs_a = doc_a.attrs || %{}
    attrs_b = doc_b.attrs || %{}

    if CompareDeep.compare(attrs_a, attrs_b) do
      tr
    else
      all_keys = (Map.keys(attrs_a) ++ Map.keys(attrs_b)) |> Enum.uniq()

      Enum.reduce(all_keys, tr, fn key, acc ->
        val_a = Map.get(attrs_a, key)
        val_b = Map.get(attrs_b, key)

        if CompareDeep.compare(val_a, val_b) do
          acc
        else
          {next_tr, _res} = Transform.maybe_step(acc, DocAttrStep.new(key, val_b))
          next_tr
        end
      end)
    end
  end

  defp fallback_doc_replace(doc_a, doc_b) do
    frag_a = doc_a.content || Fragment.empty()
    frag_b = doc_b.content || Fragment.empty()
    tr = Transform.new(doc_a) |> sync_doc_attrs(doc_a, doc_b)

    {from, to_a, to_b} = minimal_diff_range(frag_a, frag_b)
    slice = Slice.new(Fragment.cut(frag_b, from, to_b), 0, 0)
    step = ReplaceStep.new(from, to_a, slice)

    case Transform.maybe_step(tr, step) do
      {next_tr, %{failed: nil}} ->
        if Node.eq(next_tr.doc, doc_b), do: next_tr, else: full_replace(tr, doc_b)

      _ ->
        full_replace(tr, doc_b)
    end
  end

  defp full_replace(tr, doc_b) do
    frag_a = tr.doc.content || Fragment.empty()
    frag_b = doc_b.content || Fragment.empty()
    step = ReplaceStep.new(0, frag_a.size, Slice.new(frag_b, 0, 0))
    Transform.step(tr, step)
  end

  defp minimal_diff_range(frag_a, frag_b) do
    case Diff.find_diff_start(frag_a, frag_b) do
      nil ->
        {0, 0, 0}

      start ->
        %{a: end_a, b: end_b} = Diff.find_diff_end(frag_a, frag_b) || %{a: start, b: start}
        shift = max(0, max(start - end_a, start - end_b))
        {start, end_a + shift, end_b + shift}
    end
  end

  # ── Container diffing ───────────────────────────────────────────────

  defp diff_container_children(tr, node_a, node_b, base_pos, schema) do
    children_a = (node_a.content || Fragment.empty()).content
    children_b = (node_b.content || Fragment.empty()).content
    {prefix_size, mid_a, mid_b} = trim_child_edges(children_a, children_b)

    if mid_a == [] and mid_b == [] do
      tr
    else
      mid_pos = base_pos + prefix_size
      apply_container_middle(tr, mid_a, mid_b, mid_pos, schema)
    end
  end

  defp trim_child_edges(children_a, children_b) do
    {prefix_size, rem_a, rem_b} = trim_child_prefix(children_a, children_b, 0)
    {mid_a, mid_b} = trim_child_suffix(rem_a, rem_b)
    {prefix_size, mid_a, mid_b}
  end

  defp trim_child_prefix([a | ra], [b | rb], offset) do
    if Node.eq(a, b) do
      trim_child_prefix(ra, rb, offset + Node.node_size(a))
    else
      {offset, [a | ra], [b | rb]}
    end
  end

  defp trim_child_prefix(ra, rb, offset), do: {offset, ra, rb}

  defp trim_child_suffix(ra, rb) do
    {rev_a, rev_b} = strip_equal_head(Enum.reverse(ra), Enum.reverse(rb))
    {Enum.reverse(rev_a), Enum.reverse(rev_b)}
  end

  defp strip_equal_head([a | ra], [b | rb]) do
    if Node.eq(a, b), do: strip_equal_head(ra, rb), else: {[a | ra], [b | rb]}
  end

  defp strip_equal_head(ra, rb), do: {ra, rb}

  defp apply_container_middle(tr, mid_a, mid_b, mid_pos, schema) do
    total_a = children_size(mid_a)

    if mid_a == [] or mid_b == [] do
      slice = Slice.new(Fragment.from_array(mid_b), 0, 0)

      {next_tr, _res} =
        Transform.maybe_step(tr, ReplaceStep.new(mid_pos, mid_pos + total_a, slice))

      next_tr
    else
      hunks = build_child_hunks(mid_a, mid_b, mid_pos)
      apply_hunks_rtl(tr, Enum.reverse(hunks), mid_pos, total_a, mid_b, schema)
    end
  end

  defp apply_hunks_rtl(tr, rev_hunks, mid_pos, total_a, mid_b, schema) do
    snap = tr

    case apply_hunk_list(rev_hunks, tr, schema) do
      {:ok, next_tr} ->
        next_tr

      :fallback ->
        slice = Slice.new(Fragment.from_array(mid_b), 0, 0)

        {next_tr, _res} =
          Transform.maybe_step(snap, ReplaceStep.new(mid_pos, mid_pos + total_a, slice))

        next_tr
    end
  end

  defp apply_hunk_list([], tr, _schema), do: {:ok, tr}

  defp apply_hunk_list([hunk | rest], tr, schema) do
    case apply_single_hunk(hunk, tr, schema) do
      {:ok, next_tr} -> apply_hunk_list(rest, next_tr, schema)
      :error -> :fallback
    end
  end

  defp apply_single_hunk({:replace, pos, size_a, nodes_b}, tr, _schema) do
    slice = Slice.new(Fragment.from_array(nodes_b), 0, 0)

    case Transform.maybe_step(tr, ReplaceStep.new(pos, pos + size_a, slice)) do
      {next_tr, %{failed: nil}} -> {:ok, next_tr}
      _ -> :error
    end
  end

  defp apply_single_hunk({:matched, pos, child_a, child_b}, tr, schema) do
    if Node.eq(child_a, child_b) do
      {:ok, tr}
    else
      snap = tr
      next_tr = diff_matched_node(tr, child_a, child_b, pos, schema)
      updated = Node.node_at(next_tr.doc, pos)

      if updated != nil and Node.eq(updated, child_b) do
        {:ok, next_tr}
      else
        slice = Slice.new(Fragment.from(child_b), 0, 0)

        case Transform.maybe_step(
               snap,
               ReplaceStep.new(pos, pos + Node.node_size(child_a), slice)
             ) do
          {fallback_tr, %{failed: nil}} -> {:ok, fallback_tr}
          _ -> :error
        end
      end
    end
  end

  defp diff_matched_node(tr, child_a, child_b, pos, schema) do
    if child_a.type.name != child_b.type.name or Node.is_leaf(child_a) do
      replace_node_atomic(tr, pos, child_a, child_b)
    else
      tr =
        if Node.is_textblock(child_a) do
          diff_textblock(tr, child_a, child_b, pos, schema)
        else
          diff_container_children(tr, child_a, child_b, pos + 1, schema)
        end

      tr
      |> sync_node_marks(pos, child_a, child_b)
      |> sync_node_attrs(pos, child_a, child_b)
    end
  end

  defp replace_node_atomic(tr, pos, child_a, child_b) do
    slice = Slice.new(Fragment.from(child_b), 0, 0)

    {next_tr, _res} =
      Transform.maybe_step(tr, ReplaceStep.new(pos, pos + Node.node_size(child_a), slice))

    next_tr
  end

  defp sync_node_marks(tr, pos, child_a, child_b) do
    marks_a = child_a.marks || []
    marks_b = child_b.marks || []

    if Mark.same_set(marks_a, marks_b) do
      tr
    else
      tr =
        Enum.reduce(marks_a, tr, fn m, acc ->
          if Mark.is_in_set(m, marks_b),
            do: acc,
            else: maybe_apply(acc, RemoveNodeMarkStep.new(pos, m))
        end)

      Enum.reduce(marks_b, tr, fn m, acc ->
        if Mark.is_in_set(m, marks_a),
          do: acc,
          else: maybe_apply(acc, AddNodeMarkStep.new(pos, m))
      end)
    end
  end

  defp sync_node_attrs(tr, pos, child_a, child_b) do
    attrs_a = child_a.attrs || %{}
    attrs_b = child_b.attrs || %{}

    if CompareDeep.compare(attrs_a, attrs_b) do
      tr
    else
      all_keys = (Map.keys(attrs_a) ++ Map.keys(attrs_b)) |> Enum.uniq()

      Enum.reduce(all_keys, tr, fn key, acc ->
        val_a = Map.get(attrs_a, key)
        val_b = Map.get(attrs_b, key)

        if CompareDeep.compare(val_a, val_b) do
          acc
        else
          maybe_apply(acc, AttrStep.new(pos, key, val_b))
        end
      end)
    end
  end

  defp maybe_apply(tr, step) do
    {next_tr, _res} = Transform.maybe_step(tr, step)
    next_tr
  end

  # ── Block alignment (DP) ────────────────────────────────────────────

  defp build_child_hunks(mid_a, mid_b, base_pos) do
    pairs = align_children(mid_a, mid_b)
    compile_hunks(mid_a, mid_b, pairs, 0, 0, base_pos, [])
  end

  defp align_children(mid_a, mid_b) do
    len_a = length(mid_a)
    len_b = length(mid_b)

    if len_a * len_b > @max_dp_cells do
      []
    else
      dp_align(List.to_tuple(mid_a), List.to_tuple(mid_b), len_a, len_b)
    end
  end

  defp dp_align(a_tup, b_tup, n, m) do
    table = build_dp_table(0, n, m, a_tup, b_tup, %{})
    trace_dp_pairs(n, m, a_tup, b_tup, table, [])
  end

  defp build_dp_table(i, n, _m, _a_tup, _b_tup, table) when i >= n, do: table

  defp build_dp_table(i, n, m, a_tup, b_tup, table) do
    table = build_dp_row(i, 0, m, a_tup, b_tup, table)
    build_dp_table(i + 1, n, m, a_tup, b_tup, table)
  end

  defp build_dp_row(_i, j, m, _a_tup, _b_tup, table) when j >= m, do: table

  defp build_dp_row(i, j, m, a_tup, b_tup, table) do
    node_a = elem(a_tup, i)
    node_b = elem(b_tup, j)
    score = pair_similarity(node_a, node_b)

    diag = Map.get(table, {i, j}, 0) + score
    up = Map.get(table, {i, j + 1}, 0)
    left = Map.get(table, {i + 1, j}, 0)
    best = max(diag, max(up, left))

    build_dp_row(i, j + 1, m, a_tup, b_tup, Map.put(table, {i + 1, j + 1}, best))
  end

  defp trace_dp_pairs(0, _j, _a_tup, _b_tup, _table, acc), do: acc
  defp trace_dp_pairs(_i, 0, _a_tup, _b_tup, _table, acc), do: acc

  defp trace_dp_pairs(i, j, a_tup, b_tup, table, acc) do
    cur = Map.get(table, {i, j}, 0)
    up = Map.get(table, {i - 1, j}, 0)
    left = Map.get(table, {i, j - 1}, 0)
    node_a = elem(a_tup, i - 1)
    node_b = elem(b_tup, j - 1)
    score = pair_similarity(node_a, node_b)

    cond do
      score > 0 and cur == Map.get(table, {i - 1, j - 1}, 0) + score ->
        trace_dp_pairs(i - 1, j - 1, a_tup, b_tup, table, [{i - 1, j - 1} | acc])

      up >= left ->
        trace_dp_pairs(i - 1, j, a_tup, b_tup, table, acc)

      true ->
        trace_dp_pairs(i, j - 1, a_tup, b_tup, table, acc)
    end
  end

  defp pair_similarity(node_a, node_b) do
    cond do
      Node.eq(node_a, node_b) ->
        1000

      node_a.type.name == node_b.type.name and Node.is_textblock(node_a) ->
        text_a = Node.text_content(node_a)
        text_b = Node.text_content(node_b)
        common = Utf16.common_prefix(text_a, text_b) + Utf16.common_suffix(text_a, text_b)
        100 + min(common, 200)

      node_a.type.name == node_b.type.name ->
        80

      true ->
        0
    end
  end

  defp compile_hunks(mid_a, mid_b, [], ia, ib, pos, acc) do
    rem_a = Enum.drop(mid_a, ia)
    rem_b = Enum.drop(mid_b, ib)

    acc =
      if rem_a == [] and rem_b == [] do
        acc
      else
        [{:replace, pos, children_size(rem_a), rem_b} | acc]
      end

    Enum.reverse(acc)
  end

  defp compile_hunks(mid_a, mid_b, [{match_ia, match_ib} | rest], ia, ib, pos, acc) do
    gap_a = Enum.slice(mid_a, ia, match_ia - ia)
    gap_b = Enum.slice(mid_b, ib, match_ib - ib)
    gap_size_a = children_size(gap_a)

    acc =
      if gap_a == [] and gap_b == [] do
        acc
      else
        [{:replace, pos, gap_size_a, gap_b} | acc]
      end

    match_pos = pos + gap_size_a
    child_a = Enum.at(mid_a, match_ia)
    child_b = Enum.at(mid_b, match_ib)
    child_size_a = Node.node_size(child_a)

    acc = [{:matched, match_pos, child_a, child_b} | acc]
    compile_hunks(mid_a, mid_b, rest, match_ia + 1, match_ib + 1, match_pos + child_size_a, acc)
  end

  defp children_size(nodes) do
    Enum.reduce(nodes, 0, fn n, acc -> acc + Node.node_size(n) end)
  end

  # ── Textblock two-phase inline diff ─────────────────────────────────

  defp diff_textblock(tr, tb_a, tb_b, tb_pos, schema) do
    snap = tr
    content_start = tb_pos + 1

    tr = diff_inline_content(tr, tb_a, tb_b, content_start, schema)
    cur_tb = Node.node_at(tr.doc, tb_pos)

    if cur_tb != nil and cur_tb.type.name == tb_b.type.name do
      tr = reconcile_inline_marks(tr, cur_tb, tb_b, content_start)
      final_tb = Node.node_at(tr.doc, tb_pos)

      if final_tb != nil and
           Fragment.eq(final_tb.content || Fragment.empty(), tb_b.content || Fragment.empty()) do
        tr
      else
        replace_textblock_content(snap, tb_a, tb_b, content_start)
      end
    else
      replace_textblock_content(snap, tb_a, tb_b, content_start)
    end
  end

  defp replace_textblock_content(tr, tb_a, tb_b, content_start) do
    size_a = (tb_a.content || Fragment.empty()).size
    frag_b = tb_b.content || Fragment.empty()
    step = ReplaceStep.new(content_start, content_start + size_a, Slice.new(frag_b, 0, 0))
    maybe_apply(tr, step)
  end

  defp diff_inline_content(tr, tb_a, tb_b, content_start, schema) do
    tokens_a = tokenize_inline(tb_a.content || Fragment.empty())
    tokens_b = tokenize_inline(tb_b.content || Fragment.empty())
    ops = MyersDiff.myers_diff(tokens_a, tokens_b, &inline_token_content_eq?/2)
    hunks = group_inline_hunks(ops, 0, nil, [])

    Enum.reduce(Enum.reverse(hunks), tr, fn {from_u16, to_u16, ins_tokens}, acc ->
      frag = build_inline_fragment(ins_tokens, schema)
      slice = Slice.new(frag, 0, 0)
      step = ReplaceStep.new(content_start + from_u16, content_start + to_u16, slice)
      maybe_apply(acc, step)
    end)
  end

  defp tokenize_inline(%Fragment{content: children}) do
    Enum.flat_map(children, fn child ->
      if Node.is_text(child) do
        marks = child.marks || []

        child.text
        |> String.graphemes()
        |> Enum.map(fn g -> {:text, g, Utf16.length(g), marks} end)
      else
        {:leaf, child, Node.node_size(child), child.marks || []}
        |> List.wrap()
      end
    end)
  end

  defp inline_token_content_eq?({:text, g, _, _}, {:text, g, _, _}), do: true

  defp inline_token_content_eq?({:leaf, a, _, _}, {:leaf, b, _, _}) do
    a.type.name == b.type.name and CompareDeep.compare(a.attrs || %{}, b.attrs || %{})
  end

  defp inline_token_content_eq?(_, _), do: false

  defp inline_token_size({:text, _, len, _}), do: len
  defp inline_token_size({:leaf, _, len, _}), do: len

  defp group_inline_hunks([], _pos, nil, acc), do: Enum.reverse(acc)

  defp group_inline_hunks([], _pos, {from, to, rev_ins}, acc) do
    Enum.reverse([{from, to, Enum.reverse(rev_ins)} | acc])
  end

  defp group_inline_hunks([{:equal, tok_a, _tok_b} | rest], pos, current, acc) do
    len = inline_token_size(tok_a)

    acc =
      case current do
        nil -> acc
        {from, to, rev_ins} -> [{from, to, Enum.reverse(rev_ins)} | acc]
      end

    group_inline_hunks(rest, pos + len, nil, acc)
  end

  defp group_inline_hunks([{:delete, tok_a} | rest], pos, current, acc) do
    len = inline_token_size(tok_a)

    next_cur =
      case current do
        nil -> {pos, pos + len, []}
        {from, to, rev_ins} -> {from, to + len, rev_ins}
      end

    group_inline_hunks(rest, pos + len, next_cur, acc)
  end

  defp group_inline_hunks([{:insert, tok_b} | rest], pos, current, acc) do
    next_cur =
      case current do
        nil -> {pos, pos, [tok_b]}
        {from, to, rev_ins} -> {from, to, [tok_b | rev_ins]}
      end

    group_inline_hunks(rest, pos, next_cur, acc)
  end

  defp build_inline_fragment([], _schema), do: Fragment.empty()

  defp build_inline_fragment(tokens, schema) do
    nodes =
      tokens
      |> Enum.reduce([], fn tok, acc -> accumulate_inline_node(tok, acc, schema) end)
      |> Enum.reverse()
      |> Enum.map(fn
        {:text_acc, rev_chunks, marks} ->
          text = rev_chunks |> Enum.reverse() |> IO.iodata_to_binary()
          Schema.text(schema, text, marks)

        {:leaf_node, node} ->
          node
      end)

    Fragment.from_array(nodes)
  end

  defp accumulate_inline_node(
         {:text, g, _len, marks},
         [{:text_acc, chunks, prev_marks} | rest],
         _schema
       ) do
    if Mark.same_set(marks, prev_marks) do
      [{:text_acc, [g | chunks], prev_marks} | rest]
    else
      [{:text_acc, [g], marks}, {:text_acc, chunks, prev_marks} | rest]
    end
  end

  defp accumulate_inline_node({:text, g, _len, marks}, acc, _schema) do
    [{:text_acc, [g], marks} | acc]
  end

  defp accumulate_inline_node({:leaf, node, _len, _marks}, acc, _schema) do
    [{:leaf_node, node} | acc]
  end

  # ── Inline mark reconciliation ──────────────────────────────────────

  defp reconcile_inline_marks(tr, cur_tb, tb_b, content_start) do
    spans_a = inline_mark_spans(cur_tb.content || Fragment.empty(), 0, [])
    spans_b = inline_mark_spans(tb_b.content || Fragment.empty(), 0, [])
    {removals, additions} = collect_mark_diffs(spans_a, spans_b, [], [])

    tr =
      removals
      |> Enum.reverse()
      |> coalesce_mark_steps()
      |> Enum.reduce(tr, fn {from, to, mark}, acc ->
        maybe_apply(acc, RemoveMarkStep.new(content_start + from, content_start + to, mark))
      end)

    additions
    |> Enum.reverse()
    |> coalesce_mark_steps()
    |> Enum.reduce(tr, fn {from, to, mark}, acc ->
      maybe_apply(acc, AddMarkStep.new(content_start + from, content_start + to, mark))
    end)
  end

  defp inline_mark_spans(%Fragment{content: children}, pos, acc) do
    children
    |> Enum.reduce({pos, acc}, fn child, {cur_pos, list} ->
      len = Node.node_size(child)
      {cur_pos + len, [{cur_pos, cur_pos + len, child.marks || []} | list]}
    end)
    |> elem(1)
    |> Enum.reverse()
  end

  defp collect_mark_diffs([], _sb, rem_acc, add_acc), do: {rem_acc, add_acc}
  defp collect_mark_diffs(_sa, [], rem_acc, add_acc), do: {rem_acc, add_acc}

  defp collect_mark_diffs(
         [{sa, ea, ma} | ra] = list_a,
         [{sb, eb, mb} | rb] = list_b,
         rem_acc,
         add_acc
       ) do
    s = max(sa, sb)
    e = min(ea, eb)

    {rem_acc, add_acc} =
      if e > s and not Mark.same_set(ma, mb) do
        rems = for m <- ma, not Mark.is_in_set(m, mb), do: {s, e, m}
        adds = for m <- mb, not Mark.is_in_set(m, ma), do: {s, e, m}
        {Enum.reverse(rems, rem_acc), Enum.reverse(adds, add_acc)}
      else
        {rem_acc, add_acc}
      end

    cond do
      ea < eb -> collect_mark_diffs(ra, list_b, rem_acc, add_acc)
      eb < ea -> collect_mark_diffs(list_a, rb, rem_acc, add_acc)
      true -> collect_mark_diffs(ra, rb, rem_acc, add_acc)
    end
  end

  defp coalesce_mark_steps(entries) do
    entries
    |> Enum.reduce([], fn {from, to, mark}, acc ->
      merge_mark_entry(acc, from, to, mark, [])
    end)
    |> Enum.reverse()
  end

  defp merge_mark_entry([], from, to, mark, skipped) do
    [{from, to, mark} | Enum.reverse(skipped)]
  end

  defp merge_mark_entry([{p_from, p_to, p_mark} = head | rest], from, to, mark, skipped) do
    cond do
      p_to == from and Mark.eq(p_mark, mark) ->
        Enum.reverse(skipped, [{p_from, to, p_mark} | rest])

      p_to < from ->
        [{from, to, mark} | Enum.reverse(skipped, [head | rest])]

      true ->
        merge_mark_entry(rest, from, to, mark, [head | skipped])
    end
  end
end
