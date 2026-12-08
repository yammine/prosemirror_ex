defmodule ProsemirrorEx.Changeset.Change do
  @moduledoc """
  Represents a single contiguous changed region between two documents `A` and `B`,
  with coordinate bounds `[from_a, to_a]` in `A`, `[from_b, to_b]` in `B`,
  and lists of `ProsemirrorEx.Changeset.Span` entries for `deleted` and `inserted`.

  Ports `Change` from `prosemirror-changeset`.
  """

  alias ProsemirrorEx.Changeset.Span

  @enforce_keys [:from_a, :to_a, :from_b, :to_b]
  defstruct [:from_a, :to_a, :from_b, :to_b, deleted: [], inserted: []]

  @type t :: %__MODULE__{
          from_a: non_neg_integer(),
          to_a: non_neg_integer(),
          from_b: non_neg_integer(),
          to_b: non_neg_integer(),
          deleted: [Span.t()],
          inserted: [Span.t()]
        }

  @doc """
  Create a new `Change` struct.
  """
  @spec new(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          [Span.t()],
          [Span.t()]
        ) :: t()
  def new(from_a, to_a, from_b, to_b, deleted \\ [], inserted \\ []) do
    %__MODULE__{
      from_a: from_a,
      to_a: to_a,
      from_b: from_b,
      to_b: to_b,
      deleted: deleted,
      inserted: inserted
    }
  end

  @doc "Length of the deleted range in document A."
  @spec len_a(t()) :: non_neg_integer()
  def len_a(%__MODULE__{from_a: from_a, to_a: to_a}), do: to_a - from_a

  @doc "Length of the inserted range in document B."
  @spec len_b(t()) :: non_neg_integer()
  def len_b(%__MODULE__{from_b: from_b, to_b: to_b}), do: to_b - from_b

  @doc """
  Slice this change to `[start_a, end_a]` and `[start_b, end_b]`.
  """
  @spec slice(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: t()
  def slice(%__MODULE__{} = change, start_a, end_a, start_b, end_b) do
    deleted = Span.slice(change.deleted, start_a - change.from_a, end_a - change.from_a)
    inserted = Span.slice(change.inserted, start_b - change.from_b, end_b - change.from_b)
    new(start_a, end_a, start_b, end_b, deleted, inserted)
  end

  @doc """
  Merge two touching/adjacent changes using `combine` for span joining.
  """
  @spec merge(t(), t(), Span.combine_fun()) :: t()
  def merge(%__MODULE__{} = first, %__MODULE__{} = second, combine \\ nil) do
    new(
      first.from_a,
      second.to_a,
      first.from_b,
      second.to_b,
      Span.join(first.deleted, second.deleted, combine),
      Span.join(first.inserted, second.inserted, combine)
    )
  end

  @doc """
  Merge `old_changes` (mapping `A -> M`) with `new_changes` (mapping `M -> B`)
  into combined changes mapping `A -> B`.
  """
  @spec merge_changes([t()], [t()], Span.combine_fun()) :: [t()]
  def merge_changes(old_changes, new_changes, combine \\ nil) do
    do_merge(old_changes, new_changes, 0, 0, combine, [])
  end

  defp do_merge([], [], _off_a, _off_b, _combine, acc), do: Enum.reverse(acc)

  defp do_merge([old_c | rest_old], [], _off_a, off_b, combine, acc) do
    shifted = %{old_c | from_b: old_c.from_b + off_b, to_b: old_c.to_b + off_b}
    next_off_a = old_c.to_a - old_c.to_b
    do_merge(rest_old, [], next_off_a, off_b, combine, [shifted | acc])
  end

  defp do_merge([], [new_c | rest_new], off_a, _off_b, combine, acc) do
    shifted = %{new_c | from_a: new_c.from_a + off_a, to_a: new_c.to_a + off_a}
    next_off_b = new_c.to_b - new_c.to_a
    do_merge([], rest_new, off_a, next_off_b, combine, [shifted | acc])
  end

  defp do_merge([old_c | rest_old] = olds, [new_c | rest_new] = news, off_a, off_b, combine, acc) do
    cond do
      old_c.to_b < new_c.from_a ->
        shifted = %{old_c | from_b: old_c.from_b + off_b, to_b: old_c.to_b + off_b}
        next_off_a = old_c.to_a - old_c.to_b
        do_merge(rest_old, news, next_off_a, off_b, combine, [shifted | acc])

      new_c.to_a < old_c.from_b ->
        shifted = %{new_c | from_a: new_c.from_a + off_a, to_a: new_c.to_a + off_a}
        next_off_b = new_c.to_b - new_c.to_a
        do_merge(olds, rest_new, off_a, next_off_b, combine, [shifted | acc])

      true ->
        m_end = max(old_c.to_b, new_c.to_a)

        {old_cluster, rem_old, new_cluster, rem_new} =
          collect_cluster([old_c], rest_old, [new_c], rest_new, m_end)

        last_old = List.last(old_cluster)
        last_new = List.last(new_cluster)
        next_off_a = last_old.to_a - last_old.to_b
        next_off_b = last_new.to_b - last_new.to_a

        next_acc =
          case merge_cluster(old_cluster, new_cluster, off_a, off_b, combine) do
            nil -> acc
            merged -> [merged | acc]
          end

        do_merge(rem_old, rem_new, next_off_a, next_off_b, combine, next_acc)
    end
  end

  defp collect_cluster(old_rev, rem_old, new_rev, rem_new, m_end) do
    {took_old?, old_rev, rem_old, m_end} = take_overlapping_old(old_rev, rem_old, m_end, false)
    {took_new?, new_rev, rem_new, m_end} = take_overlapping_new(new_rev, rem_new, m_end, false)

    if took_old? or took_new? do
      collect_cluster(old_rev, rem_old, new_rev, rem_new, m_end)
    else
      {Enum.reverse(old_rev), rem_old, Enum.reverse(new_rev), rem_new}
    end
  end

  defp take_overlapping_old(old_rev, [next_old | rest], m_end, _took?)
       when next_old.from_b <= m_end do
    take_overlapping_old([next_old | old_rev], rest, max(m_end, next_old.to_b), true)
  end

  defp take_overlapping_old(old_rev, rem_old, m_end, took?),
    do: {took?, old_rev, rem_old, m_end}

  defp take_overlapping_new(new_rev, [next_new | rest], m_end, _took?)
       when next_new.from_a <= m_end do
    take_overlapping_new([next_new | new_rev], rest, max(m_end, next_new.to_a), true)
  end

  defp take_overlapping_new(new_rev, rem_new, m_end, took?),
    do: {took?, new_rev, rem_new, m_end}

  defp merge_cluster(old_cluster, new_cluster, off_a, off_b, combine) do
    first_old = hd(old_cluster)
    last_old = List.last(old_cluster)
    first_new = hd(new_cluster)
    last_new = List.last(new_cluster)

    a_start =
      if first_old.from_b <= first_new.from_a,
        do: first_old.from_a,
        else: first_new.from_a + off_a

    a_end =
      if last_old.to_b >= last_new.to_a,
        do: last_old.to_a,
        else: last_new.to_a + (last_old.to_a - last_old.to_b)

    b_start =
      if first_new.from_a <= first_old.from_b,
        do: first_new.from_b,
        else: first_old.from_b + off_b

    b_end =
      if last_new.to_a >= last_old.to_b,
        do: last_new.to_b,
        else: last_old.to_b + (last_new.to_b - last_new.to_a)

    m_start = min(first_old.from_b, first_new.from_a)
    {del_rev, ins_rev} = sweep_cluster(m_start, old_cluster, new_cluster, nil, nil, [], [])

    deleted = del_rev |> Enum.reverse() |> Span.join([], combine)
    inserted = ins_rev |> Enum.reverse() |> Span.join([], combine)

    if deleted == [] and inserted == [] do
      nil
    else
      new(a_start, a_end, b_start, b_end, deleted, inserted)
    end
  end

  defp sweep_cluster(_m, [], [], nil, nil, del_rev, ins_rev), do: {del_rev, ins_rev}

  defp sweep_cluster(m, olds, news, active_old, active_new, del_rev, ins_rev) do
    {active_old, olds, del_rev} = start_old_at(m, active_old, olds, del_rev)
    {active_new, news, ins_rev} = start_new_at(m, active_new, news, ins_rev)

    if active_old == nil and active_new == nil do
      case next_event_pos(olds, news, nil, nil) do
        nil -> {del_rev, ins_rev}
        next_m -> sweep_cluster(next_m, olds, news, nil, nil, del_rev, ins_rev)
      end
    else
      next_m = next_event_pos(olds, news, active_old, active_new)
      {del_rev, ins_rev} = emit_segment(m, next_m, active_old, active_new, del_rev, ins_rev)

      active_old = if active_old && active_old.to_b <= next_m, do: nil, else: active_old
      active_new = if active_new && active_new.to_a <= next_m, do: nil, else: active_new

      sweep_cluster(next_m, olds, news, active_old, active_new, del_rev, ins_rev)
    end
  end

  defp start_old_at(m, nil, [old_c | rest], del_rev) when old_c.from_b == m do
    del_rev = Enum.reverse(old_c.deleted, del_rev)

    if old_c.to_b == m do
      start_old_at(m, nil, rest, del_rev)
    else
      {old_c, rest, del_rev}
    end
  end

  defp start_old_at(_m, active_old, olds, del_rev), do: {active_old, olds, del_rev}

  defp start_new_at(m, nil, [new_c | rest], ins_rev) when new_c.from_a == m do
    ins_rev = Enum.reverse(new_c.inserted, ins_rev)

    if new_c.to_a == m do
      start_new_at(m, nil, rest, ins_rev)
    else
      {new_c, rest, ins_rev}
    end
  end

  defp start_new_at(_m, active_new, news, ins_rev), do: {active_new, news, ins_rev}

  defp next_event_pos(olds, news, active_old, active_new) do
    candidates =
      []
      |> maybe_prepend(active_old && active_old.to_b)
      |> maybe_prepend(active_new && active_new.to_a)
      |> maybe_prepend(
        case olds,
          do: (
            [h | _] -> h.from_b
            [] -> nil
          )
      )
      |> maybe_prepend(
        case news,
          do: (
            [h | _] -> h.from_a
            [] -> nil
          )
      )

    case candidates do
      [] -> nil
      list -> Enum.min(list)
    end
  end

  defp maybe_prepend(list, nil), do: list
  defp maybe_prepend(list, val), do: [val | list]

  defp emit_segment(s, e, active_old, active_new, del_rev, ins_rev) when e > s do
    case {active_old, active_new} do
      {%{}, %{}} ->
        # Inserted by old, deleted by new -> cancels out
        {del_rev, ins_rev}

      {%{from_b: fb, inserted: ins}, nil} ->
        kept = Span.slice(ins, s - fb, e - fb)
        {del_rev, Enum.reverse(kept, ins_rev)}

      {nil, %{from_a: fa, deleted: del}} ->
        removed = Span.slice(del, s - fa, e - fa)
        {Enum.reverse(removed, del_rev), ins_rev}

      {nil, nil} ->
        {del_rev, ins_rev}
    end
  end

  defp emit_segment(_s, _e, _active_old, _active_new, del_rev, ins_rev), do: {del_rev, ins_rev}
end
