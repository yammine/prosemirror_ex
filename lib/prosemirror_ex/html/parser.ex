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

    normalize_lists? = compute_normalize_lists(tag_rules, hydrated_types)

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
    tree = parse_html_tree(html, parser.normalize_lists?)
    doc = build_document(parser, tree, opts)

    case Node.validate(doc) do
      {:ok, valid_doc} -> {:ok, valid_doc}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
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
      content_element:
        fetch_rule_key(rule, [
          "contentElement",
          "content_element",
          :contentElement,
          :content_element
        ]),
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

  defp compile_selector(selector_str) do
    selector_str
    |> split_selector_branches()
    |> Enum.map(&parse_compound_selector/1)
  end

  defp split_selector_branches(str) do
    str
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_compound_selector(branch) do
    tokens =
      ~r/(?:\[[^\]]+\]|#[a-zA-Z0-9_-]+|\.[a-zA-Z0-9_-]+|[a-zA-Z*][a-zA-Z0-9:_-]*)/
      |> Regex.scan(branch)
      |> Elixir.List.flatten()

    Enum.reduce(tokens, %{tag: nil, id: nil, classes: [], attrs: []}, fn tok, acc ->
      cond do
        String.starts_with?(tok, "[") ->
          %{acc | attrs: [parse_attr_selector(tok) | acc.attrs]}

        String.starts_with?(tok, "#") ->
          %{acc | id: String.slice(tok, 1..-1//1)}

        String.starts_with?(tok, ".") ->
          %{acc | classes: [String.slice(tok, 1..-1//1) | acc.classes]}

        true ->
          %{acc | tag: String.downcase(tok)}
      end
    end)
  end

  defp parse_attr_selector(bracket) do
    inner = bracket |> String.slice(1..-2//1) |> String.trim()

    case String.split(inner, "=", parts: 2) do
      [name, raw_val] ->
        val =
          raw_val
          |> String.trim()
          |> trim_matching_quotes()

        {String.downcase(String.trim(name)), val}

      [name] ->
        {String.downcase(String.trim(name)), :present}
    end
  end

  defp trim_matching_quotes(<<"\"", rest::binary>>) do
    if String.ends_with?(rest, "\""), do: String.slice(rest, 0..-2//1), else: rest
  end

  defp trim_matching_quotes(<<"'", rest::binary>>) do
    if String.ends_with?(rest, "'"), do: String.slice(rest, 0..-2//1), else: rest
  end

  defp trim_matching_quotes(val), do: val

  defp matches_selector?(nil, _el), do: false

  defp matches_selector?(branches, el) do
    Enum.any?(branches, fn sel ->
      tag_ok?(sel.tag, el.tag) and
        id_ok?(sel.id, el.attrs) and
        classes_ok?(sel.classes, el.attrs) and
        attrs_ok?(sel.attrs, el.attrs)
    end)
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
    Enum.all?(required, fn
      {name, :present} -> Map.has_key?(attrs, name)
      {name, expected} -> Map.get(attrs, name) == expected
    end)
  end

  # ── Zero-Dep HTML5-Tolerant Tokenizer & Tree Builder ─────────────────

  defp parse_html_tree(html, normalize_lists?) do
    root = %{tag: :root, attrs: %{}, children_rev: [], dangerous: false, dangerous_root: false}
    stack = tokenize_loop(html, 0, byte_size(html), [root])
    [final_root] = close_remaining_stack(stack)
    children = Enum.reverse(final_root.children_rev)
    if normalize_lists?, do: normalize_lists_in_nodes(children), else: children
  end

  defp tokenize_loop(_html, pos, size, stack) when pos >= size, do: stack

  defp tokenize_loop(html, pos, size, stack) do
    case :binary.match(html, "<", scope: {pos, size - pos}) do
      :nomatch ->
        text = binary_slice(html, pos, size - pos)
        push_text_token(stack, text)

      {lt_pos, 1} ->
        stack =
          if lt_pos > pos do
            push_text_token(stack, binary_slice(html, pos, lt_pos - pos))
          else
            stack
          end

        handle_tag_start(html, lt_pos, size, stack)
    end
  end

  defp handle_tag_start(_html, lt_pos, size, stack) when lt_pos + 1 >= size do
    push_text_token(stack, "<")
  end

  defp handle_tag_start(html, lt_pos, size, stack) do
    next_byte = :binary.at(html, lt_pos + 1)

    cond do
      next_byte == ?! ->
        handle_bang_tag(html, lt_pos, size, stack)

      next_byte == ?? ->
        next_pos = skip_until_gt(html, lt_pos + 2, size)
        tokenize_loop(html, next_pos, size, stack)

      next_byte == ?/ ->
        handle_close_tag(html, lt_pos, size, stack)

      ascii_alpha?(next_byte) ->
        handle_open_tag(html, lt_pos, size, stack)

      true ->
        stack = push_text_token(stack, "<")
        tokenize_loop(html, lt_pos + 1, size, stack)
    end
  end

  defp handle_bang_tag(html, lt_pos, size, stack) do
    if lt_pos + 3 < size and binary_slice(html, lt_pos + 2, 2) == "--" do
      next_pos =
        case :binary.match(html, "-->", scope: {lt_pos + 4, size - (lt_pos + 4)}) do
          :nomatch -> size
          {end_pos, 3} -> end_pos + 3
        end

      tokenize_loop(html, next_pos, size, stack)
    else
      next_pos = skip_until_gt(html, lt_pos + 2, size)
      tokenize_loop(html, next_pos, size, stack)
    end
  end

  defp skip_until_gt(html, pos, size) when pos < size do
    case :binary.match(html, ">", scope: {pos, size - pos}) do
      :nomatch -> size
      {gt_pos, 1} -> gt_pos + 1
    end
  end

  defp skip_until_gt(_html, size, size), do: size

  defp handle_close_tag(html, lt_pos, size, stack) do
    {raw_name, name_end} = read_tag_name(html, lt_pos + 2, size)

    if raw_name == "" do
      stack = push_text_token(stack, "<")
      tokenize_loop(html, lt_pos + 1, size, stack)
    else
      next_pos = skip_until_gt(html, name_end, size)
      tag = String.downcase(raw_name)
      stack = close_element_in_stack(stack, tag)
      tokenize_loop(html, next_pos, size, stack)
    end
  end

  defp handle_open_tag(html, lt_pos, size, stack) do
    {raw_name, name_end} = read_tag_name(html, lt_pos + 1, size)
    tag = raw_name |> String.downcase() |> copy_if_pinned()
    {attrs, self_closing?, tag_end} = parse_tag_attributes(html, name_end, size)
    stack = if tag == "body", do: close_element_in_stack(stack, "head"), else: stack
    in_dangerous? = hd(stack).dangerous

    cond do
      Sanitizer.raw_text_tag?(tag) ->
        body_end = skip_raw_text_body(html, tag_end, size, tag)
        tokenize_loop(html, body_end, size, stack)

      in_dangerous? ->
        if self_closing? or Sanitizer.void_tag?(tag) do
          tokenize_loop(html, tag_end, size, stack)
        else
          frame = %{
            tag: tag,
            attrs: attrs,
            children_rev: [],
            dangerous: true,
            dangerous_root: false
          }

          tokenize_loop(html, tag_end, size, [frame | stack])
        end

      Sanitizer.dangerous_tag?(tag) ->
        if self_closing? or Sanitizer.void_tag?(tag) do
          tokenize_loop(html, tag_end, size, stack)
        else
          frame = %{
            tag: tag,
            attrs: attrs,
            children_rev: [],
            dangerous: true,
            dangerous_root: true
          }

          tokenize_loop(html, tag_end, size, [frame | stack])
        end

      true ->
        stack = apply_implicit_tag_closures(stack, tag)

        if self_closing? or Sanitizer.void_tag?(tag) do
          el = %{kind: :element, tag: tag, attrs: attrs, children: []}
          tokenize_loop(html, tag_end, size, append_child_to_top(stack, el))
        else
          frame = %{
            tag: tag,
            attrs: attrs,
            children_rev: [],
            dangerous: false,
            dangerous_root: false
          }

          tokenize_loop(html, tag_end, size, [frame | stack])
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

  defp parse_tag_attributes(html, pos, size) do
    do_parse_attrs(html, pos, size, %{})
  end

  defp do_parse_attrs(_html, pos, size, attrs) when pos >= size do
    {attrs, false, size}
  end

  defp do_parse_attrs(html, pos, size, attrs) do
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
            do_parse_attrs(html, pos + 1, size, attrs)
          end

        _ ->
          read_single_attr(html, pos, size, attrs)
      end
    end
  end

  defp read_single_attr(html, pos, size, attrs) do
    name_end = scan_attr_name(html, pos, size)

    if name_end == pos do
      do_parse_attrs(html, pos + 1, size, attrs)
    else
      attr_name = binary_slice(html, pos, name_end - pos) |> String.downcase() |> copy_if_pinned()
      after_name = skip_ws(html, name_end, size)

      {raw_val, next_pos} =
        if after_name < size and :binary.at(html, after_name) == ?= do
          val_start = skip_ws(html, after_name + 1, size)
          read_attr_value(html, val_start, size)
        else
          {"", after_name}
        end

      next_attrs =
        if Map.has_key?(attrs, attr_name) or Sanitizer.dangerous_attr?(attr_name) do
          attrs
        else
          Map.put(attrs, attr_name, raw_val |> Sanitizer.decode_entities() |> copy_if_pinned())
        end

      do_parse_attrs(html, next_pos, size, next_attrs)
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
    if :binary.at(html, pos) == quote_char do
      pos
    else
      find_quote_end(html, pos + 1, size, quote_char)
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

  defp push_text_token(stack, ""), do: stack
  defp push_text_token([%{dangerous: true} | _] = stack, _raw_text), do: stack

  defp push_text_token(stack, raw_text) do
    decoded = raw_text |> Sanitizer.decode_entities() |> copy_if_pinned()

    if decoded == "" do
      stack
    else
      append_child_to_top(stack, {:text, decoded})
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

  defp append_child_to_top([%{dangerous: true} | _] = stack, _child), do: stack

  defp append_child_to_top([%{children_rev: [{:text, prev} | rest]} = top | tail], {:text, cur}) do
    [%{top | children_rev: [{:text, prev <> cur} | rest]} | tail]
  end

  defp append_child_to_top([top | tail], child) do
    [%{top | children_rev: [child | top.children_rev]} | tail]
  end

  defp close_element_in_stack(stack, tag) do
    if Sanitizer.void_tag?(tag) do
      stack
    else
      case find_tag_depth(stack, tag, 0) do
        nil -> stack
        depth -> pop_frames_to_depth(stack, depth)
      end
    end
  end

  defp find_tag_depth([%{tag: :root}], _tag, _idx), do: nil
  defp find_tag_depth([%{tag: tag} | _], tag, idx), do: idx
  defp find_tag_depth([%{dangerous_root: true} | _], _tag, _idx), do: nil
  defp find_tag_depth([_ | rest], tag, idx), do: find_tag_depth(rest, tag, idx + 1)

  defp pop_frames_to_depth(stack, depth) when depth < 0, do: stack

  defp pop_frames_to_depth([top | rest], depth) do
    stack_after = finalize_frame_into_parent(top, rest)
    pop_frames_to_depth(stack_after, depth - 1)
  end

  defp close_remaining_stack([%{tag: :root}] = stack), do: stack

  defp close_remaining_stack([top | rest]) do
    close_remaining_stack(finalize_frame_into_parent(top, rest))
  end

  defp finalize_frame_into_parent(%{dangerous: true}, parent_stack), do: parent_stack

  defp finalize_frame_into_parent(frame, parent_stack) do
    el = %{
      kind: :element,
      tag: frame.tag,
      attrs: frame.attrs,
      children: Enum.reverse(frame.children_rev)
    }

    append_child_to_top(parent_stack, el)
  end

  defp apply_implicit_tag_closures(stack, tag) do
    stack =
      if MapSet.member?(@implicit_p_closers, tag) do
        close_in_scope(stack, "p", @p_scope_barriers)
      else
        stack
      end

    cond do
      tag == "li" ->
        close_in_scope(stack, "li", ["ul", "ol"])

      tag in ["dt", "dd"] ->
        close_any_in_scope(stack, ["dt", "dd"], ["dl"])

      tag == "tr" ->
        close_any_in_scope(stack, ["tr", "td", "th"], ["table", "tbody", "thead", "tfoot"])

      tag in ["td", "th"] ->
        close_any_in_scope(stack, ["td", "th"], ["tr", "table"])

      true ->
        stack
    end
  end

  defp close_in_scope(stack, target, barriers) do
    close_any_in_scope(stack, [target], barriers)
  end

  defp close_any_in_scope(stack, targets, barriers) do
    case find_scoped_depth(stack, targets, barriers, 0) do
      nil -> stack
      depth -> pop_frames_to_depth(stack, depth)
    end
  end

  defp find_scoped_depth([%{tag: :root}], _targets, _barriers, _idx), do: nil
  defp find_scoped_depth([%{dangerous: true} | _], _targets, _barriers, _idx), do: nil

  defp find_scoped_depth([%{tag: tag} | rest], targets, barriers, idx) do
    cond do
      tag in targets -> idx
      tag in barriers -> nil
      true -> find_scoped_depth(rest, targets, barriers, idx + 1)
    end
  end

  defp normalize_lists_in_nodes(nodes) do
    Enum.map(nodes, fn
      %{kind: :element, tag: tag, children: children} = el when tag in ["ul", "ol"] ->
        normalized_children =
          children
          |> normalize_lists_in_nodes()
          |> fold_nested_lists_into_li([])

        %{el | children: normalized_children}

      %{kind: :element, children: children} = el ->
        %{el | children: normalize_lists_in_nodes(children)}

      other ->
        other
    end)
  end

  defp fold_nested_lists_into_li([], acc), do: Enum.reverse(acc)

  defp fold_nested_lists_into_li(
         [%{kind: :element, tag: list_tag} = nested | rest],
         [%{kind: :element, tag: "li"} = prev_li | acc_rest]
       )
       when list_tag in ["ul", "ol"] do
    updated_li = %{prev_li | children: prev_li.children ++ [nested]}
    fold_nested_lists_into_li(rest, [updated_li | acc_rest])
  end

  defp fold_nested_lists_into_li([node | rest], acc) do
    fold_nested_lists_into_li(rest, [node | acc])
  end

  # ── ContentMatch-Guided Document Builder ──────────────────────────────

  defp build_document(parser, tree, opts) do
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
      active_marks: [],
      base_ws: base_ws
    }

    state = add_all(state, tree)
    finish_document(state)
  end

  defp finish_document(state) do
    case state.stack do
      [root] ->
        node = finish_node_context(root, state.parser)
        node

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

  defp add_element(state, el) do
    styles = parse_inline_styles(Map.get(el.attrs, "style"))
    local_preserve = local_preserve_ws(el, styles)

    case match_tag_rule(state, el) do
      {:ignore, _rule} ->
        state

      {:skip, _rule} ->
        add_all(state, el.children)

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
    attrs = safe_compute_attrs(node_type, matched_attrs)

    preserve_ws =
      if rule.preserve_whitespace == nil, do: local_preserve, else: rule.preserve_whitespace

    if node_type.is_leaf do
      canonical_type = Map.fetch!(state.parser.schema.nodes, node_type.name)
      node = NodeType.create(canonical_type, attrs, nil, [])
      insert_node(state, node)
    else
      case find_place(state.stack, node_type) do
        nil ->
          add_all(state, el.children)

        {depth, wrapping} ->
          state = close_to_depth(state, depth)
          parent_opts = hd(state.stack).options
          state = enter_wrapping(state, wrapping, parent_opts)
          opts = ws_options_for(node_type, preserve_ws, hd(state.stack).options)

          [parent | rest_stack] = state.stack

          next_parent = %{
            parent
            | match: ContentMatch.match_type(parent.match, node_type) || parent.match
          }

          new_cx = %NodeContext{
            ref: make_ref(),
            type: node_type,
            attrs: attrs,
            marks: [],
            solid: true,
            match: node_type.content_match,
            content_rev: [],
            options: opts
          }

          prev_marks = state.active_marks
          parent_len = length(state.stack)
          state = %{state | stack: [new_cx, next_parent | rest_stack]}
          state = add_all(state, el.children)
          state = close_to_stack_len(state, parent_len)
          %{state | active_marks: prev_marks}
      end
    end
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

    state = with_temp_preserve_ws(state, preserve_ws, &add_all(&1, el.children))
    %{state | active_marks: prev_marks}
  end

  defp add_element_unmatched(state, el, styles, local_preserve) do
    prev_marks = state.active_marks
    state = apply_style_rules(state, styles)

    state =
      with_temp_preserve_ws(state, local_preserve, fn s ->
        s = add_all(s, el.children)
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
           matches_selector?(rule.compiled_selectors, el) and
           matches_rule_context?(rule.context, acc.stack) do
        case eval_get_attrs(rule, el) do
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
      if matches_selector?(rule.compiled_selectors, el) and
           matches_rule_context?(rule.context, state.stack) do
        evaluate_matched_rule(rule, el)
      else
        nil
      end
    end)
  end

  defp evaluate_matched_rule(%{ignore: true} = rule, _el), do: {:ignore, rule}
  defp evaluate_matched_rule(%{skip: true} = rule, _el), do: {:skip, rule}

  defp evaluate_matched_rule(rule, arg) do
    case eval_get_attrs(rule, arg) do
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

  defp eval_get_attrs(%{get_attrs: fun, attrs: fallback}, arg) when is_function(fun, 1) do
    case fun.(arg) do
      false -> false
      nil -> fallback || %{}
      map when is_map(map) -> map
      _ -> fallback || %{}
    end
  end

  defp eval_get_attrs(%{attrs: attrs}, _arg), do: attrs || %{}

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

  defp apply_matching_style_rules_for_prop(state, prop, val) do
    val_lower = String.downcase(val)

    Enum.reduce_while(state.parser.style_rules, state, fn rule, acc ->
      if rule.style_prop == prop and
           (rule.style_val == nil or rule.style_val == val_lower) and
           matches_rule_context?(rule.context, acc.stack) do
        handle_matched_style_rule(rule, val, acc)
      else
        {:cont, acc}
      end
    end)
  end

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
    case eval_get_attrs(rule, val) do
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
          v = String.trim(val)
          if p != "" and v != "", do: [{p, v}], else: []

        _ ->
          []
      end
    end)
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

  defp matches_rule_context?(nil, _stack), do: true

  defp matches_rule_context?(context_str, stack) when is_binary(context_str) do
    context_str
    |> String.split("|")
    |> Enum.any?(fn branch ->
      parts =
        branch
        |> String.trim()
        |> String.split("/")
        |> Enum.reverse()
        |> strip_trailing_empty_context_part()

      match_context_parts?(parts, stack, 0)
    end)
  end

  defp strip_trailing_empty_context_part(["" | rest]) when rest != [], do: rest
  defp strip_trailing_empty_context_part(parts), do: parts

  defp match_context_parts?([], _stack, _idx), do: true
  defp match_context_parts?([""], _stack, _idx), do: true

  defp match_context_parts?(["" | rest], stack, idx) do
    # Wildcard "//" in context path
    idx..max(idx, length(stack) - 1)
    |> Enum.any?(fn next_idx -> match_context_parts?(rest, stack, next_idx) end)
  end

  defp match_context_parts?([part | rest], stack, idx) do
    case Enum.at(stack, idx) do
      nil ->
        false

      %NodeContext{type: type} ->
        if type.name == part or NodeType.is_in_group(type, part) do
          match_context_parts?(rest, stack, idx + 1)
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
        if String.starts_with?(collapsed, " ") and strip_leading_space?(top) do
          String.slice(collapsed, 1..-1//1)
        else
          collapsed
        end

      if trimmed == "", do: state, else: insert_text_string(state, trimmed)
    end
  end

  defp strip_leading_space?(%NodeContext{content_rev: []}), do: true
  defp strip_leading_space?(%NodeContext{type: %{inline_content: false}}), do: true

  defp strip_leading_space?(%NodeContext{content_rev: [prev | _]}) do
    if Node.is_text(prev) do
      Regex.match?(~r/\s\z/, prev.text || "")
    else
      linebreak_leaf?(prev)
    end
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
        text_node = Schema.text(state.parser.schema, text, filtered_marks)
        next_match = ContentMatch.match_type(top.match, text_type) || top.match
        next_rev = prepend_or_merge_text(top.content_rev, text_node, state.parser.schema)
        next_top = %{top | match: next_match, content_rev: next_rev}
        %{state | stack: [next_top | tl(state.stack)]}
    end
  end

  defp prepend_or_merge_text([prev | rest], cur, schema) do
    if Node.is_text(prev) and Node.same_markup(prev, cur) do
      merged = Schema.text(schema, prev.text <> cur.text, prev.marks)
      [merged | rest]
    else
      [cur, prev | rest]
    end
  end

  defp prepend_or_merge_text([], cur, _schema), do: [cur]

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

  defp close_to_stack_len(state, target_len) do
    if length(state.stack) > target_len do
      state |> leave_top_context() |> close_to_stack_len(target_len)
    else
      state
    end
  end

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

    enter_wrapping(%{state | stack: [new_cx, next_parent | rest_stack]}, rest, opts)
  end

  defp leave_top_context(%{stack: [top, parent | rest]} = state) do
    node = finish_node_context(top, state.parser)
    next_parent = %{parent | content_rev: [node | parent.content_rev]}
    %{state | stack: [next_parent | rest]}
  end

  defp finish_node_context(%NodeContext{} = cx, parser) do
    content_rev =
      if (cx.options &&& @opt_preserve_ws) == 0 do
        strip_trailing_space_rev(cx.content_rev, parser.schema)
      else
        cx.content_rev
      end

    frag = Fragment.from_array(Enum.reverse(content_rev))
    frag = ensure_valid_fragment(cx.type, frag, parser)
    canonical_type = Map.fetch!(parser.schema.nodes, cx.type.name)
    NodeType.create(canonical_type, cx.attrs, frag, cx.marks)
  end

  defp strip_trailing_space_rev([last | rest], schema) do
    if Node.is_text(last) do
      text = last.text || ""

      if String.ends_with?(text, " ") do
        trimmed = String.slice(text, 0..-2//1)

        if trimmed == "" do
          rest
        else
          [Schema.text(schema, trimmed, last.marks) | rest]
        end
      else
        [last | rest]
      end
    else
      [last | rest]
    end
  end

  defp strip_trailing_space_rev([], _schema), do: []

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
    attrs
  rescue
    _ -> NodeType.compute_attrs(node_type, nil)
  end

  defp safe_create_mark(mark_type, raw_attrs) do
    mark = MarkType.create(mark_type, raw_attrs)
    MarkType.check_attrs(mark_type, mark.attrs)
    mark
  rescue
    _ -> nil
  end
end
