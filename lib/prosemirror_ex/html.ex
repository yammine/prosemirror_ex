defmodule ProsemirrorEx.HTML do
  @moduledoc """
  Zero-dependency, XSS-safe HTML and HEEx serialization and HTML5-tolerant
  parsing for `ProsemirrorEx` documents.

  Resolves `toDOM` and `parseDOM` rules in priority order:
  1. Explicit overrides via `opts` (`:nodes`, `:marks`, `:rules`)
  2. Rules defined in a `NodeType`/`MarkType` spec map (`"toDOM"` / `"parseDOM"`,
     `"to_dom"` / `"parse_dom"`, or atom equivalents)
  3. Built-in DOM rules for `ProsemirrorEx.Schema.Basic`,
     `ProsemirrorEx.Schema.List`, and `ProsemirrorEx.Schema.Tiptap` (plus
     standard table fallbacks)

  ## Security

  - Escapes `&`, `<`, `>`, `"`, and `'` in all serialized text nodes and
    double-quoted HTML attributes.
  - Validates and sanitizes URLs (`href`, `src`, etc.) on **both** parse and
    serialize paths, decoding HTML entities and stripping ASCII control/whitespace
    obfuscation before checking against allowed schemes (`http`, `https`,
    `mailto`, `tel`, and relative URLs by default).
  - Strips dangerous elements (`<script>`, `<style>`, `<svg>`, `<math>`,
    `<iframe>`, `<object>`, `<embed>`, `<form>`, etc.) and their entire subtrees,
    as well as `on*` event handler and unsafe attributes (`srcdoc`, `formaction`,
    `xlink:href`, etc.).
  - Returns `{:safe, iodata}` from `to_heex/2` with zero `phoenix_html`
    compile-time or runtime dependency.

  ## Examples

      iex> alias ProsemirrorEx.HTML
      iex> alias ProsemirrorEx.Schema.Tiptap
      iex> schema = Tiptap.schema()
      iex> {:ok, doc} = HTML.parse(schema, ~s|<p><strong>Safe</strong> <script>alert(1)</script><a href="javascript:evil()">bad</a></p>|)
      iex> HTML.to_html(doc)
      "<p><strong>Safe</strong> bad</p>"
      iex> {:safe, iodata} = HTML.to_heex(doc)
      iex> IO.iodata_to_binary(iodata)
      "<p><strong>Safe</strong> bad</p>"
  """

  alias ProsemirrorEx.HTML.{Parser, Sanitizer, Serializer}
  alias ProsemirrorEx.Model.{Fragment, Node, Schema}

  @serialize_opts [
    :nodes,
    :marks,
    :sanitize_urls,
    :allowed_schemes,
    :allow_data_images,
    :xml_void_tags,
    :allow_unsafe_tags,
    :allow_unsafe_attrs,
    :strip_style_attr
  ]

  @parse_opts [
    :top_node,
    :preserve_whitespace,
    :rules,
    :allowed_schemes,
    :allow_data_images,
    :normalize_lists,
    :max_depth
  ]

  @doc """
  Serializes a `%Node{}` (or `%Fragment{}`) to HTML iodata.

  Custom `toDOM` callbacks (whether defined in the schema spec or passed via
  `:nodes` / `:marks`) must return list or tuple `DOMOutputSpec`s (for example
  `["span", %{"class" => "mention"}, 0]` or `{"span", %{"class" => "mention"}, 0}`),
  **not** raw HTML strings or Phoenix `~H` (`%Phoenix.LiveView.Rendered{}`)
  structs.

  ## Options
  - `:nodes` — map of node name => `toDOM` function or `DOMOutputSpec` (list or
    tuple spec).
  - `:marks` — map of mark name => `toDOM` function, `DOMOutputSpec` (list or
    tuple spec), or `nil` (to omit the mark).
  - `:sanitize_urls` — enforce URL scheme allowlist (default: `true`).
  - `:allowed_schemes` — allowed URL schemes
    (default: `["http", "https", "mailto", "tel"]`).
  - `:allow_data_images` — permit `data:image/(png|jpeg|gif|webp);base64,...`
    (default: `false`).
  - `:xml_void_tags` — emit self-closing `/>` on HTML5 void tags
    (default: `false`).
  - `:strip_style_attr` — strip `style` attributes during serialization
    (default: `true`). Setting `strip_style_attr: false` allows `style`
    attributes to be emitted, but **warning**: `ProsemirrorEx.HTML` does not
    parse or validate CSS property values, so enabling this on untrusted
    documents risks CSS injection (such as `url(...)` exfiltration or UI
    redressing). Prefer `data-*` attributes or allowlisted CSS classes instead,
    or strictly validate inline CSS values in your custom `toDOM` callback.
  - `:allow_unsafe_tags` — allow tags normally blocked by the sanitizer
    (default: `false`).
  - `:allow_unsafe_attrs` — allow attributes normally stripped by the sanitizer
    (default: `false`).
  """
  @spec to_iodata(Node.t() | Fragment.t(), keyword()) :: iodata()
  def to_iodata(node_or_frag, opts \\ [])

  def to_iodata(node_or_frag, opts) when is_list(opts) do
    Keyword.validate!(opts, @serialize_opts)
    Serializer.to_iodata(node_or_frag, opts)
  end

  def to_iodata(_node_or_frag, opts) do
    raise ArgumentError, "Expected keyword options, got: #{inspect(opts)}"
  end

  @doc """
  Serializes a `%Node{}` (or `%Fragment{}`) to an HTML string.
  """
  @spec to_html(Node.t() | Fragment.t(), keyword()) :: String.t()
  def to_html(node_or_frag, opts \\ []) do
    node_or_frag |> to_iodata(opts) |> IO.iodata_to_binary()
  end

  @doc """
  Serializes a `%Node{}` (or `%Fragment{}`) to a `{:safe, iodata}` tuple
  compatible with Phoenix HEEx (`Phoenix.HTML.Safe`) with zero runtime
  dependencies.

  Intended for read-only rendering in HEEx templates (e.g.
  `{ProsemirrorEx.HTML.to_heex(@doc)}`). When mounting an active client-side
  ProseMirror or Tiptap editor inside a Phoenix LiveView, always place
  `phx-update="ignore"` on the editor container element so LiveView DOM patches
  do not overwrite editor-managed DOM state.
  """
  @spec to_heex(Node.t() | Fragment.t(), keyword()) :: {:safe, iodata()}
  def to_heex(node_or_frag, opts \\ []) do
    {:safe, to_iodata(node_or_frag, opts)}
  end

  @doc """
  Parses an HTML string into a validated `%ProsemirrorEx.Model.Node{}` document
  for `schema`.

  Returns `{:ok, doc}` or `{:error, reason}`.

  ## Options
  - `:top_node` — parse into a specific `%Node{}` container.
  - `:preserve_whitespace` — `false` (default), `true`, or `:full`.
  - `:rules` — extra `parseDOM` rule maps prepended to schema rules.
  - `:allowed_schemes` — allowed URL schemes
    (default: `["http", "https", "mailto", "tel"]`).
  - `:allow_data_images` — permit `data:image/(png|jpeg|gif|webp);base64,...`
    (default: `false`).
  - `:normalize_lists` — fold sibling `<ul>`/`<ol>` elements into preceding
    `<li>` items (default: inferred from schema list content rules).
  - `:max_depth` — maximum HTML element nesting depth (default: `128`).
  """
  @spec parse(Schema.t(), String.t(), keyword()) :: {:ok, Node.t()} | {:error, term()}
  def parse(schema, html, opts \\ [])

  def parse(%Schema{} = schema, html, opts) when is_binary(html) and is_list(opts) do
    Keyword.validate!(opts, @parse_opts)
    Parser.parse(schema, html, opts)
  end

  def parse(%Schema{}, html, opts) when not is_binary(html) and is_list(opts) do
    {:error, "Expected HTML binary, got: #{inspect(html)}"}
  end

  def parse(%Schema{}, _html, opts) do
    {:error, "Expected keyword options, got: #{inspect(opts)}"}
  end

  def parse(other, _html, _opts) do
    {:error, "Expected a %ProsemirrorEx.Model.Schema{}, got: #{inspect(other)}"}
  end

  @doc """
  Raising variant of `parse/3`.
  """
  @spec parse!(Schema.t(), String.t(), keyword()) :: Node.t()
  def parse!(schema, html, opts \\ []) do
    case parse(schema, html, opts) do
      {:ok, doc} -> doc
      {:error, reason} -> raise ArgumentError, to_string(reason)
    end
  end

  @doc """
  Sanitizes a URL against the safe scheme allowlist, returning the cleaned URL
  or `nil` if rejected (including protocol-relative `//...` and
  backslash-prefixed `\\...`, `/\\...`, `\\/...` URLs).

  Accepts `:allowed_schemes` and `:allow_data_images` options; raises
  `ArgumentError` on unknown option keys.
  """
  @spec sanitize_url(term(), keyword()) :: String.t() | nil
  def sanitize_url(url, opts \\ []), do: Sanitizer.sanitize_url(url, opts)

  @doc """
  Escapes `&`, `<`, `>`, `"`, and `'` in `str` as HTML entities.
  """
  @spec escape_html(String.t()) :: String.t()
  def escape_html(str), do: Sanitizer.escape_html(str)
end
