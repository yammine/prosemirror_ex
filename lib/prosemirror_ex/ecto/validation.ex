defmodule ProsemirrorEx.Ecto.Validation do
  @moduledoc false

  alias ProsemirrorEx.Model.{Fragment, Mark, MarkType, Node, NodeType, Schema}

  @type schema_ref :: Schema.t() | {module(), atom(), [term()]} | (-> Schema.t())
  @type validation_error :: {:error, atom(), String.t(), keyword()}

  @spec validate_schema_ref!(term()) :: schema_ref()
  def validate_schema_ref!(%Schema{} = schema), do: schema

  def validate_schema_ref!({mod, fun, args} = mfa)
      when is_atom(mod) and is_atom(fun) and is_list(args) do
    mfa
  end

  def validate_schema_ref!(fun) when is_function(fun, 0), do: fun

  def validate_schema_ref!(other) do
    raise ArgumentError,
          "Invalid ProseMirror schema reference: #{inspect(other)}. " <>
            "Expected %ProsemirrorEx.Model.Schema{}, {mod, fun, args}, or a 0-arity function."
  end

  @spec resolve_schema(schema_ref()) :: Schema.t()
  def resolve_schema(%Schema{} = schema), do: schema

  def resolve_schema({mod, fun, args}) when is_atom(mod) and is_atom(fun) and is_list(args) do
    case apply(mod, fun, args) do
      %Schema{} = schema ->
        schema

      other ->
        raise ArgumentError,
              "Expected #{inspect(mod)}.#{fun}/#{length(args)} to return %ProsemirrorEx.Model.Schema{}, got: #{inspect(other)}"
    end
  end

  def resolve_schema(fun) when is_function(fun, 0) do
    case fun.() do
      %Schema{} = schema ->
        schema

      other ->
        raise ArgumentError,
              "Expected schema resolver function to return %ProsemirrorEx.Model.Schema{}, got: #{inspect(other)}"
    end
  end

  @spec decode_and_validate(term(), Schema.t(), keyword()) ::
          {:ok, Node.t()} | validation_error()
  def decode_and_validate(json, schema, opts \\ [])

  def decode_and_validate(json, %Schema{} = schema, opts)
      when is_map(json) and not is_struct(json) do
    with :ok <- check_max_depth_opt(json, Keyword.get(opts, :max_depth)),
         {:ok, node} <- decode_json(schema, json),
         :ok <- check_top_node(node, schema, opts),
         :ok <- validate_constraints(node, Keyword.delete(opts, :max_depth)) do
      {:ok, node}
    end
  end

  def decode_and_validate(_other, %Schema{}, _opts) do
    {:error, :invalid_json, "expected a ProseMirror JSON map", []}
  end

  @spec validate_node(term(), Schema.t(), keyword()) ::
          {:ok, Node.t()} | validation_error()
  def validate_node(node, schema, opts \\ [])

  def validate_node(%Node{} = node, %Schema{} = schema, opts) do
    with {:ok, _} <- validate_basic_node(node),
         :ok <- check_top_node(node, schema, opts),
         :ok <- check_subtree_against_schema(node, schema, true),
         :ok <- validate_constraints(node, opts) do
      {:ok, node}
    end
  end

  def validate_node(_other, %Schema{}, _opts) do
    {:error, :invalid_node, "expected a ProsemirrorEx.Model.Node struct", []}
  end

  @spec validate_constraints(Node.t(), keyword()) :: :ok | validation_error()
  def validate_constraints(%Node{} = node, opts) do
    with :ok <- check_not_empty_opt(node, opts),
         :ok <- check_max_bytes_opt(node, Keyword.get(opts, :max_bytes)),
         :ok <- check_max_depth_opt(node, Keyword.get(opts, :max_depth)),
         :ok <- check_allowed_nodes_opt(node, Keyword.get(opts, :allowed_nodes)) do
      check_allowed_marks_opt(node, Keyword.get(opts, :allowed_marks))
    end
  end

  @spec validate_not_empty(term(), Schema.t() | nil) :: :ok | validation_error()
  def validate_not_empty(doc_or_json, schema \\ nil)

  def validate_not_empty(%Node{} = node, schema) do
    if empty_document?(node, schema) do
      {:error, :empty_document, "cannot be empty", []}
    else
      :ok
    end
  end

  def validate_not_empty(json, schema) when is_map(json) and not is_struct(json) do
    case validate_json_tree(json) do
      :ok ->
        if empty_json_document?(json, schema) do
          {:error, :empty_document, "cannot be empty", []}
        else
          :ok
        end

      {:error, _, _, _} = err ->
        err
    end
  end

  def validate_not_empty(_other, _schema), do: {:error, :invalid_document, "is invalid", []}

  @spec validate_max_bytes(term(), pos_integer()) :: :ok | validation_error()
  def validate_max_bytes(%Node{} = node, max_bytes)
      when is_integer(max_bytes) and max_bytes > 0 do
    with {:ok, json} <- safe_node_to_json(node),
         {:ok, iodata} <- ProsemirrorEx.JSON.encode_to_iodata(json) do
      size = IO.iodata_length(iodata)

      if size > max_bytes do
        {:error, :max_bytes_exceeded,
         "exceeds maximum size of %{max_bytes} bytes (got %{size} bytes)",
         [max_bytes: max_bytes, size: size]}
      else
        :ok
      end
    else
      {:error, _} ->
        {:error, :invalid_document, "cannot be encoded as JSON", []}
    end
  end

  def validate_max_bytes(json, max_bytes)
      when is_map(json) and not is_struct(json) and is_integer(max_bytes) and max_bytes > 0 do
    case ProsemirrorEx.JSON.encode_to_iodata(json) do
      {:ok, iodata} ->
        size = IO.iodata_length(iodata)

        if size > max_bytes do
          {:error, :max_bytes_exceeded,
           "exceeds maximum size of %{max_bytes} bytes (got %{size} bytes)",
           [max_bytes: max_bytes, size: size]}
        else
          :ok
        end

      {:error, _} ->
        {:error, :invalid_json, "cannot be encoded as JSON", []}
    end
  end

  def validate_max_bytes(_other, _max_bytes), do: {:error, :invalid_document, "is invalid", []}

  @spec validate_max_depth(term(), pos_integer()) :: :ok | validation_error()
  def validate_max_depth(%Node{} = node, max_depth)
      when is_integer(max_depth) and max_depth > 0 do
    check_node_depth(node, 1, max_depth)
  end

  def validate_max_depth(json, max_depth)
      when is_map(json) and not is_struct(json) and is_integer(max_depth) and max_depth > 0 do
    check_json_depth(json, 1, max_depth)
  end

  def validate_max_depth(_other, _max_depth), do: {:error, :invalid_document, "is invalid", []}

  @spec validate_allowed_nodes(term(), MapSet.t(String.t()) | [String.t() | atom()]) ::
          :ok | validation_error()
  def validate_allowed_nodes(%Node{} = node, allowed) do
    allowed_set = normalize_name_set(allowed)

    case find_disallowed_node(node, allowed_set) do
      nil ->
        :ok

      bad_name ->
        {:error, :disallowed_node, "contains disallowed node type %{node}", [node: bad_name]}
    end
  end

  def validate_allowed_nodes(json, allowed) when is_map(json) and not is_struct(json) do
    allowed_set = normalize_name_set(allowed)

    with :ok <- validate_json_tree(json) do
      case find_disallowed_json_node(json, allowed_set) do
        nil ->
          :ok

        :invalid ->
          {:error, :invalid_document, "is invalid", []}

        bad_name ->
          {:error, :disallowed_node, "contains disallowed node type %{node}", [node: bad_name]}
      end
    end
  end

  def validate_allowed_nodes(_other, _allowed), do: {:error, :invalid_document, "is invalid", []}

  @spec validate_allowed_marks(term(), MapSet.t(String.t()) | [String.t() | atom()]) ::
          :ok | validation_error()
  def validate_allowed_marks(%Node{} = node, allowed) do
    allowed_set = normalize_name_set(allowed)

    case find_disallowed_mark(node, allowed_set) do
      nil ->
        :ok

      bad_name ->
        {:error, :disallowed_mark, "contains disallowed mark type %{mark}", [mark: bad_name]}
    end
  end

  def validate_allowed_marks(json, allowed) when is_map(json) and not is_struct(json) do
    allowed_set = normalize_name_set(allowed)

    with :ok <- validate_json_tree(json) do
      case find_disallowed_json_mark(json, allowed_set) do
        nil ->
          :ok

        :invalid ->
          {:error, :invalid_document, "is invalid", []}

        bad_name ->
          {:error, :disallowed_mark, "contains disallowed mark type %{mark}", [mark: bad_name]}
      end
    end
  end

  def validate_allowed_marks(_other, _allowed), do: {:error, :invalid_document, "is invalid", []}

  @spec normalize_name_set([String.t() | atom()] | MapSet.t(String.t() | atom())) ::
          MapSet.t(String.t())
  def normalize_name_set(%MapSet{} = set) do
    MapSet.new(set, &to_string/1)
  end

  def normalize_name_set(list) when is_list(list) do
    MapSet.new(list, &to_string/1)
  end

  @spec check_top_node(Node.t(), Schema.t(), keyword()) :: :ok | validation_error()
  def check_top_node(node, schema, opts) do
    if Keyword.get(opts, :require_top_node, true) do
      case schema.top_node_type do
        %NodeType{name: expected} when is_binary(expected) ->
          if node.type.name == expected do
            :ok
          else
            {:error, :invalid_top_node, "expected top node type %{expected}, got %{actual}",
             [expected: expected, actual: node.type.name]}
          end

        _ ->
          {:error, :invalid_schema, "schema is missing its top node type", []}
      end
    else
      :ok
    end
  end

  # ── Internal helpers ─────────────────────────────────────────────────

  defp decode_json(schema, json) do
    case Node.decode(schema, json) do
      {:ok, node} -> {:ok, node}
      {:error, reason} -> {:error, :invalid_document, reason, []}
    end
  end

  defp validate_basic_node(node) do
    case Node.validate(node) do
      {:ok, _} -> {:ok, node}
      {:error, reason} -> {:error, :invalid_document, reason, []}
    end
  end

  defp safe_node_to_json(%Node{} = node) do
    {:ok, Node.to_json(node)}
  rescue
    e -> {:error, e}
  end

  defp check_subtree_against_schema(node, schema, is_root?) do
    do_check_subtree(node, schema, is_root?)
    :ok
  rescue
    e -> {:error, :schema_mismatch, Exception.message(e), []}
  end

  defp do_check_subtree(%Node{text: text} = node, %Schema{} = schema, _is_root?)
       when is_binary(text) do
    unless Map.has_key?(schema.nodes, "text") and node.type.name == "text" do
      raise "Unknown node type #{inspect(node.type.name)} in schema"
    end

    check_node_marks!(node.marks, schema)
  end

  defp do_check_subtree(%Node{text: nil} = node, %Schema{} = schema, is_root?) do
    node_type = Map.get(schema.nodes, node.type.name)

    unless node_type do
      raise "Unknown node type #{inspect(node.type.name)} in schema"
    end

    if node_type.is_text do
      raise "Invalid text node: text must be a string"
    end

    if is_root? and (node.marks || []) != [] do
      raise "Root node #{node.type.name} cannot carry marks"
    end

    NodeType.check_attrs_map(node_type, node.attrs)
    NodeType.compute_attrs(node_type, node.attrs)
    NodeType.check_attrs(node_type, node.attrs || %{})
    check_node_marks!(node.marks, schema)

    content = node.content || Fragment.empty()
    NodeType.check_content(node_type, content)

    Enum.each(content.content, fn child ->
      do_check_subtree(child, schema, false)
    end)
  end

  defp do_check_subtree(%Node{} = _node, %Schema{}, _is_root?) do
    raise "Invalid node: text must be a string or nil"
  end

  defp check_node_marks!(nil, _schema), do: :ok
  defp check_node_marks!([], _schema), do: :ok

  defp check_node_marks!(marks, %Schema{} = schema) when is_list(marks) do
    schema_marks =
      Enum.map(marks, fn %Mark{type: %{name: name}, attrs: attrs} ->
        mark_type = Map.get(schema.marks, name)

        unless mark_type do
          raise "Unknown mark type #{inspect(name)} in schema"
        end

        MarkType.check_attrs_map(mark_type, attrs)
        MarkType.check_attrs(mark_type, attrs || %{})
        MarkType.create(mark_type, attrs)
      end)

    canonical = Enum.reduce(schema_marks, Mark.none(), &Mark.add_to_set/2)

    unless Mark.same_set(canonical, schema_marks) do
      mark_names = Enum.map_join(marks, ", ", & &1.type.name)
      raise "Invalid collection of marks: [#{mark_names}]"
    end

    :ok
  end

  defp check_not_empty_opt(node, opts) do
    allow_empty =
      Keyword.get(opts, :allow_empty, true) and not Keyword.get(opts, :non_empty, false)

    if allow_empty, do: :ok, else: validate_not_empty(node)
  end

  defp check_max_bytes_opt(_node, nil), do: :ok
  defp check_max_bytes_opt(node, max_bytes), do: validate_max_bytes(node, max_bytes)

  defp check_max_depth_opt(_node, nil), do: :ok
  defp check_max_depth_opt(node, max_depth), do: validate_max_depth(node, max_depth)

  defp check_allowed_nodes_opt(_node, nil), do: :ok
  defp check_allowed_nodes_opt(node, allowed), do: validate_allowed_nodes(node, allowed)

  defp check_allowed_marks_opt(_node, nil), do: :ok
  defp check_allowed_marks_opt(node, allowed), do: validate_allowed_marks(node, allowed)

  @default_empty_container_types [
    "doc",
    "paragraph",
    "heading",
    "blockquote",
    "code_block",
    "codeBlock",
    "bullet_list",
    "bulletList",
    "ordered_list",
    "orderedList",
    "list_item",
    "listItem",
    "table",
    "table_row",
    "tableRow",
    "table_cell",
    "tableCell",
    "table_header",
    "tableHeader",
    "hard_break",
    "hardBreak"
  ]

  defp empty_document?(%Node{} = node, schema) do
    String.trim(Node.text_content(node)) == "" and not has_non_linebreak_leaf?(node, schema)
  end

  defp has_non_linebreak_leaf?(%Node{text: text}, _schema) when is_binary(text), do: false

  defp has_non_linebreak_leaf?(%Node{} = node, schema) do
    type = resolve_node_type_for_empty(node.type, schema)

    if (Node.is_leaf(node) or type.is_leaf == true or type.is_atom == true) and
         not linebreak_type?(type, schema) do
      true
    else
      children = (node.content || Fragment.empty()).content
      Enum.any?(children, &has_non_linebreak_leaf?(&1, schema))
    end
  end

  defp resolve_node_type_for_empty(%NodeType{name: name} = type, %Schema{nodes: nodes})
       when is_map(nodes) do
    Map.get(nodes, name, type)
  end

  defp resolve_node_type_for_empty(type, _schema), do: type

  defp linebreak_type?(%NodeType{} = type, schema) do
    resolved_schema = type.schema || schema
    lbr = resolved_schema && resolved_schema.linebreak_replacement
    (lbr != nil and type.name == lbr.name) or type.name in ["hard_break", "hardBreak"]
  end

  defp validate_json_tree(%{"type" => type} = json)
       when is_binary(type) and byte_size(type) > 0 and not is_struct(json) do
    with :ok <- validate_json_attrs(Map.get(json, "attrs")),
         :ok <- validate_json_marks(Map.get(json, "marks")),
         :ok <- validate_json_text_and_content(type, json) do
      validate_json_children(Map.get(json, "content"))
    end
  end

  defp validate_json_tree(_other), do: {:error, :invalid_document, "is invalid", []}

  defp validate_json_attrs(nil), do: :ok
  defp validate_json_attrs(attrs) when is_map(attrs) and not is_struct(attrs), do: :ok
  defp validate_json_attrs(_), do: {:error, :invalid_document, "is invalid", []}

  defp validate_json_marks(nil), do: :ok

  defp validate_json_marks(marks) when is_list(marks) do
    if Enum.all?(marks, &valid_json_mark?/1) do
      :ok
    else
      {:error, :invalid_document, "is invalid", []}
    end
  end

  defp validate_json_marks(_), do: {:error, :invalid_document, "is invalid", []}

  defp valid_json_mark?(%{"type" => type} = mark)
       when is_binary(type) and byte_size(type) > 0 and not is_struct(mark) do
    validate_json_attrs(Map.get(mark, "attrs")) == :ok
  end

  defp valid_json_mark?(_), do: false

  defp validate_json_text_and_content("text", json) do
    if is_binary(Map.get(json, "text")) and Map.get(json, "content") == nil do
      :ok
    else
      {:error, :invalid_document, "is invalid", []}
    end
  end

  defp validate_json_text_and_content(_type, json) do
    case Map.get(json, "content") do
      nil -> :ok
      children when is_list(children) -> :ok
      _ -> {:error, :invalid_document, "is invalid", []}
    end
  end

  defp validate_json_children(nil), do: :ok

  defp validate_json_children(children) when is_list(children) do
    Enum.reduce_while(children, :ok, fn child, :ok ->
      case validate_json_tree(child) do
        :ok -> {:cont, :ok}
        {:error, _, _, _} = err -> {:halt, err}
      end
    end)
  end

  defp validate_json_children(_), do: {:error, :invalid_document, "is invalid", []}

  defp empty_json_document?(%{"type" => "text", "text" => text}, _schema) when is_binary(text) do
    String.trim(text) == ""
  end

  defp empty_json_document?(%{"type" => type} = json, %Schema{nodes: nodes} = schema)
       when is_binary(type) and is_map(nodes) do
    case Map.get(nodes, type) do
      %NodeType{} = nt ->
        empty_schema_json_node?(json, nt, schema)

      nil ->
        empty_json_without_schema?(json, type, schema)
    end
  end

  defp empty_json_document?(%{"type" => type} = json, schema) when is_binary(type) do
    empty_json_without_schema?(json, type, schema)
  end

  defp empty_json_document?(_, _schema), do: false

  defp empty_schema_json_node?(json, %NodeType{} = nt, schema) do
    cond do
      linebreak_type?(nt, schema) ->
        true

      nt.is_leaf == true or nt.is_atom == true ->
        false

      true ->
        case Map.get(json, "content") do
          nil -> true
          content when is_list(content) -> Enum.all?(content, &empty_json_document?(&1, schema))
          _ -> false
        end
    end
  end

  defp empty_json_without_schema?(%{"content" => content}, type, schema) when is_list(content) do
    if type in ["hard_break", "hardBreak"] do
      true
    else
      Enum.all?(content, &empty_json_document?(&1, schema))
    end
  end

  defp empty_json_without_schema?(_json, type, _schema) do
    type in @default_empty_container_types
  end

  defp check_node_depth(_node, cur_depth, max_depth) when cur_depth > max_depth do
    {:error, :max_depth_exceeded, "exceeds maximum depth of %{max_depth} (got %{depth})",
     [max_depth: max_depth, depth: cur_depth]}
  end

  defp check_node_depth(%Node{text: text}, _cur_depth, _max_depth) when is_binary(text), do: :ok

  defp check_node_depth(%Node{content: content}, cur_depth, max_depth) do
    children = (content || Fragment.empty()).content

    Enum.reduce_while(children, :ok, fn child, :ok ->
      case check_node_depth(child, cur_depth + 1, max_depth) do
        :ok -> {:cont, :ok}
        {:error, _, _, _} = err -> {:halt, err}
      end
    end)
  end

  defp check_json_depth(_json, cur_depth, max_depth) when cur_depth > max_depth do
    {:error, :max_depth_exceeded, "exceeds maximum depth of %{max_depth} (got %{depth})",
     [max_depth: max_depth, depth: cur_depth]}
  end

  defp check_json_depth(%{"type" => type} = json, cur_depth, max_depth)
       when is_binary(type) and byte_size(type) > 0 and not is_struct(json) do
    with :ok <- validate_json_attrs(Map.get(json, "attrs")),
         :ok <- validate_json_marks(Map.get(json, "marks")),
         :ok <- validate_json_text_and_content(type, json) do
      check_json_children_depth(Map.get(json, "content"), cur_depth + 1, max_depth)
    end
  end

  defp check_json_depth(_other, _cur_depth, _max_depth) do
    {:error, :invalid_document, "is invalid", []}
  end

  defp check_json_children_depth(nil, _next_depth, _max_depth), do: :ok

  defp check_json_children_depth(children, next_depth, max_depth) when is_list(children) do
    Enum.reduce_while(children, :ok, fn child, :ok ->
      case check_json_depth(child, next_depth, max_depth) do
        :ok -> {:cont, :ok}
        {:error, _, _, _} = err -> {:halt, err}
      end
    end)
  end

  defp check_json_children_depth(_other, _next_depth, _max_depth) do
    {:error, :invalid_document, "is invalid", []}
  end

  defp find_disallowed_node(%Node{type: %{name: name}} = node, allowed_set) do
    if MapSet.member?(allowed_set, name) do
      children = (node.content || Fragment.empty()).content
      Enum.find_value(children, &find_disallowed_node(&1, allowed_set))
    else
      name
    end
  end

  defp find_disallowed_json_node(%{"type" => name} = json, allowed_set)
       when is_binary(name) and not is_struct(json) do
    if MapSet.member?(allowed_set, name) do
      case Map.get(json, "content") do
        nil ->
          nil

        children when is_list(children) ->
          Enum.find_value(children, &find_disallowed_json_node(&1, allowed_set))

        _other ->
          :invalid
      end
    else
      name
    end
  end

  defp find_disallowed_json_node(_, _), do: :invalid

  defp find_disallowed_mark(%Node{} = node, allowed_set) do
    bad_own =
      Enum.find_value(node.marks || [], fn %Mark{type: %{name: name}} ->
        unless MapSet.member?(allowed_set, name), do: name
      end)

    bad_own ||
      Enum.find_value((node.content || Fragment.empty()).content, fn child ->
        find_disallowed_mark(child, allowed_set)
      end)
  end

  defp find_disallowed_json_mark(json, allowed_set)
       when is_map(json) and not is_struct(json) do
    find_disallowed_json_own_mark(Map.get(json, "marks"), allowed_set) ||
      find_disallowed_json_children_mark(Map.get(json, "content"), allowed_set)
  end

  defp find_disallowed_json_mark(_, _), do: :invalid

  defp find_disallowed_json_own_mark(nil, _allowed_set), do: nil

  defp find_disallowed_json_own_mark(marks, allowed_set) when is_list(marks) do
    Enum.find_value(marks, fn
      %{"type" => name} when is_binary(name) ->
        unless MapSet.member?(allowed_set, name), do: name

      _ ->
        :invalid
    end)
  end

  defp find_disallowed_json_own_mark(_other, _allowed_set), do: :invalid

  defp find_disallowed_json_children_mark(nil, _allowed_set), do: nil

  defp find_disallowed_json_children_mark(children, allowed_set) when is_list(children) do
    Enum.find_value(children, &find_disallowed_json_mark(&1, allowed_set))
  end

  defp find_disallowed_json_children_mark(_other, _allowed_set), do: :invalid
end
