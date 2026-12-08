defmodule ProsemirrorEx.Tables.Schema do
  @moduledoc """
  Table node specifications and DOM rule metadata for `ProsemirrorEx.Tables`,
  ported from `prosemirror-tables`.

  Defines `"table"`, `"table_row"`, `"table_cell"`, and `"table_header"` node
  specs (or camelCase `"table"`, `"tableRow"`, `"tableCell"`, `"tableHeader"`
  when `naming: :camel_case`) with `"tableRole"` metadata and attribute
  `"validate"` rules (`"colspan"`, `"rowspan"`, `"colwidth"`).

  To keep compiled `%ProsemirrorEx.Model.Schema{}` ETF payloads compact,
  `"toDOM"` and `"parseDOM"` rules are omitted by default (`dom: false`) because
  `ProsemirrorEx.HTML` already provides built-in table DOM fallbacks. Pass
  `dom: true` to embed `"toDOM"` and `"parseDOM"` directly into the node specs,
  or call `to_dom/0-1`, `parse_dom/0-1`, and `dom_nodes/0-1` separately.
  """

  alias ProsemirrorEx.Model.{NodeType, Schema}

  @type schema_entry :: {String.t(), map()}
  @type options :: keyword() | map()

  @doc """
  Return table node specifications as `[{name, spec}]` tuples.

  Accepted options (keyword list or map with snake_case atom keys):
  - `:table_group` — optional `"group"` string on `"table"` (default `nil`)
  - `:cell_content` — content expression for table cells and header cells
    (default `"block+"`)
  - `:cell_attributes` — map of extra attribute specs merged into cell and
    header cell `"attrs"` (default `%{}`)
  - `:dom` — when `true`, embeds `"toDOM"` and `"parseDOM"` rules in the
    returned specs (default `false`)
  - `:naming` — `:snake_case` (default, emitting `"table"`, `"table_row"`,
    `"table_cell"`, `"table_header"`) or `:camel_case` (emitting `"table"`,
    `"tableRow"`, `"tableCell"`, `"tableHeader"`)
  """
  @spec table_nodes(options()) :: [schema_entry()]
  def table_nodes(opts \\ []) do
    normalized = normalize_opts(opts)
    table_group = normalized.table_group
    cell_content = normalized.cell_content
    cell_attributes = normalized.cell_attributes
    embed_dom? = normalized.dom
    naming = normalized.naming

    {table_name, row_name, cell_name, header_name} = table_node_names(naming)
    extra_attrs = build_extra_attrs(cell_attributes)

    cell_attrs =
      Map.merge(
        %{
          "colspan" => %{"default" => 1, "validate" => &__MODULE__.validate_colspan/1},
          "rowspan" => %{"default" => 1, "validate" => &__MODULE__.validate_rowspan/1},
          "colwidth" => %{"default" => nil, "validate" => &__MODULE__.validate_colwidth/1}
        },
        extra_attrs
      )

    table_spec =
      %{"content" => "#{row_name}+", "tableRole" => "table", "isolating" => true}
      |> maybe_put_group(table_group)

    base = [
      {table_name, table_spec},
      {
        row_name,
        %{
          "content" => "(#{cell_name} | #{header_name})*",
          "tableRole" => "row"
        }
      },
      {
        cell_name,
        %{
          "content" => cell_content,
          "attrs" => cell_attrs,
          "tableRole" => "cell",
          "isolating" => true
        }
      },
      {
        header_name,
        %{
          "content" => cell_content,
          "attrs" => cell_attrs,
          "tableRole" => "header_cell",
          "isolating" => true
        }
      }
    ]

    if embed_dom? do
      dom = dom_nodes(naming: naming)
      Enum.map(base, fn {name, spec} -> {name, Map.merge(spec, Map.get(dom, name, %{}))} end)
    else
      base
    end
  end

  @doc """
  Append table node specs to an existing node spec list (or `OrderedMap`),
  deduplicating by node name while keeping the latest definition.
  """
  @spec add_table_nodes(Enumerable.t(), options()) :: [schema_entry()]
  def add_table_nodes(nodes, opts \\ []) do
    existing = Enum.to_list(nodes)

    (existing ++ table_nodes(opts))
    |> Enum.reverse()
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.reverse()
  end

  @doc """
  Resolve the table role map (`%{"table" => NodeType.t(), "row" => ..., "cell" => ...,
  "header_cell" => ...}`) from a `Schema`.

  Checks `"tableRole"` (or `:tableRole` / `"table_role"`) on each node type's
  spec first, falling back to conventional snake_case and camelCase node names.
  """
  @spec table_node_types(Schema.t()) :: %{String.t() => NodeType.t()}
  def table_node_types(%Schema{nodes: nodes}) do
    Enum.reduce(nodes, %{}, fn {_name, %NodeType{} = nt}, acc ->
      case role_for_type(nt) do
        nil -> acc
        role -> Map.put_new(acc, role, nt)
      end
    end)
  end

  @doc """
  Determine the table role (`"table"`, `"row"`, `"cell"`, `"header_cell"`, or `nil`)
  for a `NodeType`.
  """
  @spec role_for_type(NodeType.t()) :: String.t() | nil
  def role_for_type(%NodeType{name: name, spec: spec}) do
    spec_map = spec || %{}

    explicit =
      Map.get(spec_map, "tableRole") ||
        Map.get(spec_map, :tableRole) ||
        Map.get(spec_map, "table_role") ||
        Map.get(spec_map, :table_role)

    cond do
      is_binary(explicit) -> explicit
      is_atom(explicit) and not is_nil(explicit) -> Atom.to_string(explicit)
      true -> fallback_role_by_name(name)
    end
  end

  @doc """
  Returns the `toDOM` rules for table nodes.

  Accepted options:
  - `:naming` — `:snake_case` (default), `:camel_case`, or `:all` (both conventions)
  """
  @spec to_dom(keyword()) :: %{nodes: %{String.t() => term()}, marks: %{}}
  def to_dom(opts \\ []) when is_list(opts) do
    opts = Keyword.validate!(opts, naming: :snake_case)
    naming = validate_dom_naming!(Keyword.fetch!(opts, :naming))

    snake = %{
      "table" => ["table", ["tbody", 0]],
      "table_row" => ["tr", 0],
      "table_cell" => &__MODULE__.table_cell_to_dom/1,
      "table_header" => &__MODULE__.table_header_to_dom/1
    }

    camel = %{
      "table" => ["table", ["tbody", 0]],
      "tableRow" => ["tr", 0],
      "tableCell" => &__MODULE__.table_cell_to_dom/1,
      "tableHeader" => &__MODULE__.table_header_to_dom/1
    }

    nodes =
      case naming do
        :snake_case -> snake
        :camel_case -> camel
        :all -> Map.merge(snake, camel)
      end

    %{nodes: nodes, marks: %{}}
  end

  @doc """
  Returns the `parseDOM` rules for table nodes.

  Accepted options:
  - `:naming` — `:snake_case` (default), `:camel_case`, or `:all` (both conventions)
  """
  @spec parse_dom(keyword()) :: %{nodes: %{String.t() => [map()]}, marks: %{}}
  def parse_dom(opts \\ []) when is_list(opts) do
    opts = Keyword.validate!(opts, naming: :snake_case)
    naming = validate_dom_naming!(Keyword.fetch!(opts, :naming))

    cell_rule = [%{"tag" => "td", "getAttrs" => &__MODULE__.table_cell_attrs/1}]
    header_rule = [%{"tag" => "th", "getAttrs" => &__MODULE__.table_cell_attrs/1}]

    snake = %{
      "table" => [%{"tag" => "table"}],
      "table_row" => [%{"tag" => "tr"}],
      "table_cell" => cell_rule,
      "table_header" => header_rule
    }

    camel = %{
      "table" => [%{"tag" => "table"}],
      "tableRow" => [%{"tag" => "tr"}],
      "tableCell" => cell_rule,
      "tableHeader" => header_rule
    }

    nodes =
      case naming do
        :snake_case -> snake
        :camel_case -> camel
        :all -> Map.merge(snake, camel)
      end

    %{nodes: nodes, marks: %{}}
  end

  @doc """
  Combined `%{"toDOM" => ..., "parseDOM" => ...}` maps keyed by table node name.

  Accepted options:
  - `:naming` — `:snake_case` (default), `:camel_case`, or `:all` (both conventions)
  """
  @spec dom_nodes(keyword()) :: %{String.t() => map()}
  def dom_nodes(opts \\ []) when is_list(opts) do
    %{nodes: to_nodes} = to_dom(opts)
    %{nodes: parse_nodes} = parse_dom(opts)

    Map.new(to_nodes, fn {name, to_rule} ->
      {name, %{"toDOM" => to_rule, "parseDOM" => Map.fetch!(parse_nodes, name)}}
    end)
  end

  @doc false
  @spec table_cell_to_dom(map()) :: list()
  def table_cell_to_dom(node), do: cell_to_dom("td", node)

  @doc false
  @spec table_header_to_dom(map()) :: list()
  def table_header_to_dom(node), do: cell_to_dom("th", node)

  @doc false
  @spec table_cell_attrs(map()) :: map()
  def table_cell_attrs(dom) do
    attrs = dom_attrs(dom)

    %{}
    |> maybe_put_parsed_int(attrs, "colspan")
    |> maybe_put_parsed_int(attrs, "rowspan")
    |> maybe_put_parsed_colwidth(attrs)
  end

  @doc false
  @spec validate_colspan(term()) :: :ok
  def validate_colspan(v) when is_integer(v) and v >= 1, do: :ok

  def validate_colspan(v) do
    raise "Expected positive integer for attribute colspan, got #{inspect(v)}"
  end

  @doc false
  @spec validate_rowspan(term()) :: :ok
  def validate_rowspan(v) when is_integer(v) and v >= 1, do: :ok

  def validate_rowspan(v) do
    raise "Expected positive integer for attribute rowspan, got #{inspect(v)}"
  end

  @doc false
  @spec validate_colwidth(term()) :: :ok
  def validate_colwidth(nil), do: :ok

  def validate_colwidth(widths) when is_list(widths) do
    if valid_colwidth_list?(widths) do
      :ok
    else
      raise "Expected nil or list of non-negative numbers/nil for attribute colwidth, got #{inspect(widths)}"
    end
  end

  def validate_colwidth(other) do
    raise "Expected nil or list of non-negative numbers/nil for attribute colwidth, got #{inspect(other)}"
  end

  defp valid_colwidth_list?([]), do: true

  defp valid_colwidth_list?([x | rest])
       when is_nil(x) or (is_number(x) and x >= 0) do
    valid_colwidth_list?(rest)
  end

  defp valid_colwidth_list?(_), do: false

  # ── Private Helpers ──────────────────────────────────────────────────

  defp fallback_role_by_name("table"), do: "table"
  defp fallback_role_by_name(n) when n in ["table_row", "tableRow"], do: "row"
  defp fallback_role_by_name(n) when n in ["table_cell", "tableCell"], do: "cell"
  defp fallback_role_by_name(n) when n in ["table_header", "tableHeader"], do: "header_cell"
  defp fallback_role_by_name(_), do: nil

  @valid_kw_opts [:table_group, :cell_content, :cell_attributes, :dom, :naming]

  defp table_node_names(:snake_case), do: {"table", "table_row", "table_cell", "table_header"}
  defp table_node_names(:camel_case), do: {"table", "tableRow", "tableCell", "tableHeader"}

  defp validate_naming!(:snake_case), do: :snake_case
  defp validate_naming!(:camel_case), do: :camel_case

  defp validate_naming!(other) do
    raise ArgumentError,
          "expected :naming to be :snake_case or :camel_case, got: #{inspect(other)}"
  end

  defp validate_dom_naming!(:snake_case), do: :snake_case
  defp validate_dom_naming!(:camel_case), do: :camel_case
  defp validate_dom_naming!(:all), do: :all

  defp validate_dom_naming!(other) do
    raise ArgumentError,
          "expected :naming to be :snake_case, :camel_case, or :all, got: #{inspect(other)}"
  end

  defp normalize_opts(opts) when is_list(opts) do
    validated = Keyword.validate!(opts, @valid_kw_opts)

    %{
      table_group: Keyword.get(validated, :table_group),
      cell_content: Keyword.get(validated, :cell_content, "block+"),
      cell_attributes: Keyword.get(validated, :cell_attributes, %{}),
      dom: Keyword.get(validated, :dom, false) == true,
      naming: validate_naming!(Keyword.get(validated, :naming, :snake_case))
    }
  end

  defp normalize_opts(opts) when is_map(opts) and not is_struct(opts) do
    unknown = Enum.reject(Map.keys(opts), &(&1 in @valid_kw_opts))

    if unknown != [] do
      raise ArgumentError,
            "unknown keys #{inspect(unknown)} in #{inspect(opts)}, the allowed keys are: #{inspect(@valid_kw_opts)}"
    end

    %{
      table_group: Map.get(opts, :table_group),
      cell_content: Map.get(opts, :cell_content, "block+"),
      cell_attributes: Map.get(opts, :cell_attributes, %{}),
      dom: Map.get(opts, :dom, false) == true,
      naming: validate_naming!(Map.get(opts, :naming, :snake_case))
    }
  end

  defp maybe_put_group(spec, nil), do: spec
  defp maybe_put_group(spec, group) when is_binary(group), do: Map.put(spec, "group", group)

  defp build_extra_attrs(nil), do: %{}

  defp build_extra_attrs(attrs) when is_map(attrs) or is_list(attrs) do
    Enum.reduce(attrs, %{}, fn {key, spec}, acc ->
      name = to_string(key)
      Map.put(acc, name, normalize_attr_spec(spec))
    end)
  end

  defp normalize_attr_spec(spec) when is_map(spec) do
    Map.new(spec, fn {k, v} -> {to_string(k), v} end)
  end

  defp normalize_attr_spec(spec) when is_list(spec) do
    Map.new(spec, fn {k, v} -> {to_string(k), v} end)
  end

  defp cell_to_dom(tag, node) do
    attrs = Map.get(node, :attrs) || %{}
    dom = %{}

    dom =
      case Map.get(attrs, "colspan") do
        cs when is_integer(cs) and cs > 1 -> Map.put(dom, "colspan", cs)
        _ -> dom
      end

    dom =
      case Map.get(attrs, "rowspan") do
        rs when is_integer(rs) and rs > 1 -> Map.put(dom, "rowspan", rs)
        _ -> dom
      end

    dom =
      case Map.get(attrs, "colwidth") do
        widths when is_list(widths) ->
          valid_widths = Enum.filter(widths, &(is_number(&1) and &1 >= 0))

          if valid_widths != [] do
            Map.put(dom, "data-colwidth", Enum.map_join(valid_widths, ",", &to_string/1))
          else
            dom
          end

        _ ->
          dom
      end

    if map_size(dom) == 0, do: [tag, 0], else: [tag, dom, 0]
  end

  defp dom_attrs(%{attrs: attrs}) when is_map(attrs), do: attrs
  defp dom_attrs(%{"attrs" => attrs}) when is_map(attrs), do: attrs
  defp dom_attrs(attrs) when is_map(attrs), do: attrs
  defp dom_attrs(_), do: %{}

  defp maybe_put_parsed_int(acc, attrs, key) do
    case parse_positive_int(Map.get(attrs, key)) do
      nil -> acc
      val -> Map.put(acc, key, val)
    end
  end

  defp maybe_put_parsed_colwidth(acc, attrs) do
    case Map.get(attrs, "data-colwidth") do
      cw when is_binary(cw) and cw != "" ->
        widths =
          cw
          |> String.split(",")
          |> Enum.flat_map(fn part ->
            case parse_non_neg_int(part) do
              nil -> []
              n -> [n]
            end
          end)

        if widths != [], do: Map.put(acc, "colwidth", widths), else: acc

      _ ->
        acc
    end
  end

  @max_span 1_000

  defp parse_positive_int(val) when is_integer(val) and val > 0, do: min(val, @max_span)

  defp parse_positive_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n > 0 -> min(n, @max_span)
      _ -> nil
    end
  end

  defp parse_positive_int(_), do: nil

  defp parse_non_neg_int(val) when is_integer(val) and val >= 0, do: val

  defp parse_non_neg_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end

  defp parse_non_neg_int(_), do: nil
end
