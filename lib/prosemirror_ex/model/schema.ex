defmodule ProsemirrorEx.Model.Schema do
  @moduledoc """
  A document schema. Holds node and mark type objects for the nodes
  and marks that may occur in conforming documents, and provides
  functionality for creating and deserializing such documents.

  Ported from ProseMirror's schema.ts.
  """

  alias ProsemirrorEx.Model.ContentMatch
  alias ProsemirrorEx.Model.Fragment
  alias ProsemirrorEx.Model.Mark
  alias ProsemirrorEx.Model.MarkType
  alias ProsemirrorEx.Model.Node, as: PmNode
  alias ProsemirrorEx.Model.NodeType
  alias ProsemirrorEx.Model.Utf16

  @type t :: %__MODULE__{
          spec: map(),
          nodes: %{String.t() => NodeType.t()},
          marks: %{String.t() => MarkType.t()},
          top_node_type: NodeType.t() | nil,
          linebreak_replacement: NodeType.t() | nil,
          cached: map()
        }

  # `cached` is preserved as `%{}` for struct parity with JS ProseMirror Schema.
  defstruct [:spec, :nodes, :marks, :top_node_type, :linebreak_replacement, :cached]

  @doc """
  Construct a schema from a schema specification map.

  The spec should have:
  - "nodes" => list of `{name, node_spec}` tuples
  - "marks" => (optional) list of `{name, mark_spec}` tuples
  - "topNode" => (optional) name of the top node type, defaults to `"doc"`
  """
  @spec new(map()) :: t()
  def new(spec) when is_map(spec) do
    nodes_list = dedup_specs(Map.get(spec, "nodes") || [])
    marks_list = dedup_specs(Map.get(spec, "marks") || [])
    top_node_name = Map.get(spec, "topNode") || "doc"

    schema = %__MODULE__{
      spec: spec,
      nodes: %{},
      marks: %{},
      top_node_type: nil,
      linebreak_replacement: nil,
      cached: %{}
    }

    # Step 1: Compile NodeTypes
    nodes = compile_node_types(nodes_list)

    unless Map.has_key?(nodes, top_node_name) do
      raise "Schema is missing its top node type ('#{top_node_name}')"
    end

    unless Map.has_key?(nodes, "text") do
      raise "Every schema needs a 'text' type"
    end

    text_type = nodes["text"]

    if text_type.attrs != %{} do
      raise "The text node type should not have attributes"
    end

    # Step 2: Compile MarkTypes
    marks = compile_mark_types(marks_list)

    # Step 3: Check for node/mark name collisions
    Enum.each(nodes, fn {name, _} ->
      if Map.has_key?(marks, name) do
        raise "#{name} can not be both a node and a mark"
      end
    end)

    # Step 4: Compile content expressions (passing node_order explicitly)
    # and resolve inline_content, mark_set, and linebreak_replacement.
    node_order = Enum.map(nodes_list, fn {name, _} -> name end)

    {nodes, lbr_name, content_expr_by_node} =
      Enum.reduce(nodes_list, {nodes, nil, %{}}, fn {name, node_spec}, {ns, lbr, expr_acc} ->
        type = ns[name]
        content_expr = Map.get(node_spec, "content") || ""

        {content_match, expr_acc} =
          case Map.get(expr_acc, content_expr) do
            nil ->
              cm = ContentMatch.parse(content_expr, ns, node_order)
              {cm, Map.put(expr_acc, content_expr, cm)}

            cm ->
              {cm, expr_acc}
          end

        inline_content = ContentMatch.inline_content(content_match)
        is_leaf = content_match == ContentMatch.empty()
        is_textblock = type.is_block && inline_content
        is_atom_val = is_leaf || Map.get(node_spec, "atom", false) == true

        mark_set = resolve_mark_set(node_spec, inline_content, marks)

        lbr =
          if Map.get(node_spec, "linebreakReplacement", false) do
            if lbr != nil, do: raise("Multiple linebreak nodes defined")

            if !type.is_inline || !is_leaf,
              do: raise("Linebreak replacement nodes must be inline leaf nodes")

            name
          else
            lbr
          end

        mark_set_names =
          if is_list(mark_set) and mark_set != [],
            do: MapSet.new(mark_set, & &1.name),
            else: nil

        updated_type = %{
          type
          | content_match: content_match,
            inline_content: inline_content,
            is_leaf: is_leaf,
            is_textblock: is_textblock,
            is_atom: is_atom_val,
            mark_set: mark_set,
            mark_set_names: mark_set_names
        }

        {Map.put(ns, name, updated_type), lbr, expr_acc}
      end)

    # Step 5: Resolve mark exclusions
    marks = resolve_mark_exclusions(marks_list, marks)

    # Step 6: Finalize MarkTypes, NodeTypes, ContentMatches, and back-references
    # using name-keyed ContentMatch DFAs backed by a compact compressed schema
    # bundle so nesting depth is unbounded and ETF size stays compact.
    #
    # Subschema hierarchy attached to top-level `schema.nodes`:
    # - `top_node_name` (and `schema.top_node_type`): carries `core_schema` (all
    #   nodes with packed ContentMatch DFAs, marks, top_node_type, and lbr) so
    #   `doc.type.schema` is a full valid Schema.
    # - non-leaf non-top nodes: carry `node_ref_schema` (all node names mapped
    #   to lightweight `leaf_nodes` without DFA payloads, plus valid `"text"`
    #   and `linebreak_replacement`) to avoid O(N^2) duplication of `core_schema`
    #   in ETF serialization.
    # - `lbr_name` (and `schema.linebreak_replacement`): carries `bare_schema`
    #   (with `min_lbr_schema` on its lbr) so 2-hop lbr schema access works.
    # - other leaf nodes (`text`, `image`, etc.): carry `leaf_bare_schema`
    #   (`"text"` + `linebreak_replacement`), keeping document text nodes small.
    leaf_nodes =
      Map.new(nodes, fn {name, type} ->
        mark_set = if type.mark_set == [], do: [], else: nil
        cm = if name == "text" or name == lbr_name, do: ContentMatch.empty(), else: nil
        {name, %{type | schema: nil, content_match: cm, mark_set: mark_set}}
      end)

    min_lbr_schema = %__MODULE__{
      spec: %{},
      nodes: %{"text" => leaf_nodes["text"]},
      marks: %{},
      top_node_type: nil,
      linebreak_replacement: nil,
      cached: %{}
    }

    bare_schema = %__MODULE__{
      spec: %{},
      nodes: %{"text" => leaf_nodes["text"]},
      marks: %{},
      top_node_type: nil,
      linebreak_replacement: lbr_name && %{leaf_nodes[lbr_name] | schema: min_lbr_schema},
      cached: %{}
    }

    leaf_bare_schema = %__MODULE__{
      spec: %{},
      nodes: %{"text" => leaf_nodes["text"]},
      marks: %{},
      top_node_type: nil,
      linebreak_replacement: lbr_name && leaf_nodes[lbr_name],
      cached: %{}
    }

    node_ref_schema = %__MODULE__{
      spec: %{},
      nodes: leaf_nodes,
      marks: %{},
      top_node_type: nil,
      linebreak_replacement: lbr_name && leaf_nodes[lbr_name],
      cached: %{}
    }

    bare_marks =
      Map.new(marks, fn {name, type} ->
        {name, %{type | schema: nil, excluded: [], instance: nil}}
      end)

    bin =
      ContentMatch.pack_schema_bundle(nodes_list, marks_list, top_node_name, content_expr_by_node)

    packed_meta = {:packed, bin}

    core_cms =
      Map.new(content_expr_by_node, fn {expr, cm} ->
        {expr, ContentMatch.to_schema_match(cm, nil, packed_meta)}
      end)

    core_nodes =
      Enum.reduce(nodes_list, nodes, fn {name, node_spec}, ns ->
        type = ns[name]
        expr = Map.get(node_spec, "content") || ""
        cm = Map.fetch!(core_cms, expr)

        updated_mark_set =
          case type.mark_set do
            nil ->
              nil

            list when is_list(list) ->
              Enum.map(list, fn mt -> Map.get(bare_marks, mt.name, mt) end)
          end

        Map.put(ns, name, %{
          type
          | content_match: cm,
            mark_set: updated_mark_set,
            schema: nil
        })
      end)

    core_marks = bare_marks

    core_schema = %__MODULE__{
      spec: %{},
      nodes: core_nodes,
      marks: core_marks,
      top_node_type: core_nodes[top_node_name],
      linebreak_replacement: lbr_name && leaf_nodes[lbr_name],
      cached: %{}
    }

    top_nodes =
      Map.new(core_nodes, fn {name, core_type} ->
        node_schema =
          cond do
            name == top_node_name -> core_schema
            name == lbr_name -> bare_schema
            core_type.is_leaf -> leaf_bare_schema
            true -> node_ref_schema
          end

        {name, %{core_type | schema: node_schema}}
      end)

    mark_schema = %__MODULE__{
      spec: %{},
      nodes: %{},
      marks: core_marks,
      top_node_type: nil,
      linebreak_replacement: nil,
      cached: %{}
    }

    tiny_schema = %__MODULE__{
      spec: %{},
      nodes: %{},
      marks: %{},
      top_node_type: nil,
      linebreak_replacement: nil,
      cached: %{}
    }

    top_marks =
      Map.new(marks, fn {name, type} ->
        excl_for_top =
          Enum.map(type.excluded, fn ex ->
            %{Map.fetch!(bare_marks, ex.name) | schema: tiny_schema}
          end)

        updated_instance =
          if type.instance do
            inst_type = %{type | schema: tiny_schema, excluded: excl_for_top, instance: nil}
            %{type.instance | type: inst_type}
          else
            nil
          end

        {name, %{type | schema: mark_schema, excluded: excl_for_top, instance: updated_instance}}
      end)

    %{
      schema
      | nodes: top_nodes,
        marks: top_marks,
        top_node_type: top_nodes[top_node_name],
        linebreak_replacement: lbr_name && top_nodes[lbr_name]
    }
  end

  @doc false
  @spec hydrate_packed_bundle(list(), list(), String.t(), %{String.t() => ContentMatch.t()}) ::
          {%{String.t() => NodeType.t()}, t()}
  def hydrate_packed_bundle(nodes_list, marks_list, top_node_name, cm_by_node) do
    nodes = compile_node_types(nodes_list)
    marks = resolve_mark_exclusions(marks_list, compile_mark_types(marks_list))

    bare_marks =
      Map.new(marks, fn {name, type} ->
        {name, %{type | schema: nil, excluded: [], instance: nil}}
      end)

    {raw_nodes, lbr_name} =
      Enum.reduce(nodes_list, {nodes, nil}, fn {name, node_spec}, {ns, lbr} ->
        type = ns[name]
        cm = Map.fetch!(cm_by_node, name)
        inline_content = inline_content_from_nodes(cm, nodes)
        is_leaf = cm.states == nil
        is_textblock = type.is_block && inline_content
        is_atom_val = is_leaf || Map.get(node_spec, "atom", false) == true
        mark_set = resolve_mark_set(node_spec, inline_content, bare_marks)

        mark_set_names =
          if is_list(mark_set) and mark_set != [],
            do: MapSet.new(mark_set, & &1.name),
            else: nil

        lbr =
          if Map.get(node_spec, "linebreakReplacement", false),
            do: name,
            else: lbr

        updated_type = %{
          type
          | content_match: cm,
            inline_content: inline_content,
            is_leaf: is_leaf,
            is_textblock: is_textblock,
            is_atom: is_atom_val,
            mark_set: mark_set,
            mark_set_names: mark_set_names,
            schema: nil
        }

        {Map.put(ns, name, updated_type), lbr}
      end)

    lbr_node =
      if lbr_name do
        lbr = Map.fetch!(raw_nodes, lbr_name)

        min_lbr_schema = %__MODULE__{
          spec: %{},
          nodes: %{"text" => Map.fetch!(raw_nodes, "text")},
          marks: %{},
          top_node_type: nil,
          linebreak_replacement: nil,
          cached: %{}
        }

        %{lbr | schema: min_lbr_schema}
      else
        nil
      end

    hydrated_schema = %__MODULE__{
      spec: %{},
      nodes: raw_nodes,
      marks: bare_marks,
      top_node_type: Map.fetch!(raw_nodes, top_node_name),
      linebreak_replacement: lbr_node,
      cached: %{}
    }

    hydrated_nodes =
      Map.new(raw_nodes, fn {name, nt} ->
        {name, %{nt | schema: hydrated_schema}}
      end)

    {hydrated_nodes, hydrated_schema}
  end

  defp inline_content_from_nodes(%ContentMatch{states: nil}, _nodes), do: false

  defp inline_content_from_nodes(%ContentMatch{states: states, state_id: id}, nodes) do
    case Map.fetch!(states, id).edges do
      [] ->
        false

      [{type_ref, _} | _] ->
        name =
          case type_ref do
            %NodeType{name: n} -> n
            n when is_binary(n) -> n
          end

        Map.fetch!(nodes, name).is_inline == true
    end
  end

  defp resolve_mark_set(node_spec, inline_content, marks) do
    case Map.get(node_spec, "marks") do
      "_" ->
        nil

      nil ->
        if inline_content, do: nil, else: []

      "" ->
        []

      mark_expr when is_binary(mark_expr) ->
        mark_names = String.split(mark_expr, " ", trim: true)
        if mark_names == [], do: [], else: do_gather_marks(marks, mark_names)
    end
  end

  defp resolve_mark_exclusions(marks_list, marks) do
    Enum.reduce(marks_list, marks, fn {name, mark_spec}, ms ->
      type = ms[name]

      {excluded, excluded_names} =
        case Map.get(mark_spec, "excludes") do
          nil ->
            {[type], MapSet.new([type.name])}

          "" ->
            {[], MapSet.new()}

          "_" ->
            all_marks = Map.values(ms)
            {all_marks, MapSet.new(all_marks, & &1.name)}

          excl when is_binary(excl) ->
            names = String.split(excl, " ", trim: true)

            if names == [] do
              {[], MapSet.new()}
            else
              gathered = do_gather_marks(ms, names)
              {gathered, MapSet.new(gathered, & &1.name)}
            end
        end

      Map.put(ms, name, %{type | excluded: excluded, excluded_names: excluded_names})
    end)
  end

  @doc "Create a node in this schema."
  @spec node(
          t(),
          String.t() | NodeType.t(),
          map() | nil,
          Fragment.t() | PmNode.t() | [PmNode.t()] | nil,
          [Mark.t()] | Mark.t() | nil
        ) :: PmNode.t()
  def node(schema, type, attrs \\ nil, content \\ nil, marks \\ nil)

  def node(schema, type, attrs, content, marks) when is_binary(type) do
    node_type = node_type(schema, type)
    NodeType.create_checked(node_type, attrs, content, marks)
  end

  def node(_schema, %NodeType{} = type, attrs, content, marks) do
    NodeType.create_checked(type, attrs, content, marks)
  end

  @doc "Create a text node in the schema. Empty text nodes are not allowed."
  @spec text(t(), String.t(), [Mark.t()] | Mark.t() | nil) :: PmNode.t()
  def text(schema, text, marks \\ nil) when is_binary(text) do
    if text == "" do
      raise "Empty text nodes are not allowed"
    end

    type = schema.nodes["text"]

    %PmNode{
      type: type,
      attrs: type.default_attrs || %{},
      text: text,
      text_size: Utf16.length(text),
      marks: Mark.set_from(marks),
      content: Fragment.empty()
    }
  end

  @doc "Create a mark with the given type and attributes."
  @spec mark(t(), String.t() | MarkType.t(), map() | nil) :: Mark.t()
  def mark(schema, type, attrs \\ nil)

  def mark(schema, type, attrs) when is_binary(type) do
    mark_type = schema.marks[type]

    unless mark_type do
      raise "Unknown mark type: #{type}"
    end

    MarkType.create(mark_type, attrs)
  end

  def mark(_schema, %MarkType{} = type, attrs) do
    MarkType.create(type, attrs)
  end

  @doc "Look up a node type by name."
  @spec node_type(t(), String.t()) :: NodeType.t()
  def node_type(schema, name) do
    case Map.get(schema.nodes, name) do
      nil -> raise "Unknown node type: #{name}"
      type -> type
    end
  end

  @doc "Deserialize a node from its JSON representation."
  @spec node_from_json(t(), map()) :: PmNode.t()
  def node_from_json(schema, json) do
    PmNode.from_json(schema, json)
  end

  @doc "Deserialize a mark from its JSON representation."
  @spec mark_from_json(t(), map()) :: Mark.t()
  def mark_from_json(schema, json) do
    Mark.from_json(schema, json)
  end

  @doc "Safely validate a schema struct or compile and validate a schema spec map."
  @spec validate(t() | map()) :: {:ok, t()} | {:error, String.t()}
  def validate(%__MODULE__{} = schema) do
    cond do
      not is_map(schema.nodes) or is_struct(schema.nodes) ->
        {:error, "Schema nodes must be a map"}

      not is_map(schema.marks) or is_struct(schema.marks) ->
        {:error, "Schema marks must be a map"}

      not Map.has_key?(schema.nodes, "text") ->
        {:error, "Every schema needs a 'text' type"}

      not valid_node_type_fields?("text", Map.get(schema.nodes, "text")) or
        Map.get(schema.nodes, "text").is_text != true or
        Map.get(schema.nodes, "text").is_inline != true or
        Map.get(schema.nodes, "text").is_leaf != true or
        Map.get(schema.nodes, "text").is_block != false or
          not match?(%ContentMatch{valid_end: true}, Map.get(schema.nodes, "text").content_match) ->
        {:error, "Schema contains invalid node types"}

      Map.get(schema.nodes, "text").attrs != %{} or
          Map.get(schema.nodes, "text").default_attrs != %{} ->
        {:error, "The text node type should not have attributes"}

      not match?(%NodeType{name: top_name} when is_binary(top_name), schema.top_node_type) or
        not Map.has_key?(schema.nodes, schema.top_node_type.name) or
        schema.top_node_type.is_text != false or
          not valid_node_type_fields?(schema.top_node_type.name, schema.top_node_type) ->
        {:error, "Schema is missing its top node type"}

      schema.top_node_type.content_match == nil ->
        {:error, "Schema top node type has invalid content_match"}

      Enum.any?(schema.nodes, fn {name, nt} ->
        not valid_node_type_fields?(name, nt) or nt.is_text != (name == "text") or
            nt.content_match == nil
      end) ->
        {:error, "Schema contains invalid node types"}

      Enum.any?(schema.marks, fn {name, mt} ->
        not valid_mark_type_struct?(name, mt)
      end) ->
        {:error, "Schema contains invalid mark types"}

      schema.linebreak_replacement != nil and
          (not match?(
             %NodeType{name: lbr_name} when is_binary(lbr_name),
             schema.linebreak_replacement
           ) or
             not Map.has_key?(schema.nodes, schema.linebreak_replacement.name) or
             not valid_node_type_fields?(
               schema.linebreak_replacement.name,
               schema.linebreak_replacement
             ) or
             schema.linebreak_replacement.is_inline != true or
             schema.linebreak_replacement.is_leaf != true or
             schema.linebreak_replacement.is_block != false or
             schema.linebreak_replacement.is_text != false or
             schema.linebreak_replacement.has_required_attrs != false or
             not match?(
               %ContentMatch{valid_end: true},
               schema.linebreak_replacement.content_match
             )) ->
        {:error, "Schema has invalid linebreak_replacement"}

      true ->
        cms =
          [
            schema.top_node_type.content_match
            | Enum.map(schema.nodes, fn {_n, nt} -> nt.content_match end)
          ] ++
            if schema.linebreak_replacement != nil,
              do: [schema.linebreak_replacement.content_match],
              else: []

        if ContentMatch.all_resolvable?(cms) do
          {:ok, schema}
        else
          {:error, "Schema contains invalid content_match"}
        end
    end
  end

  def validate(spec) when is_map(spec) and not is_struct(spec) do
    spec |> new() |> validate()
  rescue
    e -> {:error, Exception.message(e)}
  end

  def validate(_other), do: {:error, "Invalid schema or schema spec"}

  # ── Private / Shared Internal Helpers ────────────────────────────

  @doc false
  @spec valid_node_type_fields?(term(), term(), non_neg_integer()) :: boolean()
  def valid_node_type_fields?(name, nt, depth \\ 0)

  def valid_node_type_fields?(name, %NodeType{name: name} = nt, depth) when is_binary(name) do
    is_boolean(nt.is_text) and is_boolean(nt.is_leaf) and is_boolean(nt.is_inline) and
      is_boolean(nt.is_block) and is_boolean(nt.has_required_attrs) and
      (nt.inline_content == nil or is_boolean(nt.inline_content)) and
      (nt.is_textblock == nil or is_boolean(nt.is_textblock)) and
      (nt.is_atom == nil or is_boolean(nt.is_atom)) and
      valid_subschema?(nt.schema, depth, true) and
      is_map(nt.spec) and not is_struct(nt.spec) and
      (nt.groups == nil or valid_proper_list_of?(nt.groups, &is_binary/1)) and
      (nt.mark_set == nil or
         valid_proper_list_of?(nt.mark_set, fn
           %MarkType{name: mn} = mt when is_binary(mn) -> valid_mark_type_struct?(mn, mt, depth)
           _ -> false
         end)) and
      (nt.mark_set_names == nil or valid_binary_map_set?(nt.mark_set_names)) and
      valid_compiled_attrs?(nt.attrs) and valid_default_attrs?(nt)
  end

  def valid_node_type_fields?(_name, _nt, _depth), do: false

  @doc false
  @spec valid_mark_type_struct?(term(), term(), non_neg_integer()) :: boolean()
  def valid_mark_type_struct?(name, mt, depth \\ 0)

  def valid_mark_type_struct?(name, %MarkType{name: name} = mt, depth) when is_binary(name) do
    is_integer(mt.rank) and valid_compiled_attrs?(mt.attrs) and
      valid_subschema?(mt.schema, depth, false) and
      (mt.spec == nil or (is_map(mt.spec) and not is_struct(mt.spec))) and
      valid_mark_instance?(mt.instance, name, mt.attrs, depth) and
      (mt.excluded == nil or mt.excluded == :all or
         valid_proper_list_of?(mt.excluded, &valid_excluded_mark_type?(&1, depth))) and
      (mt.excluded_names == nil or mt.excluded_names == :all or
         valid_binary_map_set?(mt.excluded_names))
  end

  def valid_mark_type_struct?(_name, _mt, _depth), do: false

  defp valid_mark_instance?(nil, _name, _mt_attrs, _depth), do: true

  defp valid_mark_instance?(
         %Mark{type: %MarkType{instance: nil} = inner_mt, attrs: inst_attrs},
         name,
         mt_attrs,
         depth
       )
       when is_map(inst_attrs) and not is_struct(inst_attrs) do
    valid_mark_type_struct?(name, inner_mt, depth) and
      inner_mt.attrs == mt_attrs and
      map_size(inst_attrs) == map_size(mt_attrs) and
      Enum.all?(mt_attrs, fn {k, attr} ->
        attr.has_default and Map.has_key?(inst_attrs, k)
      end)
  end

  defp valid_mark_instance?(_instance, _name, _mt_attrs, _depth), do: false

  defp valid_excluded_mark_type?(%MarkType{name: en, instance: nil} = elem, depth)
       when is_binary(en) do
    is_integer(elem.rank) and valid_compiled_attrs?(elem.attrs) and
      valid_subschema?(elem.schema, depth, false) and
      (elem.spec == nil or (is_map(elem.spec) and not is_struct(elem.spec))) and
      (elem.excluded == nil or elem.excluded == :all or
         valid_proper_list_of?(elem.excluded, &match?(%MarkType{name: n} when is_binary(n), &1))) and
      (elem.excluded_names == nil or elem.excluded_names == :all or
         valid_binary_map_set?(elem.excluded_names))
  end

  defp valid_excluded_mark_type?(_elem, _depth), do: false

  defp valid_binary_map_set?(val) do
    _ = MapSet.size(val)
    Enum.all?(val, &is_binary/1)
  rescue
    _ -> false
  end

  @max_subschema_depth 8

  defp valid_subschema?(nil, _depth, _require_text?), do: true
  defp valid_subschema?(_s, depth, _require_text?) when depth > @max_subschema_depth, do: false

  defp valid_subschema?(%__MODULE__{} = s, depth, require_text?) do
    is_map(s.nodes) and not is_struct(s.nodes) and
      Enum.all?(s.nodes, fn {k, v} -> is_binary(k) and match?(%NodeType{name: ^k}, v) end) and
      valid_subschema_text_node?(s.nodes, depth, require_text?) and
      is_map(s.marks) and not is_struct(s.marks) and
      Enum.all?(s.marks, fn {k, v} -> valid_mark_type_struct?(k, v, depth + 1) end) and
      (s.top_node_type == nil or
         (match?(%NodeType{name: n} when is_binary(n), s.top_node_type) and
            Map.has_key?(s.nodes, s.top_node_type.name))) and
      valid_subschema_lbr?(s.linebreak_replacement, s.nodes, depth)
  end

  defp valid_subschema?(_s, _depth, _require_text?), do: false

  defp valid_subschema_text_node?(nodes, depth, require_text?) do
    case Map.fetch(nodes, "text") do
      :error ->
        not require_text?

      {:ok, %NodeType{} = text_nt} ->
        valid_node_type_fields?("text", text_nt, depth + 1) and
          text_nt.is_text == true and
          text_nt.is_inline == true and
          text_nt.is_leaf == true and
          text_nt.is_block == false and
          text_nt.attrs == %{} and
          text_nt.default_attrs == %{} and
          text_nt.has_required_attrs == false and
          match?(%ContentMatch{valid_end: true}, text_nt.content_match) and
          ContentMatch.resolvable?(text_nt.content_match)

      {:ok, _other} ->
        false
    end
  end

  defp valid_subschema_lbr?(nil, _nodes, _depth), do: true

  defp valid_subschema_lbr?(
         %NodeType{name: n, is_inline: true, is_leaf: true, is_block: false, is_text: false} =
           lbr,
         nodes,
         depth
       )
       when is_binary(n) do
    valid_node_type_fields?(n, lbr, depth + 1) and
      lbr.has_required_attrs == false and
      match?(%ContentMatch{valid_end: true}, lbr.content_match) and
      ContentMatch.resolvable?(lbr.content_match) and
      (Map.has_key?(nodes, n) or (map_size(nodes) == 1 and Map.has_key?(nodes, "text")))
  end

  defp valid_subschema_lbr?(_lbr, _nodes, _depth), do: false

  defp valid_compiled_attrs?(attrs) when is_map(attrs) and not is_struct(attrs) do
    Enum.all?(attrs, fn
      {attr_name, %{has_default: has_default} = attr}
      when is_binary(attr_name) and is_boolean(has_default) and is_map(attr) and
             not is_struct(attr) ->
        validate = Map.get(attr, :validate)

        (not has_default or Map.has_key?(attr, :default)) and
          (validate == nil or is_binary(validate) or is_function(validate, 1))

      _ ->
        false
    end)
  end

  defp valid_compiled_attrs?(_), do: false

  defp valid_default_attrs?(%NodeType{
         has_required_attrs: true,
         default_attrs: nil,
         attrs: attrs
       }) do
    Enum.any?(attrs, fn {_k, attr} -> not attr.has_default end)
  end

  defp valid_default_attrs?(%NodeType{
         has_required_attrs: false,
         default_attrs: default_attrs,
         attrs: attrs
       })
       when is_map(default_attrs) and not is_struct(default_attrs) do
    map_size(default_attrs) == map_size(attrs) and
      Enum.all?(attrs, fn {k, attr} ->
        attr.has_default and Map.has_key?(default_attrs, k)
      end)
  end

  defp valid_default_attrs?(_), do: false

  defp valid_proper_list_of?([], _pred), do: true
  defp valid_proper_list_of?([h | t], pred), do: pred.(h) and valid_proper_list_of?(t, pred)
  defp valid_proper_list_of?(_, _pred), do: false

  defp dedup_specs(list) do
    list
    |> Enum.reverse()
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.reverse()
  end

  defp compile_node_types(nodes_list) do
    Enum.reduce(nodes_list, %{}, fn {name, spec}, acc ->
      attrs = init_attrs(name, Map.get(spec, "attrs"))
      default_attrs = compute_default_attrs(attrs)

      groups =
        case Map.get(spec, "group") do
          g when is_binary(g) and g != "" -> String.split(g, " ", trim: true)
          _ -> []
        end

      is_block = !(spec["inline"] == true || name == "text")

      type = %NodeType{
        name: name,
        schema: nil,
        spec: spec,
        groups: groups,
        attrs: attrs,
        default_attrs: default_attrs,
        has_required_attrs: has_required?(attrs),
        is_block: is_block,
        is_text: name == "text",
        is_inline: !is_block,
        content_match: nil,
        inline_content: false,
        is_textblock: false,
        is_leaf: false,
        is_atom: false,
        mark_set: nil,
        mark_set_names: nil
      }

      Map.put(acc, name, type)
    end)
  end

  defp compile_mark_types(marks_list) do
    marks_list
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn {{name, spec}, rank}, acc ->
      attrs = init_attrs(name, Map.get(spec, "attrs"))
      default_attrs = compute_default_attrs(attrs)

      type = %MarkType{
        name: name,
        rank: rank,
        schema: nil,
        spec: spec,
        attrs: attrs,
        excluded: nil,
        excluded_names: nil,
        instance: nil
      }

      type =
        if default_attrs do
          instance = %Mark{type: type, attrs: default_attrs}
          %{type | instance: instance}
        else
          type
        end

      Map.put(acc, name, type)
    end)
  end

  @doc false
  @spec init_attrs(String.t(), map() | nil) :: map()
  def init_attrs(_type_name, nil), do: %{}

  def init_attrs(type_name, attrs_spec) when is_map(attrs_spec) and not is_struct(attrs_spec) do
    Enum.reduce(attrs_spec, %{}, fn {attr_name, attr_spec}, acc ->
      unless is_binary(attr_name) do
        raise ArgumentError, "Invalid attribute name #{inspect(attr_name)} for #{type_name}"
      end

      unless is_map(attr_spec) and not is_struct(attr_spec) do
        raise ArgumentError, "Invalid attribute spec for #{type_name}.#{attr_name}"
      end

      validate = Map.get(attr_spec, "validate")

      unless validate == nil or is_binary(validate) or is_function(validate, 1) do
        raise ArgumentError,
              "Invalid validate spec for #{type_name}.#{attr_name}: expected string, 1-arity function, or nil"
      end

      has_default = Map.has_key?(attr_spec, "default")

      attr = %{
        has_default: has_default,
        default: Map.get(attr_spec, "default"),
        validate: validate
      }

      Map.put(acc, attr_name, attr)
    end)
  end

  def init_attrs(type_name, _attrs_spec) do
    raise ArgumentError, "Invalid attrs spec for #{type_name}"
  end

  @doc false
  @spec compute_default_attrs(map()) :: map() | nil
  def compute_default_attrs(attrs) when map_size(attrs) == 0, do: %{}

  def compute_default_attrs(attrs) do
    Enum.reduce_while(attrs, %{}, fn {name, attr}, acc ->
      if attr.has_default do
        {:cont, Map.put(acc, name, attr.default)}
      else
        {:halt, nil}
      end
    end)
  end

  @doc false
  @spec compute_attrs(map(), map() | nil) :: map()
  def compute_attrs(attrs_spec, value) do
    Enum.reduce(attrs_spec, %{}, fn {name, attr}, acc ->
      given =
        if value && Map.has_key?(value, name) do
          Map.get(value, name)
        else
          if attr.has_default do
            attr.default
          else
            raise "No value supplied for attribute #{name}"
          end
        end

      Map.put(acc, name, given)
    end)
  end

  @doc false
  @spec check_attrs_map(map(), term(), String.t()) :: :ok
  def check_attrs_map(attrs_spec, raw_attrs, label) do
    cond do
      raw_attrs == nil ->
        :ok

      is_map(raw_attrs) and not is_struct(raw_attrs) ->
        Enum.each(raw_attrs, fn {name, _val} ->
          unless Map.has_key?(attrs_spec, name) do
            raise "Unsupported attribute #{name} for #{label}"
          end
        end)

        :ok

      true ->
        raise "Invalid attributes for #{label}"
    end
  end

  @doc false
  @spec validate_attrs(map(), map() | nil, String.t()) :: :ok
  def validate_attrs(attrs_spec, values, kind) do
    values =
      case values do
        nil -> %{}
        m when is_map(m) and not is_struct(m) -> m
        _ -> raise "Invalid attributes for #{kind}"
      end

    Enum.each(values, fn {name, _val} ->
      unless Map.has_key?(attrs_spec, name) do
        raise "Unsupported attribute #{name} for #{kind}"
      end
    end)

    Enum.each(attrs_spec, fn {attr_name, attr} ->
      validate = Map.get(attr, :validate)

      cond do
        is_function(validate, 1) ->
          validate.(Map.get(values, attr_name))

        is_binary(validate) ->
          validate_type_expr!(validate, attr_name, Map.get(values, attr_name))

        true ->
          :ok
      end
    end)
  end

  defp validate_type_expr!(expr, attr_name, value) do
    allowed =
      expr
      |> String.split("|")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    actual = js_type_name(value)

    unless actual in allowed do
      raise "Expected value of type #{expr} for attribute #{attr_name}, got #{actual}"
    end
  end

  defp js_type_name(nil), do: "null"
  defp js_type_name(v) when is_binary(v), do: "string"
  defp js_type_name(v) when is_number(v), do: "number"
  defp js_type_name(v) when is_boolean(v), do: "boolean"
  defp js_type_name(v) when is_map(v), do: "object"
  defp js_type_name(v) when is_list(v), do: "array"
  defp js_type_name(_v), do: "unknown"

  defp has_required?(attrs) do
    Enum.any?(attrs, fn {_name, attr} -> !attr.has_default end)
  end

  defp do_gather_marks(marks_map, mark_names) do
    Enum.flat_map(mark_names, fn name ->
      case Map.get(marks_map, name) do
        nil ->
          found =
            marks_map
            |> Map.values()
            |> Enum.filter(fn mt ->
              name == "_" ||
                (is_binary(mt.spec["group"]) and mt.spec["group"] != "" and
                   name in String.split(mt.spec["group"], " ", trim: true))
            end)

          if found == [] do
            raise "Unknown mark type: '#{name}'"
          end

          found

        mark ->
          [mark]
      end
    end)
  end
end
