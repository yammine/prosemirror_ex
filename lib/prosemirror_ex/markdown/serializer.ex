defmodule ProsemirrorEx.Markdown.Serializer do
  @moduledoc """
  Zero-dependency, CommonMark-aligned Markdown serializer for
  `%ProsemirrorEx.Model.Node{}` and `%ProsemirrorEx.Model.Fragment{}` values.

  Handles contextual escaping, mark coalescing with emphasis whitespace
  hoisting, dynamic backtick/tilde fencing, tight vs loose lists, URL
  sanitization on `link` and `image`, and `leafText` fallback for custom leaf
  nodes.
  """

  alias ProsemirrorEx.HTML.Sanitizer
  alias ProsemirrorEx.Markdown.SchemaMap
  alias ProsemirrorEx.Model.{Fragment, Mark, Node, NodeType, Schema}

  @entity_lookahead_regex ~r/\A&(?:#[xX][0-9a-fA-F]{1,6}|#[0-9]{1,7}|[a-zA-Z][a-zA-Z0-9]{1,31});/
  @trailing_non_nl_ws_regex ~r/[^\S\n]+$/u

  @doc """
  Serializes a `%Node{}` or `%Fragment{}` to Markdown iodata.
  """
  @spec to_iodata(Node.t() | Fragment.t(), Schema.t() | nil, keyword()) :: iodata()
  def to_iodata(node_or_frag, schema \\ nil, opts \\ [])

  def to_iodata(%Node{} = node, schema, opts) when is_list(opts) do
    ctx = build_context(node, schema, opts)

    cond do
      Node.is_text(node) ->
        serialize_inline_list([node], ctx)

      SchemaMap.node_role(ctx.schema_map, node.type) == :doc and not custom_node?(node, ctx) ->
        serialize_blocks(node.content, ctx)

      Node.is_inline(node) ->
        serialize_inline_list([node], ctx)

      true ->
        serialize_block(node, ctx)
    end
  end

  def to_iodata(%Fragment{content: children} = frag, schema, opts) when is_list(opts) do
    ctx = build_context(nil, schema, opts)

    if children == [] do
      []
    else
      if Enum.all?(children, &Node.is_inline/1) do
        serialize_inline_list(children, ctx)
      else
        serialize_blocks(frag, ctx)
      end
    end
  end

  def to_iodata(other, _schema, _opts) do
    raise ArgumentError,
          "Expected a %ProsemirrorEx.Model.Node{} or %ProsemirrorEx.Model.Fragment{}, got: #{inspect(other)}"
  end

  defp build_context(node, schema, opts) do
    resolved_schema = schema || extract_schema(node)

    schema_map =
      case resolved_schema do
        %Schema{} = s -> SchemaMap.build(s, opts)
        _ -> nil
      end

    %{
      schema_map: schema_map,
      nodes_opt: normalize_opt_map(Keyword.get(opts, :nodes)),
      marks_opt: normalize_opt_map(Keyword.get(opts, :marks)),
      tight_lists?: Keyword.get(opts, :tight_lists, true),
      bullet_marker: Keyword.get(opts, :bullet_marker, "-"),
      ordered_delim: ".",
      in_heading?: false,
      sanitize_urls?: Keyword.get(opts, :sanitize_urls, true),
      sanitize_opts: Keyword.take(opts, [:allowed_schemes, :allow_data_images])
    }
  end

  defp extract_schema(%Node{type: %NodeType{schema: %Schema{} = s}}), do: s
  defp extract_schema(_), do: nil

  defp normalize_opt_map(map) when is_map(map) and not is_struct(map), do: map
  defp normalize_opt_map(_), do: %{}

  defp custom_node?(node, ctx), do: Map.has_key?(ctx.nodes_opt, node.type.name)

  # ── Block Serialization ──────────────────────────────────────────────

  defp serialize_blocks(nil, _ctx), do: []
  defp serialize_blocks(%Fragment{content: []}, _ctx), do: []

  defp serialize_blocks(%Fragment{content: children}, ctx) do
    {rendered, _prev} =
      Enum.map_reduce(children, nil, fn child, prev_list ->
        {child_ctx, next_prev} = next_list_context(child, prev_list, ctx)
        {serialize_block(child, child_ctx), next_prev}
      end)

    Enum.intersperse(rendered, "\n\n")
  end

  defp next_list_context(child, prev_list, ctx) do
    case SchemaMap.node_role(ctx.schema_map, child.type) do
      :bullet_list ->
        marker =
          case prev_list do
            {:bullet_list, m} when m == "-" -> "*"
            {:bullet_list, _} -> "-"
            _ -> ctx.bullet_marker
          end

        {%{ctx | bullet_marker: marker}, {:bullet_list, marker}}

      :ordered_list ->
        delim =
          case prev_list do
            {:ordered_list, "."} -> ")"
            _ -> "."
          end

        {%{ctx | ordered_delim: delim}, {:ordered_list, delim}}

      _ ->
        {ctx, nil}
    end
  end

  defp serialize_block(%Node{} = node, ctx) do
    case Map.fetch(ctx.nodes_opt, node.type.name) do
      {:ok, fun} when is_function(fun, 1) ->
        fun.(node)

      {:ok, {mod, fun}} when is_atom(mod) and is_atom(fun) ->
        apply(mod, fun, [node])

      _ ->
        serialize_builtin_block(node, ctx)
    end
  end

  defp serialize_builtin_block(node, ctx) do
    case SchemaMap.node_role(ctx.schema_map, node.type) do
      :paragraph -> serialize_paragraph(node, ctx)
      :heading -> serialize_heading(node, ctx)
      :blockquote -> serialize_blockquote(node, ctx)
      :horizontal_rule -> "---"
      :code_block -> serialize_code_block(node)
      :bullet_list -> serialize_list(node, :bullet, ctx)
      :ordered_list -> serialize_list(node, :ordered, ctx)
      :list_item -> serialize_blocks(node.content, ctx)
      _ -> serialize_fallback_node(node, ctx)
    end
  end

  defp serialize_paragraph(node, ctx) do
    raw =
      node.content
      |> fragment_children()
      |> serialize_inline_list(ctx)
      |> IO.iodata_to_binary()

    escape_paragraph_line_starts(raw)
  end

  defp serialize_heading(node, ctx) do
    level = clamp_heading_level(node.attrs["level"])
    prefix = String.duplicate("#", level)
    heading_ctx = %{ctx | in_heading?: true}

    inline =
      node.content
      |> fragment_children()
      |> serialize_inline_list(heading_ctx)
      |> IO.iodata_to_binary()
      |> String.replace("\r\n", " ")
      |> String.replace(["\r", "\n"], " ")
      |> escape_heading_trailing_hashes()

    if inline == "", do: prefix, else: [prefix, " ", inline]
  end

  defp serialize_blockquote(node, ctx) do
    inner =
      node.content
      |> serialize_blocks(ctx)
      |> IO.iodata_to_binary()

    if inner == "" do
      ">"
    else
      inner
      |> String.split("\n")
      |> Enum.map_join("\n", fn
        "" -> ">"
        line -> "> " <> line
      end)
    end
  end

  defp serialize_code_block(node) do
    attrs = node.attrs || %{}

    info =
      attrs
      |> extract_code_info()
      |> String.replace("\r\n", " ")
      |> String.replace(["\r", "\n"], " ")
      |> String.replace("\\", "\\\\")
      |> escape_entity_ampersands()

    text = Node.text_content(node)

    fence_char = if String.contains?(info, "`"), do: "~", else: "`"
    fence_len = max(3, max_char_run(text, :binary.at(fence_char, 0)) + 1)
    fence = String.duplicate(fence_char, fence_len)

    if text == "" do
      [fence, info, "\n", fence]
    else
      [fence, info, "\n", text, "\n", fence]
    end
  end

  defp extract_code_info(attrs) do
    cond do
      is_binary(attrs["language"]) -> attrs["language"]
      is_binary(attrs["params"]) -> attrs["params"]
      is_binary(attrs["lang"]) -> attrs["lang"]
      true -> ""
    end
  end

  defp serialize_list(node, list_type, ctx) do
    tight? = list_tight?(node, ctx)
    start = ordered_list_start(node)
    items = fragment_children(node.content)
    item_sep = if tight?, do: "\n", else: "\n\n"

    items
    |> Enum.with_index()
    |> Enum.map(fn {item, idx} ->
      marker = list_marker(list_type, start, idx, ctx)
      serialize_list_item(item, marker, tight?, ctx)
    end)
    |> Enum.intersperse(item_sep)
  end

  defp list_marker(:bullet, _start, _idx, ctx), do: ctx.bullet_marker <> " "
  defp list_marker(:ordered, start, idx, ctx), do: "#{start + idx}#{ctx.ordered_delim} "

  defp serialize_list_item(item, marker, tight?, ctx) do
    children = fragment_children(item.content)

    case children do
      [] ->
        String.trim_trailing(marker)

      [single] ->
        rendered = single |> serialize_block(ctx) |> IO.iodata_to_binary()
        indent_list_item_lines(rendered, marker)

      _ ->
        rendered = join_list_item_children(children, tight?, ctx)
        indent_list_item_lines(rendered, marker)
    end
  end

  defp join_list_item_children(children, tight?, ctx) do
    {rendered, _prev} =
      Enum.map_reduce(children, nil, fn child, prev_list ->
        {child_ctx, next_prev} = next_list_context(child, prev_list, ctx)
        block_bin = child |> serialize_block(child_ctx) |> IO.iodata_to_binary()
        {block_bin, next_prev}
      end)

    rendered
    |> Enum.zip(children)
    |> Enum.with_index()
    |> Enum.map(fn
      {{block_bin, _child}, 0} ->
        block_bin

      {{block_bin, child}, _idx} ->
        sep = item_child_separator(child, tight?, ctx)
        sep <> block_bin
    end)
    |> IO.iodata_to_binary()
  end

  defp item_child_separator(child, true, ctx) do
    if SchemaMap.node_role(ctx.schema_map, child.type) in [:bullet_list, :ordered_list] do
      "\n"
    else
      "\n\n"
    end
  end

  defp item_child_separator(_child, false, _ctx), do: "\n\n"

  defp indent_list_item_lines("", marker), do: String.trim_trailing(marker)

  defp indent_list_item_lines(rendered, marker) do
    indent = String.duplicate(" ", String.length(marker))

    rendered
    |> String.split("\n")
    |> Enum.with_index()
    |> Enum.map_join("\n", fn
      {line, 0} -> marker <> line
      {"", _idx} -> ""
      {line, _idx} -> indent <> line
    end)
  end

  defp list_tight?(node, ctx) do
    attrs = node.attrs || %{}

    case Map.fetch(attrs, "tight") do
      {:ok, val} when is_boolean(val) -> val
      _ -> ctx.tight_lists? and list_structurally_tight?(node, ctx)
    end
  end

  defp list_structurally_tight?(node, ctx) do
    node.content
    |> fragment_children()
    |> Enum.all?(fn item ->
      case fragment_children(item.content) do
        [] ->
          true

        [_single] ->
          true

        [first | rest] ->
          SchemaMap.node_role(ctx.schema_map, first.type) == :paragraph and
            Enum.all?(rest, fn child ->
              SchemaMap.node_role(ctx.schema_map, child.type) in [:bullet_list, :ordered_list]
            end)
      end
    end)
  end

  defp ordered_list_start(node) do
    attrs = node.attrs || %{}

    case attrs["order"] || attrs["start"] do
      n when is_integer(n) and n >= 0 -> n
      _ -> 1
    end
  end

  defp serialize_fallback_node(node, ctx) do
    if Node.is_leaf(node) do
      node
      |> resolve_leaf_text()
      |> escape_inline_text()
    else
      serialize_blocks(node.content, ctx)
    end
  end

  # ── Inline Serialization & Mark Coalescing ───────────────────────────

  defp serialize_inline_list([], _ctx), do: []

  defp serialize_inline_list(children, ctx) do
    items =
      Enum.map(children, fn child ->
        marks = sort_marks_for_markdown(child.marks || [], ctx)
        {child, marks}
      end)

    serialize_marked_items(items, ctx)
  end

  defp serialize_marked_items([], _ctx), do: []

  defp serialize_marked_items([{_child, []} | _] = items, ctx) do
    {plain, rest} = Enum.split_while(items, fn {_, marks} -> marks == [] end)
    plain_io = Enum.map(plain, fn {node, _} -> serialize_inline_leaf(node, ctx) end)
    [plain_io | serialize_marked_items(rest, ctx)]
  end

  defp serialize_marked_items([{_child, [mark | _]} | _] = items, ctx) do
    {group, rest} = take_matching_mark_group(items, mark)

    inner_items = Enum.map(group, fn {node, [_ | tail]} -> {node, tail} end)
    inner_io = serialize_marked_items(inner_items, ctx)
    wrapped = wrap_with_mark(mark, inner_io, ctx)

    [wrapped | serialize_marked_items(rest, ctx)]
  end

  defp take_matching_mark_group(items, target_mark) do
    if mark_spanning?(target_mark) do
      Enum.split_while(items, fn
        {_node, [head | _]} -> Mark.eq(head, target_mark)
        _ -> false
      end)
    else
      {[hd(items)], tl(items)}
    end
  end

  defp wrap_with_mark(mark, inner_io, ctx) do
    case Map.fetch(ctx.marks_opt, mark.type.name) do
      {:ok, nil} ->
        inner_io

      {:ok, {open, close}} ->
        [open, inner_io, close]

      {:ok, fun} when is_function(fun, 1) ->
        {open, close} = fun.(mark)
        [open, inner_io, close]

      _ ->
        wrap_builtin_mark(mark, inner_io, ctx)
    end
  end

  defp wrap_builtin_mark(mark, inner_io, ctx) do
    case SchemaMap.mark_role(ctx.schema_map, mark.type) do
      :code -> wrap_code_mark(inner_io)
      :em -> wrap_emphasis_mark("*", inner_io)
      :strong -> wrap_emphasis_mark("**", inner_io)
      :strike -> wrap_emphasis_mark("~~", inner_io)
      :link -> wrap_link_mark(mark, inner_io, ctx)
      _ -> inner_io
    end
  end

  defp wrap_code_mark(inner_io) do
    # Note: inner content of a code mark must be raw unescaped text
    # Handled in serialize_inline_leaf? Wait: serialize_inline_leaf escaped text!
    # So we unescape or better: pass raw text when :code mark is active!
    # Wait: if we handle :code mark inside serialize_marked_items directly, text stays raw!
    text = IO.iodata_to_binary(inner_io)
    format_code_span(text)
  end

  defp wrap_emphasis_mark(delim, inner_io) do
    bin = IO.iodata_to_binary(inner_io)
    {leading_ws, core, trailing_ws} = split_edge_whitespace(bin)

    if core == "" do
      bin
    else
      [leading_ws, delim, core, delim, trailing_ws]
    end
  end

  defp wrap_link_mark(mark, inner_io, ctx) do
    attrs = mark.attrs || %{}
    href = attrs["href"]
    title = attrs["title"]

    safe_href =
      if ctx.sanitize_urls? do
        Sanitizer.sanitize_url(href, ctx.sanitize_opts)
      else
        href
      end

    if is_binary(safe_href) do
      dest = format_link_dest(safe_href)
      title_part = format_link_title(title)
      ["[", inner_io, "](", dest, title_part, ")"]
    else
      inner_io
    end
  end

  defp serialize_inline_leaf(node, ctx) do
    case Map.fetch(ctx.nodes_opt, node.type.name) do
      {:ok, fun} when is_function(fun, 1) ->
        fun.(node)

      {:ok, {mod, fun}} when is_atom(mod) and is_atom(fun) ->
        apply(mod, fun, [node])

      _ ->
        serialize_builtin_inline_leaf(node, ctx)
    end
  end

  defp serialize_builtin_inline_leaf(node, ctx) do
    cond do
      Node.is_text(node) ->
        # Check if this text node carries a :code mark (handled without escaping!)
        if has_code_mark?(node.marks || [], ctx) do
          node.text || ""
        else
          escape_inline_text(node.text || "")
        end

      SchemaMap.node_role(ctx.schema_map, node.type) == :hard_break ->
        if ctx.in_heading?, do: " ", else: "\\\n"

      SchemaMap.node_role(ctx.schema_map, node.type) == :image ->
        serialize_image(node, ctx)

      true ->
        node |> resolve_leaf_text() |> escape_inline_text()
    end
  end

  defp has_code_mark?(marks, ctx) do
    Enum.any?(marks, fn mark ->
      SchemaMap.mark_role(ctx.schema_map, mark.type) == :code and
        Map.get(ctx.marks_opt, mark.type.name, :use_builtin) != nil
    end)
  end

  defp serialize_image(node, ctx) do
    attrs = node.attrs || %{}
    src = attrs["src"]
    alt = attrs["alt"] || ""
    title = attrs["title"]

    safe_src =
      if ctx.sanitize_urls? do
        Sanitizer.sanitize_url(src, ctx.sanitize_opts)
      else
        src
      end

    if is_binary(safe_src) do
      dest = format_link_dest(safe_src)
      title_part = format_link_title(title)
      ["![", escape_inline_text(alt), "](", dest, title_part, ")"]
    else
      escape_inline_text(alt)
    end
  end

  defp resolve_leaf_text(node) do
    case NodeType.leaf_text(node.type) do
      fun when is_function(fun, 1) -> fun.(node)
      str when is_binary(str) -> str
      _ -> ""
    end
  end

  # ── Mark Ordering & Helpers ──────────────────────────────────────────

  defp sort_marks_for_markdown(marks, ctx) do
    marks
    |> Enum.filter(fn mark ->
      case Map.fetch(ctx.marks_opt, mark.type.name) do
        {:ok, nil} -> false
        {:ok, _} -> true
        :error -> SchemaMap.mark_role(ctx.schema_map, mark.type) != nil
      end
    end)
    |> Enum.sort_by(fn mark ->
      role = SchemaMap.mark_role(ctx.schema_map, mark.type)
      {mark_layer(role), mark.type.rank}
    end)
  end

  defp mark_layer(:link), do: 0
  defp mark_layer(:code), do: 2
  defp mark_layer(_), do: 1

  defp mark_spanning?(mark) do
    spec = mark.type.spec || %{}
    Map.get(spec, "spanning", Map.get(spec, :spanning, true)) != false
  end

  defp format_code_span(raw_text) do
    text =
      raw_text
      |> String.replace("\r\n", " ")
      |> String.replace(["\r", "\n"], " ")

    max_bt = max_char_run(text, ?`)
    fence = String.duplicate("`", max_bt + 1)

    needs_pad? =
      String.starts_with?(text, "`") or String.ends_with?(text, "`") or
        (byte_size(text) >= 2 and String.starts_with?(text, " ") and
           String.ends_with?(text, " ") and String.trim(text, " ") != "")

    if needs_pad? do
      [fence, " ", text, " ", fence]
    else
      [fence, text, fence]
    end
  end

  defp format_link_dest(""), do: "<>"

  defp format_link_dest(dest) do
    if needs_angle_dest?(dest) do
      escaped =
        dest
        |> String.replace("\\", "\\\\")
        |> String.replace("<", "\\<")
        |> String.replace(">", "\\>")
        |> escape_entity_ampersands()

      "<" <> escaped <> ">"
    else
      dest
      |> String.replace("\\", "\\\\")
      |> escape_entity_ampersands()
    end
  end

  defp needs_angle_dest?(dest) do
    String.contains?(dest, [" ", "\t", "\n", "<", ">"]) or not balanced_parens?(dest, 0)
  end

  defp balanced_parens?("", depth), do: depth == 0
  defp balanced_parens?("(" <> rest, depth), do: balanced_parens?(rest, depth + 1)
  defp balanced_parens?(")" <> _rest, 0), do: false
  defp balanced_parens?(")" <> rest, depth), do: balanced_parens?(rest, depth - 1)
  defp balanced_parens?(<<_::utf8, rest::binary>>, depth), do: balanced_parens?(rest, depth)

  defp format_link_title(nil), do: ""

  defp format_link_title(title) when is_binary(title) do
    escaped =
      title
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")
      |> escape_entity_ampersands()
      |> String.replace("\r", "&#13;")
      |> String.replace("\n", "&#10;")

    " \"" <> escaped <> "\""
  end

  defp escape_entity_ampersands(str) do
    if String.contains?(str, "&"), do: do_escape_entity_ampersands(str, []), else: str
  end

  defp do_escape_entity_ampersands("", acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp do_escape_entity_ampersands(<<"&", _::binary>> = str, acc) do
    <<"&", rest::binary>> = str

    if Regex.match?(@entity_lookahead_regex, str) do
      do_escape_entity_ampersands(rest, ["\\&" | acc])
    else
      do_escape_entity_ampersands(rest, ["&" | acc])
    end
  end

  defp do_escape_entity_ampersands(<<cp::utf8, rest::binary>>, acc) do
    do_escape_entity_ampersands(rest, [<<cp::utf8>> | acc])
  end

  # ── Contextual Escaping ──────────────────────────────────────────────

  defp escape_inline_text(""), do: ""

  defp escape_inline_text(str) do
    do_escape_inline(str, nil, [])
  end

  defp do_escape_inline("", _prev, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp do_escape_inline(<<ch, rest::binary>>, _prev, acc)
       when ch in [?\\, ?`, ?*, ?_, ?[, ?], ?<] do
    do_escape_inline(rest, ch, [<<?\\, ch>> | acc])
  end

  defp do_escape_inline(<<"![", rest::binary>>, _prev, acc) do
    do_escape_inline(rest, ?[, ["\\!\\[" | acc])
  end

  defp do_escape_inline(<<"~", rest::binary>>, prev, acc) do
    if prev == ?~ or String.starts_with?(rest, "~") do
      do_escape_inline(rest, ?~, ["\\~" | acc])
    else
      do_escape_inline(rest, ?~, ["~" | acc])
    end
  end

  defp do_escape_inline(<<"&", _::binary>> = str, _prev, acc) do
    <<"&", rest::binary>> = str

    if Regex.match?(@entity_lookahead_regex, str) do
      do_escape_inline(rest, ?&, ["\\&" | acc])
    else
      do_escape_inline(rest, ?&, ["&" | acc])
    end
  end

  defp do_escape_inline(<<cp::utf8, rest::binary>>, _prev, acc) do
    do_escape_inline(rest, cp, [<<cp::utf8>> | acc])
  end

  defp escape_paragraph_line_starts(""), do: ""

  defp escape_paragraph_line_starts(str) do
    str
    |> String.split("\n")
    |> Enum.map_join("\n", &escape_line_start/1)
  end

  defp escape_line_start(line) do
    cond do
      Regex.match?(~r/^(?: {4}| {0,3}\t)/, line) ->
        escape_leading_indent_char(line)

      Regex.match?(~r/^ {0,3}[#]{1,6}(?:[ \t]|$)/, line) ->
        Regex.replace(~r/^( {0,3})(#)/, line, "\\1\\\\\\2", global: false)

      Regex.match?(~r/^ {0,3}>/, line) ->
        Regex.replace(~r/^( {0,3})(>)/, line, "\\1\\\\\\2", global: false)

      Regex.match?(~r/^ {0,3}(?:[-+][ \t]|[-+]$)/, line) ->
        Regex.replace(~r/^( {0,3})([-+])/, line, "\\1\\\\\\2", global: false)

      Regex.match?(~r/^ {0,3}(?:=+[ \t]*|(?:-[ \t]*){3,}|-+[ \t]*)$/, line) ->
        Regex.replace(~r/^( {0,3})([=-])/, line, "\\1\\\\\\2", global: false)

      Regex.match?(~r/^ {0,3}\d{1,9}[.)](?:[ \t]|$)/, line) ->
        Regex.replace(~r/^( {0,3}\d{1,9})([.)])/, line, "\\1\\\\\\2", global: false)

      true ->
        line
    end
  end

  defp escape_leading_indent_char(" " <> rest), do: "&#32;" <> rest
  defp escape_leading_indent_char("\t" <> rest), do: "&#9;" <> rest
  defp escape_leading_indent_char(line), do: line

  defp escape_heading_trailing_hashes(str) do
    escaped =
      if Regex.match?(~r/(?:^|[ \t])#+[ \t]*$/, str) do
        Regex.replace(~r/#([ \t]*)$/, str, "\\\\#\\1")
      else
        str
      end

    escape_trailing_heading_ws(escaped)
  end

  defp escape_trailing_heading_ws(str) do
    cond do
      String.ends_with?(str, " ") ->
        binary_part(str, 0, byte_size(str) - 1) <> "&#32;"

      String.ends_with?(str, "\t") ->
        binary_part(str, 0, byte_size(str) - 1) <> "&#9;"

      true ->
        str
    end
  end

  # ── Utility Helpers ──────────────────────────────────────────────────

  defp split_edge_whitespace(str) do
    trimmed_start = trim_leading_edge(str)
    lead_bytes = byte_size(str) - byte_size(trimmed_start)
    lead = binary_part(str, 0, lead_bytes)

    core = trim_trailing_edge(trimmed_start)
    trail_bytes = byte_size(trimmed_start) - byte_size(core)
    trail = binary_part(trimmed_start, byte_size(core), trail_bytes)

    {lead, core, trail}
  end

  defp trim_leading_edge(str) do
    trimmed = String.trim_leading(str)

    case trimmed do
      <<"\\\n", rest::binary>> -> trim_leading_edge(rest)
      _ -> trimmed
    end
  end

  defp trim_trailing_edge(str) do
    s1 = Regex.replace(@trailing_non_nl_ws_regex, str, "")

    if String.ends_with?(s1, "\n") do
      before_nl = binary_part(s1, 0, byte_size(s1) - 1)
      strip_trailing_newline(before_nl)
    else
      s1
    end
  end

  defp strip_trailing_newline(before_nl) do
    bs_count = count_trailing_backslashes(before_nl, byte_size(before_nl) - 1, 0)

    if rem(bs_count, 2) == 1 do
      before_nl
      |> binary_part(0, byte_size(before_nl) - 1)
      |> trim_trailing_edge()
    else
      trim_trailing_edge(before_nl)
    end
  end

  defp count_trailing_backslashes(_str, idx, acc) when idx < 0, do: acc

  defp count_trailing_backslashes(str, idx, acc) do
    if :binary.at(str, idx) == ?\\ do
      count_trailing_backslashes(str, idx - 1, acc + 1)
    else
      acc
    end
  end

  defp max_char_run(str, target) do
    do_max_char_run(str, target, 0, 0)
  end

  defp do_max_char_run("", _target, cur, best), do: max(cur, best)

  defp do_max_char_run(<<ch, rest::binary>>, ch, cur, best) do
    do_max_char_run(rest, ch, cur + 1, best)
  end

  defp do_max_char_run(<<_::utf8, rest::binary>>, target, cur, best) do
    do_max_char_run(rest, target, 0, max(cur, best))
  end

  defp fragment_children(nil), do: []
  defp fragment_children(%Fragment{content: children}), do: children

  defp clamp_heading_level(level) when is_integer(level) and level < 1, do: 1
  defp clamp_heading_level(level) when is_integer(level) and level > 6, do: 6
  defp clamp_heading_level(level) when is_integer(level), do: level
  defp clamp_heading_level(_), do: 1
end
