defmodule ProsemirrorEx.HTML.Sanitizer do
  @moduledoc """
  Shared XSS defense-in-depth utilities for HTML escaping, entity decoding,
  URL scheme sanitization, and dangerous tag/attribute filtering.

  Pure Elixir with zero external dependencies.
  """

  @default_allowed_schemes ["http", "https", "mailto", "tel"]
  @sanitize_url_opts [:allowed_schemes, :allow_data_images]

  @dangerous_tags MapSet.new([
                    "script",
                    "style",
                    "svg",
                    "math",
                    "iframe",
                    "frame",
                    "frameset",
                    "object",
                    "embed",
                    "applet",
                    "noscript",
                    "template",
                    "head",
                    "title",
                    "base",
                    "meta",
                    "link",
                    "form",
                    "input",
                    "button",
                    "textarea",
                    "select",
                    "option",
                    "xmp",
                    "plaintext",
                    "noembed",
                    "noframes"
                  ])

  @raw_text_tags MapSet.new([
                   "script",
                   "style",
                   "textarea",
                   "title",
                   "noscript",
                   "iframe",
                   "xmp",
                   "plaintext",
                   "noembed",
                   "noframes"
                 ])

  @void_tags MapSet.new([
               "area",
               "base",
               "br",
               "col",
               "embed",
               "hr",
               "img",
               "input",
               "link",
               "meta",
               "param",
               "source",
               "track",
               "wbr"
             ])

  @dangerous_attrs MapSet.new([
                     "srcdoc",
                     "formaction",
                     "xlink:href",
                     "action",
                     "background",
                     "dynsrc",
                     "lowsrc",
                     "srcset",
                     "imagesrcset",
                     "ping"
                   ])

  @url_attrs MapSet.new([
               "href",
               "src",
               "cite",
               "poster",
               "data",
               "action",
               "formaction",
               "xlink:href"
             ])

  @named_entities %{
    "amp" => "&",
    "AMP" => "&",
    "lt" => "<",
    "LT" => "<",
    "gt" => ">",
    "GT" => ">",
    "quot" => "\"",
    "QUOT" => "\"",
    "apos" => "'",
    "nbsp" => "\u00A0",
    "Tab" => "\t",
    "tab" => "\t",
    "NewLine" => "\n",
    "newline" => "\n",
    "colon" => ":",
    "sol" => "/",
    "lpar" => "(",
    "rpar" => ")",
    "semi" => ";",
    "comma" => ",",
    "period" => ".",
    "excl" => "!",
    "num" => "#",
    "dollar" => "$",
    "percnt" => "%",
    "ast" => "*",
    "plus" => "+",
    "equals" => "=",
    "quest" => "?",
    "commat" => "@",
    "lsqb" => "[",
    "rsqb" => "]",
    "lcub" => "{",
    "rcub" => "}",
    "verbar" => "|",
    "copy" => "©",
    "reg" => "®",
    "trade" => "™",
    "mdash" => "—",
    "ndash" => "–",
    "hellip" => "…",
    "lsquo" => "‘",
    "rsquo" => "’",
    "ldquo" => "“",
    "rdquo" => "”",
    "laquo" => "«",
    "raquo" => "»",
    "bull" => "•",
    "middot" => "·",
    "times" => "×",
    "divide" => "÷",
    "plusmn" => "±",
    "deg" => "°"
  }

  @entity_regex ~r/&(?:#[xX]([0-9a-fA-F]+);?|#([0-9]+);?|([a-zA-Z][a-zA-Z0-9]*);)/
  @event_handler_regex ~r/\Aon[a-z0-9_-]*\z/i
  @tag_name_regex ~r/\A[a-zA-Z][a-zA-Z0-9:-]*\z/
  @attr_name_regex ~r/\A[a-zA-Z_:][a-zA-Z0-9_.:-]*\z/
  @scheme_regex ~r/\A([a-z][a-z0-9+.-]*):(.*)\z/s
  @data_raster_regex ~r/\Aimage\/(?:png|jpeg|jpg|gif|webp);base64,[a-z0-9+\/]+=*\z/i
  @control_ws_regex ~r/[\x00-\x20\x7F\x{0085}\p{Cc}\p{Z}\p{Cf}]+/u
  @control_chars_regex ~r/[\x00-\x1F\x7F]+/

  @doc """
  Escapes `&`, `<`, `>`, `"`, and `'` as HTML entities, returning a binary.
  """
  @spec escape_html(String.t()) :: String.t()
  def escape_html(str) when is_binary(str) do
    str |> escape_html_iodata() |> IO.iodata_to_binary()
  end

  @doc """
  Escapes `&`, `<`, `>`, `"`, and `'` as HTML entities, returning iodata.
  """
  @spec escape_html_iodata(String.t()) :: iodata()
  def escape_html_iodata(str) when is_binary(str) do
    do_escape_iodata(str, 0, 0, [])
  end

  defp do_escape_iodata(str, start, pos, acc) when pos == byte_size(str) do
    case acc do
      [] -> str
      _ -> Enum.reverse([binary_slice(str, start, pos - start) | acc])
    end
  end

  defp do_escape_iodata(str, start, pos, acc) do
    case :binary.at(str, pos) do
      ?& -> flush_escape(str, start, pos, "&amp;", acc)
      ?< -> flush_escape(str, start, pos, "&lt;", acc)
      ?> -> flush_escape(str, start, pos, "&gt;", acc)
      ?" -> flush_escape(str, start, pos, "&quot;", acc)
      ?' -> flush_escape(str, start, pos, "&#39;", acc)
      _ -> do_escape_iodata(str, start, pos + 1, acc)
    end
  end

  defp flush_escape(str, start, pos, entity, acc) do
    acc =
      if pos > start do
        [entity, binary_slice(str, start, pos - start) | acc]
      else
        [entity | acc]
      end

    do_escape_iodata(str, pos + 1, pos + 1, acc)
  end

  @doc """
  Decodes named, decimal numeric, and hexadecimal numeric HTML entities.
  Rejects null codepoints, UTF-16 surrogates, and out-of-range codepoints.
  """
  @spec decode_entities(String.t()) :: String.t()
  def decode_entities(str) when is_binary(str) do
    if String.contains?(str, "&") do
      Regex.replace(@entity_regex, str, fn full, hex, dec, named ->
        cond do
          hex != "" -> decode_codepoint(hex, 16)
          dec != "" -> decode_codepoint(dec, 10)
          named != "" -> Map.get(@named_entities, named, full)
          true -> full
        end
      end)
    else
      copy_if_pinned(str)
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

  defp decode_codepoint(digits, base) do
    trimmed = strip_leading_zeros(digits)
    max_len = if base == 16, do: 6, else: 7

    if trimmed == "" or byte_size(trimmed) > max_len do
      ""
    else
      case Integer.parse(trimmed, base) do
        {cp, ""} when cp > 0 and cp <= 0x10FFFF and (cp < 0xD800 or cp > 0xDFFF) ->
          <<cp::utf8>>

        _ ->
          ""
      end
    end
  end

  defp strip_leading_zeros(<<"0", rest::binary>>), do: strip_leading_zeros(rest)
  defp strip_leading_zeros(rest), do: rest

  @doc """
  Sanitizes a URL string against an allowlist of safe schemes.

  Returns the cleaned URL string if safe, or `nil` if the URL is empty,
  malformed, non-binary, protocol-relative (`//evil.com`), backslash-prefixed
  (`\\evil.com`, `/\\evil.com`, `\\/evil.com`), or uses a disallowed/dangerous
  scheme (such as `javascript:`, `vbscript:`, `data:text/html`,
  `data:image/svg+xml`, etc.).

  Normal single-slash and path-relative URLs (`/path/to/page`, `./foo`,
  `../bar`, `#anchor`, `?query`) are preserved.

  Raises `ArgumentError` if `opts` contains unknown option keys or is not a
  keyword list.

  ## Options
  - `:allowed_schemes` — list of allowed lowercase schemes
    (default: `["http", "https", "mailto", "tel"]`).
  - `:allow_data_images` — allow `data:image/(png|jpeg|gif|webp);base64,...`
    (default: `false`; never permits `svg+xml` or `text/html`).
  """
  @spec sanitize_url(term(), keyword()) :: String.t() | nil
  def sanitize_url(url, opts \\ [])

  def sanitize_url(url, opts) when is_binary(url) and is_list(opts) do
    Keyword.validate!(opts, @sanitize_url_opts)

    if String.valid?(url) do
      trimmed = url |> String.replace(@control_chars_regex, "") |> String.trim()

      if trimmed == "" do
        nil
      else
        canonical = canonicalize_url_for_scheme(trimmed)

        if network_path_or_backslash_prefixed?(canonical) do
          nil
        else
          check_url_scheme(canonical, trimmed, opts)
        end
      end
    else
      nil
    end
  end

  def sanitize_url(_url, opts) when is_list(opts) do
    Keyword.validate!(opts, @sanitize_url_opts)
    nil
  end

  def sanitize_url(_url, opts) do
    raise ArgumentError, "Expected keyword options, got: #{inspect(opts)}"
  end

  @doc """
  Returns `true` if `url` passes `sanitize_url/2`.
  """
  @spec safe_url?(term(), keyword()) :: boolean()
  def safe_url?(url, opts \\ []) do
    sanitize_url(url, opts) != nil
  end

  @doc """
  Returns `true` if `tag` (case-insensitive) is a dangerous HTML tag whose
  subtree must be dropped during parsing.
  """
  @spec dangerous_tag?(String.t()) :: boolean()
  def dangerous_tag?(tag) when is_binary(tag) do
    MapSet.member?(@dangerous_tags, String.downcase(tag))
  end

  @doc """
  Returns `true` if `tag` (case-insensitive) is a raw-text element in HTML
  (`script`, `style`, `textarea`, `title`, `noscript`, `iframe`, `xmp`,
  `plaintext`, `noembed`, `noframes`).
  """
  @spec raw_text_tag?(String.t()) :: boolean()
  def raw_text_tag?(tag) when is_binary(tag) do
    MapSet.member?(@raw_text_tags, String.downcase(tag))
  end

  @doc """
  Returns `true` if `tag` (case-insensitive) is an HTML5 void element.
  """
  @spec void_tag?(String.t()) :: boolean()
  def void_tag?(tag) when is_binary(tag) do
    MapSet.member?(@void_tags, String.downcase(tag))
  end

  @doc """
  Returns `true` if `attr` is an event handler (`on*`) or known dangerous attribute.
  """
  @spec dangerous_attr?(String.t(), keyword()) :: boolean()
  def dangerous_attr?(attr, opts \\ []) when is_binary(attr) do
    lower = String.downcase(attr)
    allow_unsafe? = Keyword.get(opts, :allow_unsafe_attrs, false)

    if allow_unsafe? do
      false
    else
      Regex.match?(@event_handler_regex, lower) or
        MapSet.member?(@dangerous_attrs, lower) or
        (lower == "style" and Keyword.get(opts, :strip_style_attr, false))
    end
  end

  @doc """
  Returns `true` if `attr` holds a URL value that must be sanitized.
  """
  @spec url_attr?(String.t()) :: boolean()
  def url_attr?(attr) when is_binary(attr) do
    MapSet.member?(@url_attrs, String.downcase(attr))
  end

  @doc """
  Validates an HTML element tag name against `\\A[a-zA-Z][a-zA-Z0-9:-]*\\z`.
  """
  @spec valid_tag_name?(String.t()) :: boolean()
  def valid_tag_name?(tag) when is_binary(tag), do: Regex.match?(@tag_name_regex, tag)
  def valid_tag_name?(_), do: false

  @doc """
  Validates an HTML attribute name against `\\A[a-zA-Z_:][a-zA-Z0-9_.:-]*\\z`.
  """
  @spec valid_attr_name?(String.t()) :: boolean()
  def valid_attr_name?(attr) when is_binary(attr), do: Regex.match?(@attr_name_regex, attr)
  def valid_attr_name?(_), do: false

  defp network_path_or_backslash_prefixed?(<<"//", _::binary>>), do: true
  defp network_path_or_backslash_prefixed?(<<"/\\", _::binary>>), do: true
  defp network_path_or_backslash_prefixed?(<<"\\", _::binary>>), do: true
  defp network_path_or_backslash_prefixed?(_), do: false

  defp canonicalize_url_for_scheme(url) do
    url
    |> decode_entities_loop(3)
    |> String.trim()
    |> String.replace(@control_ws_regex, "")
    |> String.downcase()
  end

  defp decode_entities_loop(str, 0), do: str

  defp decode_entities_loop(str, remaining) do
    decoded = decode_entities(str)
    if decoded == str, do: str, else: decode_entities_loop(decoded, remaining - 1)
  end

  defp check_url_scheme(canonical, cleaned, opts) do
    [prefix | _] = String.split(canonical, ["/", "?", "#"], parts: 2)
    decoded_prefix = canonicalize_scheme_prefix(prefix)

    case Regex.run(@scheme_regex, decoded_prefix) do
      [_, scheme, rest] ->
        allowed =
          opts
          |> Keyword.get(:allowed_schemes, @default_allowed_schemes)
          |> Enum.map(&String.downcase/1)

        cond do
          scheme in allowed ->
            cleaned

          scheme == "data" and Keyword.get(opts, :allow_data_images, false) ->
            decoded_canonical =
              canonical
              |> decode_scheme_percent()
              |> String.downcase()

            full_rest =
              case Regex.run(@scheme_regex, decoded_canonical) do
                [_, "data", r] -> r
                _ -> rest
              end

            if Regex.match?(@data_raster_regex, full_rest), do: cleaned, else: nil

          true ->
            nil
        end

      nil ->
        # Relative URL (no scheme before /, ?, or #)
        cleaned
    end
  end

  defp canonicalize_scheme_prefix(prefix) do
    prefix
    |> decode_scheme_percent_loop(3)
    |> decode_entities_loop(3)
    |> decode_scheme_percent_loop(2)
    |> String.trim()
    |> String.replace(@control_ws_regex, "")
    |> String.downcase()
  end

  defp decode_scheme_percent_loop(str, 0), do: str

  defp decode_scheme_percent_loop(str, remaining) do
    decoded = decode_scheme_percent(str)
    if decoded == str, do: str, else: decode_scheme_percent_loop(decoded, remaining - 1)
  end

  defp decode_scheme_percent(str) do
    if String.contains?(str, "%") do
      Regex.replace(~r/%([0-9a-fA-F]{2})/, str, fn full, hex ->
        case Integer.parse(hex, 16) do
          {byte, ""} when byte in 0x00..0x7F -> <<byte>>
          _ -> full
        end
      end)
    else
      str
    end
  end
end
