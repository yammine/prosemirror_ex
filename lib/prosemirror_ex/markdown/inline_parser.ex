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
    ctx = %{
      strikethrough?: Keyword.get(opts, :strikethrough, false),
      sanitize_urls?: Keyword.get(opts, :sanitize_urls, true),
      sanitize_opts: Keyword.take(opts, [:allowed_schemes, :allow_data_images]),
      min_rparen_tail: compute_min_rparen_tail(raw),
      open_brackets: 0
    }

    tokens_rev = scan(raw, nil, 0, [], ctx)

    tokens_rev
    |> close_unclosed_brackets()
    |> Enum.reverse()
    |> resolve_emphasis()
    |> coalesce_text()
  end

  # ── Scanner ──────────────────────────────────────────────────────────

  defp scan("", _prev, _id, acc, _ctx), do: acc

  defp scan(<<"\n", rest::binary>>, _prev, id, acc, ctx) do
    {next_acc, break_node} = handle_newline(acc)
    trimmed_rest = trim_leading_ws(rest)
    scan(trimmed_rest, ?\n, id + 1, [break_node | next_acc], ctx)
  end

  defp scan(<<"\\", ch, rest::binary>>, _prev, id, acc, ctx)
       when ch == ?\n do
    trimmed_rest = trim_leading_ws(rest)
    scan(trimmed_rest, ?\n, id + 1, [{:hard_break} | acc], ctx)
  end

  defp scan(<<"\\", ch, rest::binary>>, _prev, id, acc, ctx)
       when ch in 0x21..0x2F or ch in 0x3A..0x40 or ch in 0x5B..0x60 or ch in 0x7B..0x7E do
    scan(rest, ch, id + 1, prepend_text(acc, <<ch>>), ctx)
  end

  defp scan(<<"\\", rest::binary>>, _prev, id, acc, ctx) do
    scan(rest, ?\\, id + 1, prepend_text(acc, "\\"), ctx)
  end

  defp scan(<<"`", _::binary>> = str, _prev, id, acc, ctx) do
    {run_len, after_open} = take_char_run(str, ?`, 0)

    case find_closing_backticks(after_open, run_len, []) do
      {:ok, code_content, rest} ->
        normalized = normalize_code_span(code_content)
        scan(rest, ?`, id + 1, [{:code, normalized} | acc], ctx)

      :not_found ->
        ticks = String.duplicate("`", run_len)
        scan(after_open, ?`, id + 1, prepend_text(acc, ticks), ctx)
    end
  end

  defp scan(<<"![", rest::binary>>, _prev, id, acc, ctx) do
    token = {:bracket, id, :image, true}
    scan(rest, ?[, id + 1, [token | acc], %{ctx | open_brackets: ctx.open_brackets + 1})
  end

  defp scan(<<"[", rest::binary>>, _prev, id, acc, ctx) do
    token = {:bracket, id, :link, true}
    scan(rest, ?[, id + 1, [token | acc], %{ctx | open_brackets: ctx.open_brackets + 1})
  end

  defp scan(<<"]", rest::binary>>, _prev, id, acc, %{open_brackets: 0} = ctx) do
    scan(rest, ?], id + 1, prepend_text(acc, "]"), ctx)
  end

  defp scan(<<"]", rest::binary>>, _prev, id, acc, ctx) do
    {next_acc, next_rest, next_prev, next_ctx} = handle_close_bracket(acc, rest, ctx)
    scan(next_rest, next_prev, id + 1, next_acc, next_ctx)
  end

  defp scan(<<"<", _::binary>> = str, _prev, id, acc, ctx) do
    case try_autolink(str, ctx) do
      {:ok, node, rest} ->
        scan(rest, ?>, id + 1, [node | acc], ctx)

      :no_match ->
        <<"<", rest::binary>> = str
        scan(rest, ?<, id + 1, prepend_text(acc, "<"), ctx)
    end
  end

  defp scan(<<"&", _::binary>> = str, prev, id, acc, ctx) do
    case Regex.run(@entity_prefix_regex, str) do
      [full, _] ->
        decoded = Sanitizer.decode_entities(full)

        if decoded != full do
          rest = binary_part(str, byte_size(full), byte_size(str) - byte_size(full))
          last_cp = last_codepoint(decoded) || prev
          scan(rest, last_cp, id + 1, prepend_text(acc, decoded), ctx)
        else
          <<"&", rest::binary>> = str
          scan(rest, ?&, id + 1, prepend_text(acc, "&"), ctx)
        end

      nil ->
        <<"&", rest::binary>> = str
        scan(rest, ?&, id + 1, prepend_text(acc, "&"), ctx)
    end
  end

  defp scan(<<ch, _::binary>> = str, prev, id, acc, ctx) when ch in [?*, ?_] do
    {count, rest} = take_char_run(str, ch, 0)
    next_cp = first_codepoint(rest)
    {can_open, can_close} = flanking_flags(ch, count, prev, next_cp)
    token = {:delim, id, ch, count, count, can_open, can_close}
    scan(rest, ch, id + 1, [token | acc], ctx)
  end

  defp scan(<<"~~", _::binary>> = str, prev, id, acc, %{strikethrough?: true} = ctx) do
    {count, rest} = take_char_run(str, ?~, 0)

    if count == 2 do
      next_cp = first_codepoint(rest)
      {can_open, can_close} = flanking_flags(?~, count, prev, next_cp)
      token = {:delim, id, ?~, count, count, can_open, can_close}
      scan(rest, ?~, id + 1, [token | acc], ctx)
    else
      tildes = String.duplicate("~", count)
      scan(rest, ?~, id + 1, prepend_text(acc, tildes), ctx)
    end
  end

  defp scan(str, _prev, id, acc, ctx) do
    {chunk, rest, last_cp} = take_plain_chunk(str, ctx.strikethrough?)
    scan(rest, last_cp, id + 1, prepend_text(acc, chunk), ctx)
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

  defp handle_newline([{:text, text} | rest]) do
    if String.ends_with?(text, "  ") do
      trimmed = String.trim_trailing(text, " ")
      next_acc = if trimmed == "", do: rest, else: [{:text, trimmed} | rest]
      {next_acc, {:hard_break}}
    else
      trimmed = String.trim_trailing(text, " ")
      next_acc = if trimmed == "", do: rest, else: [{:text, trimmed} | rest]
      {next_acc, {:soft_break}}
    end
  end

  defp handle_newline(acc), do: {acc, {:soft_break}}

  # ── Backtick Code Spans ──────────────────────────────────────────────

  defp find_closing_backticks("", _target_len, _acc), do: :not_found

  defp find_closing_backticks(<<"`", _::binary>> = str, target_len, acc) do
    {run_len, rest} = take_char_run(str, ?`, 0)

    if run_len == target_len do
      content = acc |> Enum.reverse() |> IO.iodata_to_binary()
      {:ok, content, rest}
    else
      ticks = String.duplicate("`", run_len)
      find_closing_backticks(rest, target_len, [ticks | acc])
    end
  end

  defp find_closing_backticks(<<cp::utf8, rest::binary>>, target_len, acc) do
    find_closing_backticks(rest, target_len, [<<cp::utf8>> | acc])
  end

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

  # ── Brackets, Links & Images ─────────────────────────────────────────

  defp handle_close_bracket(acc, rest, ctx) do
    case split_at_top_bracket(acc, []) do
      :none ->
        {prepend_text(acc, "]"), rest, ?], %{ctx | open_brackets: 0}}

      {:found, {:bracket, _id, type, false}, _inside_rev, _outside_rev} ->
        replaced = replace_bracket_with_text(acc, type)
        {prepend_text(replaced, "]"), rest, ?], %{ctx | open_brackets: ctx.open_brackets - 1}}

      {:found, {:bracket, _id, type, true}, inside_rev, outside_rev} ->
        next_ctx = %{ctx | open_brackets: ctx.open_brackets - 1}
        resolve_open_bracket(type, inside_rev, outside_rev, acc, rest, next_ctx)
    end
  end

  defp resolve_open_bracket(type, inside_rev, outside_rev, acc, rest, ctx) do
    case parse_inline_link_tail(rest, ctx) do
      {:ok, dest, title, next_rest} ->
        children =
          inside_rev
          |> Enum.reverse()
          |> resolve_emphasis()
          |> coalesce_text()

        finish_link_or_image(type, dest, title, children, outside_rev, next_rest, ctx)

      :error ->
        replaced = replace_bracket_with_text(acc, type)
        {prepend_text(replaced, "]"), rest, ?], ctx}
    end
  end

  defp finish_link_or_image(:link, dest, title, children, outside_rev, next_rest, ctx) do
    safe_href =
      if ctx.sanitize_urls? do
        Sanitizer.sanitize_url(dest, ctx.sanitize_opts)
      else
        dest
      end

    if safe_href do
      deactivated_outside = deactivate_link_brackets(outside_rev)
      node = {:link, copy_if_pinned(safe_href), copy_if_pinned(title), children}
      {[node | deactivated_outside], next_rest, ?), ctx}
    else
      # XSS / unsafe URL: strip the link mark while preserving inner text
      next_acc = Enum.reverse(children) ++ outside_rev
      {next_acc, next_rest, ?), ctx}
    end
  end

  defp finish_link_or_image(:image, dest, title, children, outside_rev, next_rest, ctx) do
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
          [{:image, copy_if_pinned(safe_src), alt, copy_if_pinned(title)} | outside_rev]

        alt != "" ->
          prepend_text(outside_rev, alt)

        true ->
          outside_rev
      end

    {next_acc, next_rest, ?), ctx}
  end

  defp split_at_top_bracket([], _inside_rev), do: :none

  defp split_at_top_bracket([{:bracket, _, _, _} = bracket | outside_rev], inside_rev) do
    {:found, bracket, Enum.reverse(inside_rev), outside_rev}
  end

  defp split_at_top_bracket([head | tail], inside_rev) do
    split_at_top_bracket(tail, [head | inside_rev])
  end

  defp replace_bracket_with_text(acc, type) do
    text = bracket_literal(type)
    do_replace_top_bracket(acc, text)
  end

  defp do_replace_top_bracket([{:bracket, _, _, _} | tail], text), do: prepend_text(tail, text)

  defp do_replace_top_bracket([head | tail], text),
    do: [head | do_replace_top_bracket(tail, text)]

  defp do_replace_top_bracket([], _text), do: []

  defp deactivate_link_brackets(list) do
    Enum.map(list, fn
      {:bracket, id, :link, _} -> {:bracket, id, :link, false}
      other -> other
    end)
  end

  defp close_unclosed_brackets(tokens_rev) do
    Enum.map(tokens_rev, fn
      {:bracket, _, type, _} -> {:text, bracket_literal(type)}
      other -> other
    end)
  end

  defp bracket_literal(:image), do: "!["
  defp bracket_literal(:link), do: "["

  # ── Link Destination & Title Parser ──────────────────────────────────

  defp parse_inline_link_tail("(" <> rest, %{min_rparen_tail: min_tail})
       when byte_size(rest) >= min_tail do
    rest1 = skip_optional_link_ws(rest)

    with {:ok, dest, rest2} <- parse_link_dest(rest1),
         {:ok, title, rest3} <- parse_optional_link_title(rest2),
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

  defp parse_optional_link_title(rest) do
    trimmed = skip_optional_link_ws(rest)
    had_ws? = byte_size(trimmed) < byte_size(rest)

    case trimmed do
      ")" <> _ ->
        {:ok, nil, trimmed}

      <<quote_ch, after_quote::binary>>
      when had_ws? and quote_ch in [?", ?', ?(] ->
        closing = if quote_ch == ?(, do: ?), else: quote_ch

        case scan_link_title(after_quote, closing, []) do
          {:ok, title, after_title} ->
            {:ok, title, skip_optional_link_ws(after_title)}

          :error ->
            :error
        end

      _ ->
        :error
    end
  end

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

  defp resolve_emphasis(tokens) do
    tokens
    |> do_resolve_emphasis([], 1, %{})
    |> Enum.reverse()
    |> Enum.map(fn {_seq, token} -> delim_to_text(token) end)
  end

  defp do_resolve_emphasis([], acc_rev, _next_seq, _openers_bottom), do: acc_rev

  defp do_resolve_emphasis(
         [{:delim, _id, ch, count, orig, can_open, true} = closer | rest],
         acc_rev,
         next_seq,
         openers_bottom
       )
       when count > 0 do
    bottom_key = {ch, rem(orig, 3), can_open}
    bottom_seq = Map.get(openers_bottom, bottom_key, 0)

    case find_matching_opener(acc_rev, bottom_seq, closer, []) do
      {:found, opener_entry, between, before_rev} ->
        apply_emphasis_match(
          opener_entry,
          closer,
          between,
          before_rev,
          rest,
          next_seq,
          openers_bottom
        )

      :none ->
        updated_bottom = Map.put(openers_bottom, bottom_key, next_seq - 1)

        next_acc =
          if can_open do
            [{next_seq, closer} | acc_rev]
          else
            [{next_seq, {:text, String.duplicate(<<ch>>, count)}} | acc_rev]
          end

        do_resolve_emphasis(rest, next_acc, next_seq + 1, updated_bottom)
    end
  end

  defp do_resolve_emphasis([token | rest], acc_rev, next_seq, openers_bottom) do
    do_resolve_emphasis(rest, [{next_seq, token} | acc_rev], next_seq + 1, openers_bottom)
  end

  defp apply_emphasis_match(
         {o_seq, {:delim, o_id, ch, o_count, o_orig, o_open, o_close}},
         {:delim, c_id, ch, c_count, c_orig, c_open, c_close},
         between,
         before_rev,
         rest,
         next_seq,
         openers_bottom
       ) do
    use_n = if o_count >= 2 and c_count >= 2, do: 2, else: 1

    inner =
      between
      |> Enum.map(fn {_seq, token} -> delim_to_text(token) end)
      |> coalesce_text()

    wrapped = wrap_emphasis(ch, use_n, inner)

    updated_before_rev =
      if o_count - use_n > 0 do
        [
          {next_seq, wrapped},
          {o_seq, {:delim, o_id, ch, o_count - use_n, o_orig, o_open, o_close}}
          | before_rev
        ]
      else
        [{next_seq, wrapped} | before_rev]
      end

    remaining_c = c_count - use_n

    next_rest =
      if remaining_c > 0 do
        [{:delim, c_id, ch, remaining_c, c_orig, c_open, c_close} | rest]
      else
        rest
      end

    do_resolve_emphasis(next_rest, updated_before_rev, next_seq + 1, openers_bottom)
  end

  defp find_matching_opener([], _bottom_seq, _closer, _between), do: :none

  defp find_matching_opener([{seq, _} | _before_rev], bottom_seq, _closer, _between)
       when seq <= bottom_seq do
    :none
  end

  defp find_matching_opener(
         [{o_seq, {:delim, _, ch, o_count, o_orig, true, o_close} = opener} | before_rev],
         bottom_seq,
         {:delim, _, ch, c_count, c_orig, c_open, _c_close} = closer,
         between
       )
       when o_count > 0 do
    if valid_delim_pair?(ch, o_count, o_orig, o_close, c_count, c_orig, c_open) do
      {:found, {o_seq, opener}, between, before_rev}
    else
      find_matching_opener(before_rev, bottom_seq, closer, [{o_seq, opener} | between])
    end
  end

  defp find_matching_opener([head | tail], bottom_seq, closer, between) do
    find_matching_opener(tail, bottom_seq, closer, [head | between])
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

  defp prepend_text([{:text, prev} | rest], text), do: [{:text, prev <> text} | rest]
  defp prepend_text(acc, ""), do: acc
  defp prepend_text(acc, text), do: [{:text, text} | acc]

  defp coalesce_text(nodes), do: do_coalesce(nodes, [])

  defp do_coalesce([], acc), do: Enum.reverse(acc)
  defp do_coalesce([{:text, ""} | rest], acc), do: do_coalesce(rest, acc)

  defp do_coalesce([{:text, b} | rest], [{:text, a} | acc_tail]) do
    do_coalesce(rest, [{:text, a <> b} | acc_tail])
  end

  defp do_coalesce([head | rest], acc), do: do_coalesce(rest, [head | acc])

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

  defp compute_min_rparen_tail(raw) do
    case :binary.match(raw, ")") do
      :nomatch ->
        byte_size(raw) + 1

      {first_pos, 1} ->
        last_pos = find_last_byte(raw, ?), byte_size(raw) - 1, first_pos)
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
