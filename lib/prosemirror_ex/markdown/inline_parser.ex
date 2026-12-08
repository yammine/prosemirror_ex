defmodule ProsemirrorEx.Markdown.InlineParser do
  @moduledoc """
  Zero-dependency CommonMark inline parser with UTF-8/UTF-16-safe scanning,
  backtick code spans, links/images with URL sanitization, autolinks,
  backslash escapes, entity decoding, and CommonMark 6.2 emphasis resolution.
  """

  alias ProsemirrorEx.HTML.Sanitizer

  @type inline_node ::
          {:text, String.t()}
          | {:hard_break}
          | {:soft_break}
          | {:code, String.t()}
          | {:em, [inline_node()]}
          | {:strong, [inline_node()]}
          | {:strike, [inline_node()]}
          | {:link, String.t(), String.t() | nil, [inline_node()]}
          | {:image, String.t(), String.t(), String.t() | nil}

  @default_max_inline_nesting 100

  @ascii_punct_set MapSet.new(String.to_charlist("!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~"))

  @entity_prefix_regex ~r/\A(&(?:#[xX][0-9a-fA-F]{1,6}|#[0-9]{1,7}|[a-zA-Z][a-zA-Z0-9]{1,31});)/
  @uri_autolink_regex ~r/\A<([a-zA-Z][a-zA-Z0-9+.-]{1,31}:[^\s<>]*)>/
  @email_autolink_regex ~r/\A<([a-zA-Z0-9.!#$%&'*+\/=?^_`{|}~-]+@[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*)>/
  @unicode_ws_regex ~r/\A[\p{Z}\p{C}]/u
  @unicode_punct_regex ~r/\A[\p{P}\p{S}]/u

  @doc """
  Parses an inline Markdown string into a list of inline AST nodes.
  """
  @spec parse(String.t(), keyword()) :: [inline_node()]
  def parse(raw, opts \\ []) when is_binary(raw) and is_list(opts) do
    raw_size = byte_size(raw)

    max_inline_nesting =
      case Keyword.get(opts, :max_inline_nesting, @default_max_inline_nesting) do
        n when is_integer(n) and n >= 0 -> n
        _ -> @default_max_inline_nesting
      end

    ctx = %{
      raw: raw,
      raw_size: raw_size,
      strikethrough?: Keyword.get(opts, :strikethrough, false),
      sanitize_urls?: Keyword.get(opts, :sanitize_urls, true),
      sanitize_opts: Keyword.take(opts, [:allowed_schemes, :allow_data_images]),
      min_rparen_tail: compute_min_byte_tail(raw, ?)),
      min_dquote_tail: compute_min_byte_tail(raw, ?"),
      min_squote_tail: compute_min_byte_tail(raw, ?'),
      backtick_index: build_backtick_index(raw, raw_size),
      link_epoch: 0,
      open_images: 0,
      max_inline_nesting: max_inline_nesting
    }

    {tokens_rev, bracket_stack} = scan(raw, nil, 0, [], [], ctx)

    tokens_rev
    |> close_remaining_brackets(bracket_stack)
    |> flatten_tokens_rev()
    |> resolve_emphasis(max_inline_nesting)
    |> coalesce_text()
  end

  # ── Scanner ──────────────────────────────────────────────────────────

  defp scan("", _prev, _id, acc, brackets, _ctx), do: {acc, brackets}

  defp scan(<<"\n", rest::binary>>, _prev, id, acc, brackets, ctx) do
    {next_acc, break_node} = handle_newline(acc)
    trimmed_rest = trim_leading_ws(rest)
    scan(trimmed_rest, ?\n, id + 1, [break_node | next_acc], brackets, ctx)
  end

  defp scan(<<"\\", ch, rest::binary>>, _prev, id, acc, brackets, ctx)
       when ch == ?\n do
    trimmed_rest = trim_leading_ws(rest)
    scan(trimmed_rest, ?\n, id + 1, [{:hard_break} | acc], brackets, ctx)
  end

  defp scan(<<"\\", ch, rest::binary>>, _prev, id, acc, brackets, ctx)
       when ch in 0x21..0x2F or ch in 0x3A..0x40 or ch in 0x5B..0x60 or ch in 0x7B..0x7E do
    scan(rest, ch, id + 1, prepend_text(acc, <<ch>>), brackets, ctx)
  end

  defp scan(<<"\\", rest::binary>>, _prev, id, acc, brackets, ctx) do
    scan(rest, ?\\, id + 1, prepend_text(acc, "\\"), brackets, ctx)
  end

  defp scan(<<"`", _::binary>> = str, _prev, id, acc, brackets, ctx) do
    open_pos = ctx.raw_size - byte_size(str)
    {run_len, after_open} = take_char_run(str, ?`, 0)

    case pop_next_backtick_pos(Map.get(ctx.backtick_index, run_len, []), open_pos) do
      {:found, close_pos, rest_positions} ->
        content_start = open_pos + run_len
        code_content = binary_part(ctx.raw, content_start, close_pos - content_start)
        after_close = close_pos + run_len
        rest = binary_part(ctx.raw, after_close, ctx.raw_size - after_close)
        normalized = normalize_code_span(code_content)
        next_ctx = %{ctx | backtick_index: Map.put(ctx.backtick_index, run_len, rest_positions)}
        scan(rest, ?`, id + 1, [{:code, normalized} | acc], brackets, next_ctx)

      :not_found ->
        next_ctx = %{ctx | backtick_index: Map.delete(ctx.backtick_index, run_len)}
        ticks = String.duplicate("`", run_len)
        scan(after_open, ?`, id + 1, prepend_text(acc, ticks), brackets, next_ctx)
    end
  end

  defp scan(<<"![", rest::binary>>, _prev, id, acc, brackets, ctx) do
    if ctx.open_images >= ctx.max_inline_nesting do
      scan(rest, ?[, id + 1, prepend_text(acc, "!["), brackets, ctx)
    else
      next_brackets = [{:image, ctx.link_epoch, acc} | brackets]
      next_ctx = %{ctx | open_images: ctx.open_images + 1}
      scan(rest, ?[, id + 1, [], next_brackets, next_ctx)
    end
  end

  defp scan(<<"[", rest::binary>>, _prev, id, acc, brackets, ctx) do
    next_brackets = [{:link, ctx.link_epoch, acc} | brackets]
    scan(rest, ?[, id + 1, [], next_brackets, ctx)
  end

  defp scan(<<"]", rest::binary>>, _prev, id, acc, [], ctx) do
    scan(rest, ?], id + 1, prepend_text(acc, "]"), [], ctx)
  end

  defp scan(
         <<"]", rest::binary>>,
         _prev,
         id,
         acc,
         [{type, opened_epoch, outer_acc} | rest_brackets],
         ctx
       ) do
    {next_acc, next_rest, next_prev, next_ctx} =
      handle_close_bracket(type, opened_epoch, outer_acc, acc, rest, ctx)

    scan(next_rest, next_prev, id + 1, next_acc, rest_brackets, next_ctx)
  end

  defp scan(<<"<", next, _::binary>> = str, _prev, id, acc, brackets, ctx)
       when next in 0x21..0x7E and next != ?< and next != ?> do
    case try_autolink(str, ctx) do
      {:ok, node, rest} ->
        scan(rest, ?>, id + 1, [node | acc], brackets, ctx)

      :no_match ->
        <<"<", rest::binary>> = str
        scan(rest, ?<, id + 1, prepend_text(acc, "<"), brackets, ctx)
    end
  end

  defp scan(<<"<", rest::binary>>, _prev, id, acc, brackets, ctx) do
    scan(rest, ?<, id + 1, prepend_text(acc, "<"), brackets, ctx)
  end

  defp scan(<<"&", _::binary>> = str, prev, id, acc, brackets, ctx) do
    case Regex.run(@entity_prefix_regex, str) do
      [full, _] ->
        decoded = Sanitizer.decode_entities(full)

        if decoded != full do
          rest = binary_part(str, byte_size(full), byte_size(str) - byte_size(full))
          last_cp = last_codepoint(decoded) || prev
          scan(rest, last_cp, id + 1, prepend_text(acc, decoded), brackets, ctx)
        else
          <<"&", rest::binary>> = str
          scan(rest, ?&, id + 1, prepend_text(acc, "&"), brackets, ctx)
        end

      nil ->
        <<"&", rest::binary>> = str
        scan(rest, ?&, id + 1, prepend_text(acc, "&"), brackets, ctx)
    end
  end

  defp scan(<<ch, _::binary>> = str, prev, id, acc, brackets, ctx) when ch in [?*, ?_] do
    {count, rest} = take_char_run(str, ch, 0)
    next_cp = first_codepoint(rest)
    {can_open, can_close} = flanking_flags(ch, count, prev, next_cp)
    token = {:delim, id, ch, count, count, can_open, can_close}
    scan(rest, ch, id + 1, [token | acc], brackets, ctx)
  end

  defp scan(<<"~~", _::binary>> = str, prev, id, acc, brackets, %{strikethrough?: true} = ctx) do
    {count, rest} = take_char_run(str, ?~, 0)

    if count == 2 do
      next_cp = first_codepoint(rest)
      {can_open, can_close} = flanking_flags(?~, count, prev, next_cp)
      token = {:delim, id, ?~, count, count, can_open, can_close}
      scan(rest, ?~, id + 1, [token | acc], brackets, ctx)
    else
      tildes = String.duplicate("~", count)
      scan(rest, ?~, id + 1, prepend_text(acc, tildes), brackets, ctx)
    end
  end

  defp scan(str, _prev, id, acc, brackets, ctx) do
    {chunk, rest, last_cp} = take_plain_chunk(str, ctx.strikethrough?)
    scan(rest, last_cp, id + 1, prepend_text(acc, chunk), brackets, ctx)
  end

  # ── Plain Chunk Fast-Path ────────────────────────────────────────────

  defp take_plain_chunk(str, strike?) do
    {bytes, last_cp} = scan_plain_bytes(str, 0, nil, strike?)
    chunk = str |> binary_part(0, bytes) |> copy_if_pinned()
    rest = binary_part(str, bytes, byte_size(str) - bytes)
    {chunk, rest, last_cp}
  end

  defp scan_plain_bytes("", offset, last_cp, _strike?), do: {offset, last_cp}

  defp scan_plain_bytes(<<ch, _::binary>>, offset, last_cp, _strike?)
       when offset > 0 and ch in [?\n, ?\\, ?`, ?[, ?], ?<, ?&, ?*, ?_] do
    {offset, last_cp}
  end

  defp scan_plain_bytes(<<"!", "[", _::binary>>, offset, last_cp, _strike?) when offset > 0 do
    {offset, last_cp}
  end

  defp scan_plain_bytes(<<"~~", _::binary>>, offset, last_cp, true) when offset > 0 do
    {offset, last_cp}
  end

  defp scan_plain_bytes(<<cp::utf8, rest::binary>>, offset, _last_cp, strike?) do
    cp_size = byte_size(<<cp::utf8>>)
    scan_plain_bytes(rest, offset + cp_size, cp, strike?)
  end

  # ── Newlines & Breaks ────────────────────────────────────────────────

  defp handle_newline([{:text_rev, chunks} | rest]) do
    {trimmed_chunks, space_count} = trim_trailing_spaces_chunks(chunks, 0)
    next_acc = if trimmed_chunks == [], do: rest, else: [{:text_rev, trimmed_chunks} | rest]
    break_node = if space_count >= 2, do: {:hard_break}, else: {:soft_break}
    {next_acc, break_node}
  end

  defp handle_newline(acc), do: {acc, {:soft_break}}

  defp trim_trailing_spaces_chunks([], count), do: {[], count}

  defp trim_trailing_spaces_chunks([chunk | rest], count) do
    {trimmed, removed} = trim_trailing_ascii_spaces(chunk)

    if trimmed == "" do
      trim_trailing_spaces_chunks(rest, count + removed)
    else
      {[trimmed | rest], count + removed}
    end
  end

  defp trim_trailing_ascii_spaces(bin) do
    size = byte_size(bin)
    end_idx = find_non_space_end(bin, size - 1)
    removed = size - 1 - end_idx

    cond do
      removed == 0 -> {bin, 0}
      end_idx < 0 -> {"", removed}
      true -> {binary_part(bin, 0, end_idx + 1), removed}
    end
  end

  defp find_non_space_end(_bin, idx) when idx < 0, do: -1

  defp find_non_space_end(bin, idx) do
    if :binary.at(bin, idx) == ?\s do
      find_non_space_end(bin, idx - 1)
    else
      idx
    end
  end

  # ── Backtick Code Spans (Pre-Indexed O(N)) ───────────────────────────

  defp build_backtick_index(raw, raw_size) do
    case :binary.match(raw, "`") do
      :nomatch ->
        %{}

      {first_pos, 1} ->
        raw
        |> scan_backtick_runs(first_pos, raw_size, %{})
        |> Map.new(fn {len, positions_rev} -> {len, Enum.reverse(positions_rev)} end)
    end
  end

  defp scan_backtick_runs(_raw, pos, size, index) when pos >= size, do: index

  defp scan_backtick_runs(raw, pos, size, index) do
    run_end = scan_backtick_run_end(raw, pos + 1, size)
    run_len = run_end - pos
    next_index = Map.update(index, run_len, [pos], &[pos | &1])

    if run_end >= size do
      next_index
    else
      case :binary.match(raw, "`", scope: {run_end, size - run_end}) do
        :nomatch -> next_index
        {next_pos, 1} -> scan_backtick_runs(raw, next_pos, size, next_index)
      end
    end
  end

  defp scan_backtick_run_end(raw, pos, size) when pos < size do
    if :binary.at(raw, pos) == ?` do
      scan_backtick_run_end(raw, pos + 1, size)
    else
      pos
    end
  end

  defp scan_backtick_run_end(_raw, size, size), do: size

  defp pop_next_backtick_pos([pos | rest], min_pos) when pos <= min_pos do
    pop_next_backtick_pos(rest, min_pos)
  end

  defp pop_next_backtick_pos([close_pos | rest], _min_pos), do: {:found, close_pos, rest}
  defp pop_next_backtick_pos([], _min_pos), do: :not_found

  defp normalize_code_span(raw) do
    replaced = String.replace(raw, "\n", " ")

    if byte_size(replaced) >= 2 and String.starts_with?(replaced, " ") and
         String.ends_with?(replaced, " ") and String.trim(replaced, " ") != "" do
      replaced |> binary_part(1, byte_size(replaced) - 2) |> copy_if_pinned()
    else
      copy_if_pinned(replaced)
    end
  end

  # ── Autolinks ────────────────────────────────────────────────────────

  defp try_autolink(str, ctx) do
    cond do
      match = Regex.run(@uri_autolink_regex, str) ->
        [full, uri] = match
        rest = binary_part(str, byte_size(full), byte_size(str) - byte_size(full))
        sanitize_autolink(uri, uri, rest, ctx)

      match = Regex.run(@email_autolink_regex, str) ->
        [full, email] = match
        rest = binary_part(str, byte_size(full), byte_size(str) - byte_size(full))
        sanitize_autolink("mailto:" <> email, email, rest, ctx)

      true ->
        :no_match
    end
  end

  defp sanitize_autolink(url, display, rest, ctx) do
    safe_url =
      if ctx.sanitize_urls? do
        Sanitizer.sanitize_url(url, ctx.sanitize_opts)
      else
        url
      end

    if safe_url do
      {:ok, {:link, copy_if_pinned(safe_url), nil, [{:text, copy_if_pinned(display)}]}, rest}
    else
      :no_match
    end
  end

  # ── Brackets, Links & Images (O(1) Stack + Link Epoch) ──────────────

  defp handle_close_bracket(:link, opened_epoch, outer_acc, inside_rev, rest, ctx)
       when opened_epoch != ctx.link_epoch do
    merged = merge_failed_bracket(outer_acc, "[", inside_rev)
    {merged, rest, ?], ctx}
  end

  defp handle_close_bracket(type, _opened_epoch, outer_acc, inside_rev, rest, ctx) do
    ctx = if type == :image, do: %{ctx | open_images: ctx.open_images - 1}, else: ctx

    case parse_inline_link_tail(rest, ctx) do
      {:ok, dest, title, next_rest} ->
        inner_nesting = max(ctx.max_inline_nesting - 1, 0)

        children =
          inside_rev
          |> flatten_tokens_rev()
          |> resolve_emphasis(inner_nesting)
          |> coalesce_text()

        finish_link_or_image(type, dest, title, children, outer_acc, next_rest, ctx)

      :error ->
        merged = merge_failed_bracket(outer_acc, bracket_literal(type), inside_rev)
        {merged, rest, ?], ctx}
    end
  end

  defp finish_link_or_image(:link, dest, title, children, outer_acc, next_rest, ctx) do
    next_ctx = %{ctx | link_epoch: ctx.link_epoch + 1}

    safe_href =
      if ctx.sanitize_urls? do
        Sanitizer.sanitize_url(dest, ctx.sanitize_opts)
      else
        dest
      end

    if safe_href do
      node = {:link, copy_if_pinned(safe_href), copy_if_pinned(title), children}
      {[node | outer_acc], next_rest, ?), next_ctx}
    else
      # XSS / unsafe URL: strip the link mark while preserving inner text
      next_acc = if children == [], do: outer_acc, else: [{:splice_fwd, children} | outer_acc]
      {next_acc, next_rest, ?), next_ctx}
    end
  end

  defp finish_link_or_image(:image, dest, title, children, outer_acc, next_rest, ctx) do
    alt = children |> extract_plain_text() |> copy_if_pinned()

    safe_src =
      if ctx.sanitize_urls? do
        Sanitizer.sanitize_url(dest, ctx.sanitize_opts)
      else
        dest
      end

    next_acc =
      cond do
        safe_src != nil ->
          [{:image, copy_if_pinned(safe_src), alt, copy_if_pinned(title)} | outer_acc]

        alt != "" ->
          prepend_text(outer_acc, alt)

        true ->
          outer_acc
      end

    {next_acc, next_rest, ?), ctx}
  end

  defp merge_failed_bracket(outer_acc, literal, []) do
    outer_acc |> prepend_text(literal) |> prepend_text("]")
  end

  defp merge_failed_bracket(outer_acc, literal, inside_rev) do
    outer_with_open = prepend_text(outer_acc, literal)
    [{:splice_rev, inside_rev} | outer_with_open] |> prepend_text("]")
  end

  defp close_remaining_brackets(acc, []), do: acc

  defp close_remaining_brackets(acc, [{type, _epoch, outer_acc} | rest_brackets]) do
    outer_with_open = prepend_text(outer_acc, bracket_literal(type))

    merged =
      if acc == [] do
        outer_with_open
      else
        [{:splice_rev, acc} | outer_with_open]
      end

    close_remaining_brackets(merged, rest_brackets)
  end

  defp flatten_tokens_rev(rev_list) do
    do_flatten_rev(rev_list, [], [])
  end

  defp do_flatten_rev([], [], forward_acc), do: forward_acc

  defp do_flatten_rev([], [next_list | stack], forward_acc) do
    do_flatten_rev(next_list, stack, forward_acc)
  end

  defp do_flatten_rev([{:splice_rev, inner_rev} | rest], stack, forward_acc) do
    do_flatten_rev(inner_rev, [rest | stack], forward_acc)
  end

  defp do_flatten_rev([{:splice_fwd, inner_fwd} | rest], stack, forward_acc) do
    do_flatten_rev(Enum.reverse(inner_fwd), [rest | stack], forward_acc)
  end

  defp do_flatten_rev([{:text_rev, [single]} | rest], stack, forward_acc) do
    do_flatten_rev(rest, stack, [{:text, single} | forward_acc])
  end

  defp do_flatten_rev([{:text_rev, chunks} | rest], stack, forward_acc) do
    bin = chunks |> Enum.reverse() |> IO.iodata_to_binary()
    do_flatten_rev(rest, stack, [{:text, bin} | forward_acc])
  end

  defp do_flatten_rev([token | rest], stack, forward_acc) do
    do_flatten_rev(rest, stack, [token | forward_acc])
  end

  defp bracket_literal(:image), do: "!["
  defp bracket_literal(:link), do: "["

  # ── Link Destination & Title Parser ──────────────────────────────────

  defp parse_inline_link_tail("(" <> rest, %{min_rparen_tail: min_tail} = ctx)
       when byte_size(rest) >= min_tail do
    rest1 = skip_optional_link_ws(rest)

    with {:ok, dest, rest2} <- parse_link_dest(rest1),
         {:ok, title, rest3} <- parse_optional_link_title(rest2, ctx),
         ")" <> after_paren <- rest3 do
      {:ok, dest, title, after_paren}
    else
      _ -> :error
    end
  end

  defp parse_inline_link_tail(_rest, _ctx), do: :error

  defp parse_link_dest("<" <> rest) do
    scan_angle_dest(rest, [])
  end

  defp parse_link_dest(rest) do
    scan_bare_dest(rest, 0, [])
  end

  defp scan_angle_dest("", _acc), do: :error
  defp scan_angle_dest("\n" <> _, _acc), do: :error
  defp scan_angle_dest("<" <> _, _acc), do: :error

  defp scan_angle_dest(">" <> rest, acc) do
    dest =
      acc
      |> Enum.reverse()
      |> IO.iodata_to_binary()
      |> unescape_and_decode()

    {:ok, dest, rest}
  end

  defp scan_angle_dest(<<"\\", ch, rest::binary>>, acc)
       when ch in 0x21..0x2F or ch in 0x3A..0x40 or ch in 0x5B..0x60 or ch in 0x7B..0x7E do
    scan_angle_dest(rest, [<<ch>>, "\\" | acc])
  end

  defp scan_angle_dest(<<cp::utf8, rest::binary>>, acc) do
    scan_angle_dest(rest, [<<cp::utf8>> | acc])
  end

  defp scan_bare_dest("", _parens, _acc), do: :error

  defp scan_bare_dest(<<ch, _::binary>> = rest, 0, acc)
       when ch in [?), ?\s, ?\t, ?\n] do
    dest =
      acc
      |> Enum.reverse()
      |> IO.iodata_to_binary()
      |> unescape_and_decode()

    {:ok, dest, rest}
  end

  defp scan_bare_dest(<<ch, _::binary>>, _parens, _acc) when ch < 0x20 or ch == 0x7F do
    :error
  end

  defp scan_bare_dest(<<"\\", ch, rest::binary>>, parens, acc)
       when ch in 0x21..0x2F or ch in 0x3A..0x40 or ch in 0x5B..0x60 or ch in 0x7B..0x7E do
    scan_bare_dest(rest, parens, [<<ch>>, "\\" | acc])
  end

  defp scan_bare_dest("(" <> rest, parens, acc) when parens < 32 do
    scan_bare_dest(rest, parens + 1, ["(" | acc])
  end

  defp scan_bare_dest("(" <> _rest, _parens, _acc), do: :error

  defp scan_bare_dest(")" <> rest, parens, acc) when parens > 0 do
    scan_bare_dest(rest, parens - 1, [")" | acc])
  end

  defp scan_bare_dest(<<cp::utf8, rest::binary>>, parens, acc) do
    scan_bare_dest(rest, parens, [<<cp::utf8>> | acc])
  end

  defp parse_optional_link_title(rest, ctx) do
    trimmed = skip_optional_link_ws(rest)
    had_ws? = byte_size(trimmed) < byte_size(rest)

    case trimmed do
      ")" <> _ ->
        {:ok, nil, trimmed}

      <<quote_ch, after_quote::binary>>
      when had_ws? and quote_ch in [?", ?', ?(] ->
        {closing, min_tail} = title_closing_and_min_tail(quote_ch, ctx)

        if byte_size(after_quote) >= min_tail do
          case scan_link_title(after_quote, closing, []) do
            {:ok, title, after_title} ->
              {:ok, title, skip_optional_link_ws(after_title)}

            :error ->
              :error
          end
        else
          :error
        end

      _ ->
        :error
    end
  end

  defp title_closing_and_min_tail(?", ctx), do: {?", ctx.min_dquote_tail}
  defp title_closing_and_min_tail(?', ctx), do: {?', ctx.min_squote_tail}
  defp title_closing_and_min_tail(?(, ctx), do: {?), ctx.min_rparen_tail}

  defp scan_link_title("", _closing, _acc), do: :error

  defp scan_link_title(<<ch, rest::binary>>, ch, acc) do
    title =
      acc
      |> Enum.reverse()
      |> IO.iodata_to_binary()
      |> unescape_and_decode()

    {:ok, title, rest}
  end

  defp scan_link_title(<<"\\", ch, rest::binary>>, closing, acc)
       when ch in 0x21..0x2F or ch in 0x3A..0x40 or ch in 0x5B..0x60 or ch in 0x7B..0x7E do
    scan_link_title(rest, closing, [<<ch>>, "\\" | acc])
  end

  defp scan_link_title("(" <> _rest, ?), _acc), do: :error

  defp scan_link_title(<<cp::utf8, rest::binary>>, closing, acc) do
    scan_link_title(rest, closing, [<<cp::utf8>> | acc])
  end

  defp skip_optional_link_ws(str) do
    str1 = trim_leading_ws(str)

    case str1 do
      "\n" <> rest -> trim_leading_ws(rest)
      _ -> str1
    end
  end

  @doc false
  @spec unescape_and_decode(String.t()) :: String.t()
  def unescape_and_decode(str) when is_binary(str) do
    do_unescape_and_decode(str, [])
  end

  defp do_unescape_and_decode("", acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp do_unescape_and_decode(<<"\\", ch, rest::binary>>, acc)
       when ch in 0x21..0x2F or ch in 0x3A..0x40 or ch in 0x5B..0x60 or ch in 0x7B..0x7E do
    do_unescape_and_decode(rest, [<<ch>> | acc])
  end

  defp do_unescape_and_decode(<<"&", _::binary>> = str, acc) do
    case Regex.run(@entity_prefix_regex, str) do
      [full, _] ->
        decoded = Sanitizer.decode_entities(full)

        if decoded != full do
          rest = binary_part(str, byte_size(full), byte_size(str) - byte_size(full))
          do_unescape_and_decode(rest, [decoded | acc])
        else
          <<"&", rest::binary>> = str
          do_unescape_and_decode(rest, ["&" | acc])
        end

      nil ->
        <<"&", rest::binary>> = str
        do_unescape_and_decode(rest, ["&" | acc])
    end
  end

  defp do_unescape_and_decode(<<cp::utf8, rest::binary>>, acc) do
    do_unescape_and_decode(rest, [<<cp::utf8>> | acc])
  end

  # ── CommonMark 6.2 Flanking & Emphasis Resolution ────────────────────

  defp flanking_flags(ch, count, prev_cp, next_cp) do
    before_ws? = whitespace_cp?(prev_cp)
    after_ws? = whitespace_cp?(next_cp)
    before_punct? = punctuation_cp?(prev_cp)
    after_punct? = punctuation_cp?(next_cp)

    left_flanking? =
      not after_ws? and (not after_punct? or before_ws? or before_punct?)

    right_flanking? =
      not before_ws? and (not before_punct? or after_ws? or after_punct?)

    case ch do
      ?* ->
        {left_flanking?, right_flanking?}

      ?_ ->
        can_open = left_flanking? and (not right_flanking? or before_punct?)
        can_close = right_flanking? and (not left_flanking? or after_punct?)
        {can_open, can_close}

      ?~ ->
        {left_flanking? and count == 2, right_flanking? and count == 2}
    end
  end

  defp resolve_emphasis(tokens, max_inline_nesting) do
    tokens
    |> do_resolve_emphasis([], 1, %{}, max_inline_nesting)
    |> Enum.reverse()
    |> Enum.map(fn {_seq, token, _depth} -> delim_to_text(token) end)
  end

  defp do_resolve_emphasis([], acc_rev, _next_seq, _openers_bottom, _max_nesting), do: acc_rev

  defp do_resolve_emphasis(
         [{:delim, _id, ch, count, orig, can_open, true} = closer | rest],
         acc_rev,
         next_seq,
         openers_bottom,
         max_nesting
       )
       when count > 0 do
    bottom_key = {ch, rem(orig, 3), can_open}
    bottom_seq = Map.get(openers_bottom, bottom_key, 0)

    case find_matching_opener(acc_rev, bottom_seq, closer, max_nesting, [], 0) do
      {:found, opener_entry, between, max_between_depth, before_rev} ->
        apply_emphasis_match(
          opener_entry,
          closer,
          {between, max_between_depth},
          before_rev,
          rest,
          {next_seq, openers_bottom, max_nesting}
        )

      :none ->
        updated_bottom = Map.put(openers_bottom, bottom_key, next_seq - 1)

        next_acc =
          if can_open do
            [{next_seq, closer, 0} | acc_rev]
          else
            [{next_seq, {:text, String.duplicate(<<ch>>, count)}, 0} | acc_rev]
          end

        do_resolve_emphasis(rest, next_acc, next_seq + 1, updated_bottom, max_nesting)
    end
  end

  defp do_resolve_emphasis([token | rest], acc_rev, next_seq, openers_bottom, max_nesting) do
    depth = token_ast_depth(token)

    do_resolve_emphasis(
      rest,
      [{next_seq, token, depth} | acc_rev],
      next_seq + 1,
      openers_bottom,
      max_nesting
    )
  end

  defp apply_emphasis_match(
         {o_seq, {:delim, o_id, ch, o_count, o_orig, o_open, o_close}},
         {:delim, c_id, ch, c_count, c_orig, c_open, c_close},
         {between, max_between_depth},
         before_rev,
         rest,
         {next_seq, openers_bottom, max_nesting}
       ) do
    use_n = if o_count >= 2 and c_count >= 2, do: 2, else: 1

    inner =
      between
      |> Enum.map(fn {_seq, token, _d} -> delim_to_text(token) end)
      |> coalesce_text()

    wrapped = wrap_emphasis(ch, use_n, inner)
    wrapped_depth = max_between_depth + 1

    updated_before_rev =
      if o_count - use_n > 0 do
        [
          {next_seq, wrapped, wrapped_depth},
          {o_seq, {:delim, o_id, ch, o_count - use_n, o_orig, o_open, o_close}, 0}
          | before_rev
        ]
      else
        [{next_seq, wrapped, wrapped_depth} | before_rev]
      end

    remaining_c = c_count - use_n

    next_rest =
      if remaining_c > 0 do
        [{:delim, c_id, ch, remaining_c, c_orig, c_open, c_close} | rest]
      else
        rest
      end

    do_resolve_emphasis(next_rest, updated_before_rev, next_seq + 1, openers_bottom, max_nesting)
  end

  defp find_matching_opener([], _bottom_seq, _closer, _max_nesting, _between, _max_d), do: :none

  defp find_matching_opener(
         [{seq, _token, _d} | _before_rev],
         bottom_seq,
         _closer,
         _max_nesting,
         _between,
         _max_d
       )
       when seq <= bottom_seq do
    :none
  end

  defp find_matching_opener(
         [{_seq, _token, d} | _before_rev],
         _bottom_seq,
         _closer,
         max_nesting,
         _between,
         _max_d
       )
       when d >= max_nesting do
    :none
  end

  defp find_matching_opener(
         [{o_seq, {:delim, _, ch, o_count, o_orig, true, o_close} = opener, o_d} | before_rev],
         bottom_seq,
         {:delim, _, ch, c_count, c_orig, c_open, _c_close} = closer,
         max_nesting,
         between,
         max_d
       )
       when o_count > 0 do
    if valid_delim_pair?(ch, o_count, o_orig, o_close, c_count, c_orig, c_open) do
      {:found, {o_seq, opener}, between, max_d, before_rev}
    else
      find_matching_opener(
        before_rev,
        bottom_seq,
        closer,
        max_nesting,
        [{o_seq, opener, o_d} | between],
        max(max_d, o_d)
      )
    end
  end

  defp find_matching_opener(
         [{_seq, _tok, d} = head | tail],
         bottom_seq,
         closer,
         max_nesting,
         between,
         max_d
       ) do
    find_matching_opener(tail, bottom_seq, closer, max_nesting, [head | between], max(max_d, d))
  end

  defp token_ast_depth({:link, _href, _title, children}), do: 1 + list_ast_depth(children)

  defp token_ast_depth({mark, children}) when mark in [:em, :strong, :strike],
    do: 1 + list_ast_depth(children)

  defp token_ast_depth(_), do: 0

  defp list_ast_depth(children) do
    Enum.reduce(children, 0, fn child, acc -> max(acc, token_ast_depth(child)) end)
  end

  defp valid_delim_pair?(?~, o_count, _o_orig, _o_close, c_count, _c_orig, _c_open) do
    o_count == 2 and c_count == 2
  end

  defp valid_delim_pair?(_ch, _o_count, o_orig, o_close, _c_count, c_orig, c_open) do
    if o_close or c_open do
      sum = o_orig + c_orig
      sum == 0 or rem(sum, 3) != 0 or (rem(o_orig, 3) == 0 and rem(c_orig, 3) == 0)
    else
      true
    end
  end

  defp wrap_emphasis(?~, 2, inner), do: {:strike, inner}
  defp wrap_emphasis(_ch, 2, inner), do: {:strong, inner}
  defp wrap_emphasis(_ch, 1, inner), do: {:em, inner}

  defp delim_to_text({:delim, _id, ch, count, _orig, _open, _close}) do
    {:text, String.duplicate(<<ch>>, count)}
  end

  defp delim_to_text(other), do: other

  # ── Helpers ──────────────────────────────────────────────────────────

  defp prepend_text(acc, ""), do: acc
  defp prepend_text([{:text_rev, chunks} | rest], text), do: [{:text_rev, [text | chunks]} | rest]
  defp prepend_text(acc, text), do: [{:text_rev, [text]} | acc]

  defp coalesce_text(nodes), do: do_coalesce(nodes, [])

  defp do_coalesce([], acc), do: finalize_coalesced(acc, [])
  defp do_coalesce([{:text, ""} | rest], acc), do: do_coalesce(rest, acc)

  defp do_coalesce([{:text, b} | rest], [{:text_rev, chunks} | acc_tail]) do
    do_coalesce(rest, [{:text_rev, [b | chunks]} | acc_tail])
  end

  defp do_coalesce([{:text, b} | rest], acc) do
    do_coalesce(rest, [{:text_rev, [b]} | acc])
  end

  defp do_coalesce([head | rest], acc), do: do_coalesce(rest, [head | acc])

  defp finalize_coalesced([], acc), do: acc

  defp finalize_coalesced([{:text_rev, [single]} | rest], acc) do
    finalize_coalesced(rest, [{:text, single} | acc])
  end

  defp finalize_coalesced([{:text_rev, chunks} | rest], acc) do
    bin = chunks |> Enum.reverse() |> IO.iodata_to_binary()
    finalize_coalesced(rest, [{:text, bin} | acc])
  end

  defp finalize_coalesced([head | rest], acc) do
    finalize_coalesced(rest, [head | acc])
  end

  defp extract_plain_text(nodes) do
    nodes
    |> Enum.map(&node_plain_text/1)
    |> IO.iodata_to_binary()
  end

  defp node_plain_text({:text, str}), do: str
  defp node_plain_text({:code, str}), do: str
  defp node_plain_text({:soft_break}), do: " "
  defp node_plain_text({:hard_break}), do: " "
  defp node_plain_text({:image, _src, alt, _title}), do: alt
  defp node_plain_text({:link, _href, _title, children}), do: extract_plain_text(children)
  defp node_plain_text({_mark, children}) when is_list(children), do: extract_plain_text(children)

  defp take_char_run(<<ch, rest::binary>>, ch, count), do: take_char_run(rest, ch, count + 1)
  defp take_char_run(rest, _ch, count), do: {count, rest}

  defp trim_leading_ws(<<ws, rest::binary>>) when ws in [?\s, ?\t], do: trim_leading_ws(rest)
  defp trim_leading_ws(str), do: str

  defp first_codepoint(""), do: nil
  defp first_codepoint(<<cp::utf8, _::binary>>), do: cp

  defp last_codepoint(""), do: nil

  defp last_codepoint(str) do
    str |> String.last() |> first_codepoint()
  end

  defp whitespace_cp?(nil), do: true
  defp whitespace_cp?(cp) when cp in [?\s, ?\t, ?\n, ?\r, ?\f], do: true
  defp whitespace_cp?(cp) when cp < 128, do: false
  defp whitespace_cp?(cp), do: Regex.match?(@unicode_ws_regex, <<cp::utf8>>)

  defp punctuation_cp?(nil), do: false

  defp punctuation_cp?(cp) when cp < 128 do
    MapSet.member?(@ascii_punct_set, cp)
  end

  defp punctuation_cp?(cp), do: Regex.match?(@unicode_punct_regex, <<cp::utf8>>)

  defp compute_min_byte_tail(raw, byte) do
    case :binary.match(raw, <<byte>>) do
      :nomatch ->
        byte_size(raw) + 1

      {first_pos, 1} ->
        last_pos = find_last_byte(raw, byte, byte_size(raw) - 1, first_pos)
        byte_size(raw) - last_pos
    end
  end

  defp find_last_byte(_bin, _byte, idx, min_pos) when idx <= min_pos, do: min_pos

  defp find_last_byte(bin, byte, idx, min_pos) do
    if :binary.at(bin, idx) == byte do
      idx
    else
      find_last_byte(bin, byte, idx - 1, min_pos)
    end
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
end
