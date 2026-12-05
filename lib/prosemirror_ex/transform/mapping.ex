defmodule ProsemirrorEx.Transform.Mapping do
  @moduledoc """
  A mapping represents a pipeline of zero or more StepMaps. It has special
  provisions for losslessly handling mapping positions through a series of
  steps in which some steps are inverted versions of earlier steps.

  Ports `Mapping` from prosemirror-transform/src/map.ts.
  """

  import Bitwise

  alias ProsemirrorEx.Transform.{Mappable, MapResult, StepMap}

  defstruct maps: [],
            mirror: nil,
            mirror_map: nil,
            from: 0,
            to: 0,
            map_count: nil,
            maps_by_index: nil

  @type t :: %__MODULE__{
          maps: [StepMap.t()],
          mirror: [non_neg_integer()] | nil,
          mirror_map: %{optional(non_neg_integer()) => non_neg_integer()} | nil,
          from: non_neg_integer(),
          to: non_neg_integer(),
          map_count: non_neg_integer() | nil,
          maps_by_index: %{optional(non_neg_integer()) => StepMap.t()} | nil
        }

  @doc """
  Create a new Mapping, optionally initialized with `maps`, `mirror` pairs,
  and active slice bounds `from`..`to`.
  """
  @spec new([StepMap.t()], [non_neg_integer()] | nil, non_neg_integer(), non_neg_integer() | nil) ::
          t()
  def new(maps \\ [], mirror \\ nil, from \\ 0, to \\ nil) when is_list(maps) do
    {rev_maps, maps_by_index, len} = index_forward_maps(maps, 0, [], %{})
    to = if to == nil, do: len, else: to

    unless is_integer(from) and is_integer(to) and from >= 0 and from <= to and to <= len do
      raise ArgumentError,
            "Invalid slice range #{inspect(from)}..#{inspect(to)} for mapping of length #{len}"
    end

    mirror_map = build_mirror_map(mirror, len)

    %__MODULE__{
      maps: rev_maps,
      mirror: mirror,
      mirror_map: mirror_map,
      from: from,
      to: to,
      map_count: len,
      maps_by_index: maps_by_index
    }
  end

  @doc "Return the step maps in chronological order."
  @spec maps(t()) :: [StepMap.t()]
  def maps(%__MODULE__{maps: maps, maps_by_index: nil}), do: maps
  def maps(%__MODULE__{maps: rev_maps}), do: Enum.reverse(rev_maps)

  @doc false
  @spec active_maps(t()) :: [StepMap.t()]
  def active_maps(%__MODULE__{from: from, to: to}) when from >= to, do: []

  def active_maps(%__MODULE__{maps: maps, maps_by_index: nil, from: from, to: to}) do
    maps |> Enum.drop(from) |> Enum.take(to - from)
  end

  def active_maps(%__MODULE__{maps_by_index: idx_map, from: from, to: to}) do
    collect_active_maps(to - 1, from, idx_map, [])
  end

  defp collect_active_maps(i, from, _idx_map, acc) when i < from, do: acc

  defp collect_active_maps(i, from, idx_map, acc) do
    collect_active_maps(i - 1, from, idx_map, [Map.fetch!(idx_map, i) | acc])
  end

  @doc "Create a mapping that maps only through a part of this one."
  @spec slice(t(), non_neg_integer(), non_neg_integer() | nil) :: t()
  def slice(%__MODULE__{} = mapping, from \\ 0, to \\ nil) do
    max_to = total_maps(mapping)
    to = if to == nil, do: max_to, else: to

    unless is_integer(from) and is_integer(to) and from >= 0 and from <= to and to <= max_to do
      raise ArgumentError,
            "Invalid slice range #{inspect(from)}..#{inspect(to)} for mapping of length #{max_to}"
    end

    %__MODULE__{mapping | from: from, to: to}
  end

  @doc """
  Add a step map to the end of this mapping. If `mirrors` is given,
  it should be the index of the step map that is the mirror image of this one.
  """
  @spec append_map(t(), StepMap.t(), non_neg_integer() | nil) :: t()
  def append_map(%__MODULE__{} = mapping, %StepMap{} = map, mirrors \\ nil) do
    %{maps: rev_maps, map_count: count, maps_by_index: idx_map} =
      mapping = ensure_indexed(mapping)

    new_to = count + 1

    mapping = %{
      mapping
      | maps: [map | rev_maps],
        map_count: new_to,
        maps_by_index: Map.put(idx_map, count, map),
        to: new_to
    }

    if mirrors != nil do
      set_mirror(mapping, count, mirrors)
    else
      mapping
    end
  end

  @doc """
  Add all the step maps in a given mapping to this one (preserving mirroring information).
  """
  @spec append_mapping(t(), t()) :: t()
  def append_mapping(%__MODULE__{} = mapping, %__MODULE__{maps: []}), do: mapping

  def append_mapping(%__MODULE__{} = mapping, %__MODULE__{} = other) do
    %{maps: rev_maps, map_count: start_size, maps_by_index: idx_map, mirror: cur_mirror} =
      mapping = ensure_indexed(mapping)

    mirror_map = ensure_mirror_map(mapping)
    other_forward = maps(other)

    {rev_maps, idx_map, mirror, mirror_map, total_len} =
      do_append_mapping(
        other_forward,
        other,
        0,
        start_size,
        rev_maps,
        idx_map,
        cur_mirror,
        mirror_map
      )

    final_mirror_map = if mirror == nil, do: nil, else: mirror_map

    %{
      mapping
      | maps: rev_maps,
        map_count: total_len,
        maps_by_index: idx_map,
        mirror: mirror,
        mirror_map: final_mirror_map,
        to: total_len
    }
  end

  defp do_append_mapping([], _other, _i, idx, rev_maps, idx_map, mirror, mirror_map) do
    {rev_maps, idx_map, mirror, mirror_map, idx}
  end

  defp do_append_mapping([map | rest], other, i, idx, rev_maps, idx_map, mirror, mirror_map) do
    mirr = get_mirror(other, i)

    {mirror, mirror_map} =
      if mirr != nil and mirr < i do
        partner = idx - i + mirr

        {[partner, idx | mirror || []],
         mirror_map |> Map.put(idx, partner) |> Map.put(partner, idx)}
      else
        {mirror, mirror_map}
      end

    do_append_mapping(
      rest,
      other,
      i + 1,
      idx + 1,
      [map | rev_maps],
      Map.put(idx_map, idx, map),
      mirror,
      mirror_map
    )
  end

  @doc """
  Finds the offset of the step map that mirrors the map at the given offset.
  """
  @spec get_mirror(t(), non_neg_integer()) :: non_neg_integer() | nil
  def get_mirror(%__MODULE__{mirror: nil}, _n), do: nil
  def get_mirror(%__MODULE__{mirror_map: %{} = mirror_map}, n), do: Map.get(mirror_map, n)

  def get_mirror(%__MODULE__{mirror: mirror, mirror_map: nil}, n) do
    find_mirror(mirror, n)
  end

  defp find_mirror([], _n), do: nil
  defp find_mirror([a, b | _rest], a), do: b
  defp find_mirror([a, b | _rest], b), do: a
  defp find_mirror([_a, _b | rest], n), do: find_mirror(rest, n)
  defp find_mirror([_], _n), do: nil

  @doc false
  @spec set_mirror(t(), non_neg_integer(), non_neg_integer()) :: t()
  def set_mirror(%__MODULE__{} = mapping, n, m) do
    mirror = [n, m | mapping.mirror || []]

    mirror_map =
      mapping
      |> ensure_mirror_map()
      |> Map.put(n, m)
      |> Map.put(m, n)

    %{mapping | mirror: mirror, mirror_map: mirror_map}
  end

  @doc """
  Append the inverse of the given mapping to this one.
  """
  @spec append_mapping_inverted(t(), t()) :: t()
  def append_mapping_inverted(%__MODULE__{} = mapping, %__MODULE__{maps: []}), do: mapping

  def append_mapping_inverted(%__MODULE__{} = mapping, %__MODULE__{} = other) do
    %{maps: rev_maps, map_count: start_size, maps_by_index: idx_map, mirror: cur_mirror} =
      mapping = ensure_indexed(mapping)

    other_len = total_maps(other)
    total_size = start_size + other_len
    mirror_map = ensure_mirror_map(mapping)

    other_reversed =
      if other.maps_by_index != nil do
        other.maps
      else
        Enum.reverse(other.maps)
      end

    {rev_maps, idx_map, mirror, mirror_map} =
      do_append_inverted(
        other_reversed,
        {other, total_size},
        other_len - 1,
        start_size,
        {rev_maps, idx_map, cur_mirror, mirror_map}
      )

    final_mirror_map = if mirror == nil, do: nil, else: mirror_map

    %{
      mapping
      | maps: rev_maps,
        map_count: total_size,
        maps_by_index: idx_map,
        mirror: mirror,
        mirror_map: final_mirror_map,
        to: total_size
    }
  end

  defp do_append_inverted([], _ctx, _i, _cur_idx, acc), do: acc

  defp do_append_inverted(
         [map | rest],
         {other, total_size} = ctx,
         i,
         cur_idx,
         {rev_maps, idx_map, mirror, mirror_map}
       ) do
    mirr = get_mirror(other, i)

    {mirror, mirror_map} =
      if mirr != nil and mirr > i do
        partner = total_size - mirr - 1

        {[partner, cur_idx | mirror || []],
         mirror_map |> Map.put(cur_idx, partner) |> Map.put(partner, cur_idx)}
      else
        {mirror, mirror_map}
      end

    inv_map = StepMap.invert(map)

    do_append_inverted(
      rest,
      ctx,
      i - 1,
      cur_idx + 1,
      {[inv_map | rev_maps], Map.put(idx_map, cur_idx, inv_map), mirror, mirror_map}
    )
  end

  @doc "Create an inverted version of this mapping."
  @spec invert(t()) :: t()
  def invert(%__MODULE__{} = mapping) do
    append_mapping_inverted(new(), mapping)
  end

  @doc "Map a position through this mapping."
  @spec map(t(), integer(), integer()) :: integer()
  def map(%__MODULE__{} = mapping, pos, assoc \\ 1) do
    if mapping.mirror != nil do
      do_map(mapping, pos, assoc, true)
    else
      map_simple(mapping, pos, assoc)
    end
  end

  defp map_simple(%__MODULE__{from: from, to: to}, pos, _assoc) when from >= to, do: pos

  defp map_simple(%__MODULE__{maps_by_index: %{} = idx_map, from: from, to: to}, pos, assoc) do
    do_map_simple_indexed(idx_map, from, to, pos, assoc)
  end

  defp map_simple(%__MODULE__{maps: maps, maps_by_index: nil, from: from, to: to}, pos, assoc) do
    maps
    |> Enum.drop(from)
    |> do_map_simple(to - from, pos, assoc)
  end

  defp do_map_simple_indexed(_idx_map, i, to, pos, _assoc) when i >= to, do: pos

  defp do_map_simple_indexed(idx_map, i, to, pos, assoc) do
    next_pos =
      case Map.get(idx_map, i) do
        nil -> pos
        %StepMap{} = step_map -> StepMap.do_map(step_map, pos, assoc, true)
        other -> Mappable.map(other, pos, assoc)
      end

    do_map_simple_indexed(idx_map, i + 1, to, next_pos, assoc)
  end

  defp do_map_simple(_maps, 0, pos, _assoc), do: pos
  defp do_map_simple([], _remaining, pos, _assoc), do: pos

  defp do_map_simple([step_map | rest], remaining, pos, assoc) do
    next_pos =
      case step_map do
        %StepMap{} -> StepMap.do_map(step_map, pos, assoc, true)
        other -> Mappable.map(other, pos, assoc)
      end

    do_map_simple(rest, remaining - 1, next_pos, assoc)
  end

  @doc "Map a position through this mapping, returning a MapResult."
  @spec map_result(t(), integer(), integer()) :: MapResult.t()
  def map_result(%__MODULE__{} = mapping, pos, assoc \\ 1) do
    do_map(mapping, pos, assoc, false)
  end

  @doc false
  @spec do_map(t(), integer(), integer(), true) :: integer()
  @spec do_map(t(), integer(), integer(), false) :: MapResult.t()
  def do_map(%__MODULE__{from: from, to: to} = mapping, pos, assoc, simple) do
    {final_pos, del_info} =
      cond do
        from >= to ->
          {pos, 0}

        mapping.maps_by_index != nil ->
          do_map_walk_indexed(mapping.maps_by_index, from, to, mapping, pos, assoc, 0)

        true ->
          mapping.maps
          |> Enum.drop(from)
          |> do_map_walk(from, to, mapping, pos, assoc, 0)
      end

    if simple do
      final_pos
    else
      %MapResult{pos: final_pos, del_info: del_info, recover: nil}
    end
  end

  defp do_map_walk_indexed(_idx_map, i, to, _mapping, pos, _assoc, del_info) when i >= to do
    {pos, del_info}
  end

  defp do_map_walk_indexed(idx_map, i, to, mapping, pos, assoc, del_info) do
    case Map.get(idx_map, i) do
      nil ->
        {pos, del_info}

      step_map ->
        result =
          case step_map do
            %StepMap{} -> StepMap.do_map(step_map, pos, assoc, false)
            other -> Mappable.map_result(other, pos, assoc)
          end

        if result.recover != nil do
          corr = get_mirror(mapping, i)

          if corr != nil and corr > i and corr < to do
            corr_map = Map.fetch!(idx_map, corr)
            recovered_pos = StepMap.recover(corr_map, result.recover)
            do_map_walk_indexed(idx_map, corr + 1, to, mapping, recovered_pos, assoc, del_info)
          else
            do_map_walk_indexed(
              idx_map,
              i + 1,
              to,
              mapping,
              result.pos,
              assoc,
              bor(del_info, result.del_info)
            )
          end
        else
          do_map_walk_indexed(
            idx_map,
            i + 1,
            to,
            mapping,
            result.pos,
            assoc,
            bor(del_info, result.del_info)
          )
        end
    end
  end

  defp do_map_walk(_maps, i, to, _mapping, pos, _assoc, del_info) when i >= to do
    {pos, del_info}
  end

  defp do_map_walk([], _i, _to, _mapping, pos, _assoc, del_info), do: {pos, del_info}

  defp do_map_walk([step_map | rest], i, to, mapping, pos, assoc, del_info) do
    result =
      case step_map do
        %StepMap{} -> StepMap.do_map(step_map, pos, assoc, false)
        other -> Mappable.map_result(other, pos, assoc)
      end

    if result.recover != nil do
      corr = get_mirror(mapping, i)

      if corr != nil and corr > i and corr < to do
        [corr_map | after_corr] = drop_leading(rest, corr - i - 1)
        recovered_pos = StepMap.recover(corr_map, result.recover)
        do_map_walk(after_corr, corr + 1, to, mapping, recovered_pos, assoc, del_info)
      else
        do_map_walk(rest, i + 1, to, mapping, result.pos, assoc, bor(del_info, result.del_info))
      end
    else
      do_map_walk(rest, i + 1, to, mapping, result.pos, assoc, bor(del_info, result.del_info))
    end
  end

  # ── Private helpers ──────────────────────────────────────────────────

  defp index_forward_maps([], idx, rev_maps, idx_map), do: {rev_maps, idx_map, idx}

  defp index_forward_maps([map | rest], idx, rev_maps, idx_map) do
    index_forward_maps(rest, idx + 1, [map | rev_maps], Map.put(idx_map, idx, map))
  end

  defp total_maps(%__MODULE__{map_count: count}) when is_integer(count), do: count
  defp total_maps(%__MODULE__{maps: maps}), do: length(maps)

  defp ensure_indexed(%__MODULE__{maps_by_index: %{}, map_count: count} = mapping)
       when is_integer(count) do
    mapping
  end

  defp ensure_indexed(%__MODULE__{maps: forward_maps} = mapping) do
    {rev_maps, maps_by_index, len} = index_forward_maps(forward_maps, 0, [], %{})

    %{
      mapping
      | maps: rev_maps,
        map_count: len,
        maps_by_index: maps_by_index,
        mirror_map: ensure_mirror_map_or_nil(mapping)
    }
  end

  defp ensure_mirror_map_or_nil(%__MODULE__{mirror: nil}), do: nil
  defp ensure_mirror_map_or_nil(%__MODULE__{mirror_map: %{} = mm}), do: mm
  defp ensure_mirror_map_or_nil(%__MODULE__{mirror: mirror}), do: build_mirror_map(mirror, nil)

  defp drop_leading(list, 0), do: list
  defp drop_leading([_ | rest], n) when n > 0, do: drop_leading(rest, n - 1)

  defp build_mirror_map(nil, _max_len), do: nil

  defp build_mirror_map(mirror, max_len) when is_list(mirror) do
    do_build_mirror_map(mirror, max_len, %{})
  end

  defp build_mirror_map(_, _max_len), do: raise(ArgumentError, "Invalid mirror list")

  defp do_build_mirror_map([], _max_len, acc), do: acc

  defp do_build_mirror_map([a, b | rest], max_len, acc) when is_integer(a) and is_integer(b) do
    if is_integer(max_len) and not (a >= 0 and a < max_len and b >= 0 and b < max_len) do
      raise ArgumentError,
            "Invalid mirror index #{inspect(a)} / #{inspect(b)} for mapping of length #{max_len}"
    end

    do_build_mirror_map(rest, max_len, acc |> Map.put(a, b) |> Map.put(b, a))
  end

  defp do_build_mirror_map(_, _max_len, _acc), do: raise(ArgumentError, "Invalid mirror list")

  defp ensure_mirror_map(%__MODULE__{mirror_map: %{} = mirror_map}), do: mirror_map
  defp ensure_mirror_map(%__MODULE__{mirror: nil}), do: %{}
  defp ensure_mirror_map(%__MODULE__{mirror: mirror}), do: build_mirror_map(mirror, nil)
end

# ── Mappable protocol implementation ─────────────────────────────────

defimpl ProsemirrorEx.Transform.Mappable, for: ProsemirrorEx.Transform.Mapping do
  def map(mapping, pos, assoc) do
    ProsemirrorEx.Transform.Mapping.map(mapping, pos, assoc)
  end

  def map_result(mapping, pos, assoc) do
    ProsemirrorEx.Transform.Mapping.map_result(mapping, pos, assoc)
  end
end
