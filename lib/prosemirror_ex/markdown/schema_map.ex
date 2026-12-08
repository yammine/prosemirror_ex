defmodule ProsemirrorEx.Markdown.SchemaMap do
  @moduledoc """
  Resolves semantic Markdown roles and attribute names across arbitrary
  `ProsemirrorEx.Model.Schema` definitions (including `Schema.Basic`,
  `Schema.List`, `Schema.Tiptap`, `prosemirror-markdown`-style schemas, and
  custom schemas) with optional `:nodes` / `:marks` overrides.
  """

  alias ProsemirrorEx.Model.{ContentMatch, MarkType, NodeType, Schema}

  @type role_entry :: %{
          required(:type) => NodeType.t() | MarkType.t(),
          required(:name) => String.t(),
          optional(atom()) => term()
        }

  @type t :: %__MODULE__{
          schema: Schema.t() | nil,
          hydrated_types: %{String.t() => NodeType.t()},
          nodes: %{atom() => role_entry() | nil},
          marks: %{atom() => role_entry() | nil},
          node_roles: %{String.t() => atom()},
          mark_roles: %{String.t() => atom()}
        }

  defstruct schema: nil,
            hydrated_types: %{},
            nodes: %{},
            marks: %{},
            node_roles: %{},
            mark_roles: %{}

  @node_candidates %{
    paragraph: ["paragraph"],
    heading: ["heading"],
    blockquote: ["blockquote"],
    horizontal_rule: ["horizontal_rule", "horizontalRule"],
    code_block: ["code_block", "codeBlock"],
    hard_break: ["hard_break", "hardBreak"],
    bullet_list: ["bullet_list", "bulletList"],
    ordered_list: ["ordered_list", "orderedList"],
    list_item: ["list_item", "listItem"],
    task_list: ["task_list", "taskList"],
    task_item: ["task_item", "taskItem"],
    table: ["table"],
    table_row: ["table_row", "tableRow"],
    table_cell: ["table_cell", "tableCell"],
    table_header: ["table_header", "tableHeader"],
    image: ["image"]
  }

  @table_role_to_spec %{
    table: "table",
    table_row: "row",
    table_cell: "cell",
    table_header: "header_cell"
  }

  @spec_to_table_role %{
    "table" => :table,
    "row" => :table_row,
    "cell" => :table_cell,
    "header_cell" => :table_header
  }

  @mark_candidates %{
    em: ["em", "italic"],
    strong: ["strong", "bold"],
    code: ["code"],
    link: ["link"],
    strike: ["strike", "strikethrough", "s"]
  }

  @doc """
  Builds a `%SchemaMap{}` for `schema` using optional `:nodes` and `:marks`
  override maps.
  """
  @spec build(Schema.t(), keyword()) :: t()
  def build(%Schema{} = schema, opts \\ []) when is_list(opts) do
    hydrated_types =
      if Keyword.get(opts, :hydrate, true) do
        prehydrate_schema_types(schema)
      else
        %{}
      end

    node_overrides = normalize_overrides(Keyword.get(opts, :nodes))
    mark_overrides = normalize_overrides(Keyword.get(opts, :marks))

    nodes = resolve_nodes(schema, schema.nodes, node_overrides)
    marks = resolve_marks(schema, mark_overrides)

    node_roles = build_reverse_roles(nodes)
    mark_roles = build_reverse_roles(marks)

    %__MODULE__{
      schema: schema,
      hydrated_types: hydrated_types,
      nodes: nodes,
      marks: marks,
      node_roles: node_roles,
      mark_roles: mark_roles
    }
  end

  @doc """
  Determines the semantic Markdown role of a `%NodeType{}` even when no full
  `%SchemaMap{}` is available (e.g. standalone `Fragment` serialization).
  """
  @spec node_role(t() | nil, NodeType.t()) :: atom() | nil
  def node_role(%__MODULE__{node_roles: roles}, %NodeType{name: name}) do
    Map.get(roles, name)
  end

  def node_role(nil, %NodeType{} = nt) do
    infer_node_role(nt)
  end

  @doc """
  Determines the semantic Markdown role of a `%MarkType{}`.
  """
  @spec mark_role(t() | nil, MarkType.t()) :: atom() | nil
  def mark_role(%__MODULE__{mark_roles: roles}, %MarkType{name: name}) do
    Map.get(roles, name)
  end

  def mark_role(nil, %MarkType{} = mt) do
    infer_mark_role(mt)
  end

  @doc """
  Pre-hydrates all node types in `schema` with `ContentMatch.with_schema/2` and
  `ContentMatch.precompute_wrappings/1`.
  """
  @spec prehydrate_schema_types(Schema.t()) :: %{String.t() => NodeType.t()}
  def prehydrate_schema_types(%Schema{} = schema) do
    Map.new(schema.nodes, fn {name, %NodeType{} = node_type} ->
      cm =
        case node_type.content_match do
          nil ->
            nil

          %ContentMatch{states: nil} = leaf_cm ->
            leaf_cm

          %ContentMatch{} = dfa_cm ->
            %{dfa_cm | node_types: nil, schema_meta: nil}
            |> ContentMatch.with_schema(schema)
            |> ContentMatch.precompute_wrappings()
        end

      {name, %NodeType{node_type | content_match: cm, schema: schema}}
    end)
  end

  # ── Node Resolution ──────────────────────────────────────────────────

  defp resolve_nodes(schema, hydrated_types, overrides) do
    doc_type =
      case schema.top_node_type do
        %NodeType{name: name} -> Map.get(hydrated_types, name, schema.top_node_type)
        _ -> Map.get(hydrated_types, "doc")
      end

    base = %{
      doc: if(doc_type, do: %{type: doc_type, name: doc_type.name}, else: nil)
    }

    Enum.reduce(Map.keys(@node_candidates), base, fn role, acc ->
      nt = find_node_type(role, schema, hydrated_types, overrides)
      Map.put(acc, role, build_node_entry(role, nt))
    end)
  end

  defp find_node_type(role, schema, hydrated_types, overrides) do
    case Map.fetch(overrides, Atom.to_string(role)) do
      {:ok, nil} ->
        nil

      {:ok, false} ->
        nil

      {:ok, custom_name} when is_binary(custom_name) ->
        Map.get(hydrated_types, custom_name)

      _ ->
        auto_find_node_type(role, schema, hydrated_types)
    end
  end

  defp auto_find_node_type(:hard_break, schema, hydrated_types) do
    lbr_name =
      case schema.linebreak_replacement do
        %NodeType{name: name} -> name
        _ -> nil
      end

    candidates =
      if is_binary(lbr_name) do
        [lbr_name | @node_candidates.hard_break]
      else
        @node_candidates.hard_break
      end

    Enum.find_value(candidates, &Map.get(hydrated_types, &1))
  end

  defp auto_find_node_type(:code_block, _schema, hydrated_types) do
    Enum.find_value(@node_candidates.code_block, &Map.get(hydrated_types, &1)) ||
      Enum.find_value(hydrated_types, fn {_name, nt} ->
        if is_map(nt.spec) and nt.spec["code"] == true and nt.is_block == true, do: nt
      end)
  end

  defp auto_find_node_type(:paragraph, _schema, hydrated_types) do
    Map.get(hydrated_types, "paragraph")
  end

  defp auto_find_node_type(role, _schema, hydrated_types)
       when role in [:table, :table_row, :table_cell, :table_header] do
    target_role = Map.fetch!(@table_role_to_spec, role)

    find_node_by_table_role(hydrated_types, target_role) ||
      @node_candidates
      |> Map.fetch!(role)
      |> Enum.find_value(&Map.get(hydrated_types, &1))
  end

  defp auto_find_node_type(role, _schema, hydrated_types) do
    @node_candidates
    |> Map.fetch!(role)
    |> Enum.find_value(&Map.get(hydrated_types, &1))
  end

  defp find_node_by_table_role(hydrated_types, target_role) do
    Enum.find_value(hydrated_types, fn {_name, nt} ->
      if extract_spec_table_role(nt.spec) == target_role, do: nt
    end)
  end

  defp extract_spec_table_role(spec) when is_map(spec) do
    val =
      Map.get(spec, "tableRole") ||
        Map.get(spec, :tableRole) ||
        Map.get(spec, "table_role") ||
        Map.get(spec, :table_role)

    cond do
      is_binary(val) -> val
      is_atom(val) and not is_nil(val) -> Atom.to_string(val)
      true -> nil
    end
  end

  defp extract_spec_table_role(_), do: nil

  defp table_role_from_spec(spec) do
    case extract_spec_table_role(spec) do
      nil -> nil
      role_str -> Map.get(@spec_to_table_role, role_str)
    end
  end

  defp build_node_entry(_role, nil), do: nil

  defp build_node_entry(:heading, nt) do
    attrs = nt.attrs || %{}

    %{
      type: nt,
      name: nt.name,
      level_attr: if(Map.has_key?(attrs, "level"), do: "level", else: nil)
    }
  end

  defp build_node_entry(:code_block, nt) do
    attrs = nt.attrs || %{}
    info_attr = Enum.find(["language", "params", "lang"], &Map.has_key?(attrs, &1))
    info_default = if info_attr, do: attrs[info_attr].default, else: nil

    %{
      type: nt,
      name: nt.name,
      info_attr: info_attr,
      info_default: info_default
    }
  end

  defp build_node_entry(:bullet_list, nt) do
    attrs = nt.attrs || %{}

    %{
      type: nt,
      name: nt.name,
      tight_attr: if(Map.has_key?(attrs, "tight"), do: "tight", else: nil)
    }
  end

  defp build_node_entry(:ordered_list, nt) do
    attrs = nt.attrs || %{}
    order_attr = Enum.find(["order", "start"], &Map.has_key?(attrs, &1))

    %{
      type: nt,
      name: nt.name,
      order_attr: order_attr,
      tight_attr: if(Map.has_key?(attrs, "tight"), do: "tight", else: nil)
    }
  end

  defp build_node_entry(:task_list, nt) do
    attrs = nt.attrs || %{}

    %{
      type: nt,
      name: nt.name,
      tight_attr: if(Map.has_key?(attrs, "tight"), do: "tight", else: nil)
    }
  end

  defp build_node_entry(:task_item, nt) do
    attrs = nt.attrs || %{}

    %{
      type: nt,
      name: nt.name,
      checked_attr: if(Map.has_key?(attrs, "checked"), do: "checked", else: nil)
    }
  end

  defp build_node_entry(:image, nt) do
    attrs = nt.attrs || %{}

    %{
      type: nt,
      name: nt.name,
      src_attr: if(Map.has_key?(attrs, "src"), do: "src", else: nil),
      alt_attr: if(Map.has_key?(attrs, "alt"), do: "alt", else: nil),
      title_attr: if(Map.has_key?(attrs, "title"), do: "title", else: nil)
    }
  end

  defp build_node_entry(_role, nt) do
    %{type: nt, name: nt.name}
  end

  # ── Mark Resolution ──────────────────────────────────────────────────

  defp resolve_marks(schema, overrides) do
    Enum.reduce(Map.keys(@mark_candidates), %{}, fn role, acc ->
      mt = find_mark_type(role, schema, overrides)
      Map.put(acc, role, build_mark_entry(role, mt))
    end)
  end

  defp find_mark_type(role, schema, overrides) do
    case Map.fetch(overrides, Atom.to_string(role)) do
      {:ok, nil} ->
        nil

      {:ok, false} ->
        nil

      {:ok, custom_name} when is_binary(custom_name) ->
        Map.get(schema.marks, custom_name)

      _ ->
        auto_find_mark_type(role, schema)
    end
  end

  defp auto_find_mark_type(:code, schema) do
    Map.get(schema.marks, "code") ||
      Enum.find_value(schema.marks, fn {_name, mt} ->
        if is_map(mt.spec) and mt.spec["code"] == true, do: mt
      end)
  end

  defp auto_find_mark_type(role, schema) do
    @mark_candidates
    |> Map.fetch!(role)
    |> Enum.find_value(&Map.get(schema.marks, &1))
  end

  defp build_mark_entry(_role, nil), do: nil

  defp build_mark_entry(:link, mt) do
    attrs = mt.attrs || %{}

    %{
      type: mt,
      name: mt.name,
      href_attr: if(Map.has_key?(attrs, "href"), do: "href", else: nil),
      title_attr: if(Map.has_key?(attrs, "title"), do: "title", else: nil)
    }
  end

  defp build_mark_entry(_role, mt) do
    %{type: mt, name: mt.name}
  end

  # ── Inference Fallbacks (Schema-less Fragment Serialization) ─────────

  defp infer_node_role(%NodeType{name: "doc"}), do: :doc

  defp infer_node_role(%NodeType{name: name, spec: spec}) do
    cond do
      is_map(spec) and spec["code"] == true -> :code_block
      is_map(spec) and spec["linebreakReplacement"] == true -> :hard_break
      true -> table_role_from_spec(spec) || infer_node_name(name)
    end
  end

  defp infer_node_name(name) do
    Enum.find_value(@node_candidates, fn {role, names} ->
      if name in names, do: role
    end)
  end

  defp infer_mark_role(%MarkType{name: name, spec: spec}) do
    if is_map(spec) and spec["code"] == true do
      :code
    else
      Enum.find_value(@mark_candidates, fn {role, names} ->
        if name in names, do: role
      end)
    end
  end

  defp normalize_overrides(map) when is_map(map) and not is_struct(map) do
    Enum.reduce(map, %{}, fn
      {k, v}, acc when is_atom(k) and (is_binary(v) or is_nil(v) or is_boolean(v)) ->
        Map.put(acc, Atom.to_string(k), v)

      {k, v}, acc when is_binary(k) and (is_binary(v) or is_nil(v) or is_boolean(v)) ->
        Map.put(acc, k, v)

      _, acc ->
        acc
    end)
  end

  defp normalize_overrides(_), do: %{}

  defp build_reverse_roles(entries) do
    Enum.reduce(entries, %{}, fn
      {role, %{name: name}}, acc -> Map.put_new(acc, name, role)
      _, acc -> acc
    end)
  end
end
