defmodule ProsemirrorEx.Builder do
  @moduledoc """
  Schema-agnostic document builder DSL with `"<a>"` / `"<b>"` UTF-16 position
  tag tracking.

  Ports the core document-building ergonomics of `prosemirror-test-builder` as a
  pure-functional public API usable with any `ProsemirrorEx.Model.Schema`
  (including `Schema.Basic`, `Schema.List`, `Schema.Tiptap`, and custom
  `OrderedMap`-built schemas).

  ## Example

      schema = ProsemirrorEx.Schema.Tiptap.schema()

      {doc, tags} =
        ProsemirrorEx.Builder.node(schema, "doc", [
          ProsemirrorEx.Builder.node(schema, "paragraph", [
            "Hello ",
            ProsemirrorEx.Builder.mark(schema, "bold", ["<a>world<b>"])
          ])
        ])

  ## Examples

      iex> alias ProsemirrorEx.Builder
      iex> alias ProsemirrorEx.Schema.Tiptap
      iex> schema = Tiptap.schema()
      iex> {doc, tags} = Builder.node(schema, "doc", [Builder.node(schema, "paragraph", ["Hello <a>world<b>"])])
      iex> tags
      %{"a" => 7, "b" => 12}
      iex> ProsemirrorEx.Model.Node.text_content(doc)
      "Hello world"
  """

  alias ProsemirrorEx.Model.{Fragment, Mark, MarkType, Node, NodeType, Schema, Utf16}

  @tag_regex ~r/<(\w+)>/
  @node_opts [:check, :tags]

  @type tags :: %{String.t() => non_neg_integer()}
  @type built_node :: {Node.t(), tags()}
  @type built_mark :: {:flat, [Node.t()], tags()}
  @type child :: String.t() | built_node() | built_mark() | Node.t()
  @type opts :: [check: boolean(), tags: boolean()]

  @doc """
  Extracts a map of builder closures keyed by node and mark wire names for
  `schema`, optionally merged with custom `specs` (e.g. `h1`, `a`, `img`).

  - Non-leaf node builders and mark builders are 2-arity functions: `(attrs, children)`.
  - Leaf node builders are 1-arity functions: `(attrs)`.
  - Custom `specs` accept a map, keyword list, `{name, spec}` tuple list, or
    `OrderedMap` where each spec specifies `"nodeType"`/`"node_type"` or
    `"markType"`/`"mark_type"` plus optional preset attributes.
  """
  @spec builders(Schema.t(), Enumerable.t() | nil) :: %{String.t() => function()}
  def builders(%Schema{} = schema, specs \\ %{}) do
    base = build_base_builders(schema)
    apply_custom_specs(base, schema, specs)
  end

  @doc """
  Builds a node of `type_name` in `schema` with default attrs and no children.
  """
  @spec node(Schema.t(), String.t()) :: built_node()
  def node(%Schema{} = schema, type_name) when is_binary(type_name) do
    node(schema, type_name, nil, [], [])
  end

  @doc """
  Builds a node of `type_name` in `schema` with either `children` or `attrs`.
  """
  @spec node(Schema.t(), String.t(), [child()] | child() | map() | nil) :: built_node()
  def node(%Schema{} = schema, type_name, attrs)
      when is_binary(type_name) and ((is_map(attrs) and not is_struct(attrs)) or is_nil(attrs)) do
    node(schema, type_name, attrs, [], [])
  end

  def node(%Schema{} = schema, type_name, children) when is_binary(type_name) do
    node(schema, type_name, nil, children, [])
  end

  @doc """
  Builds a node of `type_name` in `schema` with `attrs` and `children`.
  """
  @spec node(Schema.t(), String.t(), map() | nil, [child()] | child()) :: built_node()
  def node(%Schema{} = schema, type_name, attrs, children) when is_binary(type_name) do
    node(schema, type_name, attrs, children, [])
  end

  @doc """
  Builds a node of `type_name` in `schema` with `attrs`, `children`, and `opts`.

  Options:
  - `:check` (boolean, default `false`) — when `true`, validates `children`
    against the node type's content expression via `NodeType.check_content/2`.
  - `:tags` (boolean, default `true`) — when `false`, disables `<name>` tag
    parsing in string children.
  """
  @spec node(Schema.t(), String.t(), map() | nil, [child()] | child(), opts()) :: built_node()
  def node(%Schema{} = schema, type_name, attrs, children, opts)
      when is_binary(type_name) and is_list(opts) do
    Keyword.validate!(opts, @node_opts)
    node_type = Schema.node_type(schema, type_name)
    normalized_attrs = normalize_attrs(attrs)
    NodeType.check_attrs_map(node_type, normalized_attrs)

    computed_attrs = NodeType.compute_attrs(node_type, empty_map_to_nil(normalized_attrs))
    NodeType.check_attrs(node_type, computed_attrs)

    parse_tags? = Keyword.get(opts, :tags, true)
    {nodes, tags} = flatten(schema, normalize_children(children), parse_tags?)
    frag = Fragment.from(nodes)

    if Keyword.get(opts, :check, false) do
      NodeType.check_content(node_type, frag)
    end

    built = NodeType.create(node_type, computed_attrs, frag, nil)
    {built, tags}
  end

  def node(%Schema{}, type_name, _attrs, _children, opts) when is_binary(type_name) do
    raise ArgumentError, "Expected keyword options, got: #{inspect(opts)}"
  end

  @doc """
  Builds a leaf node of `type_name` in `schema` with optional `attrs`.
  """
  @spec leaf(Schema.t(), String.t(), map() | nil) :: built_node()
  def leaf(%Schema{} = schema, type_name, attrs \\ nil) when is_binary(type_name) do
    node(schema, type_name, attrs, [], [])
  end

  @doc """
  Wraps `children` with `mark_name` in `schema`, returning `{:flat, nodes, tags}`.
  """
  @spec mark(Schema.t(), String.t(), [child()] | child()) :: built_mark()
  def mark(%Schema{} = schema, mark_name, children) when is_binary(mark_name) do
    mark(schema, mark_name, nil, children)
  end

  @doc """
  Wraps `children` with `mark_name` and `attrs` in `schema`, returning
  `{:flat, nodes, tags}`.
  """
  @spec mark(Schema.t(), String.t(), map() | nil, [child()] | child()) :: built_mark()
  def mark(%Schema{} = schema, mark_name, attrs, children) when is_binary(mark_name) do
    mark_type =
      case Map.fetch(schema.marks, mark_name) do
        {:ok, mt} -> mt
        :error -> raise "Unknown mark type: #{mark_name}"
      end

    normalized_attrs = normalize_attrs(attrs)
    MarkType.check_attrs_map(mark_type, normalized_attrs)

    mark_struct = MarkType.create(mark_type, empty_map_to_nil(normalized_attrs))
    MarkType.check_attrs(mark_type, mark_struct.attrs)

    {nodes, tags} = flatten(schema, normalize_children(children), true)

    marked_nodes =
      Enum.map(nodes, fn child_node ->
        new_marks = Mark.add_to_set(mark_struct, child_node.marks || [])
        %{child_node | marks: new_marks}
      end)

    {:flat, marked_nodes, tags}
  end

  @doc """
  Convenience tuple-spec builder for `schema`.

  Supports:
  - `{type_name, attrs, children}`
  - `{type_name, children}` (when `children` is a list)
  - `{type_name, attrs}` (when `attrs` is a map or `nil`, building a leaf)
  - `type_name` (building a leaf with default attrs)
  """
  @spec build(
          Schema.t(),
          String.t()
          | {String.t(), map() | nil}
          | {String.t(), [child()]}
          | {String.t(), map() | nil, [child()] | child()}
        ) :: built_node()
  def build(%Schema{} = schema, {type_name, attrs, children}) when is_binary(type_name) do
    node(schema, type_name, attrs, children)
  end

  def build(%Schema{} = schema, {type_name, children})
      when is_binary(type_name) and is_list(children) do
    node(schema, type_name, nil, children)
  end

  def build(%Schema{} = schema, {type_name, attrs})
      when is_binary(type_name) and ((is_map(attrs) and not is_struct(attrs)) or is_nil(attrs)) do
    leaf(schema, type_name, attrs)
  end

  def build(%Schema{} = schema, type_name) when is_binary(type_name) do
    leaf(schema, type_name, nil)
  end

  @doc """
  Parses `<name>` position markers out of `str` relative to `base_pos` using
  UTF-16 code-unit offsets.

  Returns `{clean_text, tags_map}`.
  """
  @spec extract_tags(String.t(), non_neg_integer()) :: {String.t(), tags()}
  def extract_tags(str, base_pos \\ 0)
      when is_binary(str) and is_integer(base_pos) and base_pos >= 0 do
    if String.contains?(str, "<") do
      do_extract_tags(str, base_pos)
    else
      {str, %{}}
    end
  end

  @doc """
  Returns `str` with all `<name>` position markers removed.
  """
  @spec strip_tags(String.t()) :: String.t()
  def strip_tags(str) when is_binary(str) do
    {clean, _tags} = extract_tags(str, 0)
    clean
  end

  # ── Internal builders helpers ────────────────────────────────────────

  defp build_base_builders(schema) do
    node_builders =
      for {name, %NodeType{} = nt} <- schema.nodes, name != "text", into: %{} do
        fun =
          if nt.is_leaf do
            fn attrs -> leaf(schema, name, attrs) end
          else
            fn attrs, children -> node(schema, name, attrs, children) end
          end

        {name, fun}
      end

    Enum.reduce(schema.marks, node_builders, fn {name, %MarkType{}}, acc ->
      Map.put(acc, name, fn attrs, children -> mark(schema, name, attrs, children) end)
    end)
  end

  defp apply_custom_specs(base, _schema, nil), do: base

  defp apply_custom_specs(base, schema, specs) do
    specs
    |> Enum.to_list()
    |> Enum.reduce(base, fn {alias_name, spec}, acc ->
      key = to_string(alias_name)
      builder_fn = build_custom_spec_fn(schema, key, spec)
      Map.put(acc, key, builder_fn)
    end)
  end

  defp build_custom_spec_fn(schema, alias_name, spec) when is_map(spec) and not is_struct(spec) do
    node_type_name = spec["nodeType"] || spec["node_type"] || spec[:nodeType] || spec[:node_type]
    mark_type_name = spec["markType"] || spec["mark_type"] || spec[:markType] || spec[:mark_type]
    preset = extract_preset_attrs(spec)

    cond do
      is_binary(node_type_name) ->
        nt = Schema.node_type(schema, node_type_name)

        if nt.is_leaf do
          fn attrs -> leaf(schema, node_type_name, merge_preset_attrs(preset, attrs)) end
        else
          fn attrs, children ->
            node(schema, node_type_name, merge_preset_attrs(preset, attrs), children)
          end
        end

      is_binary(mark_type_name) ->
        unless Map.has_key?(schema.marks, mark_type_name) do
          raise "Unknown mark type: #{mark_type_name}"
        end

        fn attrs, children ->
          mark(schema, mark_type_name, merge_preset_attrs(preset, attrs), children)
        end

      true ->
        raise ArgumentError,
              "Builder spec for #{inspect(alias_name)} must specify nodeType or markType"
    end
  end

  defp build_custom_spec_fn(_schema, alias_name, spec) do
    raise ArgumentError,
          "Builder spec for #{inspect(alias_name)} must be a map, got: #{inspect(spec)}"
  end

  defp extract_preset_attrs(spec) do
    cond do
      Map.has_key?(spec, "attrs") ->
        normalize_attrs(Map.get(spec, "attrs"))

      Map.has_key?(spec, :attrs) ->
        normalize_attrs(Map.get(spec, :attrs))

      true ->
        spec
        |> Map.drop([
          "nodeType",
          "node_type",
          "markType",
          "mark_type",
          :nodeType,
          :node_type,
          :markType,
          :mark_type
        ])
        |> normalize_attrs()
    end
  end

  defp merge_preset_attrs(nil, attrs), do: attrs
  defp merge_preset_attrs(preset, nil), do: preset

  defp merge_preset_attrs(preset, attrs) when is_map(attrs) and not is_struct(attrs) do
    Map.merge(preset, normalize_attrs(attrs))
  end

  defp merge_preset_attrs(_preset, attrs), do: attrs

  # ── Internal flattening & tag extraction ─────────────────────────────

  defp normalize_children(children) when is_list(children), do: children
  defp normalize_children(child), do: [child]

  defp normalize_attrs(nil), do: nil

  defp normalize_attrs(attrs) when is_map(attrs) and not is_struct(attrs) do
    Map.new(attrs, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), v}
      {k, v} -> {k, v}
    end)
  end

  defp normalize_attrs(other), do: other

  defp empty_map_to_nil(map) when map == %{}, do: nil
  defp empty_map_to_nil(other), do: other

  defp flatten(schema, children, parse_tags?) do
    {rev_nodes, tags, _pos} =
      Enum.reduce(children, {[], %{}, 0}, &flatten_child(schema, &1, &2, parse_tags?))

    {Enum.reverse(rev_nodes), tags}
  end

  defp flatten_child(schema, str, {rev_nodes, tags, pos}, parse_tags?) when is_binary(str) do
    {text, new_tags} = if parse_tags?, do: extract_tags(str, pos), else: {str, %{}}
    merged_tags = merge_tags(tags, new_tags)

    if text != "" do
      text_node = Schema.text(schema, text)
      {[text_node | rev_nodes], merged_tags, pos + text_node.text_size}
    else
      {rev_nodes, merged_tags, pos}
    end
  end

  defp flatten_child(
         _schema,
         {:flat, flat_nodes, flat_tags},
         {rev_nodes, tags, pos},
         _parse_tags?
       )
       when is_list(flat_nodes) and is_map(flat_tags) do
    offset_tags = offset_tag_map(flat_tags, pos)
    child_size = Enum.reduce(flat_nodes, 0, fn n, acc -> acc + Node.node_size(n) end)
    {Enum.reverse(flat_nodes, rev_nodes), merge_tags(tags, offset_tags), pos + child_size}
  end

  defp flatten_child(_schema, {%Node{} = child_node, child_tags}, {rev_nodes, tags, pos}, _p)
       when is_map(child_tags) do
    extra = if Node.is_text(child_node), do: 0, else: 1
    offset_tags = offset_tag_map(child_tags, pos + extra)
    {[child_node | rev_nodes], merge_tags(tags, offset_tags), pos + Node.node_size(child_node)}
  end

  defp flatten_child(_schema, %Node{} = child_node, {rev_nodes, tags, pos}, _parse_tags?) do
    {[child_node | rev_nodes], tags, pos + Node.node_size(child_node)}
  end

  defp flatten_child(_schema, other, _acc, _parse_tags?) do
    raise ArgumentError, "Invalid builder child: #{inspect(other)}"
  end

  defp merge_tags(tags, new_tags) when map_size(new_tags) == 0, do: tags
  defp merge_tags(tags, new_tags) when map_size(tags) == 0, do: new_tags
  defp merge_tags(tags, new_tags), do: Map.merge(tags, new_tags)

  defp offset_tag_map(tags, _offset) when map_size(tags) == 0, do: tags
  defp offset_tag_map(tags, 0), do: tags

  defp offset_tag_map(tags, offset) do
    Map.new(tags, fn {k, v} -> {k, v + offset} end)
  end

  defp do_extract_tags(str, base_pos) do
    case Regex.scan(@tag_regex, str, return: :index) do
      [] ->
        {str, %{}}

      matches ->
        {rev_chunks, tags, cur_byte, _cur_u16} =
          Enum.reduce(matches, {[], %{}, 0, base_pos}, fn match, acc ->
            consume_tag_match(str, match, acc)
          end)

        tail_len = byte_size(str) - cur_byte

        rev_chunks =
          if tail_len > 0 do
            [binary_part(str, cur_byte, tail_len) | rev_chunks]
          else
            rev_chunks
          end

        {rev_chunks |> Enum.reverse() |> IO.iodata_to_binary(), tags}
    end
  end

  defp consume_tag_match(
         str,
         [{match_start, match_len}, {cap_start, cap_len}],
         {rev_chunks, tags, cur_byte, cur_u16}
       ) do
    before_len = match_start - cur_byte

    {rev_chunks, tag_pos} =
      if before_len > 0 do
        before = binary_part(str, cur_byte, before_len)
        {[before | rev_chunks], cur_u16 + Utf16.length(before)}
      else
        {rev_chunks, cur_u16}
      end

    tag_name = binary_part(str, cap_start, cap_len)
    {rev_chunks, Map.put(tags, tag_name, tag_pos), match_start + match_len, tag_pos}
  end
end
