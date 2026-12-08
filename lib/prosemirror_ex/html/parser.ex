defmodule ProsemirrorEx.HTML.Parser do
  @moduledoc """
  Zero-dependency, HTML5-tolerant, XSS-safe HTML parser producing validated
  `%ProsemirrorEx.Model.Node{}` documents via schema `parseDOM` rules and
  `ContentMatch`-guided wrapping and filling.
  """

  import Bitwise

  alias ProsemirrorEx.HTML.Sanitizer
  alias ProsemirrorEx.Model.{ContentMatch, Fragment, Mark, MarkType, Node, NodeType, Schema}
  alias ProsemirrorEx.Schema.Basic
  alias ProsemirrorEx.Schema.List, as: SchemaList
  alias ProsemirrorEx.Schema.Tiptap

  @opt_preserve_ws 1
  @opt_preserve_ws_full 2
  @max_colspan 1000
  @max_rowspan 1000
  @default_max_depth 128
  @max_not_selector_depth 8
  @checkbox_li_barriers ["ul", "ol", "table", "blockquote", "td", "th"]

  @basic_node_parse_dom Basic.parse_dom().nodes
  @basic_mark_parse_dom Basic.parse_dom().marks
  @list_node_parse_dom SchemaList.parse_dom().nodes
  @tiptap_node_parse_dom Tiptap.parse_dom().nodes
  @tiptap_mark_parse_dom Tiptap.parse_dom().marks

  @fallback_marks %{
    "strike" => [
      %{"tag" => "s"},
      %{"tag" => "del"},
      %{"tag" => "strike"},
      %{"style" => "text-decoration=line-through"}
    ],
    "underline" => [%{"tag" => "u"}, %{"style" => "text-decoration=underline"}],
    "subscript" => [%{"tag" => "sub"}],
    "superscript" => [%{"tag" => "sup"}]
  }

  @implicit_p_closers MapSet.new([
                        "address",
                        "article",
                        "aside",
                        "blockquote",
                        "dd",
                        "details",
                        "dialog",
                        "div",
                        "dl",
                        "dt",
                        "fieldset",
                        "figcaption",
                        "figure",
                        "footer",
                        "form",
                        "h1",
                        "h2",
                        "h3",
                        "h4",
                        "h5",
                        "h6",
                        "header",
                        "hgroup",
                        "hr",
                        "li",
                        "main",
                        "nav",
                        "ol",
                        "p",
                        "pre",
                        "section",
                        "table",
                        "ul"
                      ])

  @p_scope_barriers [
    "blockquote",
    "dd",
    "dt",
    "li",
    "td",
    "th",
    "table"
  ]

  @block_tags MapSet.new([
                "address",
                "article",
                "aside",
                "blockquote",
                "dd",
                "div",
                "dl",
                "dt",
                "fieldset",
                "figcaption",
                "figure",
                "footer",
                "h1",
                "h2",
                "h3",
                "h4",
                "h5",
                "h6",
                "header",
                "hr",
                "li",
                "main",
                "nav",
                "ol",
                "p",
                "pre",
                "section",
                "table",
                "tbody",
                "td",
                "tfoot",
                "th",
                "thead",
                "tr",
                "ul"
              ])

  defstruct [
    :schema,
    :hydrated_types,
    :tag_rules,
    :style_rules,
    :matched_styles,
    :normalize_lists?
  ]

  @type t :: %__MODULE__{
          schema: Schema.t(),
          hydrated_types: %{String.t() => NodeType.t()},
          tag_rules: [map()],
          style_rules: [map()],
          matched_styles: MapSet.t(String.t()),
          normalize_lists?: boolean()
        }

  defmodule NodeContext do
    @moduledoc false
    defstruct [
      :ref,
      :type,
      :attrs,
      :marks,
      :solid,
      :match,
      :content_rev,
      :options
    ]
  end

  @doc """
  Builds a reusable parser for `schema`, precomputing `ContentMatch` wrappings
  and sorting `parseDOM` rules by priority.
  """
  @spec from_schema(Schema.t(), keyword()) :: t()
  def from_schema(%Schema{} = schema, opts \\ []) when is_list(opts) do
    hydrated_types = prehydrate_schema_types(schema)
    rules = collect_rules(schema, hydrated_types, opts)

    {tag_rules, style_rules} = Enum.split_with(rules, fn r -> r.tag != nil end)

    matched_styles =
      style_rules
      |> Enum.map(fn r -> r.style_prop end)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    normalize_lists? =
      case Keyword.fetch(opts, :normalize_lists) do
        {:ok, val} when is_boolean(val) -> val
        _ -> compute_normalize_lists(tag_rules, hydrated_types)
      end

    %__MODULE__{
      schema: schema,
      hydrated_types: hydrated_types,
      tag_rules: tag_rules,
      style_rules: style_rules,
      matched_styles: matched_styles,
      normalize_lists?: normalize_lists?
    }
  end

  @doc """
  Parses an HTML string against `schema`, returning `{:ok, doc}` or `{:error, reason}`.
  """
  @spec parse(Schema.t(), String.t(), keyword()) :: {:ok, Node.t()} | {:error, term()}
  def parse(%Schema{} = schema, html, opts \\ []) when is_binary(html) and is_list(opts) do
    if String.valid?(html) do
      parser = from_schema(schema, opts)
      do_parse_with(parser, html, opts)
    else
      {:error, "Input must be valid UTF-8"}
    end
  end

  @doc """
  Parses an HTML string using a pre-built `%Parser{}`.
  """
  @spec parse_with(t(), String.t(), keyword()) :: {:ok, Node.t()} | {:error, term()}
  def parse_with(%__MODULE__{} = parser, html, opts \\ [])
      when is_binary(html) and is_list(opts) do
    if String.valid?(html) do
      do_parse_with(parser, html, opts)
    else
      {:error, "Input must be valid UTF-8"}
    end
  end

  defp do_parse_with(parser, html, opts) do
    max_depth = resolve_max_depth!(opts)
    normalize_lists? = resolve_normalize_lists!(opts, parser.normalize_lists?)
    url_opts = resolve_url_opts!(opts)

    tree = parse_html_tree(html, normalize_lists?, max_depth, url_opts)
    doc = build_document(parser, tree, opts, max_depth, url_opts)

    case Node.validate(doc) do
      {:ok, valid_doc} -> {:ok, valid_doc}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp resolve_max_depth!(opts) do
    case Keyword.get(opts, :max_depth, @default_max_depth) do
      d when is_integer(d) and d > 0 ->
        d

      other ->
        raise ArgumentError,
              "Expected :max_depth to be a positive integer, got: #{inspect(other)}"
    end
  end

  defp resolve_normalize_lists!(opts, default) do
    case Keyword.fetch(opts, :normalize_lists) do
      :error ->
        default

      {:ok, val} when is_boolean(val) ->
        val

      {:ok, other} ->
        raise ArgumentError, "Expected :normalize_lists to be a boolean, got: #{inspect(other)}"
    end
  end

  defp resolve_url_opts!(opts) do
    url_opts = Keyword.take(opts, [:allowed_schemes, :allow_data_images])
    validate_allowed_schemes!(Keyword.fetch(url_opts, :allowed_schemes))
    validate_allow_data_images!(Keyword.fetch(url_opts, :allow_data_images))
    url_opts
  end

  defp validate_allowed_schemes!(:error), do: :ok

  defp validate_allowed_schemes!({:ok, list}) when is_list(list) do
    if Enum.all?(list, &is_binary/1) do
      :ok
    else
      raise ArgumentError,
            "Expected :allowed_schemes to be a list of strings, got: #{inspect(list)}"
    end
  end

  defp validate_allowed_schemes!({:ok, other}) do
    raise ArgumentError,
          "Expected :allowed_schemes to be a list of strings, got: #{inspect(other)}"
  end

  defp validate_allow_data_images!(:error), do: :ok
  defp validate_allow_data_images!({:ok, val}) when is_boolean(val), do: :ok

  defp validate_allow_data_images!({:ok, other}) do
    raise ArgumentError, "Expected :allow_data_images to be a boolean, got: #{inspect(other)}"
  end

  # ── Schema Pre-hydration & Rule Collection ───────────────────────────

  defp prehydrate_schema_types(schema) do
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

  defp collect_rules(schema, hydrated_types, opts) do
    extra_rules =
      opts
      |> Keyword.get(:rules, [])
      |> Enum.map(&normalize_rule(&1, nil, nil))

    mark_rules =
      schema.marks
      |> Enum.sort_by(fn {_name, mt} -> mt.rank end)
      |> Enum.flat_map(fn {name, mark_type} ->
        raw_rules =
          fetch_spec_key(mark_type.spec, ["parseDOM", "parse_dom", :parseDOM, :parse_dom]) ||
            builtin_mark_parse_dom(name) || []

        Enum.map(raw_rules, &normalize_rule(&1, nil, name))
      end)

    node_rules =
      hydrated_types
      |> Enum.sort_by(fn {name, _nt} -> name end)
      |> Enum.flat_map(fn {name, node_type} ->
        raw_rules =
          fetch_spec_key(node_type.spec, ["parseDOM", "parse_dom", :parseDOM, :parse_dom]) ||
            builtin_node_parse_dom(name, node_type) || []

        Enum.map(raw_rules, &normalize_rule(&1, name, nil))
      end)

    (extra_rules ++ mark_rules ++ node_rules)
    |> Enum.with_index()
    |> Enum.sort_by(fn {rule, idx} -> {-rule.priority, idx} end)
    |> Enum.map(&elem(&1, 0))
  end

  defp normalize_rule(rule, default_node, default_mark) when is_map(rule) do
    tag = fetch_rule_key(rule, ["tag", :tag])
    style = fetch_rule_key(rule, ["style", :style])
    {style_prop, style_val} = parse_style_rule(style)

    content_element =
      fetch_rule_key(rule, [
        "contentElement",
        "content_element",
        :contentElement,
        :content_element
      ])

    %{
      tag: tag,
      compiled_selectors: if(is_binary(tag), do: compile_selector(tag), else: nil),
      style: style,
      style_prop: style_prop,
      style_val: style_val,
      priority: fetch_rule_key(rule, ["priority", :priority]) || 50,
      attrs: fetch_rule_key(rule, ["attrs", :attrs]),
      get_attrs: fetch_rule_key(rule, ["getAttrs", "get_attrs", :getAttrs, :get_attrs]),
      preserve_whitespace:
        normalize_preserve_ws(
          fetch_rule_key(rule, [
            "preserveWhitespace",
            "preserve_whitespace",
            :preserveWhitespace,
            :preserve_whitespace
          ])
        ),
      consuming: fetch_rule_key(rule, ["consuming", :consuming]) != false,
      context: fetch_rule_key(rule, ["context", :context]),
      ignore: fetch_rule_key(rule, ["ignore", :ignore]) == true,
      skip: fetch_rule_key(rule, ["skip", :skip]) == true,
      clear_mark: fetch_rule_key(rule, ["clearMark", "clear_mark", :clearMark, :clear_mark]),
      content_element: content_element,
      compiled_content_element:
        if(is_binary(content_element), do: compile_selector(content_element), else: nil),
      node: fetch_rule_key(rule, ["node", :node]) || default_node,
      mark: fetch_rule_key(rule, ["mark", :mark]) || default_mark
    }
  end

  defp normalize_preserve_ws("full"), do: :full
  defp normalize_preserve_ws(:full), do: :full
  defp normalize_preserve_ws(true), do: true
  defp normalize_preserve_ws(false), do: false
  defp normalize_preserve_ws(_), do: nil

  defp fetch_rule_key(map, keys) do
    Enum.reduce_while(keys, nil, fn key, acc ->
      case Map.fetch(map, key) do
        {:ok, val} -> {:halt, val}
        :error -> {:cont, acc}
      end
    end)
  end

  defp fetch_spec_key(spec, keys) when is_map(spec) do
    Enum.find_value(keys, fn key -> Map.get(spec, key) end)
  end

  defp fetch_spec_key(_, _), do: nil

  defp parse_style_rule(nil), do: {nil, nil}

  defp parse_style_rule(style) when is_binary(style) do
    case String.split(style, "=", parts: 2) do
      [prop, val] ->
        {prop |> String.trim() |> String.downcase(), val |> String.trim() |> String.downcase()}

      [prop] ->
        {prop |> String.trim() |> String.downcase(), nil}
    end
  end

  defp builtin_node_parse_dom("ordered_list", %NodeType{attrs: attrs}) do
    if is_map(attrs) and Map.has_key?(attrs, "start") do
      @tiptap_node_parse_dom["orderedList"]
    else
      @list_node_parse_dom["ordered_list"]
    end
  end

  defp builtin_node_parse_dom("orderedList", %NodeType{attrs: attrs}) do
    if is_map(attrs) and Map.has_key?(attrs, "order") do
      @list_node_parse_dom["ordered_list"]
    else
      @tiptap_node_parse_dom["orderedList"]
    end
  end

  defp builtin_node_parse_dom("code_block", %NodeType{attrs: attrs}) do
    if is_map(attrs) and Map.has_key?(attrs, "language") do
      @tiptap_node_parse_dom["codeBlock"]
    else
      @basic_node_parse_dom["code_block"]
    end
  end

  defp builtin_node_parse_dom("codeBlock", _nt), do: @tiptap_node_parse_dom["codeBlock"]

  defp builtin_node_parse_dom(name, %NodeType{} = node_type) do
    Map.get(@basic_node_parse_dom, name) ||
      Map.get(@list_node_parse_dom, name) ||
      Map.get(@tiptap_node_parse_dom, name) ||
      table_fallback_parse_dom(name, node_type)
  end

  defp table_fallback_parse_dom("table", _nt), do: [%{"tag" => "table"}]

  defp table_fallback_parse_dom(n, _nt) when n in ["table_row", "tableRow"],
    do: [%{"tag" => "tr"}]

  defp table_fallback_parse_dom(n, nt) when n in ["table_header", "tableHeader"] do
    [%{"tag" => "th", "getAttrs" => fn dom -> extract_table_cell_attrs(dom, nt.attrs) end}]
  end

  defp table_fallback_parse_dom(n, nt) when n in ["table_cell", "tableCell"] do
    [%{"tag" => "td", "getAttrs" => fn dom -> extract_table_cell_attrs(dom, nt.attrs) end}]
  end

  defp table_fallback_parse_dom(_, _), do: nil

  defp extract_table_cell_attrs(dom, allowed_attrs) do
    allowed = allowed_attrs || %{}

    %{}
    |> maybe_put_int_attr(dom.attrs, allowed, "colspan", @max_colspan)
    |> maybe_put_int_attr(dom.attrs, allowed, "rowspan", @max_rowspan)
    |> maybe_put_colwidth_attr(dom.attrs, allowed)
  end

  defp maybe_put_int_attr(res, attrs, allowed, key, max_val) do
    if Map.has_key?(allowed, key) do
      case parse_positive_int(Map.get(attrs, key), max_val) do
        nil -> res
        n -> Map.put(res, key, n)
      end
    else
      res
    end
  end

  defp maybe_put_colwidth_attr(res, attrs, allowed) do
    with true <- Map.has_key?(allowed, "colwidth"),
         cw when is_binary(cw) and cw != "" <- Map.get(attrs, "data-colwidth") do
      widths =
        cw
        |> String.split(",")
        |> Enum.flat_map(&parse_non_neg_int_list/1)

      if widths != [], do: Map.put(res, "colwidth", widths), else: res
    else
      _ -> res
    end
  end

  defp parse_non_neg_int_list(part) do
    case parse_non_neg_int(part) do
      nil -> []
      n -> [n]
    end
  end

  defp parse_non_neg_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end

  defp parse_non_neg_int(_), do: nil

  defp parse_positive_int(val, max_val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n > 0 -> min(n, max_val)
      _ -> nil
    end
  end

  defp parse_positive_int(_, _max_val), do: nil

  defp builtin_mark_parse_dom(name) do
    Map.get(@basic_mark_parse_dom, name) ||
      Map.get(@tiptap_mark_parse_dom, name) ||
      Map.get(@fallback_marks, name)
  end

  defp compute_normalize_lists(tag_rules, hydrated_types) do
    not Enum.any?(tag_rules, fn rule ->
      case rule.tag do
        tag when tag in ["ul", "ol"] and is_binary(rule.node) ->
          nt = Map.get(hydrated_types, rule.node)

          nt != nil and nt.content_match != nil and
            ContentMatch.match_type(nt.content_match, nt) != nil

        _ ->
          false
      end
    end)
  end

  # ── CSS Selector Compiler & Matcher ──────────────────────────────────

  defp compile_selector(selector_str, not_depth \\ 0) do
    selector_str
    |> split_selector_branches()
    |> Enum.flat_map(&parse_complex_selector(&1, not_depth))
  end

  defp split_selector_branches(str) do
    do_split_branches(str, byte_size(str), 0, 0, 0, 0, nil, [])
  end

  defp do_split_branches(str, size, start, pos, _br, _pr, _q, acc) when pos >= size do
    part = str |> binary_part(start, size - start) |> String.trim()
    final = if part == "", do: acc, else: [part | acc]
    Enum.reverse(final)
  end

  defp do_split_branches(str, size, start, pos, br, pr, quote_ch, acc) when quote_ch != nil do
    b = :binary.at(str, pos)

    cond do
      b == ?\\ and pos + 1 < size ->
        do_split_branches(str, size, start, pos + 2, br, pr, quote_ch, acc)

      b == quote_ch ->
        do_split_branches(str, size, start, pos + 1, br, pr, nil, acc)

      true ->
        do_split_branches(str, size, start, pos + 1, br, pr, quote_ch, acc)
    end
  end

  defp do_split_branches(str, size, start, pos, br, pr, nil, acc) do
    case :binary.at(str, pos) do
      b when b in [?", ?'] ->
        do_split_branches(str, size, start, pos + 1, br, pr, b, acc)

      ?[ ->
        do_split_branches(str, size, start, pos + 1, br + 1, pr, nil, acc)

      ?] ->
        do_split_branches(str, size, start, pos + 1, max(br - 1, 0), pr, nil, acc)

      ?( ->
        do_split_branches(str, size, start, pos + 1, br, pr + 1, nil, acc)

      ?) ->
        do_split_branches(str, size, start, pos + 1, br, max(pr - 1, 0), nil, acc)

      ?, when br == 0 and pr == 0 ->
        part = str |> binary_part(start, pos - start) |> String.trim()
        next_acc = if part == "", do: acc, else: [part | acc]
        do_split_branches(str, size, pos + 1, pos + 1, 0, 0, nil, next_acc)

      _ ->
        do_split_branches(str, size, start, pos + 1, br, pr, nil, acc)
    end
  end

  defp parse_complex_selector(branch, not_depth) do
    trimmed = String.trim(branch)

    case tokenize_complex_selector(trimmed, byte_size(trimmed), 0, []) do
      [{:compound, target_str} | rest] ->
        case pair_ancestor_segments(rest, not_depth, []) do
          {:ok, ancestors} ->
            [%{target: parse_compound_selector(target_str, not_depth), ancestors: ancestors}]

          :error ->
            []
        end

      _ ->
        []
    end
  end

  defp pair_ancestor_segments([], _not_depth, acc), do: {:ok, Enum.reverse(acc)}

  defp pair_ancestor_segments([{:comb, comb}, {:compound, str} | rest], not_depth, acc) do
    pair_ancestor_segments(rest, not_depth, [
      {comb, parse_compound_selector(str, not_depth)} | acc
    ])
  end

  defp pair_ancestor_segments(_other, _not_depth, _acc), do: :error

  defp tokenize_complex_selector(_str, size, pos, acc) when pos >= size, do: acc

  defp tokenize_complex_selector(str, size, pos, acc) do
    {ws_end, saw_ws?} = skip_selector_ws(str, pos, size, false)

    cond do
      ws_end >= size ->
        acc

      :binary.at(str, ws_end) == ?> ->
        after_gt = skip_ws(str, ws_end + 1, size)
        tokenize_complex_selector(str, size, after_gt, [{:comb, :child} | acc])

      saw_ws? and acc != [] ->
        tokenize_complex_selector(str, size, ws_end, [{:comb, :descendant} | acc])

      true ->
        end_pos = scan_compound_end(str, size, ws_end, 0, 0, nil)
        compound = binary_part(str, ws_end, end_pos - ws_end)
        tokenize_complex_selector(str, size, end_pos, [{:compound, compound} | acc])
    end
  end

  defp skip_selector_ws(str, pos, size, saw_ws?) when pos < size do
    if :binary.at(str, pos) in [?\s, ?\t, ?\n, ?\r, ?\f] do
      skip_selector_ws(str, pos + 1, size, true)
    else
      {pos, saw_ws?}
    end
  end

  defp skip_selector_ws(_str, size, size, saw_ws?), do: {size, saw_ws?}

  defp scan_compound_end(_str, size, pos, _br, _pr, _q) when pos >= size, do: size

  defp scan_compound_end(str, size, pos, br, pr, quote_ch) when quote_ch != nil do
    b = :binary.at(str, pos)

    cond do
      b == ?\\ and pos + 1 < size -> scan_compound_end(str, size, pos + 2, br, pr, quote_ch)
      b == quote_ch -> scan_compound_end(str, size, pos + 1, br, pr, nil)
      true -> scan_compound_end(str, size, pos + 1, br, pr, quote_ch)
    end
  end

  defp scan_compound_end(str, size, pos, br, pr, nil) do
    case :binary.at(str, pos) do
      b when b in [?\s, ?\t, ?\n, ?\r, ?\f, ?>] and br == 0 and pr == 0 ->
        pos

      b when b in [?", ?'] ->
        scan_compound_end(str, size, pos + 1, br, pr, b)

      ?[ ->
        scan_compound_end(str, size, pos + 1, br + 1, pr, nil)

      ?] ->
        scan_compound_end(str, size, pos + 1, max(br - 1, 0), pr, nil)

      ?( ->
        scan_compound_end(str, size, pos + 1, br, pr + 1, nil)

      ?) ->
        scan_compound_end(str, size, pos + 1, br, max(pr - 1, 0), nil)

      _ ->
        scan_compound_end(str, size, pos + 1, br, pr, nil)
    end
  end

  defp parse_compound_selector(str, not_depth) do
    base = %{tag: nil, id: nil, classes: [], attrs: [], nots: []}
    do_parse_compound(str, byte_size(str), 0, not_depth, base)
  end

  defp do_parse_compound(_str, size, pos, _not_depth, acc) when pos >= size, do: acc

  defp do_parse_compound(str, size, pos, not_depth, acc) do
    case :binary.at(str, pos) do
      ?[ ->
        close_pos = find_balanced_delimiter(str, size, pos + 1, ?[, ?], 1, nil)
        bracket = binary_part(str, pos, close_pos - pos)
        next_acc = %{acc | attrs: [parse_attr_selector(bracket) | acc.attrs]}
        do_parse_compound(str, size, close_pos, not_depth, next_acc)

      ?# ->
        end_pos = scan_css_ident(str, pos + 1, size)
        id = binary_part(str, pos + 1, end_pos - pos - 1)
        next_acc = if id == "", do: acc, else: %{acc | id: id}
        do_parse_compound(str, size, end_pos, not_depth, next_acc)

      ?. ->
        end_pos = scan_css_ident(str, pos + 1, size)
        cls = binary_part(str, pos + 1, end_pos - pos - 1)
        next_acc = if cls == "", do: acc, else: %{acc | classes: [cls | acc.classes]}
        do_parse_compound(str, size, end_pos, not_depth, next_acc)

      ?: ->
        {next_pos, next_acc} = parse_pseudo_selector(str, size, pos, not_depth, acc)
        do_parse_compound(str, size, next_pos, not_depth, next_acc)

      ?* when pos == 0 ->
        do_parse_compound(str, size, pos + 1, not_depth, %{acc | tag: "*"})

      b ->
        if pos == 0 and ascii_alpha?(b) do
          end_pos = scan_css_ident(str, pos + 1, size)
          tag = str |> binary_part(pos, end_pos - pos) |> String.downcase()
          do_parse_compound(str, size, end_pos, not_depth, %{acc | tag: tag})
        else
          do_parse_compound(str, size, pos + 1, not_depth, acc)
        end
    end
  end

  defp parse_pseudo_selector(str, size, pos, not_depth, acc) do
    name_start =
      if pos + 1 < size and :binary.at(str, pos + 1) == ?: do
        pos + 2
      else
        pos + 1
      end

    name_end = scan_css_ident(str, name_start, size)
    pseudo_name = str |> binary_part(name_start, name_end - name_start) |> String.downcase()

    if name_end < size and :binary.at(str, name_end) == ?( do
      close_pos = find_balanced_delimiter(str, size, name_end + 1, ?(, ?), 1, nil)

      inner_end =
        if close_pos > name_end + 1 and :binary.at(str, close_pos - 1) == ?) do
          close_pos - 1
        else
          close_pos
        end

      inner = str |> binary_part(name_end + 1, max(inner_end - name_end - 1, 0)) |> String.trim()

      next_acc =
        if pseudo_name == "not" and not_depth < @max_not_selector_depth and inner != "" do
          compiled_not = compile_selector(inner, not_depth + 1)
          %{acc | nots: [compiled_not | acc.nots]}
        else
          acc
        end

      {close_pos, next_acc}
    else
      {max(name_end, pos + 1), acc}
    end
  end

  defp find_balanced_delimiter(_str, size, pos, _open, _close, _depth, _q) when pos >= size,
    do: size

  defp find_balanced_delimiter(str, size, pos, open, close, depth, quote_ch)
       when quote_ch != nil do
    b = :binary.at(str, pos)

    cond do
      b == ?\\ and pos + 1 < size ->
        find_balanced_delimiter(str, size, pos + 2, open, close, depth, quote_ch)

      b == quote_ch ->
        find_balanced_delimiter(str, size, pos + 1, open, close, depth, nil)

      true ->
        find_balanced_delimiter(str, size, pos + 1, open, close, depth, quote_ch)
    end
  end

  defp find_balanced_delimiter(str, size, pos, open, close, depth, nil) do
    case :binary.at(str, pos) do
      b when b in [?", ?'] ->
        find_balanced_delimiter(str, size, pos + 1, open, close, depth, b)

      ^open ->
        find_balanced_delimiter(str, size, pos + 1, open, close, depth + 1, nil)

      ^close when depth <= 1 ->
        pos + 1

      ^close ->
        find_balanced_delimiter(str, size, pos + 1, open, close, depth - 1, nil)

      _ ->
        find_balanced_delimiter(str, size, pos + 1, open, close, depth, nil)
    end
  end

  defp scan_css_ident(str, pos, size) when pos < size do
    b = :binary.at(str, pos)

    if ascii_alpha?(b) or (b >= ?0 and b <= ?9) or b in [?-, ?_] do
      scan_css_ident(str, pos + 1, size)
    else
      pos
    end
  end

  defp scan_css_ident(_str, size, size), do: size

  defp parse_attr_selector(<<"[", rest::binary>>) do
    body =
      if String.ends_with?(rest, "]") do
        binary_part(rest, 0, byte_size(rest) - 1)
      else
        rest
      end

    inner = String.trim(body)

    case Regex.run(~r/\A([^\s=~|^$*]+)\s*([~|^$*]?=)\s*(.*)\z/s, inner) do
      [_, name, op, raw_val] ->
        val =
          raw_val
          |> String.trim()
          |> trim_matching_quotes()

        {String.downcase(name), attr_op(op), val}

      nil ->
        {String.downcase(inner), :present, nil}
    end
  end

  defp attr_op("="), do: :eq
  defp attr_op("~="), do: :word
  defp attr_op("|="), do: :dash
  defp attr_op("^="), do: :prefix
  defp attr_op("$="), do: :suffix
  defp attr_op("*="), do: :substr

  defp trim_matching_quotes(<<"\"", rest::binary>>) do
    if String.ends_with?(rest, "\""), do: String.slice(rest, 0..-2//1), else: rest
  end

  defp trim_matching_quotes(<<"'", rest::binary>>) do
    if String.ends_with?(rest, "'"), do: String.slice(rest, 0..-2//1), else: rest
  end

  defp trim_matching_quotes(val), do: val

  defp matches_selector?(nil, _el, _ancestors), do: false

  defp matches_selector?(branches, el, ancestors) do
    Enum.any?(branches, fn branch ->
      matches_compound?(branch.target, el, ancestors) and
        matches_ancestors?(branch.ancestors, ancestors)
    end)
  end

  defp matches_compound?(sel, el, ancestors) do
    tag_ok?(sel.tag, el.tag) and
      id_ok?(sel.id, el.attrs) and
      classes_ok?(sel.classes, el.attrs) and
      attrs_ok?(sel.attrs, el.attrs) and
      nots_ok?(sel.nots, el, ancestors)
  end

  defp nots_ok?([], _el, _ancestors), do: true

  defp nots_ok?(nots, el, ancestors) do
    Enum.all?(nots, fn not_branches ->
      not matches_selector?(not_branches, el, ancestors)
    end)
  end

  defp matches_ancestors?([], _ancestors), do: true
  defp matches_ancestors?([{:child, _} | _], []), do: false

  defp matches_ancestors?([{:child, compound} | rest_req], [parent | rest_ancs]) do
    matches_compound?(compound, parent, rest_ancs) and
      matches_ancestors?(rest_req, rest_ancs)
  end

  defp matches_ancestors?([{:descendant, _} | _], []), do: false

  defp matches_ancestors?([{:descendant, compound} | rest_req], ancestors) do
    match_descendant_ancestor?(compound, rest_req, ancestors)
  end

  defp match_descendant_ancestor?(_compound, _rest_req, []), do: false

  defp match_descendant_ancestor?(compound, rest_req, [anc | rest_ancs]) do
    if matches_compound?(compound, anc, rest_ancs) and
         matches_ancestors?(rest_req, rest_ancs) do
      true
    else
      match_descendant_ancestor?(compound, rest_req, rest_ancs)
    end
  end

  defp tag_ok?(nil, _tag), do: true
  defp tag_ok?("*", _tag), do: true
  defp tag_ok?(expected, actual), do: expected == actual

  defp id_ok?(nil, _attrs), do: true
  defp id_ok?(id, attrs), do: Map.get(attrs, "id") == id

  defp classes_ok?([], _attrs), do: true

  defp classes_ok?(required, attrs) do
    present =
      attrs
      |> Map.get("class", "")
      |> String.split(~r/\s+/, trim: true)

    Enum.all?(required, &(&1 in present))
  end

  defp attrs_ok?([], _attrs), do: true

  defp attrs_ok?(required, attrs) do
    Enum.all?(required, &single_attr_ok?(&1, attrs))
  end

  defp single_attr_ok?({name, :present, _}, attrs), do: Map.has_key?(attrs, name)
  defp single_attr_ok?({name, :eq, expected}, attrs), do: Map.get(attrs, name) == expected

  defp single_attr_ok?({name, :word, expected}, attrs) do
    case Map.get(attrs, name) do
      val when is_binary(val) and expected != "" ->
        expected in String.split(val, ~r/\s+/, trim: true)

      _ ->
        false
    end
  end

  defp single_attr_ok?({name, :dash, expected}, attrs) do
    case Map.get(attrs, name) do
      ^expected -> true
      val when is_binary(val) -> String.starts_with?(val, expected <> "-")
      _ -> false
    end
  end

  defp single_attr_ok?({name, :prefix, expected}, attrs) do
    case Map.get(attrs, name) do
      val when is_binary(val) and expected != "" -> String.starts_with?(val, expected)
      _ -> false
    end
  end

  defp single_attr_ok?({name, :suffix, expected}, attrs) do
    case Map.get(attrs, name) do
      val when is_binary(val) and expected != "" -> String.ends_with?(val, expected)
      _ -> false
    end
  end

  defp single_attr_ok?({name, :substr, expected}, attrs) do
    case Map.get(attrs, name) do
      val when is_binary(val) and expected != "" -> String.contains?(val, expected)
      _ -> false
    end
  end

  # ── Zero-Dep HTML5-Tolerant Tokenizer & Tree Builder ─────────────────

  defp parse_html_tree(html, normalize_lists?, max_depth, url_opts) do
    root = %{tag: :root, attrs: %{}, children_rev: []}

    tstate = %{
      stack: [root],
      depth: 0,
      max_depth: max_depth,
      tag_counts: %{},
      p_scope_stack: [0],
      li_scope_stack: [0],
      dl_scope_stack: [0],
      tr_scope_stack: [0],
      td_scope_stack: [0],
      dangerous_root: nil,
      dangerous_nesting: 0,
      url_opts: url_opts
    }

    final_tstate = tokenize_loop(html, 0, byte_size(html), tstate)
    %{stack: [final_root]} = close_remaining_stack(final_tstate)
    children = finalize_children_rev(final_root.children_rev)

    if normalize_lists? do
      normalize_lists_in_nodes(children, 0, max_depth)
    else
      children
    end
  end

  defp tokenize_loop(_html, pos, size, tstate) when pos >= size, do: tstate

  defp tokenize_loop(html, pos, size, tstate) do
    case :binary.match(html, "<", scope: {pos, size - pos}) do
      :nomatch ->
        text = binary_slice(html, pos, size - pos)
        push_text_token(tstate, text)

      {lt_pos, 1} ->
        tstate =
          if lt_pos > pos do
            push_text_token(tstate, binary_slice(html, pos, lt_pos - pos))
          else
            tstate
          end

        handle_tag_start(html, lt_pos, size, tstate)
    end
  end

  defp handle_tag_start(_html, lt_pos, size, tstate) when lt_pos + 1 >= size do
    push_text_token(tstate, "<")
  end

  defp handle_tag_start(html, lt_pos, size, tstate) do
    next_byte = :binary.at(html, lt_pos + 1)

    cond do
      next_byte == ?! ->
        handle_bang_tag(html, lt_pos, size, tstate)

      next_byte == ?? ->
        next_pos = skip_until_gt(html, lt_pos + 2, size)
        tokenize_loop(html, next_pos, size, tstate)

      next_byte == ?/ ->
        handle_close_tag(html, lt_pos, size, tstate)

      ascii_alpha?(next_byte) ->
        handle_open_tag(html, lt_pos, size, tstate)

      true ->
        tstate = push_text_token(tstate, "<")
        tokenize_loop(html, lt_pos + 1, size, tstate)
    end
  end

  defp handle_bang_tag(html, lt_pos, size, tstate) do
    if lt_pos + 3 < size and binary_slice(html, lt_pos + 2, 2) == "--" do
      next_pos =
        case :binary.match(html, "-->", scope: {lt_pos + 4, size - (lt_pos + 4)}) do
          :nomatch -> size
          {end_pos, 3} -> end_pos + 3
        end

      tokenize_loop(html, next_pos, size, tstate)
    else
      next_pos = skip_until_gt(html, lt_pos + 2, size)
      tokenize_loop(html, next_pos, size, tstate)
    end
  end

  defp skip_until_gt(html, pos, size) when pos < size do
    case :binary.match(html, ">", scope: {pos, size - pos}) do
      :nomatch -> size
      {gt_pos, 1} -> gt_pos + 1
    end
  end

  defp skip_until_gt(_html, size, size), do: size

  defp handle_close_tag(html, lt_pos, size, tstate) do
    {raw_name, name_end} = read_tag_name(html, lt_pos + 2, size)

    if raw_name == "" do
      tstate = push_text_token(tstate, "<")
      tokenize_loop(html, lt_pos + 1, size, tstate)
    else
      next_pos = skip_until_gt(html, name_end, size)
      tag = String.downcase(raw_name)
      tstate = close_element_in_stack(tstate, tag)
      tokenize_loop(html, next_pos, size, tstate)
    end
  end

  defp handle_open_tag(html, lt_pos, size, tstate) do
    {raw_name, name_end} = read_tag_name(html, lt_pos + 1, size)
    tag = raw_name |> String.downcase() |> copy_if_pinned()

    tstate =
      if tag == "body" and tstate.dangerous_root == "head" do
        %{tstate | dangerous_root: nil, dangerous_nesting: 0}
      else
        tstate
      end

    skip_attrs? = tstate.dangerous_root != nil or Sanitizer.raw_text_tag?(tag)

    {attrs, self_closing?, tag_end} =
      parse_tag_attributes(html, name_end, size, skip_attrs?, tstate.url_opts)

    handle_parsed_open_tag(html, tag, attrs, self_closing?, tag_end, size, tstate)
  end

  defp handle_parsed_open_tag(html, tag, attrs, self_closing?, tag_end, size, tstate) do
    cond do
      Sanitizer.raw_text_tag?(tag) ->
        body_end = skip_raw_text_body(html, tag_end, size, tag)
        tokenize_loop(html, body_end, size, tstate)

      tstate.dangerous_root != nil ->
        next_tstate =
          if tag == tstate.dangerous_root and not self_closing? and not Sanitizer.void_tag?(tag) do
            %{tstate | dangerous_nesting: tstate.dangerous_nesting + 1}
          else
            tstate
          end

        tokenize_loop(html, tag_end, size, next_tstate)

      Sanitizer.dangerous_tag?(tag) ->
        next_tstate = handle_dangerous_open_tag(tstate, tag, attrs, self_closing?)
        tokenize_loop(html, tag_end, size, next_tstate)

      true ->
        next_tstate = handle_normal_open_tag(tstate, tag, attrs, self_closing?)
        tokenize_loop(html, tag_end, size, next_tstate)
    end
  end

  defp handle_dangerous_open_tag(tstate, "input", attrs, _self_closing?) do
    if String.downcase(Map.get(attrs, "type", "")) == "checkbox" do
      checked_val =
        if Map.has_key?(attrs, "checked") and
             String.downcase(Map.get(attrs, "checked", "")) != "false" do
          "true"
        else
          "false"
        end

      propagate_checkbox_to_li(tstate, checked_val)
    else
      tstate
    end
  end

  defp handle_dangerous_open_tag(tstate, tag, _attrs, self_closing?) do
    if self_closing? or Sanitizer.void_tag?(tag) do
      tstate
    else
      %{tstate | dangerous_root: tag, dangerous_nesting: 1}
    end
  end

  defp handle_normal_open_tag(tstate, tag, attrs, self_closing?) do
    tstate = apply_implicit_tag_closures(tstate, tag)

    cond do
      self_closing? or Sanitizer.void_tag?(tag) ->
        el = %{kind: :element, tag: tag, attrs: attrs, children: []}
        append_child_to_top(tstate, el)

      tstate.depth >= tstate.max_depth ->
        tstate

      true ->
        frame = %{tag: tag, attrs: attrs, children_rev: []}
        push_frame(tstate, frame)
    end
  end

  defp propagate_checkbox_to_li(tstate, checked_val) do
    if Map.get(tstate.tag_counts, "li", 0) > 0 do
      case set_li_data_checked(tstate.stack, checked_val, 4) do
        {:updated, new_stack} -> %{tstate | stack: new_stack}
        :unchanged -> tstate
      end
    else
      tstate
    end
  end

  defp set_li_data_checked([%{tag: "li", attrs: attrs} = li | rest], checked_val, _rem) do
    if Map.has_key?(attrs, "data-checked") do
      :unchanged
    else
      {:updated, [%{li | attrs: Map.put(attrs, "data-checked", checked_val)} | rest]}
    end
  end

  defp set_li_data_checked([%{tag: :root} | _], _checked_val, _rem), do: :unchanged
  defp set_li_data_checked(_stack, _checked_val, 0), do: :unchanged

  defp set_li_data_checked([%{tag: tag} = frame | rest], checked_val, rem) do
    if tag in @checkbox_li_barriers do
      :unchanged
    else
      case set_li_data_checked(rest, checked_val, rem - 1) do
        {:updated, updated_rest} -> {:updated, [frame | updated_rest]}
        :unchanged -> :unchanged
      end
    end
  end

  defp skip_raw_text_body(html, pos, size, tag) do
    if pos >= size do
      size
    else
      case :binary.match(html, "</", scope: {pos, size - pos}) do
        :nomatch ->
          size

        {close_pos, 2} ->
          {raw_name, name_end} = read_tag_name(html, close_pos + 2, size)

          if String.downcase(raw_name) == tag and valid_close_boundary?(html, name_end, size) do
            skip_until_gt(html, name_end, size)
          else
            skip_raw_text_body(html, close_pos + 2, size, tag)
          end
      end
    end
  end

  defp valid_close_boundary?(_html, pos, size) when pos >= size, do: true

  defp valid_close_boundary?(html, pos, _size) do
    b = :binary.at(html, pos)
    b in [?>, ?/, ?\s, ?\t, ?\n, ?\r, ?\f]
  end

  defp read_tag_name(html, pos, size) when pos < size do
    if ascii_alpha?(:binary.at(html, pos)) do
      end_pos = scan_tag_name_chars(html, pos + 1, size)
      {binary_slice(html, pos, end_pos - pos), end_pos}
    else
      {"", pos}
    end
  end

  defp read_tag_name(_html, pos, _size), do: {"", pos}

  defp scan_tag_name_chars(html, pos, size) when pos < size do
    if tag_name_char?(:binary.at(html, pos)) do
      scan_tag_name_chars(html, pos + 1, size)
    else
      pos
    end
  end

  defp scan_tag_name_chars(_html, size, size), do: size

  defp parse_tag_attributes(html, pos, size, skip_attrs?, url_opts) do
    do_parse_attrs(html, pos, size, %{}, skip_attrs?, url_opts)
  end

  defp do_parse_attrs(_html, pos, size, attrs, _skip?, _url_opts) when pos >= size do
    {attrs, false, size}
  end

  defp do_parse_attrs(html, pos, size, attrs, skip?, url_opts) do
    pos = skip_ws(html, pos, size)

    if pos >= size do
      {attrs, false, size}
    else
      case :binary.at(html, pos) do
        ?> ->
          {attrs, false, pos + 1}

        ?/ ->
          if pos + 1 < size and :binary.at(html, pos + 1) == ?> do
            {attrs, true, pos + 2}
          else
            do_parse_attrs(html, pos + 1, size, attrs, skip?, url_opts)
          end

        _ ->
          read_single_attr(html, pos, size, attrs, skip?, url_opts)
      end
    end
  end

  defp read_single_attr(html, pos, size, attrs, skip?, url_opts) do
    name_end = scan_attr_name(html, pos, size)

    if name_end == pos do
      do_parse_attrs(html, pos + 1, size, attrs, skip?, url_opts)
    else
      after_name = skip_ws(html, name_end, size)

      {raw_val, next_pos} =
        if after_name < size and :binary.at(html, after_name) == ?= do
          val_start = skip_ws(html, after_name + 1, size)
          read_attr_value(html, val_start, size)
        else
          {"", after_name}
        end

      next_attrs =
        if skip? do
          attrs
        else
          attr_name =
            html |> binary_slice(pos, name_end - pos) |> String.downcase() |> copy_if_pinned()

          put_sanitized_attr(attrs, attr_name, raw_val, url_opts)
        end

      do_parse_attrs(html, next_pos, size, next_attrs, skip?, url_opts)
    end
  end

  defp put_sanitized_attr(attrs, attr_name, raw_val, url_opts) do
    if Map.has_key?(attrs, attr_name) or Sanitizer.dangerous_attr?(attr_name) do
      attrs
    else
      decoded = raw_val |> Sanitizer.decode_entities() |> copy_if_pinned()

      if Sanitizer.url_attr?(attr_name) do
        case Sanitizer.sanitize_url(decoded, url_opts) do
          nil -> attrs
          safe_url -> Map.put(attrs, attr_name, copy_if_pinned(safe_url))
        end
      else
        Map.put(attrs, attr_name, decoded)
      end
    end
  end

  defp scan_attr_name(html, pos, size) when pos < size do
    b = :binary.at(html, pos)

    if b in [?\s, ?\t, ?\n, ?\r, ?\f, ?=, ?>, ?/, ?<, ?", ?'] do
      pos
    else
      scan_attr_name(html, pos + 1, size)
    end
  end

  defp scan_attr_name(_html, size, size), do: size

  defp read_attr_value(_html, pos, size) when pos >= size, do: {"", size}

  defp read_attr_value(html, pos, size) do
    case :binary.at(html, pos) do
      quote_char when quote_char in [?", ?'] ->
        close_pos = find_quote_end(html, pos + 1, size, quote_char)

        if close_pos < size do
          {binary_slice(html, pos + 1, close_pos - pos - 1), close_pos + 1}
        else
          {binary_slice(html, pos + 1, size - pos - 1), size}
        end

      ?> ->
        {"", pos}

      _ ->
        end_pos = scan_unquoted_value(html, pos, size)
        {binary_slice(html, pos, end_pos - pos), end_pos}
    end
  end

  defp find_quote_end(html, pos, size, quote_char) when pos < size do
    case :binary.match(html, <<quote_char>>, scope: {pos, size - pos}) do
      :nomatch -> size
      {q_pos, 1} -> q_pos
    end
  end

  defp find_quote_end(_html, size, size, _quote_char), do: size

  defp scan_unquoted_value(html, pos, size) when pos < size do
    b = :binary.at(html, pos)

    if b in [?\s, ?\t, ?\n, ?\r, ?\f, ?>] do
      pos
    else
      scan_unquoted_value(html, pos + 1, size)
    end
  end

  defp scan_unquoted_value(_html, size, size), do: size

  defp skip_ws(html, pos, size) when pos < size do
    if :binary.at(html, pos) in [?\s, ?\t, ?\n, ?\r, ?\f] do
      skip_ws(html, pos + 1, size)
    else
      pos
    end
  end

  defp skip_ws(_html, size, size), do: size

  defp ascii_alpha?(b), do: (b >= ?a and b <= ?z) or (b >= ?A and b <= ?Z)

  defp tag_name_char?(b) do
    ascii_alpha?(b) or (b >= ?0 and b <= ?9) or b in [?-, ?:, ?_]
  end

  defp push_text_token(tstate, ""), do: tstate
  defp push_text_token(%{dangerous_root: root} = tstate, _raw_text) when root != nil, do: tstate

  defp push_text_token(tstate, raw_text) do
    decoded = raw_text |> Sanitizer.decode_entities() |> copy_if_pinned()

    if decoded == "" do
      tstate
    else
      append_text_to_top(tstate, decoded)
    end
  end

  defp copy_if_pinned(bin) do
    ref_size = :binary.referenced_byte_size(bin)

    if ref_size > 64 and ref_size > byte_size(bin) * 2 do
      :binary.copy(bin)
    else
      bin
    end
  end

  defp append_text_to_top(
         %{stack: [%{children_rev: [{:text_rev, chunks} | rest]} = top | tail]} = tstate,
         cur
       ) do
    %{tstate | stack: [%{top | children_rev: [{:text_rev, [cur | chunks]} | rest]} | tail]}
  end

  defp append_text_to_top(%{stack: [top | tail]} = tstate, cur) do
    %{tstate | stack: [%{top | children_rev: [{:text_rev, [cur]} | top.children_rev]} | tail]}
  end

  defp append_child_to_top(%{stack: [top | tail]} = tstate, child) do
    %{tstate | stack: [%{top | children_rev: [child | top.children_rev]} | tail]}
  end

  defp push_frame(tstate, frame) do
    tag = frame.tag

    %{
      tstate
      | stack: [frame | tstate.stack],
        depth: tstate.depth + 1,
        tag_counts: Map.update(tstate.tag_counts, tag, 1, &(&1 + 1)),
        p_scope_stack: scope_push(tstate.p_scope_stack, tag == "p", tag in @p_scope_barriers),
        li_scope_stack: scope_push(tstate.li_scope_stack, tag == "li", tag in ["ul", "ol"]),
        dl_scope_stack: scope_push(tstate.dl_scope_stack, tag in ["dt", "dd"], tag == "dl"),
        tr_scope_stack:
          scope_push(
            tstate.tr_scope_stack,
            tag == "tr",
            tag in ["table", "tbody", "thead", "tfoot"]
          ),
        td_scope_stack:
          scope_push(tstate.td_scope_stack, tag in ["td", "th"], tag in ["tr", "table"])
    }
  end

  defp pop_frame(%{stack: [top | rest]} = tstate) do
    tag = top.tag
    next_stack = finalize_frame_into_parent(top, rest)

    next_counts =
      case Map.fetch!(tstate.tag_counts, tag) do
        1 -> Map.delete(tstate.tag_counts, tag)
        n -> Map.put(tstate.tag_counts, tag, n - 1)
      end

    %{
      tstate
      | stack: next_stack,
        depth: tstate.depth - 1,
        tag_counts: next_counts,
        p_scope_stack: scope_pop(tstate.p_scope_stack, tag == "p", tag in @p_scope_barriers),
        li_scope_stack: scope_pop(tstate.li_scope_stack, tag == "li", tag in ["ul", "ol"]),
        dl_scope_stack: scope_pop(tstate.dl_scope_stack, tag in ["dt", "dd"], tag == "dl"),
        tr_scope_stack:
          scope_pop(
            tstate.tr_scope_stack,
            tag == "tr",
            tag in ["table", "tbody", "thead", "tfoot"]
          ),
        td_scope_stack:
          scope_pop(tstate.td_scope_stack, tag in ["td", "th"], tag in ["tr", "table"])
    }
  end

  defp scope_push([c | rest], true, _barrier?), do: [c + 1 | rest]
  defp scope_push(stack, false, true), do: [0 | stack]
  defp scope_push(stack, false, false), do: stack

  defp scope_pop([c | rest], true, _barrier?), do: [c - 1 | rest]
  defp scope_pop([_ | rest], false, true), do: rest
  defp scope_pop(stack, false, false), do: stack

  defp close_element_in_stack(%{dangerous_root: root, dangerous_nesting: n} = tstate, tag)
       when root != nil do
    cond do
      tag != root -> tstate
      n > 1 -> %{tstate | dangerous_nesting: n - 1}
      true -> %{tstate | dangerous_root: nil, dangerous_nesting: 0}
    end
  end

  defp close_element_in_stack(tstate, tag) do
    if Sanitizer.void_tag?(tag) or Map.get(tstate.tag_counts, tag, 0) == 0 do
      tstate
    else
      pop_until_tag(tstate, tag)
    end
  end

  defp pop_until_tag(%{stack: [%{tag: tag} | _]} = tstate, tag), do: pop_frame(tstate)
  defp pop_until_tag(%{stack: [%{tag: :root}]} = tstate, _tag), do: tstate

  defp pop_until_tag(tstate, tag) do
    tstate |> pop_frame() |> pop_until_tag(tag)
  end

  defp pop_until_any(%{stack: [%{tag: :root}]} = tstate, _targets), do: tstate

  defp pop_until_any(%{stack: [%{tag: tag} | _]} = tstate, targets) do
    next = pop_frame(tstate)
    if tag in targets, do: next, else: pop_until_any(next, targets)
  end

  defp close_remaining_stack(%{stack: [%{tag: :root}]} = tstate), do: tstate

  defp close_remaining_stack(tstate) do
    tstate |> pop_frame() |> close_remaining_stack()
  end

  defp finalize_frame_into_parent(frame, [parent | tail]) do
    el = %{
      kind: :element,
      tag: frame.tag,
      attrs: frame.attrs,
      children: finalize_children_rev(frame.children_rev)
    }

    [%{parent | children_rev: [el | parent.children_rev]} | tail]
  end

  defp finalize_children_rev(children_rev) do
    do_finalize_children_rev(children_rev, [])
  end

  defp do_finalize_children_rev([], acc), do: acc

  defp do_finalize_children_rev([{:text_rev, [single]} | rest], acc) do
    do_finalize_children_rev(rest, [{:text, single} | acc])
  end

  defp do_finalize_children_rev([{:text_rev, chunks} | rest], acc) do
    bin = chunks |> Enum.reverse() |> IO.iodata_to_binary()
    do_finalize_children_rev(rest, [{:text, bin} | acc])
  end

  defp do_finalize_children_rev([child | rest], acc) do
    do_finalize_children_rev(rest, [child | acc])
  end

  defp apply_implicit_tag_closures(tstate, tag) do
    tstate =
      if MapSet.member?(@implicit_p_closers, tag) and hd(tstate.p_scope_stack) > 0 do
        pop_until_tag(tstate, "p")
      else
        tstate
      end

    cond do
      tag == "li" and hd(tstate.li_scope_stack) > 0 ->
        pop_until_tag(tstate, "li")

      tag in ["dt", "dd"] and hd(tstate.dl_scope_stack) > 0 ->
        pop_until_any(tstate, ["dt", "dd"])

      tag == "tr" ->
        tstate =
          if hd(tstate.tr_scope_stack) > 0, do: pop_until_tag(tstate, "tr"), else: tstate

        if hd(tstate.td_scope_stack) > 0, do: pop_until_any(tstate, ["td", "th"]), else: tstate

      tag in ["td", "th"] and hd(tstate.td_scope_stack) > 0 ->
        pop_until_any(tstate, ["td", "th"])

      true ->
        tstate
    end
  end

  defp normalize_lists_in_nodes(nodes, depth, max_depth) when depth >= max_depth, do: nodes

  defp normalize_lists_in_nodes(nodes, depth, max_depth) do
    next_depth = depth + 1

    Enum.map(nodes, fn
      %{kind: :element, tag: tag, children: children} = el when tag in ["ul", "ol"] ->
        normalized_children =
          children
          |> normalize_lists_in_nodes(next_depth, max_depth)
          |> fold_nested_lists_into_li([])

        %{el | children: normalized_children}

      %{kind: :element, children: children} = el ->
        %{el | children: normalize_lists_in_nodes(children, next_depth, max_depth)}

      other ->
        other
    end)
  end

  defp fold_nested_lists_into_li([], acc), do: finalize_folded_li(acc, [])

  defp fold_nested_lists_into_li(
         [%{kind: :element, tag: list_tag} = nested | rest],
         [{:li_pending, prev_li, extra_rev} | acc_rest]
       )
       when list_tag in ["ul", "ol"] do
    fold_nested_lists_into_li(rest, [{:li_pending, prev_li, [nested | extra_rev]} | acc_rest])
  end

  defp fold_nested_lists_into_li(
         [%{kind: :element, tag: list_tag} = nested | rest],
         [%{kind: :element, tag: "li"} = prev_li | acc_rest]
       )
       when list_tag in ["ul", "ol"] do
    fold_nested_lists_into_li(rest, [{:li_pending, prev_li, [nested]} | acc_rest])
  end

  defp fold_nested_lists_into_li([node | rest], acc) do
    fold_nested_lists_into_li(rest, [node | acc])
  end

  defp finalize_folded_li([], acc), do: acc

  defp finalize_folded_li([{:li_pending, prev_li, extra_rev} | rest], acc) do
    updated_li = %{prev_li | children: prev_li.children ++ Enum.reverse(extra_rev)}
    finalize_folded_li(rest, [updated_li | acc])
  end

  defp finalize_folded_li([node | rest], acc) do
    finalize_folded_li(rest, [node | acc])
  end

  # ── ContentMatch-Guided Document Builder ──────────────────────────────

  defp build_document(parser, tree, opts, max_depth, url_opts) do
    top_node = Keyword.get(opts, :top_node)

    {top_type, top_attrs} =
      case top_node do
        %Node{type: t, attrs: a} -> {Map.fetch!(parser.hydrated_types, t.name), a}
        nil -> {Map.fetch!(parser.hydrated_types, parser.schema.top_node_type.name), nil}
      end

    base_ws =
      case Keyword.get(opts, :preserve_whitespace, false) do
        :full -> @opt_preserve_ws ||| @opt_preserve_ws_full
        "full" -> @opt_preserve_ws ||| @opt_preserve_ws_full
        true -> @opt_preserve_ws
        _ -> 0
      end

    root_cx = %NodeContext{
      ref: make_ref(),
      type: top_type,
      attrs: NodeType.compute_attrs(top_type, top_attrs),
      marks: [],
      solid: true,
      match: top_type.content_match,
      content_rev: [],
      options: ws_options_for(top_type, nil, base_ws)
    }

    state = %{
      parser: parser,
      stack: [root_cx],
      stack_len: 1,
      active_marks: [],
      base_ws: base_ws,
      dom_ancestors: [],
      dom_depth: 0,
      max_depth: max_depth,
      url_opts: url_opts
    }

    state = add_all(state, tree)
    finish_document(state)
  end

  defp finish_document(state) do
    case state.stack do
      [root] ->
        finish_node_context(root, state.parser)

      [_top | _rest] ->
        finish_document(leave_top_context(state))
    end
  end

  defp add_all(state, []), do: state

  defp add_all(state, [child | rest]) do
    state =
      case child do
        {:text, str} -> add_text(state, str)
        %{kind: :element} = el -> add_element(state, el)
      end

    add_all(state, rest)
  end

  defp descend_children(state, _el, []), do: state

  defp descend_children(state, el, children) do
    descend_with_ancestors(state, [el | state.dom_ancestors], children)
  end

  defp descend_with_ancestors(state, _ancestors, []), do: state

  defp descend_with_ancestors(state, ancestors, children) do
    if state.dom_depth >= state.max_depth do
      state
    else
      prev_ancestors = state.dom_ancestors
      prev_depth = state.dom_depth

      next_state =
        state
        |> Map.put(:dom_ancestors, ancestors)
        |> Map.put(:dom_depth, prev_depth + 1)
        |> add_all(children)

      %{next_state | dom_ancestors: prev_ancestors, dom_depth: prev_depth}
    end
  end

  defp add_element(state, el) do
    styles = parse_inline_styles(Map.get(el.attrs, "style"))
    local_preserve = local_preserve_ws(el, styles)

    case match_tag_rule(state, el) do
      {:ignore, _rule} ->
        state

      {:skip, _rule} ->
        descend_children(state, el, el.children)

      {:node, rule, matched_attrs} ->
        add_element_from_node_rule(state, rule, matched_attrs, local_preserve, el)

      {:mark, rule, matched_attrs} ->
        add_element_from_mark_rule(state, rule, matched_attrs, styles, local_preserve, el)

      :none ->
        add_element_unmatched(state, el, styles, local_preserve)
    end
  end

  defp add_element_from_node_rule(state, rule, matched_attrs, local_preserve, el) do
    node_type = Map.fetch!(state.parser.hydrated_types, rule.node)

    case safe_compute_attrs(node_type, matched_attrs) do
      :error ->
        if node_type.is_leaf do
          state
        else
          descend_children(state, el, el.children)
        end

      {:ok, attrs} ->
        preserve_ws =
          if rule.preserve_whitespace == nil, do: local_preserve, else: rule.preserve_whitespace

        if node_type.is_leaf do
          canonical_type = Map.fetch!(state.parser.schema.nodes, node_type.name)
          node = NodeType.create(canonical_type, attrs, nil, [])
          insert_node(state, node)
        else
          open_node_from_rule(state, node_type, attrs, preserve_ws, rule, el)
        end
    end
  end

  defp open_node_from_rule(state, node_type, attrs, preserve_ws, rule, el) do
    case find_place(state.stack, node_type) do
      nil ->
        descend_children(state, el, el.children)

      {depth, wrapping} ->
        target_stack_len = state.stack_len - depth + length(wrapping) + 1

        if target_stack_len > state.max_depth + 4 do
          descend_children(state, el, el.children)
        else
          push_and_populate_node(state, node_type, attrs, preserve_ws, rule, el, depth, wrapping)
        end
    end
  end

  defp push_and_populate_node(state, node_type, attrs, preserve_ws, rule, el, depth, wrapping) do
    state = close_to_depth(state, depth)
    parent_opts = hd(state.stack).options
    state = enter_wrapping(state, wrapping, parent_opts)
    opts = ws_options_for(node_type, preserve_ws, hd(state.stack).options)

    [parent | rest_stack] = state.stack

    node_marks =
      if node_type.is_inline do
        allowed_mark_set(parent.type, state.active_marks)
      else
        []
      end

    next_parent = %{
      parent
      | match: ContentMatch.match_type(parent.match, node_type) || parent.match
    }

    new_cx = %NodeContext{
      ref: make_ref(),
      type: node_type,
      attrs: attrs,
      marks: node_marks,
      solid: true,
      match: node_type.content_match,
      content_rev: [],
      options: opts
    }

    prev_marks = state.active_marks
    inner_marks = if node_type.is_inline, do: [], else: prev_marks
    parent_len = state.stack_len

    {content_children, content_ancestors} =
      resolve_content_element(rule, el, state.dom_ancestors)

    state = %{
      state
      | stack: [new_cx, next_parent | rest_stack],
        stack_len: parent_len + 1,
        active_marks: inner_marks
    }

    state = descend_with_ancestors(state, content_ancestors, content_children)
    state = close_to_stack_len(state, parent_len)
    %{state | active_marks: prev_marks}
  end

  defp resolve_content_element(%{content_element: nil}, el, dom_ancestors) do
    {el.children, [el | dom_ancestors]}
  end

  defp resolve_content_element(%{compiled_content_element: compiled}, el, dom_ancestors)
       when is_list(compiled) do
    base_ancestors = [el | dom_ancestors]

    case find_first_matching_descendant(el.children, compiled, base_ancestors) do
      {:found, matched_el, matched_ancestors} ->
        {matched_el.children, matched_ancestors}

      :not_found ->
        {el.children, base_ancestors}
    end
  end

  defp resolve_content_element(%{content_element: fun}, el, dom_ancestors)
       when is_function(fun, 1) do
    base_ancestors = [el | dom_ancestors]

    case fun.(el) do
      %{kind: :element, children: children} = content_el ->
        next_ancestors =
          if content_el == el, do: base_ancestors, else: [content_el | base_ancestors]

        {children, next_ancestors}

      _ ->
        {el.children, base_ancestors}
    end
  rescue
    _ -> {el.children, [el | dom_ancestors]}
  end

  defp resolve_content_element(_rule, el, dom_ancestors) do
    {el.children, [el | dom_ancestors]}
  end

  defp find_first_matching_descendant([], _compiled, _ancestors), do: :not_found

  defp find_first_matching_descendant([%{kind: :element} = child | rest], compiled, ancestors) do
    if matches_selector?(compiled, child, ancestors) do
      {:found, child, [child | ancestors]}
    else
      case find_first_matching_descendant(child.children, compiled, [child | ancestors]) do
        {:found, _, _} = found -> found
        :not_found -> find_first_matching_descendant(rest, compiled, ancestors)
      end
    end
  end

  defp find_first_matching_descendant([_other | rest], compiled, ancestors) do
    find_first_matching_descendant(rest, compiled, ancestors)
  end

  defp add_element_from_mark_rule(state, rule, matched_attrs, styles, local_preserve, el) do
    prev_marks = state.active_marks
    state = apply_mark_rule_to_state(state, rule, matched_attrs)

    state =
      if rule.consuming do
        apply_style_rules(state, styles)
      else
        state
        |> apply_remaining_tag_marks(el, rule)
        |> apply_style_rules(styles)
      end

    preserve_ws =
      if rule.preserve_whitespace == nil, do: local_preserve, else: rule.preserve_whitespace

    state = with_temp_preserve_ws(state, preserve_ws, &descend_children(&1, el, el.children))
    %{state | active_marks: prev_marks}
  end

  defp add_element_unmatched(state, el, styles, local_preserve) do
    prev_marks = state.active_marks
    state = apply_style_rules(state, styles)

    state =
      with_temp_preserve_ws(state, local_preserve, fn s ->
        s = descend_children(s, el, el.children)
        if MapSet.member?(@block_tags, el.tag), do: close_non_solid_top(s), else: s
      end)

    %{state | active_marks: prev_marks}
  end

  defp close_non_solid_top(%{stack: [%NodeContext{solid: false} | _rest]} = state) do
    state |> leave_top_context() |> close_non_solid_top()
  end

  defp close_non_solid_top(state), do: state

  defp with_temp_preserve_ws(state, nil, fun), do: fun.(state)

  defp with_temp_preserve_ws(state, preserve_ws, fun) do
    [top | rest] = state.stack
    target_ref = top.ref
    prev_opts = top.options
    next_opts = ws_options_for(nil, preserve_ws, prev_opts)
    state = fun.(%{state | stack: [%{top | options: next_opts} | rest]})
    restore_preserve_ws(state, target_ref, prev_opts)
  end

  defp restore_preserve_ws(state, target_ref, prev_opts) do
    case split_stack_at_ref(state.stack, target_ref, []) do
      nil ->
        state

      {above_rev, target, below} ->
        {updated_above, _opts} = propagate_non_solid_ws(above_rev, prev_opts, [], true)
        %{state | stack: updated_above ++ [%{target | options: prev_opts} | below]}
    end
  end

  defp split_stack_at_ref([], _target_ref, _acc), do: nil

  defp split_stack_at_ref([%NodeContext{ref: target_ref} = target | below], target_ref, acc) do
    {acc, target, below}
  end

  defp split_stack_at_ref([frame | rest], target_ref, acc) do
    split_stack_at_ref(rest, target_ref, [frame | acc])
  end

  defp propagate_non_solid_ws([], opts, acc, _propagate?), do: {acc, opts}

  defp propagate_non_solid_ws([%NodeContext{solid: true} = cx | rest], opts, acc, _propagate?) do
    propagate_non_solid_ws(rest, opts, [cx | acc], false)
  end

  defp propagate_non_solid_ws([cx | rest], opts, acc, false) do
    propagate_non_solid_ws(rest, opts, [cx | acc], false)
  end

  defp propagate_non_solid_ws([cx | rest], opts, acc, true) do
    next_opts = ws_options_for(cx.type, nil, opts)
    propagate_non_solid_ws(rest, next_opts, [%{cx | options: next_opts} | acc], true)
  end

  defp apply_mark_rule_to_state(state, %{mark: mark_name}, matched_attrs)
       when is_binary(mark_name) do
    case Map.get(state.parser.schema.marks, mark_name) do
      nil ->
        state

      mark_type ->
        case safe_create_mark(mark_type, matched_attrs) do
          nil -> state
          mark -> %{state | active_marks: Mark.add_to_set(mark, state.active_marks)}
        end
    end
  end

  defp apply_mark_rule_to_state(state, _rule, _matched_attrs), do: state

  defp apply_remaining_tag_marks(state, el, consumed_rule) do
    Enum.reduce_while(state.parser.tag_rules, state, fn rule, acc ->
      if rule != consumed_rule and rule.mark != nil and
           matches_selector?(rule.compiled_selectors, el, acc.dom_ancestors) and
           matches_rule_context?(rule.context, acc.stack, acc.stack_len) do
        case eval_get_attrs(rule, el, acc.url_opts) do
          false ->
            {:cont, acc}

          attrs ->
            next_acc = apply_mark_rule_to_state(acc, rule, attrs)
            if rule.consuming, do: {:halt, next_acc}, else: {:cont, next_acc}
        end
      else
        {:cont, acc}
      end
    end)
  end

  defp match_tag_rule(state, el) do
    Enum.find_value(state.parser.tag_rules, :none, fn rule ->
      if matches_selector?(rule.compiled_selectors, el, state.dom_ancestors) and
           matches_rule_context?(rule.context, state.stack, state.stack_len) do
        evaluate_matched_rule(rule, el, state.url_opts)
      else
        nil
      end
    end)
  end

  defp evaluate_matched_rule(%{ignore: true} = rule, _el, _url_opts), do: {:ignore, rule}
  defp evaluate_matched_rule(%{skip: true} = rule, _el, _url_opts), do: {:skip, rule}

  defp evaluate_matched_rule(rule, arg, url_opts) do
    case eval_get_attrs(rule, arg, url_opts) do
      false ->
        nil

      attrs ->
        cond do
          rule.node != nil -> {:node, rule, attrs}
          rule.mark != nil -> {:mark, rule, attrs}
          true -> nil
        end
    end
  end

  defp eval_get_attrs(%{get_attrs: fun, attrs: fallback}, arg, url_opts)
       when is_function(fun, 1) do
    result = invoke_get_attrs(fun, arg, url_opts)

    case result do
      false -> false
      nil -> fallback || %{}
      map when is_map(map) -> map
      _ -> fallback || %{}
    end
  end

  defp eval_get_attrs(%{attrs: attrs}, _arg, _url_opts), do: attrs || %{}

  defp invoke_get_attrs(fun, arg, url_opts) do
    cond do
      fun == (&Basic.image_attrs/1) -> basic_image_attrs_with_opts(arg, url_opts)
      fun == (&Basic.link_attrs/1) -> basic_link_attrs_with_opts(arg, url_opts)
      true -> fun.(arg)
    end
  end

  defp basic_image_attrs_with_opts(dom, url_opts) do
    attrs = extract_dom_attrs(dom)

    case Sanitizer.sanitize_url(Map.get(attrs, "src"), url_opts) do
      nil ->
        false

      safe_src ->
        %{
          "src" => safe_src,
          "alt" => Map.get(attrs, "alt"),
          "title" => Map.get(attrs, "title")
        }
    end
  end

  defp basic_link_attrs_with_opts(dom, url_opts) do
    attrs = extract_dom_attrs(dom)

    case Sanitizer.sanitize_url(Map.get(attrs, "href"), url_opts) do
      nil ->
        false

      safe_href ->
        %{
          "href" => safe_href,
          "title" => Map.get(attrs, "title")
        }
    end
  end

  defp extract_dom_attrs(%{attrs: attrs}) when is_map(attrs), do: attrs
  defp extract_dom_attrs(%{"attrs" => attrs}) when is_map(attrs), do: attrs
  defp extract_dom_attrs(attrs) when is_map(attrs), do: attrs
  defp extract_dom_attrs(_), do: %{}

  defp apply_style_rules(state, []), do: state

  defp apply_style_rules(state, styles) do
    Enum.reduce(styles, state, fn {prop, val}, acc ->
      if MapSet.member?(acc.parser.matched_styles, prop) do
        apply_matching_style_rules_for_prop(acc, prop, val)
      else
        acc
      end
    end)
  end

  defp apply_matching_style_rules_for_prop(state, prop, val)
       when prop in ["text-decoration", "text-decoration-line"] do
    val_lower = String.downcase(val)

    {final_state, _consumed} =
      Enum.reduce_while(state.parser.style_rules, {state, MapSet.new()}, fn rule,
                                                                            {acc, consumed} ->
        if rule.style_prop == prop and
             not MapSet.member?(consumed, rule.style_val) and
             style_value_matches?(prop, rule.style_val, val_lower) and
             matches_rule_context?(rule.context, acc.stack, acc.stack_len) do
          apply_compound_style_rule(rule, val, acc, consumed)
        else
          {:cont, {acc, consumed}}
        end
      end)

    final_state
  end

  defp apply_matching_style_rules_for_prop(state, prop, val) do
    val_lower = String.downcase(val)

    Enum.reduce_while(state.parser.style_rules, state, fn rule, acc ->
      if rule.style_prop == prop and
           style_value_matches?(prop, rule.style_val, val_lower) and
           matches_rule_context?(rule.context, acc.stack, acc.stack_len) do
        handle_matched_style_rule(rule, val, acc)
      else
        {:cont, acc}
      end
    end)
  end

  defp apply_compound_style_rule(rule, val, acc, consumed) do
    case handle_matched_style_rule(rule, val, acc) do
      {:halt, next_acc} when rule.style_val == nil ->
        {:halt, {next_acc, consumed}}

      {:halt, next_acc} ->
        {:cont, {next_acc, MapSet.put(consumed, rule.style_val)}}

      {:cont, next_acc} ->
        {:cont, {next_acc, consumed}}
    end
  end

  defp style_value_matches?(_prop, nil, _val_lower), do: true
  defp style_value_matches?(_prop, expected, val_lower) when expected == val_lower, do: true

  defp style_value_matches?(prop, expected, val_lower)
       when prop in ["text-decoration", "text-decoration-line"] do
    expected in split_css_tokens(val_lower)
  end

  defp style_value_matches?("font-weight", expected, val_lower) do
    tokens = split_css_tokens(val_lower)

    expected in tokens or
      (expected == "400" and "normal" in tokens) or
      (expected == "normal" and "400" in tokens) or
      (expected == "700" and "bold" in tokens) or
      (expected == "bold" and "700" in tokens)
  end

  defp style_value_matches?("font-style", expected, val_lower) do
    expected in split_css_tokens(val_lower)
  end

  defp style_value_matches?(_prop, _expected, _val_lower), do: false

  defp split_css_tokens(val_lower), do: String.split(val_lower, ~r/\s+/, trim: true)

  defp handle_matched_style_rule(%{clear_mark: clear_fn} = rule, _val, state)
       when is_function(clear_fn, 1) or clear_fn == true do
    next_marks =
      Enum.reject(state.active_marks, fn mark ->
        if clear_fn == true do
          mark.type.name == rule.mark
        else
          clear_fn.(mark) == true
        end
      end)

    next_state = %{state | active_marks: next_marks}
    if rule.consuming, do: {:halt, next_state}, else: {:cont, next_state}
  end

  defp handle_matched_style_rule(rule, val, state) do
    case eval_get_attrs(rule, val, state.url_opts) do
      false ->
        {:cont, state}

      attrs ->
        next_state = apply_mark_rule_to_state(state, rule, attrs)
        if rule.consuming, do: {:halt, next_state}, else: {:cont, next_state}
    end
  end

  defp parse_inline_styles(nil), do: []
  defp parse_inline_styles(""), do: []

  defp parse_inline_styles(style_str) when is_binary(style_str) do
    style_str
    |> String.split(";")
    |> Enum.flat_map(fn decl ->
      case String.split(decl, ":", parts: 2) do
        [prop, val] ->
          p = prop |> String.trim() |> String.downcase()
          v = val |> String.trim() |> strip_css_important()
          if p != "" and v != "", do: [{p, v}], else: []

        _ ->
          []
      end
    end)
  end

  defp strip_css_important(val) do
    if String.contains?(val, "!") do
      val |> String.replace(~r/\s*!\s*important\s*\z/i, "") |> String.trim()
    else
      val
    end
  end

  defp local_preserve_ws(el, styles) do
    ws_style =
      Enum.find_value(styles, fn
        {"white-space", val} -> String.downcase(val)
        _ -> nil
      end)

    cond do
      ws_style in ["pre", "pre-wrap", "break-spaces"] -> :full
      ws_style in ["normal", "nowrap"] -> false
      el.tag == "pre" -> :full
      true -> nil
    end
  end

  defp ws_options_for(_type, true, _base), do: @opt_preserve_ws
  defp ws_options_for(_type, :full, _base), do: @opt_preserve_ws ||| @opt_preserve_ws_full
  defp ws_options_for(_type, false, _base), do: 0

  defp ws_options_for(%NodeType{} = type, nil, base) do
    if NodeType.whitespace(type) == "pre" do
      @opt_preserve_ws ||| @opt_preserve_ws_full
    else
      base
    end
  end

  # ── Context Path Matching ────────────────────────────────────────────

  defp matches_rule_context?(nil, _stack, _stack_len), do: true

  defp matches_rule_context?(context_str, stack, stack_len) when is_binary(context_str) do
    context_str
    |> String.split("|")
    |> Enum.any?(fn branch ->
      parts =
        branch
        |> String.trim()
        |> String.split("/")
        |> Enum.reverse()
        |> strip_trailing_empty_context_part()

      match_context_parts?(parts, stack, stack_len, 0)
    end)
  end

  defp strip_trailing_empty_context_part(["" | rest]) when rest != [], do: rest
  defp strip_trailing_empty_context_part(parts), do: parts

  defp match_context_parts?([], _stack, _stack_len, _idx), do: true
  defp match_context_parts?([""], _stack, _stack_len, _idx), do: true

  defp match_context_parts?(["" | rest], stack, stack_len, idx) do
    # Wildcard "//" in context path
    idx..max(idx, stack_len - 1)
    |> Enum.any?(fn next_idx -> match_context_parts?(rest, stack, stack_len, next_idx) end)
  end

  defp match_context_parts?([part | rest], stack, stack_len, idx) do
    case Enum.at(stack, idx) do
      nil ->
        false

      %NodeContext{type: type} ->
        if type.name == part or NodeType.is_in_group(type, part) do
          match_context_parts?(rest, stack, stack_len, idx + 1)
        else
          false
        end
    end
  end

  # ── Text Insertion & Whitespace Collapsing ───────────────────────────

  defp add_text(state, ""), do: state

  defp add_text(state, raw_text) do
    top = hd(state.stack)
    full? = (top.options &&& @opt_preserve_ws_full) != 0
    preserve? = (top.options &&& @opt_preserve_ws) != 0

    cond do
      full? ->
        normalized = String.replace(raw_text, ~r/\r\n?/, "\n")
        if normalized == "", do: state, else: insert_text_string(state, normalized)

      preserve? ->
        add_preserved_text(state, raw_text)

      true ->
        add_collapsed_text(state, raw_text)
    end
  end

  defp add_preserved_text(state, raw_text) do
    lbr = state.parser.schema.linebreak_replacement

    if lbr != nil and Regex.match?(~r/[\r\n]/, raw_text) do
      lbr_type = Map.get(state.parser.hydrated_types, lbr.name)

      if lbr_type != nil and find_place(state.stack, lbr_type) != nil do
        parts = String.split(raw_text, ~r/\r\n|\r|\n/)
        insert_text_with_linebreaks(state, parts, lbr_type)
      else
        insert_text_string(state, String.replace(raw_text, ~r/\r\n|\r|\n/, " "))
      end
    else
      insert_text_string(state, raw_text)
    end
  end

  defp insert_text_with_linebreaks(state, [], _lbr_type), do: state

  defp insert_text_with_linebreaks(state, [last], _lbr_type) do
    if last == "", do: state, else: insert_text_string(state, last)
  end

  defp insert_text_with_linebreaks(state, [head | tail], lbr_type) do
    state = if head == "", do: state, else: insert_text_string(state, head)
    canonical_lbr = Map.fetch!(state.parser.schema.nodes, lbr_type.name)
    state = insert_node(state, NodeType.create(canonical_lbr, nil, nil, []))
    insert_text_with_linebreaks(state, tail, lbr_type)
  end

  defp add_collapsed_text(state, raw_text) do
    collapsed = String.replace(raw_text, ~r/[ \t\r\n\f]+/, " ")
    top = hd(state.stack)

    if String.trim(collapsed) == "" and not top.type.inline_content do
      state
    else
      trimmed =
        case collapsed do
          <<" ", rest::binary>> -> if strip_leading_space?(top), do: rest, else: collapsed
          _ -> collapsed
        end

      if trimmed == "", do: state, else: insert_text_string(state, trimmed)
    end
  end

  defp strip_leading_space?(%NodeContext{content_rev: []}), do: true
  defp strip_leading_space?(%NodeContext{type: %{inline_content: false}}), do: true

  defp strip_leading_space?(%NodeContext{
         content_rev: [{:text_buf, _marks, [last_chunk | _]} | _]
       }) do
    ends_with_ascii_ws?(last_chunk)
  end

  defp strip_leading_space?(%NodeContext{content_rev: [prev | _]}) do
    if Node.is_text(prev) do
      ends_with_ascii_ws?(prev.text || "")
    else
      linebreak_leaf?(prev)
    end
  end

  defp ends_with_ascii_ws?(""), do: false

  defp ends_with_ascii_ws?(bin) do
    :binary.at(bin, byte_size(bin) - 1) in [?\s, ?\t, ?\n, ?\r, ?\f]
  end

  defp linebreak_leaf?(%Node{type: type}) do
    if type.is_leaf == true do
      spec = type.spec || %{}
      lbr = type.schema && type.schema.linebreak_replacement

      (lbr != nil and type.name == lbr.name) or
        Map.get(spec, "linebreakReplacement") == true or
        Map.get(spec, :linebreakReplacement) == true or
        type.name in ["hard_break", "hardBreak"]
    else
      false
    end
  end

  defp insert_text_string(state, ""), do: state

  defp insert_text_string(state, text) do
    text_type = Map.fetch!(state.parser.hydrated_types, "text")

    case find_place(state.stack, text_type) do
      nil ->
        state

      {depth, wrapping} ->
        state = close_to_depth(state, depth)
        parent_opts = hd(state.stack).options
        state = enter_wrapping(state, wrapping, parent_opts)

        top = hd(state.stack)
        filtered_marks = allowed_mark_set(top.type, state.active_marks)
        next_match = ContentMatch.match_type(top.match, text_type) || top.match
        next_rev = prepend_or_merge_text(top.content_rev, text, filtered_marks)
        next_top = %{top | match: next_match, content_rev: next_rev}
        %{state | stack: [next_top | tl(state.stack)]}
    end
  end

  defp prepend_or_merge_text([{:text_buf, prev_marks, chunks} | rest], text, marks) do
    if Mark.same_set(prev_marks, marks) do
      [{:text_buf, prev_marks, [text | chunks]} | rest]
    else
      [{:text_buf, marks, [text]}, {:text_buf, prev_marks, chunks} | rest]
    end
  end

  defp prepend_or_merge_text(content_rev, text, marks) do
    [{:text_buf, marks, [text]} | content_rev]
  end

  # ── Node Insertion, Wrapping & Stack Management ──────────────────────

  defp insert_node(state, %Node{} = node) do
    case find_place(state.stack, node.type) do
      nil ->
        state

      {depth, wrapping} ->
        state = close_to_depth(state, depth)
        parent_opts = hd(state.stack).options
        state = enter_wrapping(state, wrapping, parent_opts)

        top = hd(state.stack)
        filtered_marks = allowed_mark_set(top.type, state.active_marks)
        marked_node = if filtered_marks == [], do: node, else: Node.mark(node, filtered_marks)
        next_match = ContentMatch.match_type(top.match, node.type) || top.match
        next_top = %{top | match: next_match, content_rev: [marked_node | top.content_rev]}
        %{state | stack: [next_top | tl(state.stack)]}
    end
  end

  defp find_place(stack, target_type) do
    find_place_loop(stack, target_type, 0, 0, nil)
  end

  defp find_place_loop([], _target_type, _idx, _penalty, best), do: unwrap_best(best)

  defp find_place_loop([cx | rest], target_type, idx, penalty, best) do
    wrapping =
      if cx.match != nil do
        ContentMatch.find_wrapping(cx.match, target_type)
      else
        nil
      end

    best =
      if wrapping != nil do
        cost = length(wrapping) + penalty

        case best do
          nil -> {idx, wrapping, cost}
          {_, _, best_cost} when cost < best_cost -> {idx, wrapping, cost}
          _ -> best
        end
      else
        best
      end

    if best != nil and elem(best, 2) == 0 do
      {elem(best, 0), elem(best, 1)}
    else
      next_penalty = if cx.solid, do: penalty + 2, else: penalty
      find_place_loop(rest, target_type, idx + 1, next_penalty, best)
    end
  end

  defp unwrap_best(nil), do: nil
  defp unwrap_best({depth, wrapping, _cost}), do: {depth, wrapping}

  defp close_to_depth(state, 0), do: state

  defp close_to_depth(state, depth) when depth > 0 do
    state
    |> leave_top_context()
    |> close_to_depth(depth - 1)
  end

  defp close_to_stack_len(%{stack_len: len} = state, target_len) when len > target_len do
    state |> leave_top_context() |> close_to_stack_len(target_len)
  end

  defp close_to_stack_len(state, _target_len), do: state

  defp enter_wrapping(state, [], _base_opts), do: state

  defp enter_wrapping(state, [wrapper | rest], base_opts) do
    hydrated = Map.fetch!(state.parser.hydrated_types, wrapper.name)
    attrs = NodeType.compute_attrs(hydrated, nil)
    opts = ws_options_for(hydrated, nil, base_opts)

    [parent | rest_stack] = state.stack

    next_parent = %{
      parent
      | match: ContentMatch.match_type(parent.match, hydrated) || parent.match
    }

    new_cx = %NodeContext{
      ref: make_ref(),
      type: hydrated,
      attrs: attrs,
      marks: [],
      solid: false,
      match: hydrated.content_match,
      content_rev: [],
      options: opts
    }

    next_state = %{
      state
      | stack: [new_cx, next_parent | rest_stack],
        stack_len: state.stack_len + 1
    }

    enter_wrapping(next_state, rest, opts)
  end

  defp leave_top_context(%{stack: [top, parent | rest]} = state) do
    node = finish_node_context(top, state.parser)
    next_parent = %{parent | content_rev: [node | parent.content_rev]}
    %{state | stack: [next_parent | rest], stack_len: state.stack_len - 1}
  end

  defp finish_node_context(%NodeContext{} = cx, parser) do
    content_rev =
      if (cx.options &&& @opt_preserve_ws) == 0 do
        strip_trailing_space_rev(cx.content_rev)
      else
        cx.content_rev
      end

    children = finalize_content_rev(content_rev, parser.schema, [])
    frag = Fragment.from_array(children)
    frag = ensure_valid_fragment(cx.type, frag, parser)
    canonical_type = Map.fetch!(parser.schema.nodes, cx.type.name)
    NodeType.create(canonical_type, cx.attrs, frag, cx.marks)
  end

  defp strip_trailing_space_rev([{:text_buf, marks, [last_chunk | rest_chunks]} | rest]) do
    if String.ends_with?(last_chunk, " ") do
      trimmed = binary_part(last_chunk, 0, byte_size(last_chunk) - 1)

      cond do
        trimmed != "" -> [{:text_buf, marks, [trimmed | rest_chunks]} | rest]
        rest_chunks != [] -> [{:text_buf, marks, rest_chunks} | rest]
        true -> rest
      end
    else
      [{:text_buf, marks, [last_chunk | rest_chunks]} | rest]
    end
  end

  defp strip_trailing_space_rev(content_rev), do: content_rev

  defp finalize_content_rev([], _schema, acc), do: acc

  defp finalize_content_rev([{:text_buf, marks, [single]} | rest], schema, acc) do
    finalize_content_rev(rest, schema, [Schema.text(schema, single, marks) | acc])
  end

  defp finalize_content_rev([{:text_buf, marks, chunks} | rest], schema, acc) do
    text = chunks |> Enum.reverse() |> IO.iodata_to_binary()
    finalize_content_rev(rest, schema, [Schema.text(schema, text, marks) | acc])
  end

  defp finalize_content_rev([node | rest], schema, acc) do
    finalize_content_rev(rest, schema, [node | acc])
  end

  defp ensure_valid_fragment(type, frag, parser) do
    if type.content_match == nil do
      frag
    else
      canonical_nodes = parser.schema.nodes

      case ContentMatch.match_fragment(type.content_match, frag) do
        %ContentMatch{valid_end: true} ->
          frag

        %ContentMatch{} = matched ->
          case ContentMatch.fill_before(matched, Fragment.empty(), true) do
            nil -> frag
            filled -> Fragment.append(frag, canonicalize_fragment_types(filled, canonical_nodes))
          end

        nil ->
          case ContentMatch.fill_before(type.content_match, frag, true) do
            nil ->
              case ContentMatch.fill_before(type.content_match, Fragment.empty(), true) do
                nil -> frag
                filled -> canonicalize_fragment_types(filled, canonical_nodes)
              end

            filled ->
              Fragment.append(canonicalize_fragment_types(filled, canonical_nodes), frag)
          end
      end
    end
  end

  defp canonicalize_fragment_types(nil, _canonical_nodes), do: nil
  defp canonicalize_fragment_types(%Fragment{content: []}, _canonical_nodes), do: Fragment.empty()

  defp canonicalize_fragment_types(%Fragment{content: children}, canonical_nodes) do
    children
    |> Enum.map(&canonicalize_node_types(&1, canonical_nodes))
    |> Fragment.from_array()
  end

  defp canonicalize_node_types(%Node{text: text} = node, canonical_nodes) when is_binary(text) do
    canonical = Map.fetch!(canonical_nodes, node.type.name)
    if node.type == canonical, do: node, else: %{node | type: canonical}
  end

  defp canonicalize_node_types(%Node{type: type, content: content} = node, canonical_nodes) do
    canonical = Map.fetch!(canonical_nodes, type.name)
    %{node | type: canonical, content: canonicalize_fragment_types(content, canonical_nodes)}
  end

  defp allowed_mark_set(_node_type, []), do: []

  defp allowed_mark_set(node_type, marks) do
    Enum.reduce(marks, [], fn mark, acc ->
      if NodeType.allows_mark_type(node_type, mark.type) do
        Mark.add_to_set(mark, acc)
      else
        acc
      end
    end)
  end

  defp safe_compute_attrs(node_type, raw_attrs) do
    attrs = NodeType.compute_attrs(node_type, raw_attrs)
    NodeType.check_attrs(node_type, attrs)
    {:ok, attrs}
  rescue
    _ -> fallback_default_attrs(node_type)
  end

  defp fallback_default_attrs(node_type) do
    default_attrs = NodeType.compute_attrs(node_type, nil)
    NodeType.check_attrs(node_type, default_attrs)
    {:ok, default_attrs}
  rescue
    _ -> :error
  end

  defp safe_create_mark(mark_type, raw_attrs) do
    mark = MarkType.create(mark_type, raw_attrs)
    MarkType.check_attrs(mark_type, mark.attrs)
    mark
  rescue
    _ -> nil
  end
end
