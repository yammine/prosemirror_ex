defmodule ProsemirrorEx.Search.Query do
  @moduledoc """
  Compiled search query and safe, ReDoS-bounded regex execution for
  `ProsemirrorEx.Search`.
  """

  alias ProsemirrorEx.Search.Result

  @default_match_limit 1_000_000
  @default_match_limit_recursion 10_000

  @compile_opts [
    :case_sensitive,
    :regexp,
    :whole_word,
    :literal,
    :match_limit,
    :match_limit_recursion
  ]

  # Explicit Unicode word-character class used for `:whole_word` boundaries.
  # Across OTP 27+ (PCRE1 and PCRE2), PCRE1 (OTP 27) excludes combining marks
  # (`\p{M}`) and non-ASCII connector punctuation (`\p{Pc}`) from `\w` even under
  # `[:unicode, :ucp]`, while PCRE2 (OTP 28+) omits `\p{Mc}`, `\p{Me}`, and ZWJ
  # (`\x{200D}`). Using an explicit single character class ensures identical
  # fixed-length lookbehind/lookahead semantics across OTP 27+ (PCRE1 and PCRE2).
  @word_char_class "[\\p{L}\\p{N}\\p{M}\\p{Pc}\\x{200D}]"

  defstruct [
    :search,
    :regexp,
    :case_sensitive,
    :whole_word,
    :literal,
    :compiled,
    :empty?,
    :match_limit,
    :match_limit_recursion
  ]

  @type raw_query :: t() | String.t() | Regex.t() | {:regexp, String.t()}

  @type t :: %__MODULE__{
          search: String.t(),
          regexp: boolean(),
          case_sensitive: boolean(),
          whole_word: boolean(),
          literal: boolean(),
          compiled: Regex.t() | nil,
          empty?: boolean(),
          match_limit: pos_integer(),
          match_limit_recursion: pos_integer()
        }

  @doc """
  Compile a search query (`String.t()`, `Regex.t()`, `{:regexp, String.t()}`,
  or an existing `ProsemirrorEx.Search.Query.t()`) into a `%Query{}`.

  ## Options

  - `:case_sensitive` — defaults to `false` for strings; for `%Regex{}`, preserves
    the regex `:caseless` flag unless explicitly overridden.
  - `:regexp` — defaults to `false` for strings and `true` for `%Regex{}`.
  - `:whole_word` — defaults to `false`. When `true`, wraps the pattern with
    explicit Unicode word-character lookaround boundaries
    (`(?<![\\p{L}\\p{N}\\p{M}\\p{Pc}\\x{200D}])(?:...)(?![\\p{L}\\p{N}\\p{M}\\p{Pc}\\x{200D}])`)
    so behavior is identical across OTP 27+ (PCRE1 and PCRE2).
  - `:literal` — defaults to `false`. When `true`, disables `$&`/`$0`/`$1`/`$$`
    expansion in regex replacements.
  - `:match_limit` — PCRE backtrack limit (default `1_000_000`).
  - `:match_limit_recursion` — PCRE recursion limit (default `10_000`).
  """
  @spec compile(raw_query(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def compile(query, opts \\ [])

  def compile(%__MODULE__{} = query, opts) when is_list(opts) do
    Keyword.validate!(opts, @compile_opts)
    {:ok, query}
  end

  def compile({:regexp, pattern}, opts) when is_binary(pattern) and is_list(opts) do
    Keyword.validate!(opts, @compile_opts)
    compile(pattern, Keyword.put(opts, :regexp, true))
  end

  def compile(query, opts) when is_binary(query) and is_list(opts) do
    Keyword.validate!(opts, @compile_opts)

    if String.valid?(query) do
      compile_binary_query(query, opts)
    else
      {:error, "Invalid search query: pattern must be valid UTF-8"}
    end
  end

  def compile(%Regex{source: source} = regex, opts) when is_list(opts) do
    Keyword.validate!(opts, @compile_opts)

    if String.valid?(source) do
      compile_valid_regex(regex, source, opts)
    else
      {:error, "Invalid regular expression: pattern must be valid UTF-8"}
    end
  end

  def compile(query, opts) when is_list(opts) do
    Keyword.validate!(opts, @compile_opts)
    {:error, "Invalid search query: #{inspect(query)}"}
  end

  def compile(_query, opts) do
    raise ArgumentError, "Expected keyword options, got: #{inspect(opts)}"
  end

  defp compile_binary_query(query, opts) do
    regexp = Keyword.get(opts, :regexp, false)
    case_sensitive = Keyword.get(opts, :case_sensitive, false)
    whole_word = Keyword.get(opts, :whole_word, false)
    literal = Keyword.get(opts, :literal, false)
    match_limit = normalize_limit(Keyword.get(opts, :match_limit), @default_match_limit)

    match_limit_rec =
      normalize_limit(Keyword.get(opts, :match_limit_recursion), @default_match_limit_recursion)

    if query == "" or (regexp and empty_regex_source?(query)) do
      {:ok,
       %__MODULE__{
         search: query,
         regexp: regexp,
         case_sensitive: case_sensitive,
         whole_word: whole_word,
         literal: literal,
         compiled: nil,
         empty?: true,
         match_limit: match_limit,
         match_limit_recursion: match_limit_rec
       }}
    else
      compile_non_empty_binary_query(
        query,
        regexp,
        case_sensitive,
        whole_word,
        literal,
        match_limit,
        match_limit_rec
      )
    end
  end

  defp compile_non_empty_binary_query(
         query,
         regexp,
         case_sensitive,
         whole_word,
         literal,
         match_limit,
         match_limit_rec
       ) do
    analysis =
      if regexp, do: analyze_pcre(query, false), else: %{extended?: false, backslash_c?: false}

    if analysis.backslash_c? do
      {:error, "Invalid regular expression: \\C byte matching is not supported"}
    else
      base = if regexp, do: query, else: Regex.escape(query)
      flags = build_flags([:unicode, :ucp], case_sensitive)
      pattern = wrap_whole_word(base, whole_word, analysis.extended?)

      case Regex.compile(pattern, flags) do
        {:ok, compiled} ->
          {:ok,
           %__MODULE__{
             search: query,
             regexp: regexp,
             case_sensitive: case_sensitive,
             whole_word: whole_word,
             literal: literal,
             compiled: compiled,
             empty?: false,
             match_limit: match_limit,
             match_limit_recursion: match_limit_rec
           }}

        {:error, {reason, pos}} ->
          {:error, "Invalid regular expression: #{reason} at position #{pos}"}
      end
    end
  end

  defp compile_valid_regex(regex, source, opts) do
    orig_opts = Regex.opts(regex)
    has_cs_opt = Keyword.has_key?(opts, :case_sensitive)

    case_sensitive =
      if has_cs_opt, do: Keyword.fetch!(opts, :case_sensitive), else: :caseless not in orig_opts

    whole_word = Keyword.get(opts, :whole_word, false)
    literal = Keyword.get(opts, :literal, false)
    match_limit = normalize_limit(Keyword.get(opts, :match_limit), @default_match_limit)

    match_limit_rec =
      normalize_limit(Keyword.get(opts, :match_limit_recursion), @default_match_limit_recursion)

    if empty_regex_source?(source) do
      {:ok,
       %__MODULE__{
         search: source,
         regexp: true,
         case_sensitive: case_sensitive,
         whole_word: whole_word,
         literal: literal,
         compiled: nil,
         empty?: true,
         match_limit: match_limit,
         match_limit_recursion: match_limit_rec
       }}
    else
      compile_regex_struct(regex, orig_opts, %{
        case_sensitive: case_sensitive,
        has_cs_opt: has_cs_opt,
        whole_word: whole_word,
        literal: literal,
        match_limit: match_limit,
        match_limit_recursion: match_limit_rec
      })
    end
  end

  @doc false
  @spec run(t(), String.t()) :: {:ok, [[{integer(), integer()}]]} | {:error, String.t()}
  def run(%__MODULE__{empty?: true}, _subject), do: {:ok, []}

  def run(%__MODULE__{compiled: %Regex{} = regex} = query, subject) when is_binary(subject) do
    re_opts = [
      :global,
      {:capture, :all, :index},
      :report_errors,
      {:match_limit, query.match_limit},
      {:match_limit_recursion, query.match_limit_recursion}
    ]

    case :re.run(subject, Regex.re_pattern(regex), re_opts) do
      :nomatch ->
        {:ok, []}

      {:match, raw_matches} ->
        non_empty = Enum.filter(raw_matches, fn [{_s, len} | _] -> len > 0 end)
        {:ok, non_empty}

      {:error, reason} ->
        {:error, "Regex execution failed: #{inspect(reason)}"}
    end
  end

  @doc false
  @spec expand_replacement(t() | nil, String.t(), Result.t(), keyword()) :: String.t()
  def expand_replacement(query, replacement, %Result{} = result, opts \\ [])
      when is_binary(replacement) do
    literal? = Keyword.get(opts, :literal, if(query, do: query.literal, else: false))
    regexp? = if query, do: query.regexp, else: is_list(result.match)

    if regexp? and not literal? and is_list(result.match) do
      expand_match_string(replacement, result)
    else
      replacement
    end
  end

  @doc false
  @spec expand_match_string(String.t(), Result.t()) :: String.t()
  def expand_match_string(replacement, %Result{text: text, match: match})
      when is_binary(replacement) and is_list(match) do
    if String.contains?(replacement, "$") do
      Regex.replace(~r/\$(\$|&|\d{1,2})/, replacement, fn _, token ->
        expand_token(token, text, match)
      end)
    else
      replacement
    end
  end

  def expand_match_string(replacement, _result) when is_binary(replacement), do: replacement

  defp expand_token("$", _text, _match), do: "$"
  defp expand_token("&", text, _match), do: text
  defp expand_token("0", text, _match), do: text

  defp expand_token(digits, _text, match) do
    idx = String.to_integer(digits)
    Enum.at(match, idx) || ""
  end

  defp compile_regex_struct(%Regex{source: source} = regex, orig_opts, cfg) do
    analysis = analyze_pcre(source, :extended in orig_opts)

    if analysis.backslash_c? do
      {:error, "Invalid regular expression: \\C byte matching is not supported"}
    else
      recompile_or_reuse_regex(regex, source, orig_opts, cfg, analysis.extended?)
    end
  end

  defp recompile_or_reuse_regex(regex, source, orig_opts, cfg, extended?) do
    needs_recompile =
      cfg.whole_word or cfg.has_cs_opt or :unicode not in orig_opts or :ucp not in orig_opts

    if needs_recompile do
      extra = Enum.reject(orig_opts, &(&1 in [:caseless, :unicode, :ucp]))
      flags = build_flags([:unicode, :ucp | extra], cfg.case_sensitive)
      pattern = wrap_whole_word(source, cfg.whole_word, extended?)

      case Regex.compile(pattern, flags) do
        {:ok, compiled} ->
          {:ok, build_regex_query(source, compiled, cfg)}

        {:error, {reason, pos}} ->
          {:error, "Invalid regular expression: #{reason} at position #{pos}"}
      end
    else
      {:ok, build_regex_query(source, regex, cfg)}
    end
  end

  defp build_regex_query(source, compiled, cfg) do
    %__MODULE__{
      search: source,
      regexp: true,
      case_sensitive: cfg.case_sensitive,
      whole_word: cfg.whole_word,
      literal: cfg.literal,
      compiled: compiled,
      empty?: false,
      match_limit: cfg.match_limit,
      match_limit_recursion: cfg.match_limit_recursion
    }
  end

  defp wrap_whole_word(pattern, false, _extended?), do: pattern

  defp wrap_whole_word(pattern, true, true) do
    "(?<!#{@word_char_class})(?:" <> pattern <> "\n)(?!#{@word_char_class})"
  end

  defp wrap_whole_word(pattern, true, false) do
    "(?<!#{@word_char_class})(?:" <> pattern <> ")(?!#{@word_char_class})"
  end

  # Left-to-right PCRE scanner tracking top-level extended mode at the end of
  # `pattern` and detecting any unescaped `\C` byte-match escape outside
  # character classes, `\Q...\E` literals, `(?#...)` comments, and `#...\n`
  # extended-mode comments.
  defp analyze_pcre(pattern, initial_ext) do
    scan_pcre(pattern, initial_ext, [], false)
  end

  defp scan_pcre(<<>>, ext, _stack, has_c?) do
    %{extended?: ext, backslash_c?: has_c?}
  end

  defp scan_pcre(<<?\\, ?Q, rest::binary>>, ext, stack, has_c?) do
    scan_pcre(skip_quoted_literal(rest), ext, stack, has_c?)
  end

  defp scan_pcre(<<?\\, ?C, rest::binary>>, ext, stack, _has_c?) do
    scan_pcre(rest, ext, stack, true)
  end

  defp scan_pcre(<<?\\, _ch::utf8, rest::binary>>, ext, stack, has_c?) do
    scan_pcre(rest, ext, stack, has_c?)
  end

  defp scan_pcre(<<?\\, _byte, rest::binary>>, ext, stack, has_c?) do
    scan_pcre(rest, ext, stack, has_c?)
  end

  defp scan_pcre(<<?#, rest::binary>>, true, stack, has_c?) do
    scan_pcre(skip_line_comment(rest), true, stack, has_c?)
  end

  defp scan_pcre(<<?[, rest::binary>>, ext, stack, has_c?) do
    scan_pcre(skip_char_class(rest), ext, stack, has_c?)
  end

  defp scan_pcre(<<?(, ??, ?#, rest::binary>>, ext, stack, has_c?) do
    scan_pcre(skip_paren_comment(rest), ext, stack, has_c?)
  end

  defp scan_pcre(<<?(, ??, rest::binary>>, ext, stack, has_c?) do
    case parse_pcre_flags(rest) do
      {:directive, flags_bin, after_paren} ->
        scan_pcre(after_paren, apply_pcre_flags(ext, flags_bin), stack, has_c?)

      {:scoped, flags_bin, after_colon} ->
        scan_pcre(after_colon, apply_pcre_flags(ext, flags_bin), [ext | stack], has_c?)

      :other ->
        scan_pcre(rest, ext, [ext | stack], has_c?)
    end
  end

  defp scan_pcre(<<?(, rest::binary>>, ext, stack, has_c?) do
    scan_pcre(rest, ext, [ext | stack], has_c?)
  end

  defp scan_pcre(<<?), rest::binary>>, ext, stack, has_c?) do
    {next_ext, next_stack} = pop_scope(stack, ext)
    scan_pcre(rest, next_ext, next_stack, has_c?)
  end

  defp scan_pcre(<<_ch::utf8, rest::binary>>, ext, stack, has_c?) do
    scan_pcre(rest, ext, stack, has_c?)
  end

  defp scan_pcre(<<_byte, rest::binary>>, ext, stack, has_c?) do
    scan_pcre(rest, ext, stack, has_c?)
  end

  defp pop_scope([prev_ext | tail], _ext), do: {prev_ext, tail}
  defp pop_scope([], ext), do: {ext, []}

  defp skip_quoted_literal(<<>>), do: <<>>
  defp skip_quoted_literal(<<?\\, ?E, rest::binary>>), do: rest
  defp skip_quoted_literal(<<_ch::utf8, rest::binary>>), do: skip_quoted_literal(rest)
  defp skip_quoted_literal(<<_byte, rest::binary>>), do: skip_quoted_literal(rest)

  defp skip_line_comment(<<>>), do: <<>>
  defp skip_line_comment(<<?\n, rest::binary>>), do: rest
  defp skip_line_comment(<<_ch::utf8, rest::binary>>), do: skip_line_comment(rest)
  defp skip_line_comment(<<_byte, rest::binary>>), do: skip_line_comment(rest)

  defp skip_paren_comment(<<>>), do: <<>>
  defp skip_paren_comment(<<?), rest::binary>>), do: rest
  defp skip_paren_comment(<<_ch::utf8, rest::binary>>), do: skip_paren_comment(rest)
  defp skip_paren_comment(<<_byte, rest::binary>>), do: skip_paren_comment(rest)

  defp skip_char_class(<<?^, ?], rest::binary>>), do: do_skip_char_class(rest)
  defp skip_char_class(<<?^, rest::binary>>), do: do_skip_char_class(rest)
  defp skip_char_class(<<?], rest::binary>>), do: do_skip_char_class(rest)
  defp skip_char_class(rest), do: do_skip_char_class(rest)

  defp do_skip_char_class(<<>>), do: <<>>
  defp do_skip_char_class(<<?], rest::binary>>), do: rest

  defp do_skip_char_class(<<?\\, ?Q, rest::binary>>),
    do: do_skip_char_class(skip_quoted_literal(rest))

  defp do_skip_char_class(<<?\\, _ch::utf8, rest::binary>>), do: do_skip_char_class(rest)
  defp do_skip_char_class(<<?\\, _byte, rest::binary>>), do: do_skip_char_class(rest)

  defp do_skip_char_class(<<?[, ?:, rest::binary>>),
    do: do_skip_char_class(skip_posix_class(rest))

  defp do_skip_char_class(<<_ch::utf8, rest::binary>>), do: do_skip_char_class(rest)
  defp do_skip_char_class(<<_byte, rest::binary>>), do: do_skip_char_class(rest)

  defp skip_posix_class(<<>>), do: <<>>
  defp skip_posix_class(<<?:, ?], rest::binary>>), do: rest
  defp skip_posix_class(<<_ch::utf8, rest::binary>>), do: skip_posix_class(rest)
  defp skip_posix_class(<<_byte, rest::binary>>), do: skip_posix_class(rest)

  defp parse_pcre_flags(bin), do: do_parse_pcre_flags(bin, [], false)

  defp do_parse_pcre_flags(<<?), rest::binary>>, acc, true) when acc != [] do
    {:directive, acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  end

  defp do_parse_pcre_flags(<<?:, rest::binary>>, acc, true) when acc != [] do
    {:scoped, acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  end

  defp do_parse_pcre_flags(<<ch, rest::binary>>, acc, _has_flag?)
       when ch in [?a, ?i, ?m, ?n, ?s, ?x, ?U, ?J] do
    do_parse_pcre_flags(rest, [ch | acc], true)
  end

  defp do_parse_pcre_flags(<<?^, rest::binary>>, acc, _has_flag?) do
    do_parse_pcre_flags(rest, [?^ | acc], true)
  end

  defp do_parse_pcre_flags(<<?-, rest::binary>>, acc, has_flag?) do
    do_parse_pcre_flags(rest, [?- | acc], has_flag?)
  end

  defp do_parse_pcre_flags(_rest, _acc, _has_flag?), do: :other

  defp apply_pcre_flags(ext, flags_bin) do
    do_apply_pcre_flags(flags_bin, ext, false)
  end

  defp do_apply_pcre_flags(<<>>, ext, _neg?), do: ext

  defp do_apply_pcre_flags(<<?^, rest::binary>>, _ext, _neg?),
    do: do_apply_pcre_flags(rest, false, false)

  defp do_apply_pcre_flags(<<?-, rest::binary>>, ext, _neg?),
    do: do_apply_pcre_flags(rest, ext, true)

  defp do_apply_pcre_flags(<<?x, rest::binary>>, _ext, neg?),
    do: do_apply_pcre_flags(rest, not neg?, neg?)

  defp do_apply_pcre_flags(<<_, rest::binary>>, ext, neg?),
    do: do_apply_pcre_flags(rest, ext, neg?)

  defp build_flags(base, true), do: base
  defp build_flags(base, false), do: [:caseless | base]

  defp empty_regex_source?(source) when source in ["", "(?:)"], do: true
  defp empty_regex_source?(_source), do: false

  defp normalize_limit(val, _default) when is_integer(val) and val > 0, do: val
  defp normalize_limit(_val, default), do: default
end
