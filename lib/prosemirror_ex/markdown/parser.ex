defmodule ProsemirrorEx.Markdown.Parser do
  @moduledoc """
  Converts parsed Markdown block & inline ASTs into validated
  `%ProsemirrorEx.Model.Node{}` trees using `ProsemirrorEx.Markdown.SchemaMap`
  and `ContentMatch` wrapping/filling.
  """

  alias ProsemirrorEx.Markdown.{BlockParser, InlineParser, SchemaMap}
  alias ProsemirrorEx.Model.{ContentMatch, Fragment, Mark, Node, NodeType, Schema}

  @doc """
  Parses `markdown` against `schema` and validates the resulting document node.
  """
  @spec parse(Schema.t(), String.t(), keyword()) :: {:ok, Node.t()} | {:error, term()}
  def parse(%Schema{} = schema, markdown, opts \\ [])
      when is_binary(markdown) and is_list(opts) do
    if String.valid?(markdown) do
      do_parse(schema, markdown, opts)
    else
      {:error, "Input must be valid UTF-8"}
    end
  end

  defp do_parse(schema, markdown, opts) do
    schema_map = SchemaMap.build(schema, opts)
    ctx = build_context(schema, schema_map, opts)

    gfm_tables_block? =
      case Keyword.get(opts, :gfm_tables, :auto) do
        :auto -> supports_tables?(schema_map)
        val -> val == true
      end

    block_opts =
      opts
      |> Keyword.take([:max_nesting])
      |> Keyword.put(:gfm_tables, gfm_tables_block?)
      |> Keyword.put(:task_lists, Keyword.get(opts, :task_lists, :auto) != false)

    ast = BlockParser.parse(markdown, block_opts)

    doc_entry = Map.fetch!(schema_map.nodes, :doc)
    doc_type = doc_entry.type

    children = convert_blocks(ast.children, doc_type, ctx)
    frag = build_valid_fragment(doc_type, children, ctx)
    doc = NodeType.create(doc_type, nil, frag)

    Node.validate(doc)
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp build_context(schema, schema_map, opts) do
    strike? = resolve_auto_feature(opts, :strikethrough, schema_map.marks[:strike] != nil)
    autolinks? = resolve_auto_feature(opts, :autolinks, schema_map.marks[:link] != nil)
    gfm_tables? = Keyword.get(opts, :gfm_tables, :auto) != false and supports_tables?(schema_map)

    task_lists? =
      Keyword.get(opts, :task_lists, :auto) != false and supports_task_lists?(schema_map)

    softbreak_str =
      case Keyword.get(opts, :softbreak, :newline) do
        :space -> " "
        str when is_binary(str) -> str
        _ -> "\n"
      end

    inline_opts =
      opts
      |> Keyword.take([:sanitize_urls, :allowed_schemes, :allow_data_images, :max_inline_nesting])
      |> Keyword.put(:strikethrough, strike?)
      |> Keyword.put(:autolinks, autolinks?)

    %{
      schema: schema,
      schema_map: schema_map,
      inline_opts: inline_opts,
      softbreak_str: softbreak_str,
      gfm_tables?: gfm_tables?,
      task_lists?: task_lists?
    }
  end

  defp resolve_auto_feature(opts, key, schema_supported?) do
    case Keyword.get(opts, key, :auto) do
      :auto -> schema_supported?
      val -> val == true and schema_supported?
    end
  end

  defp supports_tables?(schema_map) do
    schema_map.nodes[:table] != nil and
      schema_map.nodes[:table_row] != nil and
      (schema_map.nodes[:table_cell] != nil or schema_map.nodes[:table_header] != nil)
  end

  defp supports_task_lists?(schema_map) do
    schema_map.nodes[:task_list] != nil and schema_map.nodes[:task_item] != nil
  end

  # ── Block AST -> ProseMirror Nodes ───────────────────────────────────

  defp convert_blocks(blocks, parent_type, ctx) do
    blocks
    |> Enum.flat_map(&convert_block(&1, parent_type, ctx))
    |> fit_children_to_parent(parent_type, ctx)
  end

  defp convert_block(%{kind: :paragraph, raw: raw}, _parent_type, ctx) do
    inlines = InlineParser.parse(raw, ctx.inline_opts)
    build_paragraph_or_inline_nodes(inlines, ctx)
  end

  defp convert_block(%{kind: :heading, level: level, raw: raw}, _parent_type, ctx) do
    inlines = InlineParser.parse(raw, ctx.inline_opts)

    case ctx.schema_map.nodes[:heading] do
      %{type: nt, level_attr: level_attr} ->
        attrs =
          if level_attr do
            %{level_attr => clamp_level(level)}
          else
            nil
          end

        inline_nodes = convert_inlines(inlines, [], nt, ctx)
        frag = build_valid_textblock_fragment(nt, inline_nodes, ctx)
        [NodeType.create(nt, attrs, frag)]

      nil ->
        build_paragraph_or_inline_nodes(inlines, ctx)
    end
  end

  defp convert_block(%{kind: :blockquote, children: children}, parent_type, ctx) do
    case ctx.schema_map.nodes[:blockquote] do
      %{type: nt} ->
        child_nodes = convert_blocks(children, nt, ctx)
        frag = build_valid_fragment(nt, child_nodes, ctx)
        [NodeType.create(nt, nil, frag)]

      nil ->
        convert_blocks(children, parent_type, ctx)
    end
  end

  defp convert_block(%{kind: :horizontal_rule}, _parent_type, ctx) do
    case ctx.schema_map.nodes[:horizontal_rule] do
      %{type: nt} -> [NodeType.create(nt)]
      nil -> []
    end
  end

  defp convert_block(%{kind: :code_block, info: info, text: text}, _parent_type, ctx) do
    case ctx.schema_map.nodes[:code_block] do
      %{type: nt, info_attr: info_attr, info_default: info_default} ->
        attrs =
          if info_attr do
            val = if info == "", do: info_default, else: copy_if_pinned(info)
            %{info_attr => val}
          else
            nil
          end

        children = if text == "", do: [], else: [Schema.text(ctx.schema, copy_if_pinned(text))]
        frag = build_valid_fragment(nt, children, ctx)
        [NodeType.create(nt, attrs, frag)]

      nil ->
        fallback_code_block_as_paragraph(text, ctx)
    end
  end

  defp convert_block(%{kind: :table, headers: headers, rows: rows} = table, _parent_type, ctx) do
    if ctx.gfm_tables? do
      table_type = ctx.schema_map.nodes[:table].type
      row_type = ctx.schema_map.nodes[:table_row].type

      header_type =
        (ctx.schema_map.nodes[:table_header] || ctx.schema_map.nodes[:table_cell]).type

      cell_type = (ctx.schema_map.nodes[:table_cell] || ctx.schema_map.nodes[:table_header]).type

      header_row = build_table_row(headers, row_type, header_type, ctx)
      body_rows = Enum.map(rows, &build_table_row(&1, row_type, cell_type, ctx))
      frag = build_valid_fragment(table_type, [header_row | body_rows], ctx)
      [NodeType.create(table_type, nil, frag)]
    else
      fallback_table_as_paragraph(table, ctx)
    end
  end

  defp convert_block(
         %{kind: :list, list_type: :bullet, start: start, tight?: tight?, items: items},
         parent_type,
         ctx
       ) do
    if ctx.task_lists? and Enum.any?(items, &task_item?/1) do
      convert_mixed_bullet_and_task_list(items, start, tight?, parent_type, ctx)
    else
      restored = restore_task_items(items)
      convert_regular_list(:bullet, start, tight?, restored, parent_type, ctx)
    end
  end

  defp convert_block(
         %{kind: :list, list_type: list_type, start: start, tight?: tight?, items: items},
         parent_type,
         ctx
       ) do
    convert_regular_list(list_type, start, tight?, items, parent_type, ctx)
  end

  defp build_table_row(cells, row_type, cell_type, ctx) do
    cell_nodes = Enum.map(cells, &build_table_cell(&1, cell_type, ctx))
    frag = build_valid_fragment(row_type, cell_nodes, ctx)
    NodeType.create(row_type, nil, frag)
  end

  defp build_table_cell(raw_cell, cell_type, ctx) do
    inlines = InlineParser.parse(raw_cell, ctx.inline_opts)

    frag =
      if cell_type.is_textblock do
        inline_nodes = convert_inlines(inlines, [], cell_type, ctx)
        build_valid_textblock_fragment(cell_type, inline_nodes, ctx)
      else
        blocks =
          inlines
          |> build_paragraph_or_inline_nodes(ctx)
          |> fit_children_to_parent(cell_type, ctx)

        build_valid_fragment(cell_type, blocks, ctx)
      end

    NodeType.create(cell_type, nil, frag)
  end

  defp fallback_table_as_paragraph(%{headers: headers, rows: rows} = table, ctx) do
    raw =
      case Map.get(table, :raw_lines) do
        lines when is_list(lines) and lines != [] ->
          Enum.join(lines, "\n")

        _ ->
          [headers | rows]
          |> Enum.map_join("\n", &Enum.join(&1, " | "))
      end

    inlines = InlineParser.parse(raw, ctx.inline_opts)
    build_paragraph_or_inline_nodes(inlines, ctx)
  end

  defp task_item?(%{checked: checked}) when is_boolean(checked), do: true
  defp task_item?(_), do: false

  defp convert_mixed_bullet_and_task_list(items, start, tight?, parent_type, ctx) do
    items
    |> Enum.chunk_by(&task_item?/1)
    |> Enum.flat_map(fn chunk ->
      if task_item?(hd(chunk)) do
        build_task_list_node(chunk, tight?, ctx)
      else
        convert_regular_list(:bullet, start, tight?, chunk, parent_type, ctx)
      end
    end)
  end

  defp build_task_list_node(items, tight?, ctx) do
    task_list_entry = ctx.schema_map.nodes[:task_list]
    task_item_entry = ctx.schema_map.nodes[:task_item]
    item_nodes = Enum.map(items, &convert_task_item(&1, task_item_entry, ctx))
    attrs = build_list_attrs(task_list_entry, :bullet, 1, tight?)
    frag = build_valid_fragment(task_list_entry.type, item_nodes, ctx)
    [NodeType.create(task_list_entry.type, attrs, frag)]
  end

  defp convert_task_item(
         %{children: children, checked: checked},
         %{type: item_type, checked_attr: checked_attr},
         ctx
       ) do
    child_nodes = convert_blocks(children, item_type, ctx)
    frag = build_valid_fragment(item_type, child_nodes, ctx)
    attrs = if checked_attr, do: %{checked_attr => checked == true}, else: nil
    NodeType.create(item_type, attrs, frag)
  end

  defp restore_task_items(items), do: Enum.map(items, &restore_task_item/1)

  defp restore_task_item(
         %{task_prefix: prefix, children: [%{kind: :paragraph, raw: raw} = para | rest]} = item
       )
       when is_binary(prefix) do
    %{item | children: [%{para | raw: prefix <> raw} | rest]}
  end

  defp restore_task_item(item), do: item

  defp convert_regular_list(list_type, start, tight?, items, parent_type, ctx) do
    role = if list_type == :ordered, do: :ordered_list, else: :bullet_list
    list_entry = ctx.schema_map.nodes[role]
    item_entry = ctx.schema_map.nodes[:list_item]

    if list_entry && item_entry do
      item_nodes = Enum.map(items, &convert_list_item(&1, item_entry.type, ctx))
      attrs = build_list_attrs(list_entry, list_type, start, tight?)
      frag = build_valid_fragment(list_entry.type, item_nodes, ctx)
      [NodeType.create(list_entry.type, attrs, frag)]
    else
      Enum.flat_map(items, fn item ->
        convert_blocks(item.children, parent_type, ctx)
      end)
    end
  end

  defp convert_list_item(%{children: children}, item_type, ctx) do
    child_nodes = convert_blocks(children, item_type, ctx)
    frag = build_valid_fragment(item_type, child_nodes, ctx)
    NodeType.create(item_type, nil, frag)
  end

  defp build_list_attrs(list_entry, list_type, start, tight?) do
    attrs = %{}

    attrs =
      if list_type == :ordered and Map.get(list_entry, :order_attr) do
        Map.put(attrs, list_entry.order_attr, start)
      else
        attrs
      end

    attrs =
      if Map.get(list_entry, :tight_attr) do
        Map.put(attrs, list_entry.tight_attr, tight?)
      else
        attrs
      end

    if map_size(attrs) == 0, do: nil, else: attrs
  end

  defp build_paragraph_or_inline_nodes(inlines, ctx) do
    case ctx.schema_map.nodes[:paragraph] do
      %{type: nt} ->
        inline_nodes = convert_inlines(inlines, [], nt, ctx)
        frag = build_valid_textblock_fragment(nt, inline_nodes, ctx)
        [NodeType.create(nt, nil, frag)]

      nil ->
        doc_type = ctx.schema_map.nodes[:doc].type
        convert_inlines(inlines, [], doc_type, ctx)
    end
  end

  defp fallback_code_block_as_paragraph("", ctx) do
    build_paragraph_or_inline_nodes([], ctx)
  end

  defp fallback_code_block_as_paragraph(text, ctx) do
    build_paragraph_or_inline_nodes([{:code, text}], ctx)
  end

  # ── Inline AST -> ProseMirror Nodes ──────────────────────────────────

  defp convert_inlines(inlines, active_marks, parent_type, ctx) do
    inlines
    |> Enum.reduce([], fn inline, acc_rev ->
      append_inline(inline, active_marks, parent_type, ctx, acc_rev)
    end)
    |> finalize_inline_rev(ctx.schema, [])
  end

  defp append_inline({:text, ""}, _marks, _parent_type, _ctx, acc_rev), do: acc_rev

  defp append_inline({:text, str}, marks, parent_type, _ctx, acc_rev) do
    allowed = NodeType.allowed_marks(parent_type, marks)
    prepend_or_merge_text(copy_if_pinned(str), allowed, acc_rev)
  end

  defp append_inline({:soft_break}, marks, parent_type, ctx, acc_rev) do
    if ctx.softbreak_str == "" do
      acc_rev
    else
      allowed = NodeType.allowed_marks(parent_type, marks)
      prepend_or_merge_text(ctx.softbreak_str, allowed, acc_rev)
    end
  end

  defp append_inline({:hard_break}, marks, parent_type, ctx, acc_rev) do
    case ctx.schema_map.nodes[:hard_break] do
      %{type: nt} ->
        allowed = NodeType.allowed_marks(parent_type, marks)
        node = NodeType.create(nt, nil, nil, allowed)
        [node | acc_rev]

      nil ->
        allowed = NodeType.allowed_marks(parent_type, marks)
        prepend_or_merge_text("\n", allowed, acc_rev)
    end
  end

  defp append_inline({:code, ""}, _marks, _parent_type, _ctx, acc_rev), do: acc_rev

  defp append_inline({:code, str}, marks, parent_type, ctx, acc_rev) do
    next_marks = add_role_mark(marks, :code, nil, ctx)
    allowed = NodeType.allowed_marks(parent_type, next_marks)
    prepend_or_merge_text(copy_if_pinned(str), allowed, acc_rev)
  end

  defp append_inline({role, children}, marks, parent_type, ctx, acc_rev)
       when role in [:em, :strong, :strike] do
    next_marks = add_role_mark(marks, role, nil, ctx)

    Enum.reduce(children, acc_rev, fn child, inner_acc ->
      append_inline(child, next_marks, parent_type, ctx, inner_acc)
    end)
  end

  defp append_inline({:link, href, title, children}, marks, parent_type, ctx, acc_rev) do
    next_marks = add_link_mark(marks, href, title, ctx)

    Enum.reduce(children, acc_rev, fn child, inner_acc ->
      append_inline(child, next_marks, parent_type, ctx, inner_acc)
    end)
  end

  defp append_inline({:image, src, alt, title}, marks, parent_type, ctx, acc_rev) do
    case ctx.schema_map.nodes[:image] do
      %{type: nt} = entry ->
        attrs = build_image_attrs(entry, src, alt, title)
        allowed = NodeType.allowed_marks(parent_type, marks)
        [NodeType.create(nt, attrs, nil, allowed) | acc_rev]

      nil ->
        if alt != "" do
          allowed = NodeType.allowed_marks(parent_type, marks)
          prepend_or_merge_text(copy_if_pinned(alt), allowed, acc_rev)
        else
          acc_rev
        end
    end
  end

  defp add_role_mark(marks, role, attrs, ctx) do
    case ctx.schema_map.marks[role] do
      %{name: name} ->
        mark = Schema.mark(ctx.schema, name, attrs)
        Mark.add_to_set(mark, marks)

      nil ->
        marks
    end
  end

  defp add_link_mark(marks, href, title, ctx) do
    case ctx.schema_map.marks[:link] do
      %{name: name} = entry ->
        attrs = %{}

        attrs =
          if entry.href_attr,
            do: Map.put(attrs, entry.href_attr, copy_if_pinned(href)),
            else: attrs

        attrs =
          if entry.title_attr,
            do: Map.put(attrs, entry.title_attr, copy_if_pinned(title)),
            else: attrs

        mark = Schema.mark(ctx.schema, name, attrs)
        Mark.add_to_set(mark, marks)

      nil ->
        marks
    end
  end

  defp build_image_attrs(entry, src, alt, title) do
    attrs = %{}

    attrs =
      if entry.src_attr, do: Map.put(attrs, entry.src_attr, copy_if_pinned(src)), else: attrs

    attrs =
      if entry.alt_attr, do: Map.put(attrs, entry.alt_attr, copy_if_pinned(alt)), else: attrs

    if entry.title_attr,
      do: Map.put(attrs, entry.title_attr, copy_if_pinned(title)),
      else: attrs
  end

  defp prepend_or_merge_text(text, marks, [{:text_buf, prev_marks, chunks} | rest]) do
    if Mark.same_set(prev_marks, marks) do
      [{:text_buf, prev_marks, [text | chunks]} | rest]
    else
      [{:text_buf, marks, [text]}, {:text_buf, prev_marks, chunks} | rest]
    end
  end

  defp prepend_or_merge_text(text, marks, acc_rev) do
    [{:text_buf, marks, [text]} | acc_rev]
  end

  defp prepend_or_merge_inline(%Node{text: text, marks: marks}, acc_rev)
       when is_binary(text) do
    prepend_or_merge_text(text, marks || [], acc_rev)
  end

  defp prepend_or_merge_inline(node, acc_rev), do: [node | acc_rev]

  defp finalize_inline_rev([], _schema, acc), do: acc

  defp finalize_inline_rev([{:text_buf, marks, [single]} | rest], schema, acc) do
    finalize_inline_rev(rest, schema, [Schema.text(schema, single, marks) | acc])
  end

  defp finalize_inline_rev([{:text_buf, marks, chunks} | rest], schema, acc) do
    text = chunks |> Enum.reverse() |> IO.iodata_to_binary()
    finalize_inline_rev(rest, schema, [Schema.text(schema, text, marks) | acc])
  end

  defp finalize_inline_rev([node | rest], schema, acc) do
    finalize_inline_rev(rest, schema, [node | acc])
  end

  # ── ContentMatch Tree Validation & Wrapping ──────────────────────────

  defp hydrated_content_match(%NodeType{name: name, content_match: fallback_cm}, ctx) do
    case Map.get(ctx.schema_map.hydrated_types, name) do
      %NodeType{content_match: cm} -> cm
      nil -> fallback_cm
    end
  end

  defp fit_children_to_parent(children, %NodeType{} = parent_type, ctx) do
    case hydrated_content_match(parent_type, ctx) do
      nil ->
        children

      cm ->
        frag = Fragment.from_array(children)

        case ContentMatch.match_fragment(cm, frag) do
          %ContentMatch{} ->
            children

          nil ->
            wrap_mismatched_children(children, cm, ctx)
        end
    end
  end

  defp wrap_mismatched_children(children, cm, ctx) do
    {rev_nodes, _match} =
      Enum.reduce(children, {[], cm}, fn child, {acc, match} ->
        place_child_with_match(child, match, acc, ctx)
      end)

    Enum.reverse(rev_nodes)
  end

  defp place_child_with_match(child, match, acc, ctx) do
    case ContentMatch.match_type(match, child.type) do
      %ContentMatch{} = next_match ->
        {[child | acc], next_match}

      nil ->
        wrap_or_fill_child(child, match, acc, ctx)
    end
  end

  defp wrap_or_fill_child(child, match, acc, ctx) do
    canonical_nodes = ctx.schema.nodes

    case ContentMatch.find_wrapping(match, child.type) do
      [wrapper | rest_wrappers] ->
        wrapped = wrap_in_chain(child, [wrapper | rest_wrappers], canonical_nodes)
        next_match = ContentMatch.match_type(match, wrapped.type) || match
        {[wrapped | acc], next_match}

      _ ->
        case ContentMatch.fill_before(match, Fragment.from_array([child])) do
          %Fragment{content: fill_nodes} when fill_nodes != [] ->
            canonical_fill = Enum.map(fill_nodes, &canonicalize_node_types(&1, canonical_nodes))

            next_match =
              Enum.reduce(canonical_fill ++ [child], match, fn n, m ->
                ContentMatch.match_type(m, n.type) || m
              end)

            {[child | Enum.reverse(canonical_fill)] ++ acc, next_match}

          _ ->
            {acc, match}
        end
    end
  end

  defp wrap_in_chain(node, [single], canonical_nodes) do
    NodeType.create(Map.fetch!(canonical_nodes, single.name), nil, [node])
  end

  defp wrap_in_chain(node, [outer | rest], canonical_nodes) do
    inner = wrap_in_chain(node, rest, canonical_nodes)
    NodeType.create(Map.fetch!(canonical_nodes, outer.name), nil, [inner])
  end

  defp build_valid_textblock_fragment(%NodeType{} = nt, children, ctx) do
    case hydrated_content_match(nt, ctx) do
      nil ->
        build_valid_fragment(nt, children, ctx)

      cm ->
        frag = Fragment.from_array(children)

        case ContentMatch.match_fragment(cm, frag) do
          %ContentMatch{} ->
            build_valid_fragment(nt, children, ctx)

          nil ->
            filtered = degrade_invalid_inlines(cm, children, nt, ctx)
            build_valid_fragment(nt, filtered, ctx)
        end
    end
  end

  defp degrade_invalid_inlines(cm, children, parent_type, ctx) do
    {rev_kept, _match} =
      Enum.reduce(children, {[], cm}, fn child, {acc_rev, match} ->
        fit_inline_child(child, match, parent_type, ctx, acc_rev)
      end)

    finalize_inline_rev(rev_kept, ctx.schema, [])
  end

  defp fit_inline_child(child, match, parent_type, ctx, acc_rev) do
    case ContentMatch.match_type(match, child.type) do
      %ContentMatch{} = next_match ->
        {prepend_or_merge_inline(child, acc_rev), next_match}

      nil ->
        degrade_disallowed_inline(child, match, parent_type, ctx, acc_rev)
    end
  end

  defp degrade_disallowed_inline(child, match, parent_type, ctx, acc_rev) do
    text_str = fallback_inline_text(child, ctx)

    if text_str == "" do
      {acc_rev, match}
    else
      allowed = NodeType.allowed_marks(parent_type, child.marks || [])
      place_fallback_text_node(text_str, allowed, match, ctx.schema, acc_rev)
    end
  end

  defp place_fallback_text_node(text_str, marks, match, schema, [
         {:text_buf, prev_marks, chunks} | rest
       ]) do
    if Mark.same_set(prev_marks, marks) do
      {[{:text_buf, prev_marks, [text_str | chunks]} | rest], match}
    else
      try_append_text_node(text_str, marks, match, schema, [
        {:text_buf, prev_marks, chunks} | rest
      ])
    end
  end

  defp place_fallback_text_node(text_str, marks, match, schema, acc_rev) do
    try_append_text_node(text_str, marks, match, schema, acc_rev)
  end

  defp try_append_text_node(text_str, marks, match, schema, acc_rev) do
    case Map.get(schema.nodes, "text") do
      %NodeType{} = text_type ->
        case ContentMatch.match_type(match, text_type) do
          %ContentMatch{} = next_match ->
            {prepend_or_merge_text(text_str, marks, acc_rev), next_match}

          nil ->
            {acc_rev, match}
        end

      nil ->
        {acc_rev, match}
    end
  end

  defp fallback_inline_text(child, ctx) do
    image_name = get_in(ctx.schema_map.nodes, [:image, :name])
    hb_name = get_in(ctx.schema_map.nodes, [:hard_break, :name])

    cond do
      Node.is_text(child) ->
        child.text || ""

      child.type.name == image_name ->
        (child.attrs || %{})["alt"] || ""

      child.type.name == hb_name ->
        " "

      Node.is_leaf(child) ->
        case NodeType.leaf_text(child.type) do
          fun when is_function(fun, 1) -> fun.(child)
          str when is_binary(str) -> str
          _ -> ""
        end

      true ->
        ""
    end
  end

  defp build_valid_fragment(%NodeType{} = nt, children, ctx) do
    case hydrated_content_match(nt, ctx) do
      nil ->
        Fragment.from_array(children)

      cm ->
        frag = Fragment.from_array(children)
        canonical_nodes = ctx.schema.nodes

        case ContentMatch.match_fragment(cm, frag) do
          %ContentMatch{valid_end: true} ->
            frag

          %ContentMatch{} = matched ->
            case ContentMatch.fill_before(matched, Fragment.empty(), true) do
              nil ->
                frag

              filled ->
                Fragment.append(frag, canonicalize_fragment_types(filled, canonical_nodes))
            end

          nil ->
            fill_invalid_fragment(cm, frag, canonical_nodes)
        end
    end
  end

  defp fill_invalid_fragment(cm, frag, canonical_nodes) do
    case ContentMatch.fill_before(cm, frag, true) do
      nil ->
        case ContentMatch.fill_before(cm, Fragment.empty(), true) do
          nil -> frag
          filled -> canonicalize_fragment_types(filled, canonical_nodes)
        end

      filled ->
        Fragment.append(canonicalize_fragment_types(filled, canonical_nodes), frag)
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

  defp copy_if_pinned(bin) when is_binary(bin) do
    ref_size = :binary.referenced_byte_size(bin)

    if ref_size > 64 and ref_size > byte_size(bin) * 2 do
      :binary.copy(bin)
    else
      bin
    end
  end

  defp copy_if_pinned(other), do: other

  defp clamp_level(level) when is_integer(level) and level < 1, do: 1
  defp clamp_level(level) when is_integer(level) and level > 6, do: 6
  defp clamp_level(level) when is_integer(level), do: level
  defp clamp_level(_), do: 1
end
