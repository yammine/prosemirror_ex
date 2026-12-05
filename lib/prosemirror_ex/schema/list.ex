defmodule ProsemirrorEx.Schema.List do
  @moduledoc """
  Port of [prosemirror-schema-list](https://github.com/ProseMirror/prosemirror-schema-list)
  providing list node specs (`ordered_list/0`, `bullet_list/0`, `list_item/0`),
  `add_list_nodes/2-4`, DOM rule metadata, and pure server-side list transforms:

  - `wrap_in_list/3-5` & `wrap_range_in_list/3-4` (`wrapInList` / `wrapRangeInList`)
  - `split_list_item/3-4` (`splitListItem`)
  - `lift_list_item/3` (`liftListItem`)
  - `sink_list_item/3` (`sinkListItem`)

  All pure transform functions return `{:ok, tr} | {:error, reason}` without
  mutating inputs, with `!` variants (`wrap_in_list!/3-5`, `split_list_item!/3-4`,
  `lift_list_item!/3`, `sink_list_item!/3`) that raise
  `ProsemirrorEx.Transform.TransformError` on failure.

  (`splitListItemKeepMarks` is client-side `EditorState.storedMarks` UI logic
  and is not applicable to server-side `Transform`; inline marks across text
  split boundaries are preserved automatically by `Transform.split/4`.)

  To keep compiled `%ProsemirrorEx.Model.Schema{}` ETF payloads under 250 KB,
  `toDOM` and `parseDOM` rules are exposed separately via `to_dom/0`,
  `parse_dom/0`, and `dom_nodes/0`, and resolved automatically by
  `ProsemirrorEx.HTML`. Pass `dom: true` to `nodes/3` or `add_list_nodes/4`
  if you explicitly want `"toDOM"` and `"parseDOM"` embedded in the spec maps.

  ## Example

      nodes =
        ProsemirrorEx.Schema.Basic.nodes()
        |> add_list_nodes("paragraph block*", "block")

      schema = ProsemirrorEx.Model.Schema.new(%{
        "nodes" => nodes,
        "marks" => ProsemirrorEx.Schema.Basic.marks()
      })
  """

  alias ProsemirrorEx.Model.{
    ContentMatch,
    Fragment,
    Node,
    NodeRange,
    NodeType,
    ResolvedPos,
    Slice
  }

  alias ProsemirrorEx.Transform.{
    Mapping,
    Replace,
    ReplaceAroundStep,
    Structure,
    Transform,
    TransformError
  }

  @type transform_result :: {:ok, Transform.transform_like()} | {:error, atom() | String.t()}
  @type pos_or_range :: integer() | {integer(), integer()}

  @doc """
  Base ordered list node spec.

  Has a single `order` attribute defaulting to `1`. Content and group are not
  set — use `add_list_nodes/3` or `nodes/2` to fill those in.
  """
  @spec ordered_list() :: map()
  def ordered_list do
    %{"attrs" => %{"order" => %{"default" => 1, "validate" => "number"}}}
  end

  @doc """
  Base bullet list node spec.

  Content and group are not set — use `add_list_nodes/3` or `nodes/2` to fill
  those in.
  """
  @spec bullet_list() :: map()
  def bullet_list, do: %{}

  @doc """
  Base list item node spec.

  Marked as defining. Content is not set — use `add_list_nodes/3` or `nodes/2`
  to fill it in.
  """
  @spec list_item() :: map()
  def list_item do
    %{"defining" => true}
  end

  @doc """
  Returns the three list node entries as `{name, spec}` tuples.

  `item_content` sets the list item content expression (e.g. `"paragraph block*"`).
  When `list_group` is a string, both list types get `"group" => list_group`;
  when `nil`, no group is set.

  Pass `dom: true` as `opts` to embed `"toDOM"` and `"parseDOM"` rules in the
  returned spec maps (default: `false`).
  """
  @spec nodes(String.t(), String.t() | nil, keyword()) :: [{String.t(), map()}]
  def nodes(item_content, list_group \\ nil, opts \\ []) when is_list(opts) do
    base = [
      {"ordered_list", list_spec(ordered_list(), list_group)},
      {"bullet_list", list_spec(bullet_list(), list_group)},
      {"list_item", Map.put(list_item(), "content", item_content)}
    ]

    if Keyword.get(opts, :dom, false) do
      dom = dom_nodes()
      Enum.map(base, fn {name, spec} -> {name, Map.merge(spec, Map.get(dom, name, %{}))} end)
    else
      base
    end
  end

  @doc """
  Appends `ordered_list`, `bullet_list`, and `list_item` to a node list.

  `nodes` is a list of `{name, spec}` tuples in this project's schema format.
  Returns a new list with the three list nodes appended.
  """
  @spec add_list_nodes([{String.t(), map()}], String.t(), String.t() | nil, keyword()) :: [
          {String.t(), map()}
        ]
  def add_list_nodes(nodes, item_content, list_group \\ nil, opts \\ []) when is_list(opts) do
    (nodes ++ nodes(item_content, list_group, opts))
    |> Enum.reverse()
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.reverse()
  end

  @doc """
  Returns the `toDOM` rules for `Schema.List` nodes.
  """
  @spec to_dom() :: %{nodes: %{String.t() => term()}, marks: %{}}
  def to_dom do
    %{
      nodes: %{
        "ordered_list" => &__MODULE__.ordered_list_to_dom/1,
        "bullet_list" => ["ul", 0],
        "list_item" => ["li", 0]
      },
      marks: %{}
    }
  end

  @doc """
  Returns the `parseDOM` rules for `Schema.List` nodes.
  """
  @spec parse_dom() :: %{nodes: %{String.t() => [map()]}, marks: %{}}
  def parse_dom do
    %{
      nodes: %{
        "ordered_list" => [%{"tag" => "ol", "getAttrs" => &__MODULE__.ordered_list_attrs/1}],
        "bullet_list" => [%{"tag" => "ul"}],
        "list_item" => [%{"tag" => "li"}]
      },
      marks: %{}
    }
  end

  @doc """
  Combined `%{"toDOM" => ..., "parseDOM" => ...}` maps keyed by list node name.
  """
  @spec dom_nodes() :: %{String.t() => map()}
  def dom_nodes do
    %{nodes: to_nodes} = to_dom()
    %{nodes: parse_nodes} = parse_dom()

    Map.new(to_nodes, fn {name, to_rule} ->
      {name, %{"toDOM" => to_rule, "parseDOM" => Map.fetch!(parse_nodes, name)}}
    end)
  end

  @doc false
  @spec ordered_list_to_dom(map()) :: list()
  def ordered_list_to_dom(node) do
    order = node.attrs["order"]

    if is_integer(order) and order != 1 do
      ["ol", %{"start" => order}, 0]
    else
      ["ol", 0]
    end
  end

  @doc false
  @spec ordered_list_attrs(map()) :: map()
  def ordered_list_attrs(dom) do
    start_val = dom |> dom_attrs() |> Map.get("start")
    %{"order" => parse_start_attr(start_val)}
  end

  defp parse_start_attr(nil), do: 1
  defp parse_start_attr(val) when is_integer(val) and val >= 0, do: val

  defp parse_start_attr(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n >= 0 -> n
      _ -> 1
    end
  end

  defp parse_start_attr(_), do: 1

  defp dom_attrs(%{attrs: attrs}) when is_map(attrs), do: attrs
  defp dom_attrs(%{"attrs" => attrs}) when is_map(attrs), do: attrs
  defp dom_attrs(attrs) when is_map(attrs), do: attrs
  defp dom_attrs(_), do: %{}

  defp list_spec(base, nil), do: Map.put(base, "content", "list_item+")

  defp list_spec(base, list_group) do
    base
    |> list_spec(nil)
    |> Map.put("group", list_group)
  end

  # ── Pure List Transforms ─────────────────────────────────────────────

  @doc """
  Wrap the blocks covered by `range_or_pos` in a list of type `list_type`
  with optional `attrs`.

  `range_or_pos` may be a `%ProsemirrorEx.Model.NodeRange{}`, `{from, to}`
  integer tuple, or single integer position.

  Returns `{:ok, updated_tr}` or `{:error, reason}`.
  """
  @spec wrap_in_list(
          Transform.transform_like(),
          NodeRange.t() | pos_or_range(),
          NodeType.t(),
          map() | nil
        ) :: transform_result()
  def wrap_in_list(tr, range_or_pos, list_type, attrs \\ nil)

  def wrap_in_list(tr, range_or_pos, %NodeType{} = list_type, attrs) do
    with :ok <- check_transform_like(tr),
         {:ok, resolved_list_type} <- resolve_schema_type(tr.doc, list_type),
         :ok <- check_list_type(resolved_list_type, tr.doc.type.schema),
         :ok <- validate_attrs(resolved_list_type, attrs),
         {:ok, range} <- resolve_wrap_range(tr.doc, range_or_pos) do
      do_wrap_range_in_list(tr, range, resolved_list_type, attrs)
    end
  end

  def wrap_in_list(_tr, _range_or_pos, _list_type, _attrs), do: {:error, :invalid_node_type}

  @doc """
  Wrap the blocks between `from_pos` and `to_pos` in a list of type
  `list_type` with `attrs`.

  Equivalent to `wrap_in_list(tr, {from_pos, to_pos}, list_type, attrs)`.
  """
  @spec wrap_in_list(
          Transform.transform_like(),
          integer(),
          integer(),
          NodeType.t(),
          map() | nil
        ) :: transform_result()
  def wrap_in_list(tr, from_pos, to_pos, list_type, attrs)
      when is_integer(from_pos) and is_integer(to_pos) do
    wrap_in_list(tr, {from_pos, to_pos}, list_type, attrs)
  end

  def wrap_in_list(_tr, _from_pos, _to_pos, _list_type, _attrs), do: {:error, :invalid_position}

  @doc """
  Raising variant of `wrap_in_list/3-4`. Raises `ProsemirrorEx.Transform.TransformError`
  on failure.
  """
  @spec wrap_in_list!(
          Transform.transform_like(),
          NodeRange.t() | pos_or_range(),
          NodeType.t(),
          map() | nil
        ) :: Transform.transform_like()
  def wrap_in_list!(tr, range_or_pos, list_type, attrs \\ nil) do
    unwrap_or_raise!(wrap_in_list(tr, range_or_pos, list_type, attrs))
  end

  @doc """
  Raising variant of `wrap_in_list/5`. Raises `ProsemirrorEx.Transform.TransformError`
  on failure.
  """
  @spec wrap_in_list!(
          Transform.transform_like(),
          integer(),
          integer(),
          NodeType.t(),
          map() | nil
        ) :: Transform.transform_like()
  def wrap_in_list!(tr, from_pos, to_pos, list_type, attrs) do
    unwrap_or_raise!(wrap_in_list(tr, from_pos, to_pos, list_type, attrs))
  end

  @doc """
  Wrap the given `%ProsemirrorEx.Model.NodeRange{}` in a list of type `list_type`
  with optional `attrs`.

  Port of `wrapRangeInList` from `prosemirror-schema-list`.
  """
  @spec wrap_range_in_list(
          Transform.transform_like(),
          NodeRange.t(),
          NodeType.t(),
          map() | nil
        ) :: transform_result()
  def wrap_range_in_list(tr, range, list_type, attrs \\ nil)

  def wrap_range_in_list(tr, %NodeRange{} = range, %NodeType{} = list_type, attrs) do
    wrap_in_list(tr, range, list_type, attrs)
  end

  def wrap_range_in_list(_tr, _range, _list_type, _attrs), do: {:error, :invalid_range}

  @doc """
  Split a non-empty textblock inside a list item by also splitting that list item.

  When called inside an empty trailing textblock of a nested list item, splits out
  of the wrapping list item. When called inside an empty trailing textblock of a
  top-level list item, exits the list to a paragraph via `lift_list_item/3` (falling
  back to a split if lifting is disallowed by the parent schema).

  Returns `{:ok, updated_tr}` or `{:error, reason}`.
  """
  @spec split_list_item(
          Transform.transform_like(),
          pos_or_range(),
          NodeType.t(),
          map() | nil
        ) :: transform_result()
  def split_list_item(tr, pos_or_range, item_type, item_attrs \\ nil)

  def split_list_item(tr, pos_or_range, %NodeType{} = item_type, item_attrs) do
    with :ok <- check_transform_like(tr),
         {:ok, resolved_item_type} <- resolve_schema_type(tr.doc, item_type),
         :ok <- validate_attrs(resolved_item_type, item_attrs),
         {:ok, r_from, r_to} <- resolve_pos_or_range(tr.doc, pos_or_range),
         {:ok, grand_parent} <- check_in_list_item(r_from, r_to, resolved_item_type) do
      do_split_list_item(tr, r_from, r_to, grand_parent, resolved_item_type, item_attrs)
    end
  end

  def split_list_item(_tr, _pos_or_range, _item_type, _item_attrs),
    do: {:error, :invalid_node_type}

  @doc """
  Raising variant of `split_list_item/3-4`. Raises `ProsemirrorEx.Transform.TransformError`
  on failure.
  """
  @spec split_list_item!(
          Transform.transform_like(),
          pos_or_range(),
          NodeType.t(),
          map() | nil
        ) :: Transform.transform_like()
  def split_list_item!(tr, pos_or_range, item_type, item_attrs \\ nil) do
    unwrap_or_raise!(split_list_item(tr, pos_or_range, item_type, item_attrs))
  end

  @doc """
  Lift the list item around `pos_or_range` up into a wrapping list or out of
  the list into its enclosing container.

  Returns `{:ok, updated_tr}` or `{:error, reason}`.
  """
  @spec lift_list_item(Transform.transform_like(), pos_or_range(), NodeType.t()) ::
          transform_result()
  def lift_list_item(tr, pos_or_range, %NodeType{} = item_type) do
    with :ok <- check_transform_like(tr),
         {:ok, resolved_item_type} <- resolve_schema_type(tr.doc, item_type),
         {:ok, r_from, r_to} <- resolve_pos_or_range(tr.doc, pos_or_range),
         {:ok, range} <- find_item_range(r_from, r_to, resolved_item_type) do
      if range.depth >= 1 and
           ResolvedPos.node(range.from, range.depth - 1).type.name == resolved_item_type.name do
        lift_to_outer_list(tr, resolved_item_type, range)
      else
        lift_out_of_list(tr, range)
      end
    end
  end

  def lift_list_item(_tr, _pos_or_range, _item_type), do: {:error, :invalid_node_type}

  @doc """
  Raising variant of `lift_list_item/3`. Raises `ProsemirrorEx.Transform.TransformError`
  on failure.
  """
  @spec lift_list_item!(Transform.transform_like(), pos_or_range(), NodeType.t()) ::
          Transform.transform_like()
  def lift_list_item!(tr, pos_or_range, item_type) do
    unwrap_or_raise!(lift_list_item(tr, pos_or_range, item_type))
  end

  @doc """
  Sink the list item around `pos_or_range` down into an inner nested list inside
  the preceding sibling list item.

  Returns `{:ok, updated_tr}` or `{:error, reason}`.
  """
  @spec sink_list_item(Transform.transform_like(), pos_or_range(), NodeType.t()) ::
          transform_result()
  def sink_list_item(tr, pos_or_range, %NodeType{} = item_type) do
    with :ok <- check_transform_like(tr),
         {:ok, resolved_item_type} <- resolve_schema_type(tr.doc, item_type),
         {:ok, r_from, r_to} <- resolve_pos_or_range(tr.doc, pos_or_range),
         {:ok, range} <- find_item_range(r_from, r_to, resolved_item_type) do
      do_sink_list_item(tr, range, resolved_item_type)
    end
  end

  def sink_list_item(_tr, _pos_or_range, _item_type), do: {:error, :invalid_node_type}

  @doc """
  Raising variant of `sink_list_item/3`. Raises `ProsemirrorEx.Transform.TransformError`
  on failure.
  """
  @spec sink_list_item!(Transform.transform_like(), pos_or_range(), NodeType.t()) ::
          Transform.transform_like()
  def sink_list_item!(tr, pos_or_range, item_type) do
    unwrap_or_raise!(sink_list_item(tr, pos_or_range, item_type))
  end

  # ── Transform Implementation Helpers ─────────────────────────────────

  defp unwrap_or_raise!({:ok, tr}), do: tr

  defp unwrap_or_raise!({:error, reason}) do
    raise TransformError, message: "List transform failed: #{inspect(reason)}"
  end

  defp check_transform_like(%{doc: %Node{}, steps: steps, docs: docs, mapping: %Mapping{}})
       when is_list(steps) and is_list(docs),
       do: :ok

  defp check_transform_like(_), do: {:error, :invalid_transform}

  defp resolve_schema_type(%Node{type: %{schema: nil}}, %NodeType{} = type), do: {:ok, type}

  defp resolve_schema_type(%Node{type: %{schema: schema}}, %NodeType{name: name}) do
    case Map.get(schema.nodes, name) do
      nil -> {:error, :unknown_node_type}
      schema_type -> {:ok, schema_type}
    end
  end

  defp check_list_type(
         %NodeType{is_block: true, is_leaf: false, inline_content: false} = type,
         schema
       ) do
    if list_node_type?(type, schema) do
      :ok
    else
      {:error, :not_a_list_type}
    end
  end

  defp check_list_type(_type, _schema), do: {:error, :not_a_list_type}

  defp list_node_type?(type, schema) do
    cond do
      type.name in ["bullet_list", "ordered_list", "bulletList", "orderedList"] ->
        true

      NodeType.is_in_group(type, "list") ->
        true

      type.name in [
        "doc",
        "blockquote",
        "table",
        "table_row",
        "table_cell",
        "table_header",
        "tableRow",
        "tableCell",
        "tableHeader"
      ] ->
        false

      true ->
        wraps_list_item?(type, schema)
    end
  end

  defp wraps_list_item?(type, doc_schema) do
    schema = type.schema || doc_schema
    cm = type.content_match && ContentMatch.with_schema(type.content_match, schema)
    default_child = cm && ContentMatch.default_type(cm)

    default_child != nil and
      (default_child.name in ["list_item", "listItem"] or
         String.ends_with?(default_child.name, "_item") or
         String.ends_with?(default_child.name, "Item"))
  end

  defp validate_attrs(_type, nil), do: :ok

  defp validate_attrs(type, attrs) when is_map(attrs) and not is_struct(attrs) do
    NodeType.check_attrs_map(type, attrs)
    computed = NodeType.compute_attrs(type, attrs)
    NodeType.check_attrs(type, computed)
    :ok
  rescue
    _ -> {:error, :invalid_attrs}
  end

  defp validate_attrs(_type, _attrs), do: {:error, :invalid_attrs}

  defp resolve_pos_or_range(doc, pos) when is_integer(pos) do
    size = doc.content.size

    if pos >= 0 and pos <= size do
      rpos = Node.resolve(doc, pos)

      if valid_utf16_boundary?(rpos) do
        {:ok, rpos, rpos}
      else
        {:error, :invalid_position}
      end
    else
      {:error, :invalid_position}
    end
  end

  defp resolve_pos_or_range(doc, {from, to}) when is_integer(from) and is_integer(to) do
    size = doc.content.size

    if from >= 0 and from <= to and to <= size do
      r_from = Node.resolve(doc, from)
      r_to = Node.resolve(doc, to)

      if valid_utf16_boundary?(r_from) and valid_utf16_boundary?(r_to) do
        {:ok, r_from, r_to}
      else
        {:error, :invalid_position}
      end
    else
      {:error, :invalid_position}
    end
  end

  defp resolve_pos_or_range(_doc, _other), do: {:error, :invalid_position}

  defp valid_utf16_boundary?(%ResolvedPos{} = rpos) do
    offset = ResolvedPos.text_offset(rpos)

    if offset == 0 do
      true
    else
      parent = ResolvedPos.parent(rpos)
      child = Node.child(parent, ResolvedPos.index(rpos))
      not mid_surrogate_offset?(child.text, offset, 0)
    end
  end

  defp mid_surrogate_offset?(<<>>, _target, _u16), do: false

  defp mid_surrogate_offset?(<<c::utf8, rest::binary>>, target, u16) do
    units = if c > 0xFFFF, do: 2, else: 1

    cond do
      u16 + units == target -> false
      u16 + units > target -> true
      true -> mid_surrogate_offset?(rest, target, u16 + units)
    end
  end

  defp resolve_wrap_range(doc, %NodeRange{} = range) do
    size = doc.content.size

    if range.from.pos >= 0 and range.to.pos <= size and
         NodeRange.start_index(range) < NodeRange.end_index(range) do
      {:ok, range}
    else
      {:error, :invalid_range}
    end
  end

  defp resolve_wrap_range(doc, pos_or_range) do
    with {:ok, r_from, r_to} <- resolve_pos_or_range(doc, pos_or_range) do
      case ResolvedPos.block_range(r_from, r_to) do
        %NodeRange{} = range ->
          if NodeRange.start_index(range) < NodeRange.end_index(range) do
            {:ok, range}
          else
            {:error, :no_block_range}
          end

        nil ->
          {:error, :no_block_range}
      end
    end
  end

  defp do_wrap_range_in_list(tr, range, list_type, attrs) do
    case prepare_wrap_ranges(tr.doc, range, list_type) do
      {:ok, outer_range, inner_range, do_join?} ->
        case Structure.find_wrapping(outer_range, list_type, attrs, inner_range) do
          nil -> {:error, :cannot_wrap}
          wrappers -> apply_wrap_in_list(tr, inner_range, wrappers, do_join?, list_type)
        end

      {:error, _} = err ->
        err
    end
  end

  defp prepare_wrap_ranges(doc, range, list_type) do
    join_candidate? =
      range.depth >= 2 and
        NodeType.compatible_content(
          ResolvedPos.node(range.from, range.depth - 1).type,
          list_type
        ) and
        NodeRange.start_index(range) == 0

    if join_candidate? do
      if ResolvedPos.index(range.from, range.depth - 1) == 0 do
        {:error, :cannot_wrap}
      else
        r_insert = Node.resolve(doc, NodeRange.start(range) - 2)
        outer_range = NodeRange.new(r_insert, r_insert, range.depth)

        expanded_range =
          if NodeRange.end_index(range) < Node.child_count(NodeRange.parent(range)) do
            r_end = Node.resolve(doc, ResolvedPos.end_pos(range.to, range.depth))
            NodeRange.new(range.from, r_end, range.depth)
          else
            range
          end

        {:ok, outer_range, expanded_range, true}
      end
    else
      {:ok, range, range, false}
    end
  end

  defp apply_wrap_in_list(tr, range, wrappers, do_join?, list_type) do
    schema = tr.doc.type.schema
    offset = if do_join?, do: 2, else: 0
    range_start = NodeRange.start(range)
    range_end = NodeRange.end_pos(range)

    content =
      wrappers
      |> Enum.reverse()
      |> Enum.reduce(Fragment.empty(), fn wrapper, acc ->
        w_type = hydrate_type(wrapper.type, schema)
        Fragment.from(NodeType.create(w_type, Map.get(wrapper, :attrs), acc))
      end)

    step =
      ReplaceAroundStep.new(
        range_start - offset,
        range_end,
        range_start,
        range_end,
        Slice.new(content, 0, 0),
        length(wrappers),
        true
      )

    with {:ok, next_tr} <- safe_step(tr, step) do
      split_wrapped_items(
        next_tr,
        range,
        wrappers,
        range_start + length(wrappers) - offset,
        list_type
      )
    end
  end

  defp split_wrapped_items(tr, range, wrappers, init_split_pos, list_type) do
    found =
      wrappers
      |> Enum.with_index(1)
      |> Enum.find_value(0, fn {w, idx} ->
        if w.type.name == list_type.name, do: idx
      end)

    split_depth = length(wrappers) - found
    start_idx = NodeRange.start_index(range)
    end_idx = NodeRange.end_index(range)
    parent = NodeRange.parent(range)

    if start_idx >= end_idx do
      {:ok, tr}
    else
      {final_tr, _pos} =
        Enum.reduce(start_idx..(end_idx - 1)//1, {tr, init_split_pos}, fn i, {acc_tr, pos} ->
          split_and_advance(acc_tr, pos, i, start_idx, split_depth, parent)
        end)

      {:ok, final_tr}
    end
  end

  defp split_and_advance(acc_tr, pos, idx, start_idx, split_depth, parent) do
    {next_tr, next_pos} =
      if idx > start_idx and split_depth > 0 and Structure.can_split(acc_tr.doc, pos, split_depth) do
        {Transform.split(acc_tr, pos, split_depth), pos + 2 * split_depth}
      else
        {acc_tr, pos}
      end

    {next_tr, next_pos + Node.node_size(Node.child(parent, idx))}
  end

  defp check_in_list_item(r_from, r_to, item_type) do
    if r_from.depth >= 2 and ResolvedPos.same_parent(r_from, r_to) do
      grand_parent = ResolvedPos.node(r_from, -1)

      cond do
        grand_parent.type.name != item_type.name ->
          {:error, :not_in_list_item}

        not Node.is_textblock(ResolvedPos.parent(r_from)) ->
          {:error, :not_in_textblock}

        true ->
          {:ok, grand_parent}
      end
    else
      {:error, :not_in_list_item}
    end
  end

  defp do_split_list_item(tr, r_from, r_to, grand_parent, item_type, item_attrs) do
    empty_trailing? =
      ResolvedPos.parent(r_from).content.size == 0 and
        Node.child_count(grand_parent) == ResolvedPos.index_after(r_from, -1)

    if empty_trailing? do
      handle_empty_trailing_split(tr, r_from, r_to, grand_parent, item_type, item_attrs)
    else
      do_normal_split_list_item(tr, r_from, r_to, grand_parent, item_type, item_attrs)
    end
  end

  defp handle_empty_trailing_split(tr, r_from, r_to, grand_parent, item_type, item_attrs) do
    nested_empty? =
      r_from.depth > 3 and
        ResolvedPos.node(r_from, -3).type.name == item_type.name and
        ResolvedPos.index(r_from, -2) == Node.child_count(ResolvedPos.node(r_from, -2)) - 1

    if nested_empty? do
      split_nested_empty_item(tr, r_from, item_type, item_attrs)
    else
      case lift_list_item(tr, r_from.pos, item_type) do
        {:ok, _} = ok ->
          ok

        {:error, _} ->
          do_normal_split_list_item(tr, r_from, r_to, grand_parent, item_type, item_attrs)
      end
    end
  end

  defp split_nested_empty_item(tr, r_from, item_type, item_attrs) do
    depth_before =
      cond do
        ResolvedPos.index(r_from, -1) > 0 -> 1
        ResolvedPos.index(r_from, -2) > 0 -> 2
        true -> 3
      end

    wrap =
      Enum.reduce(
        (r_from.depth - depth_before)..(r_from.depth - 3)//-1,
        Fragment.empty(),
        fn d, acc ->
          Fragment.from(Node.copy(ResolvedPos.node(r_from, d), acc))
        end
      )

    depth_after =
      cond do
        ResolvedPos.index_after(r_from, -1) < Node.child_count(ResolvedPos.node(r_from, -2)) -> 1
        ResolvedPos.index_after(r_from, -2) < Node.child_count(ResolvedPos.node(r_from, -3)) -> 2
        true -> 3
      end

    case NodeType.create_and_fill(item_type, item_attrs) do
      nil ->
        {:error, :cannot_split}

      new_item ->
        wrap_frag = Fragment.append(wrap, Fragment.from(new_item))
        start_pos = ResolvedPos.before(r_from, r_from.depth - (depth_before - 1))
        end_pos = ResolvedPos.after_pos(r_from, -depth_after)
        slice = Slice.new(wrap_frag, 4 - depth_before, 0)
        safe_replace_step(tr, start_pos, end_pos, slice)
    end
  end

  defp do_normal_split_list_item(tr, r_from, r_to, grand_parent, item_type, item_attrs) do
    next_type =
      if r_to.pos == ResolvedPos.end_pos(r_from) do
        ContentMatch.default_type(Node.content_match_at(grand_parent, 0))
      else
        nil
      end

    types_after = build_split_types(next_type, item_type, item_attrs)

    with {:ok, del_tr} <- delete_if_nonempty(tr, r_from.pos, r_to.pos) do
      if Structure.can_split(del_tr.doc, r_from.pos, 2, types_after) do
        safe_split(del_tr, r_from.pos, 2, types_after)
      else
        {:error, :cannot_split}
      end
    end
  end

  defp safe_split(tr, pos, depth, types_after) do
    {:ok, Transform.split(tr, pos, depth, types_after)}
  rescue
    _e in TransformError -> {:error, :cannot_split}
  end

  defp build_split_types(nil, _item_type, nil), do: nil

  defp build_split_types(nil, item_type, item_attrs) do
    [%{type: item_type, attrs: item_attrs}, nil]
  end

  defp build_split_types(next_type, item_type, item_attrs) do
    item_spec = if item_attrs, do: %{type: item_type, attrs: item_attrs}, else: nil
    [item_spec, %{type: next_type, attrs: nil}]
  end

  defp delete_if_nonempty(tr, from, to) when from < to do
    safe_replace_step(tr, from, to, Slice.empty())
  end

  defp delete_if_nonempty(tr, _from, _to), do: {:ok, tr}

  defp find_item_range(r_from, r_to, item_type) do
    range =
      ResolvedPos.block_range(r_from, r_to, fn node ->
        Node.child_count(node) > 0 and Node.first_child(node).type.name == item_type.name
      end)

    case range do
      %NodeRange{} = r -> {:ok, r}
      nil -> {:error, :not_in_list_item}
    end
  end

  defp lift_to_outer_list(tr, item_type, range) do
    map_from = length(tr.steps)
    end_pos = NodeRange.end_pos(range)
    end_of_list = ResolvedPos.end_pos(range.to, range.depth)

    with {:ok, tr, range} <-
           maybe_move_trailing_siblings(tr, item_type, range, end_pos, end_of_list),
         {:ok, target} <- fetch_lift_target(range),
         {:ok, tr} <- safe_lift(tr, range, target) do
      after_pos =
        tr.mapping
        |> Mapping.slice(map_from)
        |> Mapping.map(end_pos, -1)
        |> Kernel.-(1)

      {:ok, maybe_join_after_lift(tr, after_pos)}
    end
  end

  defp maybe_move_trailing_siblings(tr, item_type, range, end_pos, end_of_list)
       when end_pos < end_of_list do
    outer_attrs =
      if NodeType.has_required_attrs?(item_type) do
        ResolvedPos.node(range.from, range.depth - 1).attrs
      else
        nil
      end

    wrapper = NodeType.create(item_type, outer_attrs, Node.copy(NodeRange.parent(range)))

    step =
      ReplaceAroundStep.new(
        end_pos - 1,
        end_of_list,
        end_pos,
        end_of_list,
        Slice.new(Fragment.from(wrapper), 1, 0),
        1,
        true
      )

    with {:ok, next_tr} <- safe_step(tr, step) do
      next_range =
        NodeRange.new(
          Node.resolve(next_tr.doc, range.from.pos),
          Node.resolve(next_tr.doc, end_of_list),
          range.depth
        )

      {:ok, next_tr, next_range}
    end
  end

  defp maybe_move_trailing_siblings(tr, _item_type, range, _end_pos, _end_of_list) do
    {:ok, tr, range}
  end

  defp fetch_lift_target(range) do
    case Structure.lift_target(range) do
      nil -> {:error, :cannot_lift}
      target -> {:ok, target}
    end
  end

  defp safe_lift(tr, range, target) do
    {:ok, Transform.lift(tr, range, target)}
  rescue
    _e in TransformError -> {:error, :cannot_lift}
  end

  defp maybe_join_after_lift(tr, after_pos) do
    if after_pos >= 0 and after_pos <= tr.doc.content.size do
      r_after = Node.resolve(tr.doc, after_pos)
      before_node = ResolvedPos.node_before(r_after)
      after_node = ResolvedPos.node_after(r_after)

      if before_node != nil and after_node != nil and
           before_node.type.name == after_node.type.name and
           Structure.can_join(tr.doc, r_after.pos) do
        Transform.join(tr, r_after.pos)
      else
        tr
      end
    else
      tr
    end
  end

  defp lift_out_of_list(tr, range) do
    map_from = length(tr.steps)
    list = NodeRange.parent(range)

    with {:ok, merged_tr} <- merge_selected_list_items(tr, range, list),
         {:ok, step} <- build_lift_out_step(merged_tr, range, list, map_from) do
      safe_step(merged_tr, step)
    end
  end

  defp merge_selected_list_items(tr, range, list) do
    start_idx = NodeRange.start_index(range)
    end_idx = NodeRange.end_index(range)

    if end_idx - 1 > start_idx do
      Enum.reduce_while(
        (end_idx - 1)..(start_idx + 1)//-1,
        {:ok, {tr, NodeRange.end_pos(range)}},
        fn i, {:ok, {acc_tr, pos}} ->
          next_pos = pos - Node.node_size(Node.child(list, i))

          case safe_replace_step(acc_tr, next_pos - 1, next_pos + 1, Slice.empty()) do
            {:ok, next_tr} -> {:cont, {:ok, {next_tr, next_pos}}}
            {:error, _} = err -> {:halt, err}
          end
        end
      )
      |> case do
        {:ok, {final_tr, _pos}} -> {:ok, final_tr}
        {:error, _} = err -> err
      end
    else
      {:ok, tr}
    end
  end

  defp build_lift_out_step(tr, range, list, map_from) do
    r_start = Node.resolve(tr.doc, NodeRange.start(range))
    item = ResolvedPos.node_after(r_start)
    mapped_end = tr.mapping |> Mapping.slice(map_from) |> Mapping.map(NodeRange.end_pos(range))

    if item == nil or mapped_end != r_start.pos + Node.node_size(item) do
      {:error, :cannot_lift}
    else
      at_start? = NodeRange.start_index(range) == 0
      at_end? = NodeRange.end_index(range) == Node.child_count(list)
      parent = ResolvedPos.node(r_start, -1)
      index_before = ResolvedPos.index(r_start, -1)

      replacement =
        Fragment.append(
          item.content,
          if(at_end?, do: Fragment.empty(), else: Fragment.from(list))
        )

      if Node.can_replace(
           parent,
           index_before + if(at_start?, do: 0, else: 1),
           index_before + 1,
           replacement
         ) do
        start_pos = r_start.pos
        end_pos = start_pos + Node.node_size(item)

        slice_content =
          Fragment.append(
            if(at_start?,
              do: Fragment.empty(),
              else: Fragment.from(Node.copy(list, Fragment.empty()))
            ),
            if(at_end?,
              do: Fragment.empty(),
              else: Fragment.from(Node.copy(list, Fragment.empty()))
            )
          )

        slice =
          Slice.new(slice_content, if(at_start?, do: 0, else: 1), if(at_end?, do: 0, else: 1))

        {:ok,
         ReplaceAroundStep.new(
           start_pos - if(at_start?, do: 1, else: 0),
           end_pos + if(at_end?, do: 1, else: 0),
           start_pos + 1,
           end_pos - 1,
           slice,
           if(at_start?, do: 0, else: 1)
         )}
      else
        {:error, :cannot_lift}
      end
    end
  end

  defp do_sink_list_item(tr, range, item_type) do
    start_idx = NodeRange.start_index(range)

    if start_idx == 0 do
      {:error, :cannot_sink_first_item}
    else
      parent = NodeRange.parent(range)
      node_before = Node.child(parent, start_idx - 1)
      do_sink_into_sibling(tr, range, parent, node_before, item_type)
    end
  end

  defp do_sink_into_sibling(
         tr,
         range,
         parent,
         %{type: %{name: name}} = node_before,
         %{name: name} = item_type
       ) do
    last = Node.last_child(node_before)
    nested_before? = last != nil and last.type.name == parent.type.name

    can_sink? =
      if nested_before? do
        Node.can_replace_with(last, Node.child_count(last), Node.child_count(last), item_type)
      else
        Node.can_replace_with(
          node_before,
          Node.child_count(node_before),
          Node.child_count(node_before),
          parent.type
        )
      end

    if can_sink? do
      inner =
        if nested_before?, do: Fragment.from(NodeType.create(item_type)), else: Fragment.empty()

      list_attrs = if NodeType.has_required_attrs?(parent.type), do: parent.attrs, else: nil
      list_node = NodeType.create(parent.type, list_attrs, inner)
      outer = NodeType.create(item_type, nil, Fragment.from(list_node))
      open_start = if nested_before?, do: 3, else: 1
      slice = Slice.new(Fragment.from(outer), open_start, 0)
      before_pos = NodeRange.start(range)
      after_pos = NodeRange.end_pos(range)

      step =
        ReplaceAroundStep.new(
          before_pos - open_start,
          after_pos,
          before_pos,
          after_pos,
          slice,
          1,
          true
        )

      safe_step(tr, step)
    else
      {:error, :cannot_sink}
    end
  end

  defp do_sink_into_sibling(_tr, _range, _parent, _node_before, _item_type) do
    {:error, :cannot_sink}
  end

  defp safe_replace_step(tr, from, to, slice) do
    case Replace.replace_step(tr.doc, from, to, slice) do
      nil -> {:error, :cannot_replace}
      step -> safe_step(tr, step)
    end
  end

  defp safe_step(tr, step) do
    {next_tr, result} = Transform.maybe_step(tr, step)

    if result.failed do
      {:error, result.failed}
    else
      {:ok, next_tr}
    end
  end

  defp hydrate_type(%NodeType{schema: nil} = type, fallback_schema) when fallback_schema != nil do
    %{
      type
      | schema: fallback_schema,
        content_match: ContentMatch.with_schema(type.content_match, fallback_schema)
    }
  end

  defp hydrate_type(type, _fallback_schema), do: type
end
