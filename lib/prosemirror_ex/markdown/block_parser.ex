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
              kind: :list,
              list_type: :bullet | :ordered,
              start: pos_integer(),
              tight?: boolean(),
              items: [list_item_node()]
            }

  @type list_item_node :: %{
          kind: :list_item,
          children: [block_node()],
          has_internal_blank?: boolean()
        }

  @doc """
  Parses a Markdown string into a block AST rooted at `:doc`.
  """
  @spec parse(String.t(), keyword()) :: block_node()
  def parse(markdown, opts \\ []) when is_binary(markdown) and is_list(opts) do
    max_nesting = Keyword.get(opts, :max_nesting, @default_max_nesting)

    lines =
      markdown
      |> normalize_input()
      |> String.split("\n")
      |> Enum.map(&copy_if_pinned/1)

    initial_stack = [%{kind: :document, children_rev: []}]

    final_stack =
      Enum.reduce(lines, initial_stack, fn line, stack ->
        process_line(line, stack, max_nesting)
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

  defp process_line(line, stack, max_nesting) do
    {matched_rev, unmatched, rest, col, consumed?} = match_open_blocks(stack, line, 0, [])

    if consumed? do
      close_unmatched_and_rejoin(matched_rev, unmatched)
    else
      handle_unconsumed_line(matched_rev, unmatched, rest, col, max_nesting)
    end
  end

  defp handle_unconsumed_line(matched_rev, unmatched, rest, col, max_nesting) do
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
        max_nesting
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
         max_nesting
       ) do
    depth = length(matched_rev)

    cond do
      depth >= max_nesting ->
        finish_as_paragraph(matched_rev, unmatched, rest)

      indent <= 3 ->
        try_block_starters(
          matched_rev,
          unmatched,
          rest,
          indent,
          after_ws,
          after_col,
          max_nesting
        )

      true ->
        try_indented_code_or_para(matched_rev, unmatched, rest, col, indent, max_nesting)
    end
  end

  defp try_block_starters(
         matched_rev,
         unmatched,
         rest,
         indent,
         after_ws,
         after_col,
         max_nesting
       ) do
    with :no_match <- try_blockquote(matched_rev, unmatched, after_ws, after_col, max_nesting),
         :no_match <- try_atx_heading(matched_rev, unmatched, after_ws),
         :no_match <- try_fenced_code(matched_rev, unmatched, indent, after_ws),
         :no_match <- try_setext_heading(matched_rev, unmatched, after_ws),
         :no_match <- try_horizontal_rule(matched_rev, unmatched, after_ws),
         :no_match <-
           try_list_marker(matched_rev, unmatched, indent, after_ws, after_col, max_nesting) do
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
            max_nesting
          )
        end
    end
  end

  defp try_blockquote(matched_rev, unmatched, ">" <> inner, after_col, max_nesting) do
    if length(matched_rev) < max_nesting do
      closed_rev = close_all_into_matched(unmatched, matched_rev)
      {next_rest, next_col} = consume_optional_space(inner, after_col + 1)
      {:continue, [%{kind: :blockquote, children_rev: []} | closed_rev], next_rest, next_col}
    else
      :no_match
    end
  end

  defp try_blockquote(_matched_rev, _unmatched, _after_ws, _after_col, _max_nesting),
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

  defp try_list_marker(matched_rev, unmatched, indent, after_ws, after_col, max_nesting) do
    case parse_list_marker(after_ws, after_col, indent) do
      {:ok, spec, rest_after_marker, next_col, empty_after?} ->
        if list_marker_allowed?(unmatched, spec, empty_after?) and
             length(matched_rev) + 1 < max_nesting do
          {next_matched_rev, item} = open_list_and_item(matched_rev, unmatched, spec)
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

  defp open_list_and_item(matched_rev, unmatched, spec) do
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

  defp try_indented_code_or_para(matched_rev, unmatched, rest, col, _indent, _max_nesting) do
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
    items = Enum.reverse(list.children_rev)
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
