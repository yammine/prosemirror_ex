defmodule ProsemirrorEx.Changeset do
  @moduledoc """
  Tracks document changes across multiple steps and authors, computing
  fine-grained deleted and inserted `ProsemirrorEx.Changeset.Span`s per
  `ProsemirrorEx.Changeset.Change`.

  Ports `ChangeSet` from `prosemirror-changeset`.
  """

  alias ProsemirrorEx.Changeset.{Change, Diff, Span}
  alias ProsemirrorEx.Model.{Fragment, Node, ResolvedPos}
  alias ProsemirrorEx.Transform.{Mapping, StepMap, Transform}

  defstruct [:doc, :combine, :default_data, changes: []]

  @type t :: %__MODULE__{
          doc: Node.t(),
          combine: Span.combine_fun(),
          default_data: term(),
          changes: [Change.t()]
        }

  @doc """
  Create a new `Changeset` anchored at `doc`.

  The optional second argument may be:
  - `nil` (default equality combining)
  - a 2-arity `combine` function `(data_a, data_b -> merged_data | nil | false)`
  - a keyword list with `:combine` and/or `:changes` / `:data`
  - any other term used as default metadata for steps without explicit data
  """
  @spec create(Node.t(), Span.combine_fun() | keyword() | term()) :: t()
  def create(%Node{} = doc, combine_or_opts \\ nil) do
    {combine, default_data, changes} = parse_create_opt(combine_or_opts)

    %__MODULE__{
      doc: doc,
      combine: combine,
      default_data: default_data,
      changes: changes
    }
  end

  @doc """
  Alias for `create/2`.
  """
  @spec new(Node.t(), Span.combine_fun() | keyword() | term()) :: t()
  def new(%Node{} = doc, combine_or_opts \\ nil), do: create(doc, combine_or_opts)

  defp parse_create_opt(nil), do: {nil, nil, []}
  defp parse_create_opt(fun) when is_function(fun, 2), do: {fun, nil, []}

  defp parse_create_opt(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      {
        Keyword.get(opts, :combine),
        Keyword.get(opts, :data),
        Keyword.get(opts, :changes, [])
      }
    else
      {nil, opts, []}
    end
  end

  defp parse_create_opt(other), do: {nil, other, []}

  @doc """
  Record all steps from a `Transform` into this `Changeset`, attributing each
  step map's ranges with `data` (or `changeset.default_data` when `data` is `nil`).
  """
  @spec add_steps(t(), Transform.t(), term()) :: t()
  def add_steps(%__MODULE__{} = cs, %Transform{} = tr, data \\ nil) do
    maps = Mapping.maps(tr.mapping)
    effective_data = if is_nil(data), do: cs.default_data, else: data
    step_data = List.duplicate(effective_data, length(maps))
    add_steps(cs, tr.doc, maps, step_data)
  end

  @doc """
  Add steps given `new_doc`, a list of `StepMap`s, and a parallel list (or single value)
  of `step_data` metadata per step map.
  """
  @spec add_steps(t(), Node.t(), [StepMap.t()], [term()] | term()) :: t()
  def add_steps(%__MODULE__{} = cs, %Node{} = new_doc, maps, step_data) when is_list(maps) do
    data_list = normalize_step_data(maps, step_data, cs.default_data)

    merged_changes =
      maps
      |> Enum.zip(data_list)
      |> Enum.reduce(cs.changes, fn {%StepMap{} = step_map, data}, acc_changes ->
        new_changes = changes_from_step_map(step_map, data)

        if new_changes == [] do
          acc_changes
        else
          Change.merge_changes(acc_changes, new_changes, cs.combine)
        end
      end)

    %{cs | doc: new_doc, changes: merged_changes}
  end

  defp normalize_step_data(maps, step_data, default) when is_list(step_data) do
    map_len = length(maps)
    data_len = length(step_data)

    cond do
      data_len == map_len -> step_data
      data_len > map_len -> Enum.take(step_data, map_len)
      true -> step_data ++ List.duplicate(default, map_len - data_len)
    end
  end

  defp normalize_step_data(maps, single_data, default) do
    val = if is_nil(single_data), do: default, else: single_data
    List.duplicate(val, length(maps))
  end

  defp changes_from_step_map(%StepMap{} = step_map, data) do
    StepMap.for_each(step_map, fn old_start, old_end, new_start, new_end ->
      if old_start == old_end and new_start == new_end do
        nil
      else
        del = if old_end > old_start, do: [Span.new(old_end - old_start, data)], else: []
        ins = if new_end > new_start, do: [Span.new(new_end - new_start, data)], else: []
        Change.new(old_start, old_end, new_start, new_end, del, ins)
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  Simplify a `Changeset` or list of `Change` structs relative to `doc`,
  merging adjacent same-author edits separated by small inline gaps (< 4 UTF-16 units)
  while preserving distinct-author boundaries and block boundaries.
  """
  @spec simplify_changes(t()) :: t()
  def simplify_changes(%__MODULE__{changes: changes, doc: doc, combine: combine} = cs) do
    %{cs | changes: simplify_changes(changes, doc, combine)}
  end

  @doc """
  Simplify a list of `Change` structs relative to `doc`.
  """
  @spec simplify_changes([Change.t()], Node.t(), Span.combine_fun()) :: [Change.t()]
  def simplify_changes(changes, %Node{} = doc, combine \\ nil) when is_list(changes) do
    do_simplify(changes, doc, combine, [])
  end

  @doc """
  Alias for `simplify_changes/1`.
  """
  @spec simplify(t()) :: t()
  def simplify(%__MODULE__{} = cs), do: simplify_changes(cs)

  defp do_simplify([], _doc, _combine, acc), do: Enum.reverse(acc)

  defp do_simplify([c | rest], doc, combine, []) do
    do_simplify(rest, doc, combine, [c])
  end

  defp do_simplify([next | rest], doc, combine, [prev | tail] = acc) do
    gap_a = next.from_a - prev.to_a
    gap_b = next.from_b - prev.to_b

    cond do
      gap_a == 0 and gap_b == 0 and compatible_changes?(prev, next, combine) ->
        merged = Change.merge(prev, next, combine)
        do_simplify(rest, doc, combine, [merged | tail])

      gap_a > 0 and gap_a == gap_b and gap_b < 4 and
          same_inline_block?(doc, prev.to_b, next.from_b) ->
        case compatible_gap_data(prev, next, combine) do
          {:ok, gap_data} ->
            gap_span = Span.new(gap_b, gap_data)

            merged =
              Change.new(
                prev.from_a,
                next.to_a,
                prev.from_b,
                next.to_b,
                Span.join(prev.deleted ++ [gap_span], next.deleted, combine),
                Span.join(prev.inserted ++ [gap_span], next.inserted, combine)
              )

            do_simplify(rest, doc, combine, [merged | tail])

          :no_merge ->
            do_simplify(rest, doc, combine, [next | acc])
        end

      true ->
        do_simplify(rest, doc, combine, [next | acc])
    end
  end

  defp compatible_changes?(prev, next, combine) do
    case {last_data(prev), first_data(next)} do
      {{:ok, da}, {:ok, db}} -> Span.try_combine(da, db, combine) != :no_merge
      _ -> false
    end
  end

  defp compatible_gap_data(prev, next, combine) do
    spans_a = prev.deleted ++ prev.inserted
    spans_b = next.deleted ++ next.inserted

    case {spans_a, spans_b} do
      {[s1 | _], [s2 | _]} ->
        if uniform_author?(spans_a, s1.data, combine) and
             uniform_author?(spans_b, s2.data, combine) do
          Span.try_combine(s1.data, s2.data, combine)
        else
          :no_merge
        end

      _ ->
        :no_merge
    end
  end

  defp uniform_author?(spans, ref_data, combine) do
    Enum.all?(spans, fn %Span{data: d} ->
      Span.try_combine(ref_data, d, combine) != :no_merge
    end)
  end

  defp last_data(%Change{inserted: [_ | _] = ins}), do: {:ok, List.last(ins).data}
  defp last_data(%Change{deleted: [_ | _] = del}), do: {:ok, List.last(del).data}
  defp last_data(_), do: :none

  defp first_data(%Change{inserted: [h | _]}), do: {:ok, h.data}
  defp first_data(%Change{deleted: [h | _]}), do: {:ok, h.data}
  defp first_data(_), do: :none

  defp same_inline_block?(doc, pos_a, pos_b) do
    doc_size = (doc.content || Fragment.empty()).size

    if pos_a < 0 or pos_b > doc_size or pos_a > pos_b do
      false
    else
      ra = Node.resolve(doc, pos_a)
      rb = Node.resolve(doc, pos_b)

      ra.depth > 0 and ra.depth == rb.depth and
        ResolvedPos.start(ra) == ResolvedPos.start(rb) and
        Node.inline_content(ResolvedPos.parent(ra))
    end
  end

  @doc """
  Compute a list of `Change` structs directly comparing two documents or fragments.
  """
  @spec compute_diff(Node.t() | Fragment.t(), Node.t() | Fragment.t(), term()) :: [Change.t()]
  def compute_diff(a, b, data \\ nil) do
    Diff.compute_diff(a, b, data)
  end
end
