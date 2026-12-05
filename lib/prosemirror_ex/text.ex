defmodule ProsemirrorEx.Text do
  @moduledoc """
  Plain text extraction, text slicing, word/character counting, reading time
  estimation, and document statistics for ProseMirror documents.

  Works with any `ProsemirrorEx.Model.Schema` (including `Schema.Basic`,
  `Schema.List`, `Schema.Tiptap`, and custom schemas with `leafText` specs)
  using UTF-16 code-unit positions consistent with `ProsemirrorEx.Model.Node`.
  """

  alias ProsemirrorEx.Model.{Fragment, Node, Utf16}

  @default_block_separator "\n"
  @default_hard_break_text "\n"
  @default_wpm 200

  @text_opts [:block_separator, :hard_break_text, :leaf_text]
  @word_count_opts [:mode | @text_opts]
  @char_count_opts [:unit, :mode, :include_whitespace | @text_opts]
  @reading_time_opts [:wpm, :unit, :reading_unit, :mode | @text_opts]
  @stats_opts [:wpm, :mode | @text_opts]

  @type leaf_text_resolver ::
          String.t()
          | (Node.t() -> String.t())
          | %{optional(String.t()) => String.t() | (Node.t() -> String.t())}
          | nil

  @type text_option ::
          {:block_separator, String.t() | nil}
          | {:leaf_text, leaf_text_resolver()}
          | {:hard_break_text, String.t()}

  @type char_unit :: :graphemes | :codepoints | :utf16 | :bytes | :non_whitespace

  @type count_option ::
          text_option()
          | {:mode, :whitespace | :alphanumeric | char_unit()}
          | {:unit, char_unit()}
          | {:include_whitespace, boolean()}
          | {:wpm, number()}
          | {:reading_unit, :minutes | :seconds}

  @type stats_map :: %{
          words: non_neg_integer(),
          chars: non_neg_integer(),
          codepoints: non_neg_integer(),
          graphemes: non_neg_integer(),
          utf16_chars: non_neg_integer(),
          non_whitespace_chars: non_neg_integer(),
          reading_time: non_neg_integer(),
          reading_time_minutes: non_neg_integer(),
          reading_time_seconds: non_neg_integer()
        }

  @doc """
  Extracts plain text from `node`.

  ## Options
  - `:block_separator` — string inserted between blocks (default: `"\\n"`).
  - `:hard_break_text` — string emitted for `hard_break` / `hardBreak` /
    `linebreakReplacement` leaf nodes when no `leafText` is defined (default: `"\\n"`).
  - `:leaf_text` — overrides leaf node text resolution; accepts a string, a
    1-arity function `(node -> binary)`, or a map keyed by node type name
    (falling back to the node type's `spec["leafText"]` when a key is absent).
  """
  @spec to_text(Node.t(), [text_option()]) :: String.t()
  def to_text(node, opts \\ [])

  def to_text(%Node{} = node, opts) when is_list(opts) do
    Keyword.validate!(opts, @text_opts)
    do_to_text(node, opts)
  end

  def to_text(%Node{}, opts) do
    raise ArgumentError, "Expected keyword options, got: #{inspect(opts)}"
  end

  def to_text(other, _opts) do
    raise ArgumentError, "Expected a %ProsemirrorEx.Model.Node{}, got: #{inspect(other)}"
  end

  defp do_to_text(%Node{} = node, opts) do
    block_sep =
      validate_block_separator!(Keyword.get(opts, :block_separator, @default_block_separator))

    hard_break_text =
      validate_hard_break_text!(Keyword.get(opts, :hard_break_text, @default_hard_break_text))

    leaf_text_opt = validate_leaf_text!(Keyword.get(opts, :leaf_text))

    cond do
      Node.is_text(node) ->
        node.text || ""

      Node.is_leaf(node) ->
        resolve_leaf_text(node, leaf_text_opt, hard_break_text)

      true ->
        size = content_size(node)
        resolver = fn leaf -> resolve_leaf_text(leaf, leaf_text_opt, hard_break_text) end
        Node.text_between(node, 0, size, block_sep, resolver)
    end
  end

  @doc """
  Alias for `to_text/2`.
  """
  @spec plain_text(Node.t(), [text_option()]) :: String.t()
  def plain_text(node, opts \\ []), do: to_text(node, opts)

  @doc """
  Extracts plain text between UTF-16 positions `from` and `to` in `node`.

  Supports both keyword options (`block_separator: "\\n", leaf_text: ...`) and
  positional arguments (`text_between(node, from, to, block_sep, leaf_text)`).
  """
  @spec text_between(
          Node.t(),
          integer(),
          integer(),
          [text_option()] | String.t() | nil,
          leaf_text_resolver()
        ) :: String.t()
  def text_between(node, from, to, opts_or_block_sep \\ [], leaf_text \\ nil)

  def text_between(%Node{} = node, from, to, opts, _leaf_text)
      when is_integer(from) and is_integer(to) and is_list(opts) do
    Keyword.validate!(opts, @text_opts)

    block_sep =
      validate_block_separator!(Keyword.get(opts, :block_separator, @default_block_separator))

    hard_break_text =
      validate_hard_break_text!(Keyword.get(opts, :hard_break_text, @default_hard_break_text))

    leaf_text_opt = validate_leaf_text!(Keyword.get(opts, :leaf_text))
    do_text_between(node, from, to, block_sep, leaf_text_opt, hard_break_text)
  end

  def text_between(%Node{} = node, from, to, block_sep, leaf_text)
      when is_integer(from) and is_integer(to) and (is_binary(block_sep) or is_nil(block_sep)) do
    validated_leaf_text = validate_leaf_text!(leaf_text)
    do_text_between(node, from, to, block_sep, validated_leaf_text, @default_hard_break_text)
  end

  def text_between(other, _from, _to, _opts_or_block_sep, _leaf_text) do
    raise ArgumentError,
          "Invalid arguments for text_between: expected (%Node{}, integer, integer, ...), got: #{inspect(other)}"
  end

  defp do_text_between(_node, from, to, _block_sep, _leaf_text_opt, _hard_break_text)
       when to <= from do
    ""
  end

  defp do_text_between(node, from, to, block_sep, leaf_text_opt, hard_break_text) do
    cond do
      Node.is_text(node) ->
        Utf16.slice(node.text || "", max(0, from), to)

      Node.is_leaf(node) ->
        if from < 1 and to > 0 do
          resolve_leaf_text(node, leaf_text_opt, hard_break_text)
        else
          ""
        end

      true ->
        resolver = fn leaf -> resolve_leaf_text(leaf, leaf_text_opt, hard_break_text) end
        Node.text_between(node, from, to, block_sep, resolver)
    end
  end

  @doc """
  Counts words in `doc`.

  Uses `to_text(doc, opts)` and splits on Unicode whitespace by default
  (`mode: :whitespace`), or counts alphanumeric tokens when `mode: :alphanumeric`.
  Returns `0` for empty or whitespace-only documents.
  """
  @spec word_count(Node.t(), [count_option()]) :: non_neg_integer()
  def word_count(doc, opts \\ [])

  def word_count(%Node{} = doc, opts) when is_list(opts) do
    Keyword.validate!(opts, @word_count_opts)
    do_word_count(doc, opts)
  end

  def word_count(%Node{}, opts) do
    raise ArgumentError, "Expected keyword options, got: #{inspect(opts)}"
  end

  def word_count(other, _opts) do
    raise ArgumentError, "Expected a %ProsemirrorEx.Model.Node{}, got: #{inspect(other)}"
  end

  defp do_word_count(doc, opts) do
    text = do_to_text(doc, opts)
    mode = Keyword.get(opts, :mode, :whitespace)
    count_words_in_text(text, mode)
  end

  @doc """
  Counts characters in `doc` using `to_text(doc, opts)`.

  ## Options
  - `:unit` (or `:mode`) — `:graphemes` (default), `:codepoints`, `:utf16`,
    `:bytes`, or `:non_whitespace` (alias for `include_whitespace: false`).
  - `:include_whitespace` — whether whitespace characters are counted (default: `true`).
  """
  @spec char_count(Node.t(), [count_option()]) :: non_neg_integer()
  def char_count(doc, opts \\ [])

  def char_count(%Node{} = doc, opts) when is_list(opts) do
    Keyword.validate!(opts, @char_count_opts)
    text = do_to_text(doc, opts)
    raw_unit = Keyword.get(opts, :unit) || Keyword.get(opts, :mode) || :graphemes
    include_ws? = Keyword.get(opts, :include_whitespace, true)

    {unit, include_ws?} =
      case raw_unit do
        :non_whitespace -> {:graphemes, false}
        other -> {other, include_ws?}
      end

    target = if include_ws?, do: text, else: strip_whitespace(text)
    count_chars_in_text(target, unit)
  end

  def char_count(%Node{}, opts) do
    raise ArgumentError, "Expected keyword options, got: #{inspect(opts)}"
  end

  def char_count(other, _opts) do
    raise ArgumentError, "Expected a %ProsemirrorEx.Model.Node{}, got: #{inspect(other)}"
  end

  @doc """
  Estimates reading time for `doc` in minutes (default) or seconds.

  ## Options
  - `:wpm` — reading speed in words per minute (default: `200`; must be `> 0`).
  - `:unit` (or `:reading_unit`) — `:minutes` (default) or `:seconds`.
  """
  @spec reading_time(Node.t(), [count_option()]) :: non_neg_integer()
  def reading_time(doc, opts \\ [])

  def reading_time(%Node{} = doc, opts) when is_list(opts) do
    Keyword.validate!(opts, @reading_time_opts)
    wpm = validate_wpm!(Keyword.get(opts, :wpm, @default_wpm))
    unit = Keyword.get(opts, :unit) || Keyword.get(opts, :reading_unit) || :minutes
    words = do_word_count(doc, opts)
    compute_reading_time(words, wpm, unit)
  end

  def reading_time(%Node{}, opts) do
    raise ArgumentError, "Expected keyword options, got: #{inspect(opts)}"
  end

  def reading_time(other, _opts) do
    raise ArgumentError, "Expected a %ProsemirrorEx.Model.Node{}, got: #{inspect(other)}"
  end

  @doc """
  Computes text statistics for `doc` in a single document traversal.
  """
  @spec stats(Node.t(), [count_option()]) :: stats_map()
  def stats(doc, opts \\ [])

  def stats(%Node{} = doc, opts) when is_list(opts) do
    Keyword.validate!(opts, @stats_opts)
    wpm = validate_wpm!(Keyword.get(opts, :wpm, @default_wpm))
    word_mode = Keyword.get(opts, :mode, :whitespace)
    text = do_to_text(doc, opts)

    words = count_words_in_text(text, word_mode)
    graphemes = String.length(text)
    codepoints = count_codepoints(text, 0)
    utf16_chars = Utf16.length(text)
    non_ws_chars = text |> strip_whitespace() |> String.length()
    minutes = compute_reading_time(words, wpm, :minutes)
    seconds = compute_reading_time(words, wpm, :seconds)

    %{
      words: words,
      chars: graphemes,
      codepoints: codepoints,
      graphemes: graphemes,
      utf16_chars: utf16_chars,
      non_whitespace_chars: non_ws_chars,
      reading_time: minutes,
      reading_time_minutes: minutes,
      reading_time_seconds: seconds
    }
  end

  def stats(%Node{}, opts) do
    raise ArgumentError, "Expected keyword options, got: #{inspect(opts)}"
  end

  def stats(other, _opts) do
    raise ArgumentError, "Expected a %ProsemirrorEx.Model.Node{}, got: #{inspect(other)}"
  end

  # ── Private Helpers ──────────────────────────────────────────────────

  defp content_size(%Node{content: %Fragment{size: size}}), do: size
  defp content_size(%Node{content: nil}), do: 0

  defp validate_block_separator!(val) when is_binary(val) or is_nil(val), do: val

  defp validate_block_separator!(other) do
    raise ArgumentError, "Invalid :block_separator option: #{inspect(other)}"
  end

  defp validate_hard_break_text!(val) when is_binary(val), do: val

  defp validate_hard_break_text!(other) do
    raise ArgumentError, "Invalid :hard_break_text option: #{inspect(other)}"
  end

  defp validate_leaf_text!(nil), do: nil
  defp validate_leaf_text!(val) when is_binary(val), do: val
  defp validate_leaf_text!(val) when is_function(val, 1), do: val
  defp validate_leaf_text!(val) when is_map(val) and not is_struct(val), do: val

  defp validate_leaf_text!(other) do
    raise ArgumentError, "Invalid :leaf_text option: #{inspect(other)}"
  end

  defp resolve_leaf_text(node, leaf_text_opt, hard_break_text) do
    case resolve_explicit_leaf_text(node, leaf_text_opt) do
      {:ok, value} -> value
      :fallback -> resolve_spec_leaf_text(node, hard_break_text)
    end
  end

  defp resolve_explicit_leaf_text(_node, nil), do: :fallback
  defp resolve_explicit_leaf_text(_node, text) when is_binary(text), do: {:ok, text}

  defp resolve_explicit_leaf_text(node, fun) when is_function(fun, 1) do
    {:ok, coerce_text(fun.(node))}
  end

  defp resolve_explicit_leaf_text(node, map) when is_map(map) do
    type_name = Map.get(node.type, :name)

    case Map.fetch(map, type_name) do
      {:ok, fun} when is_function(fun, 1) -> {:ok, coerce_text(fun.(node))}
      {:ok, text} -> {:ok, coerce_text(text)}
      :error -> :fallback
    end
  end

  defp resolve_spec_leaf_text(node, hard_break_text) do
    spec = Map.get(node.type, :spec) || %{}
    spec_leaf = spec["leafText"] || spec[:leafText]

    cond do
      is_function(spec_leaf, 1) ->
        coerce_text(spec_leaf.(node))

      is_binary(spec_leaf) ->
        spec_leaf

      hard_break?(node, spec) ->
        hard_break_text

      true ->
        ""
    end
  end

  defp hard_break?(node, spec) do
    Map.get(spec, "linebreakReplacement") == true or
      Map.get(spec, :linebreakReplacement) == true or
      Map.get(node.type, :name) in ["hard_break", "hardBreak"]
  end

  defp coerce_text(val) when is_binary(val), do: val
  defp coerce_text(nil), do: ""
  defp coerce_text(val), do: to_string(val)

  defp count_words_in_text(text, mode) when mode in [:whitespace, :alphanumeric] do
    do_count_words(text, mode)
  end

  defp count_words_in_text(_text, mode) do
    raise ArgumentError, "Invalid word count mode: #{inspect(mode)}"
  end

  defp do_count_words("", _mode), do: 0

  defp do_count_words(text, :whitespace) do
    text
    |> String.split(~r/\s+/u, trim: true)
    |> length()
  end

  defp do_count_words(text, :alphanumeric) do
    ~r/[\p{L}\p{N}][\p{L}\p{N}\p{M}]*/u
    |> Regex.scan(text)
    |> length()
  end

  defp strip_whitespace(text), do: String.replace(text, ~r/\s+/u, "")

  defp count_chars_in_text(text, :graphemes), do: String.length(text)
  defp count_chars_in_text(text, :codepoints), do: count_codepoints(text, 0)
  defp count_chars_in_text(text, :utf16), do: Utf16.length(text)
  defp count_chars_in_text(text, :bytes), do: byte_size(text)

  defp count_chars_in_text(_text, unit) do
    raise ArgumentError, "Invalid char count unit: #{inspect(unit)}"
  end

  defp count_codepoints(<<>>, acc), do: acc
  defp count_codepoints(<<_::utf8, rest::binary>>, acc), do: count_codepoints(rest, acc + 1)
  defp count_codepoints(<<_, rest::binary>>, acc), do: count_codepoints(rest, acc + 1)

  defp validate_wpm!(wpm) when is_number(wpm) and wpm > 0, do: wpm

  defp validate_wpm!(wpm) do
    raise ArgumentError, "Expected :wpm to be a positive number, got: #{inspect(wpm)}"
  end

  defp compute_reading_time(0, _wpm, unit) when unit in [:minutes, :seconds], do: 0

  defp compute_reading_time(words, wpm, :minutes) do
    trunc(:math.ceil(words / wpm))
  end

  defp compute_reading_time(words, wpm, :seconds) do
    trunc(:math.ceil(words * 60 / wpm))
  end

  defp compute_reading_time(_words, _wpm, unit) do
    raise ArgumentError, "Invalid reading time unit: #{inspect(unit)}"
  end
end
