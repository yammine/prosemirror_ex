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
        %Schema{} = s -> SchemaMap.build(s, Keyword.put(opts, :hydrate, false))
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
      in_table_cell?: false,
      sanitize_urls?: Keyword.get(opts, :sanitize_urls, true),
      sanitize_opts: Keyword.take(opts, [:allowed_schemes, :allow_data_images])
    }
  end

  defp extract_schema(%Node{type: %NodeType{schema: %Schema{top_node_type: %NodeType{}} = s}}),
    do: s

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

      :task_list ->
        marker =
          case prev_list do
            {:task_list, "-"} -> "*"
            {:task_list, _} -> "-"
            _ -> ctx.bullet_marker
          end

        {%{ctx | bullet_marker: marker}, {:task_list, marker}}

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
      :task_list -> serialize_task_list(node, ctx)
      :task_item -> serialize_task_item(node, ctx)
      :table -> serialize_table(node, ctx)
      :table_row -> serialize_standalone_table_row(node, ctx)
      _ -> serialize_fallback_node(node, ctx)
    end
  end

  defp serialize_paragraph(node, ctx) do
    inline_io =
      node.content
      |> fragment_children()
      |> serialize_inline_list(ctx)

    if needs_paragraph_line_escape?(inline_io) do
      inline_io |> IO.iodata_to_binary() |> escape_paragraph_line_starts()
    else
      inline_io
    end
  end

  defp serialize_heading(node, ctx) do
    level = clamp_heading_level(node.attrs["level"])
    prefix = String.duplicate("#", level)
    heading_ctx = %{ctx | in_heading?: true}

    inline_io =
      node.content
      |> fragment_children()
      |> serialize_inline_list(heading_ctx)

    case iodata_first_byte(inline_io) do
      nil ->
        prefix

      _ ->
        if needs_heading_cleanup?(inline_io) do
          inline =
            inline_io
            |> IO.iodata_to_binary()
            |> String.replace("\r\n", " ")
            |> String.replace(["\r", "\n"], " ")
            |> escape_heading_trailing_hashes()

          if inline == "", do: prefix, else: [prefix, " ", inline]
        else
          [prefix, " ", inline_io]
        end
    end
  end

  defp serialize_blockquote(node, ctx) do
    node.content
    |> serialize_blocks(ctx)
    |> prefix_blockquote_iodata()
  end

  defp serialize_code_block(node) do
    attrs = node.attrs || %{}

    info_base =
      attrs
      |> extract_code_info()
      |> String.replace("\r\n", " ")
      |> String.replace(["\r", "\n"], " ")
      |> String.replace("\\", "\\\\")

    info_io = escape_entity_ampersands_iodata(info_base)
    text = Node.text_content(node)

    fence_char = if String.contains?(info_base, "`"), do: "~", else: "`"
    fence_len = max(3, max_char_run(text, :binary.at(fence_char, 0)) + 1)
    fence = String.duplicate(fence_char, fence_len)

    if text == "" do
      [fence, info_io, "\n", fence]
    else
      [fence, info_io, "\n", text, "\n", fence]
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
        single
        |> serialize_block(ctx)
        |> indent_list_item_iodata(marker)

      _ ->
        children
        |> join_list_item_children(tight?, ctx)
        |> indent_list_item_iodata(marker)
    end
  end

  defp join_list_item_children(children, tight?, ctx) do
    {rendered, _prev} =
      Enum.map_reduce(children, nil, fn child, prev_list ->
        {child_ctx, next_prev} = next_list_context(child, prev_list, ctx)
        {serialize_block(child, child_ctx), next_prev}
      end)

    rendered
    |> Enum.zip(children)
    |> Enum.with_index()
    |> Enum.map(fn
      {{block_io, _child}, 0} ->
        block_io

      {{block_io, child}, _idx} ->
        [item_child_separator(child, tight?, ctx), block_io]
    end)
  end

  defp item_child_separator(child, true, ctx) do
    if SchemaMap.node_role(ctx.schema_map, child.type) in [
         :bullet_list,
         :ordered_list,
         :task_list
       ] do
      "\n"
    else
      "\n\n"
    end
  end

  defp item_child_separator(_child, false, _ctx), do: "\n\n"

  defp indent_list_item_iodata(rendered_io, marker) do
    indent = String.duplicate(" ", String.length(marker))
    indent_list_item_iodata(rendered_io, marker, indent)
  end

  defp indent_list_item_iodata(rendered_io, first_prefix, indent) do
    {rev, state} = walk_list_item_io(rendered_io, first_prefix, indent, [], :first_empty)

    case state do
      :first_empty -> String.trim_trailing(first_prefix)
      _ -> Enum.reverse(rev)
    end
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
              SchemaMap.node_role(ctx.schema_map, child.type) in [
                :bullet_list,
                :ordered_list,
                :task_list
              ]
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

  defp serialize_task_list(node, ctx) do
    tight? = list_tight?(node, ctx)
    items = fragment_children(node.content)
    item_sep = if tight?, do: "\n", else: "\n\n"

    items
    |> Enum.map(&serialize_task_item_entry(&1, tight?, ctx))
    |> Enum.intersperse(item_sep)
  end

  defp serialize_task_item(node, ctx) do
    serialize_task_item_entry(node, ctx.tight_lists?, ctx)
  end

  defp serialize_task_item_entry(item, tight?, ctx) do
    checked? = (item.attrs || %{})["checked"] == true
    bullet = ctx.bullet_marker <> " "
    checkbox = if checked?, do: "[x] ", else: "[ ] "
    first_prefix = bullet <> checkbox
    indent = String.duplicate(" ", String.length(bullet))
    children = fragment_children(item.content)

    case children do
      [] ->
        String.trim_trailing(first_prefix)

      [single] ->
        single
        |> serialize_block(ctx)
        |> indent_list_item_iodata(first_prefix, indent)

      _ ->
        children
        |> join_list_item_children(tight?, ctx)
        |> indent_list_item_iodata(first_prefix, indent)
    end
  end

  # ── GFM Table Serialization ──────────────────────────────────────────

  defp serialize_table(node, ctx) do
    rows =
      node.content
      |> fragment_children()
      |> Enum.map(&serialize_table_row_cells(&1, ctx))

    col_count = rows |> Enum.map(&length/1) |> Enum.max(fn -> 0 end)

    case {rows, col_count} do
      {[], _} ->
        []

      {_, 0} ->
        []

      {[header_cells | body_rows], cols} ->
        header_line = header_cells |> pad_row_cells(cols) |> format_pipe_row()
        sep_line = "---" |> List.duplicate(cols) |> format_pipe_row()

        body_lines =
          Enum.map(body_rows, fn cells ->
            cells |> pad_row_cells(cols) |> format_pipe_row()
          end)

        Enum.intersperse([header_line, sep_line | body_lines], "\n")
    end
  end

  defp serialize_standalone_table_row(node, ctx) do
    case serialize_table_row_cells(node, ctx) do
      [] -> []
      cells -> format_pipe_row(cells)
    end
  end

  defp serialize_table_row_cells(row_node, ctx) do
    row_node.content
    |> fragment_children()
    |> Enum.flat_map(fn cell ->
      cell_str = serialize_table_cell(cell, ctx)
      colspan = cell_colspan(cell)
      [cell_str | List.duplicate("", colspan - 1)]
    end)
  end

  defp cell_colspan(cell) do
    case (cell.attrs || %{})["colspan"] do
      n when is_integer(n) and n > 1 -> n
      _ -> 1
    end
  end

  defp serialize_table_cell(cell_node, ctx) do
    cell_ctx = %{ctx | in_table_cell?: true}
    children = fragment_children(cell_node.content)

    raw_io =
      cond do
        children == [] ->
          ""

        Enum.all?(children, &Node.is_inline/1) ->
          serialize_inline_list(children, cell_ctx)

        true ->
          children
          |> Enum.map(&serialize_table_cell_block(&1, cell_ctx))
          |> Enum.reject(&(&1 == "" or &1 == []))
          |> Enum.intersperse(" ")
      end

    raw_io
    |> IO.iodata_to_binary()
    |> normalize_table_cell_text()
  end

  defp serialize_table_cell_block(block, cell_ctx) do
    case SchemaMap.node_role(cell_ctx.schema_map, block.type) do
      role when role in [:paragraph, :heading] ->
        block.content |> fragment_children() |> serialize_inline_list(cell_ctx)

      :code_block ->
        format_code_span(Node.text_content(block))

      _ ->
        serialize_block(block, cell_ctx)
    end
  end

  defp normalize_table_cell_text(""), do: ""

  defp normalize_table_cell_text(str) do
    str
    |> String.replace("\r\n", " ")
    |> String.replace(["\r", "\n"], " ")
    |> escape_table_cell_pipes()
  end

  defp escape_table_cell_pipes(str) do
    if String.contains?(str, "|") do
      str
      |> do_escape_cell_pipes(byte_size(str), 0, 0, [])
      |> IO.iodata_to_binary()
    else
      str
    end
  end

  defp do_escape_cell_pipes(str, size, start, pos, acc) when pos >= size do
    case acc do
      [] -> str
      _ when pos > start -> Enum.reverse([binary_slice(str, start, pos - start) | acc])
      _ -> Enum.reverse(acc)
    end
  end

  defp do_escape_cell_pipes(str, size, start, pos, acc) do
    case :binary.at(str, pos) do
      ?\\ when pos + 1 < size ->
        case :binary.at(str, pos + 1) do
          ?| -> flush_cell_pipe_escape(str, size, start, pos, pos + 2, "\\\\\\|", acc)
          _ -> do_escape_cell_pipes(str, size, start, pos + 2, acc)
        end

      ?| ->
        flush_cell_pipe_escape(str, size, start, pos, pos + 1, "\\|", acc)

      _ ->
        do_escape_cell_pipes(str, size, start, pos + 1, acc)
    end
  end

  defp flush_cell_pipe_escape(str, size, start, pos, next_pos, escaped, acc) do
    next_acc =
      if pos > start do
        [escaped, binary_slice(str, start, pos - start) | acc]
      else
        [escaped | acc]
      end

    do_escape_cell_pipes(str, size, next_pos, next_pos, next_acc)
  end

  defp pad_row_cells(cells, cols) do
    len = length(cells)
    if len < cols, do: cells ++ List.duplicate("", cols - len), else: cells
  end

  defp format_pipe_row(cells) do
    ["| ", Enum.intersperse(cells, " | "), " |"]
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
    text =
      case unwrap_single_binary(inner_io) do
        {:ok, bin} -> bin
        :multi -> IO.iodata_to_binary(inner_io)
      end

    format_code_span(text)
  end

  defp wrap_emphasis_mark(delim, inner_io) do
    first = iodata_first_byte(inner_io)

    if first == nil do
      inner_io
    else
      last = iodata_last_byte(inner_io)

      if non_edge_ascii_byte?(first) and first != ?\\ and non_edge_ascii_byte?(last) do
        [delim, inner_io, delim]
      else
        bin = IO.iodata_to_binary(inner_io)
        {leading_ws, core, trailing_ws} = split_edge_whitespace(bin)

        if core == "" do
          bin
        else
          [leading_ws, delim, core, delim, trailing_ws]
        end
      end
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
        if ctx.in_heading? or ctx.in_table_cell?, do: " ", else: "\\\n"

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
        |> escape_entity_ampersands_iodata()

      ["<", escaped, ">"]
    else
      dest
      |> String.replace("\\", "\\\\")
      |> escape_entity_ampersands_iodata()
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
    escaped = do_escape_title_iodata(title, byte_size(title), 0, 0, [])
    [" \"", escaped, "\""]
  end

  defp do_escape_title_iodata(str, size, start, pos, acc) when pos >= size do
    case acc do
      [] -> str
      _ when pos > start -> Enum.reverse([binary_slice(str, start, pos - start) | acc])
      _ -> Enum.reverse(acc)
    end
  end

  defp do_escape_title_iodata(str, size, start, pos, acc) do
    case :binary.at(str, pos) do
      ?\\ ->
        flush_title_escape(str, size, start, pos, "\\\\", acc)

      ?" ->
        flush_title_escape(str, size, start, pos, "\\\"", acc)

      ?\r ->
        flush_title_escape(str, size, start, pos, "&#13;", acc)

      ?\n ->
        flush_title_escape(str, size, start, pos, "&#10;", acc)

      ?& ->
        if Regex.match?(@entity_lookahead_regex, binary_part(str, pos, size - pos)) do
          flush_title_escape(str, size, start, pos, "\\&", acc)
        else
          do_escape_title_iodata(str, size, start, pos + 1, acc)
        end

      _ ->
        do_escape_title_iodata(str, size, start, pos + 1, acc)
    end
  end

  defp flush_title_escape(str, size, start, pos, escaped, acc) do
    next_acc =
      if pos > start do
        [escaped, binary_slice(str, start, pos - start) | acc]
      else
        [escaped | acc]
      end

    do_escape_title_iodata(str, size, pos + 1, pos + 1, next_acc)
  end

  defp escape_entity_ampersands_iodata(str) do
    if String.contains?(str, "&") do
      do_escape_amp_iodata(str, byte_size(str), 0, 0, [])
    else
      str
    end
  end

  defp do_escape_amp_iodata(str, size, start, pos, acc) when pos >= size do
    case acc do
      [] -> str
      _ when pos > start -> Enum.reverse([binary_slice(str, start, pos - start) | acc])
      _ -> Enum.reverse(acc)
    end
  end

  defp do_escape_amp_iodata(str, size, start, pos, acc) do
    case :binary.match(str, "&", scope: {pos, size - pos}) do
      :nomatch ->
        do_escape_amp_iodata(str, size, start, size, acc)

      {amp_pos, 1} ->
        if Regex.match?(@entity_lookahead_regex, binary_part(str, amp_pos, size - amp_pos)) do
          next_acc =
            if amp_pos > start do
              ["\\&", binary_slice(str, start, amp_pos - start) | acc]
            else
              ["\\&" | acc]
            end

          do_escape_amp_iodata(str, size, amp_pos + 1, amp_pos + 1, next_acc)
        else
          do_escape_amp_iodata(str, size, start, amp_pos + 1, acc)
        end
    end
  end

  # ── Contextual Escaping (Zero-Copy Run-Slicing Iodata) ──────────────

  defp escape_inline_text(""), do: ""

  defp escape_inline_text(str) when is_binary(str) do
    do_escape_inline_iodata(str, byte_size(str), 0, 0, [])
  end

  defp do_escape_inline_iodata(str, size, start, pos, acc) when pos >= size do
    case acc do
      [] -> str
      _ when pos > start -> Enum.reverse([binary_slice(str, start, pos - start) | acc])
      _ -> Enum.reverse(acc)
    end
  end

  defp do_escape_inline_iodata(str, size, start, pos, acc) do
    case :binary.at(str, pos) do
      ch when ch in [?\\, ?`, ?*, ?_, ?[, ?], ?<] ->
        flush_inline_escape(str, size, start, pos, pos + 1, <<?\\, ch>>, acc)

      ?! ->
        if pos + 1 < size and :binary.at(str, pos + 1) == ?[ do
          flush_inline_escape(str, size, start, pos, pos + 2, "\\!\\[", acc)
        else
          do_escape_inline_iodata(str, size, start, pos + 1, acc)
        end

      ?~ ->
        if (pos > 0 and :binary.at(str, pos - 1) == ?~) or
             (pos + 1 < size and :binary.at(str, pos + 1) == ?~) do
          flush_inline_escape(str, size, start, pos, pos + 1, "\\~", acc)
        else
          do_escape_inline_iodata(str, size, start, pos + 1, acc)
        end

      ?& ->
        if Regex.match?(@entity_lookahead_regex, binary_part(str, pos, size - pos)) do
          flush_inline_escape(str, size, start, pos, pos + 1, "\\&", acc)
        else
          do_escape_inline_iodata(str, size, start, pos + 1, acc)
        end

      _ ->
        do_escape_inline_iodata(str, size, start, pos + 1, acc)
    end
  end

  defp flush_inline_escape(str, size, start, pos, next_pos, escaped, acc) do
    next_acc =
      if pos > start do
        [escaped, binary_slice(str, start, pos - start) | acc]
      else
        [escaped | acc]
      end

    do_escape_inline_iodata(str, size, next_pos, next_pos, next_acc)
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

  # ── Iodata Composition Helpers ───────────────────────────────────────

  defp needs_paragraph_line_escape?(io) do
    case iodata_first_byte(io) do
      nil -> false
      b -> line_start_trigger?(b) or iodata_contains_newline?(io)
    end
  end

  defp line_start_trigger?(b) do
    b in [?\s, ?\t, ?#, ?>, ?-, ?+, ?=] or (b >= ?0 and b <= ?9)
  end

  defp needs_heading_cleanup?(io) do
    iodata_last_byte(io) in [?#, ?\s, ?\t] or iodata_contains_newline?(io)
  end

  defp non_edge_ascii_byte?(b) when is_integer(b), do: b > 0x20 and b < 0x7F
  defp non_edge_ascii_byte?(_), do: false

  defp unwrap_single_binary(bin) when is_binary(bin), do: {:ok, bin}
  defp unwrap_single_binary([]), do: {:ok, ""}
  defp unwrap_single_binary([single]), do: unwrap_single_binary(single)
  defp unwrap_single_binary([<<>> | rest]), do: unwrap_single_binary(rest)
  defp unwrap_single_binary([[] | rest]), do: unwrap_single_binary(rest)
  defp unwrap_single_binary(_), do: :multi

  defp iodata_first_byte(<<>>), do: nil
  defp iodata_first_byte(<<b, _::binary>>), do: b
  defp iodata_first_byte(b) when is_integer(b), do: b
  defp iodata_first_byte([]), do: nil
  defp iodata_first_byte([h | t]), do: iodata_first_byte(h) || iodata_first_byte(t)

  defp iodata_last_byte(<<>>), do: nil

  defp iodata_last_byte(bin) when is_binary(bin),
    do: :binary.at(bin, byte_size(bin) - 1)

  defp iodata_last_byte(b) when is_integer(b), do: b
  defp iodata_last_byte([]), do: nil
  defp iodata_last_byte([h | t]), do: iodata_last_byte(t) || iodata_last_byte(h)

  defp iodata_contains_newline?(<<>>), do: false

  defp iodata_contains_newline?(bin) when is_binary(bin),
    do: :binary.match(bin, ["\n", "\r"]) != :nomatch

  defp iodata_contains_newline?(b) when is_integer(b), do: b in [?\n, ?\r]
  defp iodata_contains_newline?([]), do: false

  defp iodata_contains_newline?([h | t]),
    do: iodata_contains_newline?(h) or iodata_contains_newline?(t)

  defp prefix_blockquote_iodata(io) do
    {rev, state} = walk_blockquote_io(io, [], :line_start)
    rev = if state == :line_start, do: [">" | rev], else: rev
    Enum.reverse(rev)
  end

  defp walk_blockquote_io(<<>>, acc, state), do: {acc, state}

  defp walk_blockquote_io(bin, acc, state) when is_binary(bin) do
    walk_blockquote_bin(bin, 0, byte_size(bin), acc, state)
  end

  defp walk_blockquote_io(?\n, acc, :line_start), do: {[">\n" | acc], :line_start}
  defp walk_blockquote_io(?\n, acc, :in_line), do: {["\n" | acc], :line_start}

  defp walk_blockquote_io(b, acc, :line_start) when is_integer(b),
    do: {[<<b>>, "> " | acc], :in_line}

  defp walk_blockquote_io(b, acc, :in_line) when is_integer(b), do: {[<<b>> | acc], :in_line}
  defp walk_blockquote_io([], acc, state), do: {acc, state}

  defp walk_blockquote_io([h | t], acc, state) do
    {acc1, state1} = walk_blockquote_io(h, acc, state)
    walk_blockquote_io(t, acc1, state1)
  end

  defp walk_blockquote_bin(_bin, pos, size, acc, state) when pos >= size, do: {acc, state}

  defp walk_blockquote_bin(bin, pos, size, acc, state) do
    case :binary.match(bin, "\n", scope: {pos, size - pos}) do
      :nomatch ->
        chunk = if pos == 0, do: bin, else: binary_slice(bin, pos, size - pos)
        next_acc = if state == :line_start, do: [chunk, "> " | acc], else: [chunk | acc]
        {next_acc, :in_line}

      {nl_pos, 1} ->
        {acc1, state1} =
          if nl_pos > pos do
            chunk = binary_slice(bin, pos, nl_pos - pos)
            next_acc = if state == :line_start, do: [chunk, "> " | acc], else: [chunk | acc]
            {next_acc, :in_line}
          else
            {acc, state}
          end

        acc2 = if state1 == :line_start, do: [">\n" | acc1], else: ["\n" | acc1]
        walk_blockquote_bin(bin, nl_pos + 1, size, acc2, :line_start)
    end
  end

  defp walk_list_item_io(<<>>, _marker, _indent, acc, state), do: {acc, state}

  defp walk_list_item_io(bin, marker, indent, acc, state) when is_binary(bin) do
    walk_list_item_bin(bin, 0, byte_size(bin), marker, indent, acc, state)
  end

  defp walk_list_item_io(?\n, marker, _indent, acc, :first_empty),
    do: {["\n", marker | acc], :cont_line_start}

  defp walk_list_item_io(?\n, _marker, _indent, acc, _state),
    do: {["\n" | acc], :cont_line_start}

  defp walk_list_item_io(b, marker, _indent, acc, :first_empty) when is_integer(b),
    do: {[<<b>>, marker | acc], :in_line}

  defp walk_list_item_io(b, _marker, indent, acc, :cont_line_start) when is_integer(b),
    do: {[<<b>>, indent | acc], :in_line}

  defp walk_list_item_io(b, _marker, _indent, acc, :in_line) when is_integer(b),
    do: {[<<b>> | acc], :in_line}

  defp walk_list_item_io([], _marker, _indent, acc, state), do: {acc, state}

  defp walk_list_item_io([h | t], marker, indent, acc, state) do
    {acc1, state1} = walk_list_item_io(h, marker, indent, acc, state)
    walk_list_item_io(t, marker, indent, acc1, state1)
  end

  defp walk_list_item_bin(_bin, pos, size, _marker, _indent, acc, state) when pos >= size,
    do: {acc, state}

  defp walk_list_item_bin(bin, pos, size, marker, indent, acc, state) do
    case :binary.match(bin, "\n", scope: {pos, size - pos}) do
      :nomatch ->
        chunk = if pos == 0, do: bin, else: binary_slice(bin, pos, size - pos)
        {prepend_list_chunk(chunk, marker, indent, acc, state), :in_line}

      {nl_pos, 1} ->
        {acc1, state1} =
          if nl_pos > pos do
            chunk = binary_slice(bin, pos, nl_pos - pos)
            {prepend_list_chunk(chunk, marker, indent, acc, state), :in_line}
          else
            {acc, state}
          end

        acc2 =
          if state1 == :first_empty do
            ["\n", marker | acc1]
          else
            ["\n" | acc1]
          end

        walk_list_item_bin(bin, nl_pos + 1, size, marker, indent, acc2, :cont_line_start)
    end
  end

  defp prepend_list_chunk(chunk, marker, _indent, acc, :first_empty),
    do: [chunk, marker | acc]

  defp prepend_list_chunk(chunk, _marker, indent, acc, :cont_line_start),
    do: [chunk, indent | acc]

  defp prepend_list_chunk(chunk, _marker, _indent, acc, :in_line),
    do: [chunk | acc]
end
