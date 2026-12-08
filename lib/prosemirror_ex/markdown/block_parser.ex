defmodule ProsemirrorEx.Markdown.BlockParser do
  @moduledoc """
  Zero-dependency, linear-time CommonMark block-level parser.

  Produces a pure block AST using an explicit container stack bounded by
  `:max_nesting` (default `100`) and O(1) reversed-list accumulation.
  """

  alias ProsemirrorEx.Markdown.InlineParser

  @default_max_nesting 100

  @type block_node ::
          %{kind: :doc, children: [block_node()]}
          | %{kind: :paragraph, raw: String.t()}
          | %{kind: :heading, level: 1..6, raw: String.t()}
          | %{kind: :blockquote, children: [block_node()]}
          | %{kind: :horizontal_rule}
          | %{kind: :code_block, info: String.t(), text: String.t()}
          | %{
              kind: :table,
              headers: [String.t()],
              alignments: [:left | :center | :right | nil],
              rows: [[String.t()]],
              raw_lines: [String.t()]
            }
          | %{
              kind: :list,
              list_type: :bullet | :ordered,
              start: pos_integer(),
              tight?: boolean(),
              items: [list_item_node()]
            }

  @type list_item_node :: %{
          required(:kind) => :list_item,
          required(:children) => [block_node()],
          required(:has_internal_blank?) => boolean(),
          optional(:checked) => boolean(),
          optional(:task_prefix) => String.t()
        }

  @doc """
  Parses a Markdown string into a block AST rooted at `:doc`.
  """
  @spec parse(String.t(), keyword()) :: block_node()
  def parse(markdown, opts \\ []) when is_binary(markdown) and is_list(opts) do
    cfg = %{
      max_nesting: Keyword.get(opts, :max_nesting, @default_max_nesting),
      gfm_tables?: Keyword.get(opts, :gfm_tables, true) != false,
      task_lists?: Keyword.get(opts, :task_lists, true) != false
    }

    lines =
      markdown
      |> normalize_input()
      |> String.split("\n")
      |> Enum.map(&copy_if_pinned/1)

    initial_stack = [%{kind: :document, children_rev: []}]

    final_stack =
      Enum.reduce(lines, initial_stack, fn line, stack ->
        process_line(line, stack, cfg)
      end)

    [doc_frame] = final_stack |> Enum.reverse() |> close_frames_to(1)
    %{kind: :doc, children: Enum.reverse(doc_frame.children_rev)}
  end

  defp normalize_input(str) do
    str
    |> String.replace("\r\n", "\n")
    |> String.replace("\r", "\n")
    |> String.replace("\x00", "\uFFFD")
  end

  # ── Per-Line Processing (3-Phase CommonMark) ─────────────────────────

  defp process_line(line, stack, cfg) do
    {matched_rev, unmatched, rest, col, consumed?} = match_open_blocks(stack, line, 0, [])

    if consumed? do
      close_unmatched_and_rejoin(matched_rev, unmatched)
    else
      handle_unconsumed_line(matched_rev, unmatched, rest, col, cfg)
    end
  end

  defp handle_unconsumed_line(matched_rev, unmatched, rest, col, cfg) do
    {indent, after_ws, after_col} = measure_indent(rest, col)

    if after_ws == "" do
      handle_blank_line(matched_rev, unmatched)
    else
      step_open_starts(
        matched_rev,
        unmatched,
        rest,
        col,
        indent,
        after_ws,
        after_col,
        cfg
      )
    end
  end

  defp handle_blank_line(matched_rev, unmatched) do
    # Blank line closes any open paragraph/code_block in unmatched,
    # keeping matched containers open and marking open list_item if needed.
    closed_rev = close_all_into_matched(unmatched, matched_rev)
    mark_blank_on_tip(closed_rev)
  end

  defp mark_blank_on_tip([%{kind: :list_item} = item | rest]) do
    Enum.reverse([%{item | ended_with_blank?: true} | rest])
  end

  defp mark_blank_on_tip(stack_rev), do: Enum.reverse(stack_rev)

  defp close_unmatched_and_rejoin(matched_rev, unmatched) do
    unmatched
    |> close_all_into_matched(matched_rev)
    |> Enum.reverse()
  end

  # ── Phase 1: Match Existing Containers ───────────────────────────────

  defp match_open_blocks([], rest, col, matched_rev) do
    {matched_rev, [], rest, col, false}
  end

  defp match_open_blocks([%{kind: :document} = frame | tail], rest, col, matched_rev) do
    match_open_blocks(tail, rest, col, [frame | matched_rev])
  end

  defp match_open_blocks([%{kind: :blockquote} = frame | tail], rest, col, matched_rev) do
    {indent, after_ws, after_col} = measure_indent(rest, col)

    case after_ws do
      ">" <> inner when indent <= 3 ->
        {next_rest, next_col} = consume_optional_space(inner, after_col + 1)
        match_open_blocks(tail, next_rest, next_col, [frame | matched_rev])

      _ ->
        {matched_rev, [frame | tail], rest, col, false}
    end
  end

  defp match_open_blocks([%{kind: :list} = list | tail], rest, col, matched_rev) do
    match_open_blocks(tail, rest, col, [list | matched_rev])
  end

  defp match_open_blocks([%{kind: :list_item} = item | tail], rest, col, matched_rev) do
    {indent, after_ws, _} = measure_indent(rest, col)

    cond do
      after_ws == "" ->
        {next_rest, next_col} = advance_columns(rest, col, item.content_offset)
        match_open_blocks(tail, next_rest, next_col, [item | matched_rev])

      indent >= item.content_offset ->
        {next_rest, next_col} = advance_columns(rest, col, item.content_offset)
        match_open_blocks(tail, next_rest, next_col, [item | matched_rev])

      true ->
        # Pop the parent :list out of matched_rev into unmatched so sibling markers can detect it
        case matched_rev do
          [%{kind: :list} = list | outer_rev] ->
            {outer_rev, [list, item | tail], rest, col, false}

          _ ->
            {matched_rev, [item | tail], rest, col, false}
        end
    end
  end

  defp match_open_blocks(
         [%{kind: :code_block, mode: :fenced} = cb | tail],
         rest,
         col,
         matched_rev
       ) do
    {indent, after_ws, _} = measure_indent(rest, col)

    if indent <= 3 and closing_fence?(after_ws, cb.fence_char, cb.fence_len) do
      # Close this fenced code block directly into its parent
      [parent | outer_rev] = matched_rev
      new_parent = finalize_frame(cb, parent)
      {[new_parent | outer_rev], tail, "", col, true}
    else
      stripped = strip_up_to_spaces(rest, col, cb.fence_indent)
      updated_cb = %{cb | lines_rev: [stripped | cb.lines_rev]}
      {[updated_cb | matched_rev], tail, "", col, true}
    end
  end

  defp match_open_blocks(
         [%{kind: :code_block, mode: :indented} = cb | tail],
         rest,
         col,
         matched_rev
       ) do
    {indent, after_ws, _} = measure_indent(rest, col)

    cond do
      after_ws == "" ->
        stripped = strip_up_to_spaces(rest, col, 4)
        updated_cb = %{cb | lines_rev: [stripped | cb.lines_rev]}
        {[updated_cb | matched_rev], tail, "", col, true}

      indent >= 4 ->
        {stripped, _} = advance_columns(rest, col, 4)
        updated_cb = %{cb | lines_rev: [stripped | cb.lines_rev]}
        {[updated_cb | matched_rev], tail, "", col, true}

      true ->
        {matched_rev, [cb | tail], rest, col, false}
    end
  end

  defp match_open_blocks([%{kind: :table} = table | tail], rest, col, matched_rev) do
    {indent, after_ws, after_col} = measure_indent(rest, col)

    if after_ws == "" or table_interrupted?(indent, after_ws, after_col) do
      {matched_rev, [table | tail], rest, col, false}
    else
      cells = rest |> parse_table_row() |> normalize_table_row(table.col_count)
      raw_line = rest |> trim_leading_spaces_and_tabs() |> copy_if_pinned()

      updated_table = %{
        table
        | rows_rev: [cells | table.rows_rev],
          raw_lines_rev: [raw_line | table.raw_lines_rev]
      }

      {[updated_table | matched_rev], tail, "", col, true}
    end
  end

  defp match_open_blocks([%{kind: :paragraph} = para | tail], rest, col, matched_rev) do
    {matched_rev, [para | tail], rest, col, false}
  end

  # ── Phase 2: Open New Blocks ─────────────────────────────────────────

  defp step_open_starts(
         matched_rev,
         unmatched,
         rest,
         col,
         indent,
         after_ws,
         after_col,
         cfg
       ) do
    depth = length(matched_rev)

    cond do
      depth >= cfg.max_nesting ->
        finish_as_paragraph(matched_rev, unmatched, rest)

      indent <= 3 ->
        try_block_starters(
          matched_rev,
          unmatched,
          rest,
          indent,
          after_ws,
          after_col,
          cfg
        )

      true ->
        try_indented_code_or_para(matched_rev, unmatched, rest, col, indent, cfg)
    end
  end

  defp try_block_starters(
         matched_rev,
         unmatched,
         rest,
         indent,
         after_ws,
         after_col,
         cfg
       ) do
    with :no_match <- try_blockquote(matched_rev, unmatched, after_ws, after_col, cfg),
         :no_match <- try_atx_heading(matched_rev, unmatched, after_ws),
         :no_match <- try_fenced_code(matched_rev, unmatched, indent, after_ws),
         :no_match <- try_setext_heading(matched_rev, unmatched, after_ws),
         :no_match <- try_horizontal_rule(matched_rev, unmatched, after_ws),
         :no_match <- try_table_delimiter(matched_rev, unmatched, after_ws, cfg),
         :no_match <-
           try_list_marker(matched_rev, unmatched, indent, after_ws, after_col, cfg) do
      finish_as_paragraph(matched_rev, unmatched, rest)
    else
      {:matched, stack} ->
        stack

      {:continue, next_matched, next_rest, next_col} ->
        {next_indent, next_after_ws, next_after_col} = measure_indent(next_rest, next_col)

        if next_after_ws == "" do
          Enum.reverse(next_matched)
        else
          step_open_starts(
            next_matched,
            [],
            next_rest,
            next_col,
            next_indent,
            next_after_ws,
            next_after_col,
            cfg
          )
        end
    end
  end

  defp try_blockquote(matched_rev, unmatched, ">" <> inner, after_col, cfg) do
    if length(matched_rev) < cfg.max_nesting do
      closed_rev = close_all_into_matched(unmatched, matched_rev)
      {next_rest, next_col} = consume_optional_space(inner, after_col + 1)
      {:continue, [%{kind: :blockquote, children_rev: []} | closed_rev], next_rest, next_col}
    else
      :no_match
    end
  end

  defp try_blockquote(_matched_rev, _unmatched, _after_ws, _after_col, _cfg),
    do: :no_match

  defp try_atx_heading(matched_rev, unmatched, "#" <> _ = after_ws) do
    case parse_atx_heading(after_ws) do
      {:ok, level, raw} ->
        [parent | rest_rev] = close_all_into_matched(unmatched, matched_rev)
        new_parent = add_child_node(parent, %{kind: :heading, level: level, raw: raw})
        {:matched, Enum.reverse([new_parent | rest_rev])}

      :error ->
        :no_match
    end
  end

  defp try_atx_heading(_matched_rev, _unmatched, _after_ws), do: :no_match

  defp try_fenced_code(matched_rev, unmatched, indent, after_ws) do
    case parse_opening_fence(after_ws) do
      {:ok, fence_char, fence_len, info} ->
        closed_rev = close_all_into_matched(unmatched, matched_rev)

        frame = %{
          kind: :code_block,
          mode: :fenced,
          fence_char: fence_char,
          fence_len: fence_len,
          fence_indent: indent,
          info: info,
          lines_rev: []
        }

        {:matched, Enum.reverse([frame | closed_rev])}

      :error ->
        :no_match
    end
  end

  defp try_setext_heading(matched_rev, [%{kind: :paragraph} = para], after_ws) do
    case parse_setext_underline(after_ws) do
      {:ok, level} ->
        raw = para.lines_rev |> Enum.reverse() |> Enum.join("\n")
        [parent | rest_rev] = matched_rev
        new_parent = add_child_node(parent, %{kind: :heading, level: level, raw: raw})
        {:matched, Enum.reverse([new_parent | rest_rev])}

      :error ->
        :no_match
    end
  end

  defp try_setext_heading(_matched_rev, _unmatched, _after_ws), do: :no_match

  defp try_horizontal_rule(matched_rev, unmatched, after_ws) do
    if horizontal_rule?(after_ws) do
      [parent | rest_rev] = close_all_into_matched(unmatched, matched_rev)
      new_parent = add_child_node(parent, %{kind: :horizontal_rule})
      {:matched, Enum.reverse([new_parent | rest_rev])}
    else
      :no_match
    end
  end

  defp try_table_delimiter(
         matched_rev,
         [%{kind: :paragraph, lines_rev: [header_line]}],
         after_ws,
         %{gfm_tables?: true}
       ) do
    with {:ok, alignments} <- parse_table_delimiter_row(after_ws),
         headers = parse_table_row(header_line),
         true <- length(headers) == length(alignments) do
      table_frame = %{
        kind: :table,
        headers: headers,
        alignments: alignments,
        col_count: length(alignments),
        rows_rev: [],
        raw_lines_rev: [copy_if_pinned(after_ws), copy_if_pinned(header_line)]
      }

      {:matched, Enum.reverse([table_frame | matched_rev])}
    else
      _ -> :no_match
    end
  end

  defp try_table_delimiter(_matched_rev, _unmatched, _after_ws, _cfg), do: :no_match

  defp try_list_marker(matched_rev, unmatched, indent, after_ws, after_col, cfg) do
    case parse_list_marker(after_ws, after_col, indent) do
      {:ok, spec, rest_after_marker, next_col, empty_after?} ->
        if list_marker_allowed?(unmatched, spec, empty_after?) and
             length(matched_rev) + 1 < cfg.max_nesting do
          {next_matched_rev, item} = open_list_and_item(matched_rev, unmatched, spec, cfg)
          {:continue, [item | next_matched_rev], rest_after_marker, next_col}
        else
          :no_match
        end

      :error ->
        :no_match
    end
  end

  defp list_marker_allowed?(
         [%{kind: :list, list_type: lt, delimiter: delim} | _],
         %{list_type: lt, delimiter: delim},
         _empty_after?
       ) do
    true
  end

  defp list_marker_allowed?(unmatched, spec, empty_after?) do
    if ends_with_paragraph?(unmatched) do
      not empty_after? and (spec.list_type == :bullet or spec.start == 1)
    else
      true
    end
  end

  defp open_list_and_item(matched_rev, unmatched, spec, cfg) do
    {list_frame, outer_rev} =
      case unmatched do
        [%{kind: :list, list_type: lt, delimiter: delim} = existing_list | rest_unmatched]
        when lt == spec.list_type and delim == spec.delimiter ->
          [closed_list | outer] =
            close_all_into_matched(rest_unmatched, [existing_list | matched_rev])

          tight? = closed_list.tight? and not closed_list.last_ended_with_blank?
          {%{closed_list | tight?: tight?, last_ended_with_blank?: false}, outer}

        _ ->
          closed_rev = close_all_into_matched(unmatched, matched_rev)

          new_list = %{
            kind: :list,
            list_type: spec.list_type,
            delimiter: spec.delimiter,
            start: spec.start,
            tight?: true,
            task_lists?: cfg.task_lists?,
            children_rev: [],
            last_ended_with_blank?: false
          }

          {new_list, closed_rev}
      end

    item = %{
      kind: :list_item,
      content_offset: spec.content_offset,
      children_rev: [],
      ended_with_blank?: false,
      has_internal_blank?: false
    }

    {[list_frame | outer_rev], item}
  end

  defp try_indented_code_or_para(matched_rev, unmatched, rest, col, _indent, _cfg) do
    if ends_with_paragraph?(unmatched) do
      finish_as_paragraph(matched_rev, unmatched, rest)
    else
      closed_rev = close_all_into_matched(unmatched, matched_rev)
      {code_rest, _} = advance_columns(rest, col, 4)

      frame = %{
        kind: :code_block,
        mode: :indented,
        fence_char: nil,
        fence_len: 0,
        fence_indent: 4,
        info: "",
        lines_rev: [code_rest]
      }

      Enum.reverse([frame | closed_rev])
    end
  end

  # ── Phase 3: Paragraph / Lazy Continuation ───────────────────────────

  defp finish_as_paragraph(matched_rev, unmatched, rest) do
    trimmed = trim_leading_spaces_and_tabs(rest)

    if ends_with_paragraph?(unmatched) do
      # Lazy continuation: keep unmatched containers open and append to paragraph
      [para | rev_prefix] = Enum.reverse(unmatched) ++ matched_rev
      updated_para = %{para | lines_rev: [trimmed | para.lines_rev]}
      Enum.reverse([updated_para | rev_prefix])
    else
      closed_rev = close_all_into_matched(unmatched, matched_rev)
      para = %{kind: :paragraph, lines_rev: [trimmed]}
      Enum.reverse([para | closed_rev])
    end
  end

  defp ends_with_paragraph?([]), do: false

  defp ends_with_paragraph?(list) do
    case List.last(list) do
      %{kind: :paragraph} -> true
      _ -> false
    end
  end

  # ── Stack Closing & Frame Finalization ───────────────────────────────

  defp close_all_into_matched([], matched_rev), do: matched_rev

  defp close_all_into_matched(unmatched, matched_rev) do
    stack_rev = Enum.reverse(unmatched) ++ matched_rev
    close_frames_to(stack_rev, length(matched_rev))
  end

  defp close_frames_to(stack_rev, target_len) when length(stack_rev) <= target_len do
    stack_rev
  end

  defp close_frames_to([top, parent | rest], target_len) do
    updated_parent = finalize_frame(top, parent)
    close_frames_to([updated_parent | rest], target_len)
  end

  defp finalize_frame(%{kind: :paragraph, lines_rev: lines_rev}, parent) do
    raw = lines_rev |> Enum.reverse() |> Enum.join("\n") |> copy_if_pinned()
    add_child_node(parent, %{kind: :paragraph, raw: raw})
  end

  defp finalize_frame(%{kind: :code_block, mode: :fenced} = cb, parent) do
    text = cb.lines_rev |> Enum.reverse() |> Enum.join("\n") |> copy_if_pinned()
    add_child_node(parent, %{kind: :code_block, info: copy_if_pinned(cb.info), text: text})
  end

  defp finalize_frame(%{kind: :code_block, mode: :indented} = cb, parent) do
    had_trailing_blank? =
      case cb.lines_rev do
        [last_line | _] -> trim_leading_spaces_and_tabs(last_line) == ""
        [] -> false
      end

    lines =
      cb.lines_rev
      |> Enum.reverse()
      |> trim_blank_edges()

    text = lines |> Enum.join("\n") |> copy_if_pinned()
    parent = add_child_node(parent, %{kind: :code_block, info: "", text: text})

    case parent do
      %{kind: :list_item} when had_trailing_blank? ->
        %{parent | ended_with_blank?: true}

      _ ->
        parent
    end
  end

  defp finalize_frame(%{kind: :table} = table, parent) do
    table_node = %{
      kind: :table,
      headers: table.headers,
      alignments: table.alignments,
      rows: Enum.reverse(table.rows_rev),
      raw_lines: Enum.reverse(table.raw_lines_rev)
    }

    add_child_node(parent, table_node)
  end

  defp finalize_frame(%{kind: :blockquote, children_rev: children_rev}, parent) do
    add_child_node(parent, %{kind: :blockquote, children: Enum.reverse(children_rev)})
  end

  defp finalize_frame(%{kind: :list_item} = item, %{kind: :list} = list) do
    item_node = %{
      kind: :list_item,
      children: Enum.reverse(item.children_rev),
      has_internal_blank?: item.has_internal_blank?
    }

    last_blank? = item.ended_with_blank?

    %{
      list
      | children_rev: [item_node | list.children_rev],
        last_ended_with_blank?: last_blank?
    }
  end

  defp finalize_frame(%{kind: :list} = list, parent) do
    items =
      list.children_rev
      |> Enum.reverse()
      |> maybe_tag_task_items(list.list_type, list.task_lists?)

    tight? = list.tight? and not Enum.any?(items, & &1.has_internal_blank?)

    list_node = %{
      kind: :list,
      list_type: list.list_type,
      start: list.start,
      tight?: tight?,
      items: items
    }

    parent = add_child_node(parent, list_node)

    case parent do
      %{kind: :list_item} ->
        %{parent | ended_with_blank?: list.last_ended_with_blank?}

      _ ->
        parent
    end
  end

  defp maybe_tag_task_items(items, :bullet, true) do
    Enum.map(items, &tag_task_item/1)
  end

  defp maybe_tag_task_items(items, _list_type, _task_lists?), do: items

  defp tag_task_item(%{children: [%{kind: :paragraph, raw: raw} = para | rest]} = item) do
    case parse_task_checkbox(raw) do
      {:ok, checked, prefix, remaining} ->
        updated_para = %{para | raw: copy_if_pinned(remaining)}

        item
        |> Map.put(:children, [updated_para | rest])
        |> Map.put(:checked, checked)
        |> Map.put(:task_prefix, prefix)

      :none ->
        item
    end
  end

  defp tag_task_item(item), do: item

  defp parse_task_checkbox(<<"[ ] ", rest::binary>>), do: {:ok, false, "[ ] ", rest}
  defp parse_task_checkbox(<<"[x] ", rest::binary>>), do: {:ok, true, "[x] ", rest}
  defp parse_task_checkbox(<<"[X] ", rest::binary>>), do: {:ok, true, "[X] ", rest}
  defp parse_task_checkbox(<<"[ ]\t", rest::binary>>), do: {:ok, false, "[ ]\t", rest}
  defp parse_task_checkbox(<<"[x]\t", rest::binary>>), do: {:ok, true, "[x]\t", rest}
  defp parse_task_checkbox(<<"[X]\t", rest::binary>>), do: {:ok, true, "[X]\t", rest}
  defp parse_task_checkbox(<<"[ ]\n", rest::binary>>), do: {:ok, false, "[ ]\n", rest}
  defp parse_task_checkbox(<<"[x]\n", rest::binary>>), do: {:ok, true, "[x]\n", rest}
  defp parse_task_checkbox(<<"[X]\n", rest::binary>>), do: {:ok, true, "[X]\n", rest}
  defp parse_task_checkbox("[ ]"), do: {:ok, false, "[ ]", ""}
  defp parse_task_checkbox("[x]"), do: {:ok, true, "[x]", ""}
  defp parse_task_checkbox("[X]"), do: {:ok, true, "[X]", ""}
  defp parse_task_checkbox(_), do: :none

  defp add_child_node(%{kind: :list_item} = item, child) do
    has_internal? =
      item.has_internal_blank? or (item.ended_with_blank? and item.children_rev != [])

    %{
      item
      | children_rev: [child | item.children_rev],
        ended_with_blank?: false,
        has_internal_blank?: has_internal?
    }
  end

  defp add_child_node(parent, child) do
    %{parent | children_rev: [child | parent.children_rev]}
  end

  # ── Block Syntax Scanners ────────────────────────────────────────────

  defp parse_atx_heading(str) do
    {hashes, rest} = take_run(str, ?#, 0)

    if hashes in 1..6 and (rest == "" or starts_with_ws?(rest)) do
      raw =
        rest
        |> trim_leading_spaces_and_tabs()
        |> strip_atx_closing_hashes()
        |> trim_trailing_spaces_and_tabs()
        |> copy_if_pinned()

      {:ok, hashes, raw}
    else
      :error
    end
  end

  defp strip_atx_closing_hashes(str) do
    trimmed = trim_trailing_spaces_and_tabs(str)

    if String.ends_with?(trimmed, "#") do
      without_hashes = String.trim_trailing(trimmed, "#")

      if without_hashes == "" or String.ends_with?(without_hashes, " ") or
           String.ends_with?(without_hashes, "\t") do
        trim_trailing_spaces_and_tabs(without_hashes)
      else
        trimmed
      end
    else
      trimmed
    end
  end

  defp parse_opening_fence("`" <> _ = str) do
    {len, rest} = take_run(str, ?`, 0)

    if len >= 3 and not String.contains?(rest, "`") do
      {:ok, "`", len, normalize_info_string(rest)}
    else
      :error
    end
  end

  defp parse_opening_fence("~" <> _ = str) do
    {len, rest} = take_run(str, ?~, 0)

    if len >= 3 do
      {:ok, "~", len, normalize_info_string(rest)}
    else
      :error
    end
  end

  defp parse_opening_fence(_), do: :error

  defp normalize_info_string(raw) do
    trimmed = raw |> trim_leading_spaces_and_tabs() |> trim_trailing_spaces_and_tabs()

    case String.split(trimmed, ~r/[ \t]+/, parts: 2) do
      [first | _] when first != "" ->
        first |> InlineParser.unescape_and_decode() |> copy_if_pinned()

      _ ->
        ""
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

  defp closing_fence?(str, fence_char, min_len) do
    ch = :binary.at(fence_char, 0)
    {len, rest} = take_run(str, ch, 0)
    len >= min_len and trim_leading_spaces_and_tabs(rest) == ""
  end

  defp parse_setext_underline("=" <> _ = str) do
    {_len, rest} = take_run(str, ?=, 0)
    if trim_leading_spaces_and_tabs(rest) == "", do: {:ok, 1}, else: :error
  end

  defp parse_setext_underline("-" <> _ = str) do
    {_len, rest} = take_run(str, ?-, 0)
    if trim_leading_spaces_and_tabs(rest) == "", do: {:ok, 2}, else: :error
  end

  defp parse_setext_underline(_), do: :error

  defp horizontal_rule?(<<ch, _::binary>> = str) when ch in [?*, ?-, ?_] do
    check_hr(str, ch, 0)
  end

  defp horizontal_rule?(_), do: false

  defp check_hr("", _target, count), do: count >= 3
  defp check_hr(<<ch, rest::binary>>, ch, count), do: check_hr(rest, ch, count + 1)

  defp check_hr(<<ws, rest::binary>>, target, count) when ws in [?\s, ?\t],
    do: check_hr(rest, target, count)

  defp check_hr(_, _target, _count), do: false

  defp parse_list_marker(<<ch, rest::binary>>, after_col, indent)
       when ch in [?-, ?+, ?*] do
    if rest == "" or starts_with_ws?(rest) do
      finish_list_marker(:bullet, <<ch>>, 1, 1, rest, after_col + 1, indent)
    else
      :error
    end
  end

  defp parse_list_marker(<<d, _::binary>> = str, after_col, indent)
       when d in ?0..?9 do
    {digits, after_digits} = take_digits(str, [])
    digit_len = byte_size(digits)

    with true <- digit_len in 1..9,
         <<delim, rest::binary>> when delim in [?., ?)] <- after_digits,
         true <- rest == "" or starts_with_ws?(rest) do
      start_num = String.to_integer(digits)

      finish_list_marker(
        :ordered,
        <<delim>>,
        start_num,
        digit_len + 1,
        rest,
        after_col + digit_len + 1,
        indent
      )
    else
      _ -> :error
    end
  end

  defp parse_list_marker(_, _, _), do: :error

  defp finish_list_marker(list_type, delim, start, marker_len, rest, col, indent) do
    {spaces, after_ws, _} = measure_indent(rest, col)
    empty_after? = after_ws == ""

    cond do
      empty_after? or spaces >= 5 ->
        {next_rest, next_col} = advance_columns(rest, col, 1)

        spec = %{
          list_type: list_type,
          delimiter: delim,
          start: start,
          content_offset: indent + marker_len + 1
        }

        {:ok, spec, next_rest, next_col, empty_after?}

      spaces >= 1 ->
        {next_rest, next_col} = advance_columns(rest, col, spaces)

        spec = %{
          list_type: list_type,
          delimiter: delim,
          start: start,
          content_offset: indent + marker_len + spaces
        }

        {:ok, spec, next_rest, next_col, false}

      true ->
        :error
    end
  end

  # ── GFM Table Scanners ───────────────────────────────────────────────

  defp table_interrupted?(indent, _after_ws, _after_col) when indent > 3, do: false

  defp table_interrupted?(indent, after_ws, after_col) do
    match?(">" <> _, after_ws) or
      match?({:ok, _, _}, parse_atx_heading(after_ws)) or
      match?({:ok, _, _, _}, parse_opening_fence(after_ws)) or
      horizontal_rule?(after_ws) or
      list_interrupts_table?(after_ws, after_col, indent)
  end

  defp list_interrupts_table?(after_ws, after_col, indent) do
    case parse_list_marker(after_ws, after_col, indent) do
      {:ok, spec, _rest, _col, empty_after?} ->
        not empty_after? and (spec.list_type == :bullet or spec.start == 1)

      :error ->
        false
    end
  end

  defp parse_table_delimiter_row(str) do
    if delimiter_line_shape?(str, false, false) do
      inner =
        str
        |> trim_leading_spaces_and_tabs()
        |> trim_trailing_spaces_and_tabs()
        |> strip_leading_pipe()
        |> strip_trailing_pipe()

      inner
      |> String.split("|")
      |> parse_delimiter_cells([])
    else
      :error
    end
  end

  defp delimiter_line_shape?("", saw_pipe?, saw_dash?), do: saw_pipe? and saw_dash?

  defp delimiter_line_shape?(<<?|, rest::binary>>, _saw_pipe?, saw_dash?),
    do: delimiter_line_shape?(rest, true, saw_dash?)

  defp delimiter_line_shape?(<<?-, rest::binary>>, saw_pipe?, _saw_dash?),
    do: delimiter_line_shape?(rest, saw_pipe?, true)

  defp delimiter_line_shape?(<<ch, rest::binary>>, saw_pipe?, saw_dash?)
       when ch in [?:, ?\s, ?\t],
       do: delimiter_line_shape?(rest, saw_pipe?, saw_dash?)

  defp delimiter_line_shape?(_, _saw_pipe?, _saw_dash?), do: false

  defp parse_delimiter_cells([], []), do: :error
  defp parse_delimiter_cells([], acc), do: {:ok, Enum.reverse(acc)}

  defp parse_delimiter_cells([raw_cell | rest], acc) do
    case parse_delimiter_cell(raw_cell) do
      {:ok, align} -> parse_delimiter_cells(rest, [align | acc])
      :error -> :error
    end
  end

  defp parse_delimiter_cell(raw_cell) do
    trimmed = raw_cell |> trim_leading_spaces_and_tabs() |> trim_trailing_spaces_and_tabs()

    case trimmed do
      ":" <> rest -> parse_delimiter_dashes(rest, true)
      rest -> parse_delimiter_dashes(rest, false)
    end
  end

  defp parse_delimiter_dashes(str, left_colon?) do
    {dashes, rest} = take_run(str, ?-, 0)

    cond do
      dashes == 0 -> :error
      rest == "" -> {:ok, if(left_colon?, do: :left, else: nil)}
      rest == ":" -> {:ok, if(left_colon?, do: :center, else: :right)}
      true -> :error
    end
  end

  defp parse_table_row(line) do
    line
    |> trim_leading_spaces_and_tabs()
    |> trim_trailing_spaces_and_tabs()
    |> strip_leading_pipe()
    |> strip_trailing_unescaped_pipe()
    |> split_table_cells()
  end

  defp strip_leading_pipe("|" <> rest), do: rest
  defp strip_leading_pipe(str), do: str

  defp strip_trailing_pipe(""), do: ""

  defp strip_trailing_pipe(str) do
    last_idx = byte_size(str) - 1
    if :binary.at(str, last_idx) == ?|, do: binary_part(str, 0, last_idx), else: str
  end

  defp strip_trailing_unescaped_pipe(""), do: ""

  defp strip_trailing_unescaped_pipe(str) do
    last_idx = byte_size(str) - 1

    if :binary.at(str, last_idx) == ?| and
         rem(count_preceding_backslashes(str, last_idx - 1, 0), 2) == 0 do
      binary_part(str, 0, last_idx)
    else
      str
    end
  end

  defp count_preceding_backslashes(_str, idx, acc) when idx < 0, do: acc

  defp count_preceding_backslashes(str, idx, acc) do
    if :binary.at(str, idx) == ?\\ do
      count_preceding_backslashes(str, idx - 1, acc + 1)
    else
      acc
    end
  end

  defp split_table_cells(str) do
    do_split_table_cells(str, byte_size(str), 0, 0, [], [])
  end

  defp do_split_table_cells(str, size, start, pos, cell_chunks, cells_rev) when pos >= size do
    cell = finish_table_cell(str, start, size, cell_chunks)
    Enum.reverse([cell | cells_rev])
  end

  defp do_split_table_cells(str, size, start, pos, cell_chunks, cells_rev) do
    case :binary.at(str, pos) do
      ?\\ when pos + 1 < size ->
        if :binary.at(str, pos + 1) == ?| do
          next_chunks = prepend_slice(cell_chunks, str, start, pos)
          do_split_table_cells(str, size, pos + 2, pos + 2, ["|" | next_chunks], cells_rev)
        else
          do_split_table_cells(str, size, start, pos + 2, cell_chunks, cells_rev)
        end

      ?| ->
        cell = finish_table_cell(str, start, pos, cell_chunks)
        do_split_table_cells(str, size, pos + 1, pos + 1, [], [cell | cells_rev])

      _ ->
        do_split_table_cells(str, size, start, pos + 1, cell_chunks, cells_rev)
    end
  end

  defp prepend_slice(chunks, str, start, pos) when pos > start do
    [binary_part(str, start, pos - start) | chunks]
  end

  defp prepend_slice(chunks, _str, _start, _pos), do: chunks

  defp finish_table_cell(str, start, end_pos, []) do
    str
    |> binary_part(start, end_pos - start)
    |> trim_leading_spaces_and_tabs()
    |> trim_trailing_spaces_and_tabs()
    |> copy_if_pinned()
  end

  defp finish_table_cell(str, start, end_pos, chunks) do
    chunks
    |> prepend_slice(str, start, end_pos)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
    |> trim_leading_spaces_and_tabs()
    |> trim_trailing_spaces_and_tabs()
    |> copy_if_pinned()
  end

  defp normalize_table_row(cells, col_count) do
    len = length(cells)

    cond do
      len == col_count -> cells
      len < col_count -> cells ++ List.duplicate("", col_count - len)
      true -> Enum.take(cells, col_count)
    end
  end

  # ── Indentation & String Helpers ─────────────────────────────────────

  defp measure_indent(line, col), do: do_measure_indent(line, col, 0)

  defp do_measure_indent(" " <> rest, col, indent) do
    do_measure_indent(rest, col + 1, indent + 1)
  end

  defp do_measure_indent("\t" <> rest, col, indent) do
    tab_width = 4 - rem(col, 4)
    do_measure_indent(rest, col + tab_width, indent + tab_width)
  end

  defp do_measure_indent(rest, col, indent), do: {indent, rest, col}

  defp advance_columns(line, col, 0), do: {line, col}

  defp advance_columns(" " <> rest, col, remaining) when remaining > 0 do
    advance_columns(rest, col + 1, remaining - 1)
  end

  defp advance_columns("\t" <> rest, col, remaining) when remaining > 0 do
    tab_width = 4 - rem(col, 4)

    if tab_width <= remaining do
      advance_columns(rest, col + tab_width, remaining - tab_width)
    else
      extra_spaces = String.duplicate(" ", tab_width - remaining)
      {extra_spaces <> rest, col + remaining}
    end
  end

  defp advance_columns(rest, col, _remaining), do: {rest, col}

  defp consume_optional_space(" " <> rest, col), do: {rest, col + 1}

  defp consume_optional_space("\t" <> rest, col) do
    tab_width = 4 - rem(col, 4)
    {String.duplicate(" ", tab_width - 1) <> rest, col + 1}
  end

  defp consume_optional_space(rest, col), do: {rest, col}

  defp strip_up_to_spaces(line, _col, 0), do: line

  defp strip_up_to_spaces(" " <> rest, col, remaining) when remaining > 0 do
    strip_up_to_spaces(rest, col + 1, remaining - 1)
  end

  defp strip_up_to_spaces("\t" <> rest, col, remaining) when remaining > 0 do
    tab_width = 4 - rem(col, 4)

    if tab_width <= remaining do
      strip_up_to_spaces(rest, col + tab_width, remaining - tab_width)
    else
      String.duplicate(" ", tab_width - remaining) <> rest
    end
  end

  defp strip_up_to_spaces(rest, _col, _remaining), do: rest

  defp take_run(<<ch, rest::binary>>, ch, count), do: take_run(rest, ch, count + 1)
  defp take_run(rest, _ch, count), do: {count, rest}

  defp take_digits(<<d, rest::binary>>, acc) when d in ?0..?9 do
    take_digits(rest, [d | acc])
  end

  defp take_digits(rest, acc) do
    {acc |> Enum.reverse() |> List.to_string(), rest}
  end

  defp starts_with_ws?(<<ws, _::binary>>) when ws in [?\s, ?\t], do: true
  defp starts_with_ws?(_), do: false

  defp trim_leading_spaces_and_tabs(<<ws, rest::binary>>) when ws in [?\s, ?\t],
    do: trim_leading_spaces_and_tabs(rest)

  defp trim_leading_spaces_and_tabs(str), do: str

  defp trim_trailing_spaces_and_tabs(str) do
    end_idx = find_non_ws_end(str, byte_size(str) - 1)
    if end_idx + 1 == byte_size(str), do: str, else: binary_part(str, 0, end_idx + 1)
  end

  defp find_non_ws_end(_str, idx) when idx < 0, do: -1

  defp find_non_ws_end(str, idx) do
    if :binary.at(str, idx) in [?\s, ?\t] do
      find_non_ws_end(str, idx - 1)
    else
      idx
    end
  end

  defp trim_blank_edges(lines) do
    lines
    |> Enum.drop_while(&(trim_leading_spaces_and_tabs(&1) == ""))
    |> Enum.reverse()
    |> Enum.drop_while(&(trim_leading_spaces_and_tabs(&1) == ""))
    |> Enum.reverse()
  end
end
