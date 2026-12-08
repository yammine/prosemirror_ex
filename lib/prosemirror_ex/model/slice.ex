defmodule ProsemirrorEx.Model.Slice do
  @moduledoc """
  A slice represents a piece cut out of a larger document. It stores not only
  a fragment, but also the depth up to which nodes on both sides are 'open'
  (cut through).

  Ported from ProseMirror's replace.ts Slice class.
  """

  alias ProsemirrorEx.Model.ContentMatch
  alias ProsemirrorEx.Model.Fragment
  alias ProsemirrorEx.Model.Node, as: PmNode
  alias ProsemirrorEx.Model.NodeType
  alias ProsemirrorEx.Model.RangeError, as: PmRangeError
  alias ProsemirrorEx.Model.Schema

  @enforce_keys [:content, :open_start, :open_end]
  defstruct [:content, :open_start, :open_end]

  @type t :: %__MODULE__{
          content: Fragment.t(),
          open_start: non_neg_integer(),
          open_end: non_neg_integer()
        }

  @doc "Create a new slice."
  @spec new(Fragment.t(), non_neg_integer(), non_neg_integer()) :: t()
  def new(%Fragment{} = content, open_start, open_end) do
    %__MODULE__{content: content, open_start: open_start, open_end: open_end}
  end

  @doc "The size this slice would add when inserted into a document."
  @spec size(t()) :: integer()
  def size(%__MODULE__{content: content, open_start: open_start, open_end: open_end}) do
    content.size - open_start - open_end
  end

  @doc "Insert a fragment at the given position in this slice."
  @spec insert_at(t(), integer(), Fragment.t()) :: t() | nil
  def insert_at(%__MODULE__{} = slice, pos, %Fragment{} = fragment) do
    content = insert_into(slice.content, pos + slice.open_start, fragment, nil)

    if content do
      new(content, slice.open_start, slice.open_end)
    else
      nil
    end
  end

  @doc "Remove content between the given positions in this slice."
  @spec remove_between(t(), integer(), integer()) :: t()
  def remove_between(%__MODULE__{} = slice, from, to) do
    if to <= from do
      slice
    else
      content = remove_range(slice.content, from + slice.open_start, to + slice.open_start)
      new(content, slice.open_start, slice.open_end)
    end
  end

  @doc "Test whether this slice is equal to another slice."
  @spec eq(t(), t()) :: boolean()
  def eq(%__MODULE__{} = a, %__MODULE__{} = b) do
    Fragment.eq(a.content, b.content) and
      a.open_start == b.open_start and
      a.open_end == b.open_end
  end

  @doc "String representation of this slice."
  @spec to_string(t()) :: String.t()
  def to_string(%__MODULE__{} = slice) do
    "<#{Fragment.to_string_inner(slice.content)}>(#{slice.open_start},#{slice.open_end})"
  end

  @doc "Convert a slice to a JSON-serializable representation."
  @spec to_json(t()) :: map() | nil
  def to_json(%__MODULE__{content: content, open_start: open_start, open_end: open_end}) do
    if content.size == 0 do
      nil
    else
      json = %{"content" => Fragment.to_json(content)}
      json = if open_start > 0, do: Map.put(json, "openStart", open_start), else: json
      json = if open_end > 0, do: Map.put(json, "openEnd", open_end), else: json
      json
    end
  end

  @doc """
  Deserialize a slice from its JSON representation.

  ## Options

  - `:insert` — optional non-negative insert offset (used by `ReplaceAroundStep`)
  - `:max_depth` — maximum allowed node nesting depth (default `128`, or
    `:infinity` / `nil` for unlimited)
  """
  @spec from_json(Schema.t(), term(), keyword()) :: t()
  def from_json(schema, json, opts \\ [])

  def from_json(_schema, nil, opts) do
    {insert, _max_depth} = parse_from_json_opts!(opts)
    slice = empty()
    validate_insert_opt!(slice, insert)
    slice
  end

  def from_json(_schema, json, opts) when json == %{} do
    {insert, _max_depth} = parse_from_json_opts!(opts)
    slice = empty()
    validate_insert_opt!(slice, insert)
    slice
  end

  def from_json(schema, json, opts) when is_map(json) and not is_struct(json) do
    {insert, max_depth} = parse_from_json_opts!(opts)
    open_start = parse_open_depth(json, "openStart")
    open_end = parse_open_depth(json, "openEnd")

    if is_integer(max_depth) and (open_start > max_depth or open_end > max_depth) do
      raise ArgumentError, "Maximum nesting depth (#{max_depth}) exceeded"
    end

    content = Fragment.from_json_at_depth(schema, Map.get(json, "content"), false, 1, max_depth)
    slice = new(content, open_start, open_end)

    if size(slice) < 0 do
      raise ArgumentError, "Invalid input for Slice.fromJSON"
    end

    validate_insert_opt!(slice, insert)
    validate_slice!(slice, insert)
    slice
  end

  def from_json(_schema, _json, _opts) do
    raise ArgumentError, "Invalid input for Slice.fromJSON"
  end

  @doc """
  Safely deserialize a slice from its JSON representation.

  Accepts the same options as `from_json/3` (e.g., `:insert`, `:max_depth`).
  Returns `{:ok, slice}` on success or `{:error, reason}` on invalid input.
  """
  @spec decode(Schema.t(), term(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def decode(schema, json, opts \\ [])

  def decode(%Schema{} = schema, json, opts) when is_list(opts) do
    {:ok, from_json(schema, json, opts)}
  rescue
    e -> {:error, Exception.message(e)}
  end

  def decode(%Schema{}, _json, _opts), do: {:error, "Invalid options for Slice.decode"}

  def decode(_schema, _json, _opts), do: {:error, "Invalid schema"}

  @doc """
  Bang variant of `decode/3` (alias for `from_json/3`). Raises on invalid input.
  """
  @spec decode!(Schema.t(), term(), keyword()) :: t()
  def decode!(schema, json, opts \\ []), do: from_json(schema, json, opts)

  defp parse_from_json_opts!(opts) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError, "Invalid options for Slice.fromJSON"
    end

    validated = Keyword.validate!(opts, [:insert, :max_depth])
    insert = Keyword.get(validated, :insert)

    max_depth =
      case Keyword.fetch(validated, :max_depth) do
        :error -> PmNode.default_max_depth()
        {:ok, val} -> PmNode.validate_max_depth!(val)
      end

    {insert, max_depth}
  end

  defp parse_open_depth(json, key) do
    case Map.get(json, key) do
      nil -> 0
      val when is_integer(val) and val >= 0 -> val
      _ -> raise ArgumentError, "Invalid input for Slice.fromJSON"
    end
  end

  @doc """
  Create a slice from a fragment by taking the maximum possible
  open value on both sides of the fragment.
  """
  @spec max_open(Fragment.t(), boolean()) :: t()
  def max_open(%Fragment{} = fragment, open_isolating \\ true) do
    open_start = compute_open_start(Fragment.first_child(fragment), open_isolating, 0)
    open_end = compute_open_end(Fragment.last_child(fragment), open_isolating, 0)
    new(fragment, open_start, open_end)
  end

  defp compute_open_start(nil, _open_isolating, depth), do: depth

  defp compute_open_start(%PmNode{} = node, open_isolating, depth) do
    spec = Map.get(node.type, :spec) || %{}

    if PmNode.is_leaf(node) or (!open_isolating and Map.get(spec, "isolating", false)) do
      depth
    else
      compute_open_start(PmNode.first_child(node), open_isolating, depth + 1)
    end
  end

  defp compute_open_end(nil, _open_isolating, depth), do: depth

  defp compute_open_end(%PmNode{} = node, open_isolating, depth) do
    spec = Map.get(node.type, :spec) || %{}

    if PmNode.is_leaf(node) or (!open_isolating and Map.get(spec, "isolating", false)) do
      depth
    else
      compute_open_end(PmNode.last_child(node), open_isolating, depth + 1)
    end
  end

  @doc "The empty slice."
  @spec empty() :: t()
  def empty do
    %__MODULE__{content: Fragment.empty(), open_start: 0, open_end: 0}
  end

  # ── Private helpers ──────────────────────────────────────────────────

  defp remove_range(%Fragment{} = content, from, to) do
    {index, offset} = Fragment.find_index(content, from)
    child = Fragment.maybe_child(content, index)
    {index_to, offset_to} = Fragment.find_index(content, to)

    if offset == from or (child && PmNode.is_text(child)) do
      if offset_to != to and !PmNode.is_text(Fragment.child(content, index_to)) do
        raise PmRangeError, "Removing non-flat range"
      end

      Fragment.append(Fragment.cut(content, 0, from), Fragment.cut(content, to))
    else
      if index != index_to do
        raise PmRangeError, "Removing non-flat range"
      end

      child_content = child.content || Fragment.empty()

      Fragment.replace_child(
        content,
        index,
        PmNode.copy(child, remove_range(child_content, from - offset - 1, to - offset - 1))
      )
    end
  end

  defp insert_into(%Fragment{} = content, dist, %Fragment{} = insert, parent) do
    {index, offset} = Fragment.find_index(content, dist)
    child = Fragment.maybe_child(content, index)

    if offset == dist or (child && PmNode.is_text(child)) do
      if parent && !PmNode.can_replace(parent, index, index, insert) do
        nil
      else
        content
        |> Fragment.cut(0, dist)
        |> Fragment.append(insert)
        |> Fragment.append(Fragment.cut(content, dist))
      end
    else
      child_content = child.content || Fragment.empty()
      inner = insert_into(child_content, dist - offset - 1, insert, child)

      if inner do
        Fragment.replace_child(content, index, PmNode.copy(child, inner))
      else
        nil
      end
    end
  end

  defp validate_insert_opt!(_slice, nil), do: :ok

  defp validate_insert_opt!(slice, insert) do
    unless is_integer(insert) and insert >= 0 and insert <= size(slice) do
      raise ArgumentError, "Invalid insert offset for Slice.fromJSON"
    end

    :ok
  end

  defp validate_slice!(
         %__MODULE__{content: content, open_start: open_start, open_end: open_end},
         insert
       ) do
    insert_dist = if insert != nil, do: insert + open_start, else: nil

    validate_fragment!(
      content,
      open_start > 0,
      open_end > 0,
      open_start,
      open_end,
      insert_dist,
      1
    )
  end

  defp validate_fragment!(
         %Fragment{content: children},
         parent_on_start?,
         parent_on_end?,
         open_start,
         open_end,
         insert_dist,
         depth
       ) do
    count = length(children)

    _total =
      children
      |> Enum.with_index()
      |> Enum.reduce(0, fn {child, idx}, pos ->
        node_size = PmNode.node_size(child)
        on_start? = parent_on_start? and idx == 0 and depth <= open_start
        on_end? = parent_on_end? and idx == count - 1 and depth <= open_end

        child_insert =
          if insert_dist != nil and insert_dist > pos and insert_dist < pos + node_size do
            insert_dist - pos - 1
          else
            nil
          end

        validate_slice_node!(child, on_start?, on_end?, open_start, open_end, child_insert, depth)
        pos + node_size
      end)

    :ok
  end

  defp validate_slice_node!(node, false, false, _open_start, _open_end, nil, _depth) do
    PmNode.check(node)
  end

  defp validate_slice_node!(node, on_start?, on_end?, open_start, open_end, child_insert, depth) do
    if PmNode.is_leaf(node) do
      validate_leaf_slice_node!(node, on_start?, on_end?)
    else
      validate_container_slice_node!(
        node,
        on_start?,
        on_end?,
        open_start,
        open_end,
        child_insert,
        depth
      )
    end
  end

  defp validate_leaf_slice_node!(node, on_start?, on_end?) do
    if on_start? or on_end? do
      raise ArgumentError, "Invalid open depth for leaf node #{node.type.name}"
    end

    if PmNode.is_text(node) and not String.valid?(node.text) do
      raise ArgumentError, "Text node contains invalid UTF-8"
    end

    :ok
  end

  defp validate_container_slice_node!(
         node,
         on_start?,
         on_end?,
         open_start,
         open_end,
         child_insert,
         depth
       ) do
    child_content = node.content || Fragment.empty()
    child_count = Fragment.child_count(child_content)

    if on_start? and depth < open_start and child_count == 0 do
      raise ArgumentError, "Invalid openStart depth for Slice.fromJSON"
    end

    if on_end? and depth < open_end and child_count == 0 do
      raise ArgumentError, "Invalid openEnd depth for Slice.fromJSON"
    end

    Enum.each(child_content.content, fn gc ->
      unless NodeType.allows_marks(node.type, gc.marks || []) do
        raise ArgumentError, "Invalid content for node #{node.type.name}: disallowed mark"
      end
    end)

    if child_insert != nil do
      case locate_insert(child_content.content, child_insert) do
        {:inside_element, _idx} ->
          validate_node_content_match!(node, child_content, on_start?, on_end?)

          validate_fragment!(
            child_content,
            on_start?,
            on_end?,
            open_start,
            open_end,
            child_insert,
            depth + 1
          )

        {:at_boundary, prefix_end, suffix_start} ->
          validate_content_with_gap!(
            node,
            child_content,
            on_start?,
            on_end?,
            prefix_end,
            suffix_start
          )

          validate_fragment!(
            child_content,
            on_start?,
            on_end?,
            open_start,
            open_end,
            nil,
            depth + 1
          )
      end
    else
      validate_node_content_match!(node, child_content, on_start?, on_end?)

      validate_fragment!(
        child_content,
        on_start?,
        on_end?,
        open_start,
        open_end,
        nil,
        depth + 1
      )
    end
  end

  defp validate_node_content_match!(node, child_content, false, false) do
    NodeType.check_content(node.type, child_content)
  end

  defp validate_node_content_match!(node, child_content, false, true) do
    unless ContentMatch.match_fragment(node.type.content_match, child_content) != nil do
      raise ArgumentError, "Invalid content for node #{node.type.name}"
    end
  end

  defp validate_node_content_match!(node, child_content, true, false) do
    unless ContentMatch.match_from_any_state?(node.type.content_match, child_content, true) do
      raise ArgumentError, "Invalid content for node #{node.type.name}"
    end
  end

  defp validate_node_content_match!(node, child_content, true, true) do
    unless ContentMatch.match_from_any_state?(node.type.content_match, child_content, false) do
      raise ArgumentError, "Invalid content for node #{node.type.name}"
    end
  end

  defp validate_content_with_gap!(
         node,
         child_content,
         on_start?,
         on_end?,
         prefix_end,
         suffix_start
       ) do
    cm = node.type.content_match

    prefix_matches =
      if on_start? do
        cm
        |> ContentMatch.reachable_states()
        |> Enum.map(&ContentMatch.match_fragment(&1, child_content, 0, prefix_end))
        |> Enum.reject(&is_nil/1)
      else
        case ContentMatch.match_fragment(cm, child_content, 0, prefix_end) do
          nil -> []
          m -> [m]
        end
      end

    valid_with_gap? =
      Enum.any?(prefix_matches, fn m_p ->
        ContentMatch.match_from_any_state?(m_p, child_content, not on_end?, suffix_start)
      end)

    unless valid_with_gap? do
      raise ArgumentError, "Invalid content for node #{node.type.name}"
    end
  end

  defp locate_insert(children, target_offset) do
    do_locate_insert(children, target_offset, 0, 0)
  end

  defp do_locate_insert([], _target_offset, _pos, idx), do: {:at_boundary, idx, idx}

  defp do_locate_insert([child | rest], target_offset, pos, idx) do
    cond do
      target_offset == pos ->
        {:at_boundary, idx, idx}

      target_offset < pos + PmNode.node_size(child) ->
        if PmNode.is_text(child) do
          {:at_boundary, idx + 1, idx + 1}
        else
          {:inside_element, idx}
        end

      true ->
        do_locate_insert(rest, target_offset, pos + PmNode.node_size(child), idx + 1)
    end
  end
end
