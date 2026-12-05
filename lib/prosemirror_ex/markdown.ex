defmodule ProsemirrorEx.Markdown do
  @moduledoc """
  Zero-dependency, CommonMark-aligned Markdown parser and serializer for
  `ProsemirrorEx` documents.

  Supports `ProsemirrorEx.Schema.Basic`, `ProsemirrorEx.Schema.List`,
  `ProsemirrorEx.Schema.Tiptap`, `prosemirror-markdown`-style schemas, and
  custom schemas (including `leafText` leaf nodes and `:nodes`/`:marks`
  overrides), with XSS URL sanitization via `ProsemirrorEx.HTML.Sanitizer`.

  ## Usage

      schema = ProsemirrorEx.Schema.Tiptap.schema()
      {:ok, doc} = ProsemirrorEx.Markdown.parse(schema, "# Hello **world**")
      md = ProsemirrorEx.Markdown.serialize(doc, schema)
  """

  alias ProsemirrorEx.Markdown.{Parser, Serializer}
  alias ProsemirrorEx.Model.{Fragment, Node, Schema}

  @parse_opts [
    :nodes,
    :marks,
    :max_nesting,
    :strikethrough,
    :softbreak,
    :sanitize_urls,
    :allowed_schemes,
    :allow_data_images
  ]

  @serialize_opts [
    :nodes,
    :marks,
    :tight_lists,
    :bullet_marker,
    :sanitize_urls,
    :allowed_schemes,
    :allow_data_images
  ]

  @doc """
  Parses a Markdown string into a validated `%ProsemirrorEx.Model.Node{}`
  document for `schema`.

  Returns `{:ok, doc}` or `{:error, reason}`.

  ## Options
  - `:nodes` — map of role (`:heading`, `:code_block`, etc.) => node name or `nil`
  - `:marks` — map of role (`:em`, `:strong`, etc.) => mark name or `nil`
  - `:max_nesting` — maximum container nesting depth (default: `100`)
  - `:strikethrough` — `:auto` (default, enabled when schema has a strike mark),
    `true`, or `false`
  - `:softbreak` — `:newline` (default) or `:space` or binary string
  - `:sanitize_urls` — enforce URL allowlist on links/images (default: `true`)
  - `:allowed_schemes` — allowed URL schemes (default: `["http", "https", "mailto", "tel"]`)
  - `:allow_data_images` — allow base64 raster `data:image/...` URLs (default: `false`)
  """
  @spec parse(Schema.t(), String.t(), keyword()) :: {:ok, Node.t()} | {:error, term()}
  def parse(schema, markdown, opts \\ [])

  def parse(%Schema{} = schema, markdown, opts)
      when is_binary(markdown) and is_list(opts) do
    Keyword.validate!(opts, @parse_opts)
    Parser.parse(schema, markdown, opts)
  end

  def parse(%Schema{}, markdown, opts) when not is_binary(markdown) and is_list(opts) do
    {:error, "Expected Markdown binary, got: #{inspect(markdown)}"}
  end

  def parse(%Schema{}, _markdown, opts) do
    {:error, "Expected keyword options, got: #{inspect(opts)}"}
  end

  def parse(other, _markdown, _opts) do
    {:error, "Expected a %ProsemirrorEx.Model.Schema{}, got: #{inspect(other)}"}
  end

  @doc """
  Raising variant of `parse/3`.
  """
  @spec parse!(Schema.t(), String.t(), keyword()) :: Node.t()
  def parse!(schema, markdown, opts \\ []) do
    case parse(schema, markdown, opts) do
      {:ok, doc} -> doc
      {:error, reason} -> raise ArgumentError, to_string(reason)
    end
  end

  @doc """
  Alias for `parse/3`.
  """
  @spec from_markdown(Schema.t(), String.t(), keyword()) ::
          {:ok, Node.t()} | {:error, term()}
  def from_markdown(schema, markdown, opts \\ []), do: parse(schema, markdown, opts)

  @doc """
  Alias for `parse!/3`.
  """
  @spec from_markdown!(Schema.t(), String.t(), keyword()) :: Node.t()
  def from_markdown!(schema, markdown, opts \\ []), do: parse!(schema, markdown, opts)

  @doc """
  Serializes a `%Node{}` or `%Fragment{}` to Markdown iodata.

  Accepts `to_iodata(doc)`, `to_iodata(doc, opts)`, `to_iodata(doc, schema)`,
  or `to_iodata(doc, schema, opts)`.

  ## Options
  - `:nodes` — map of node name => `(node -> iodata)` override function
  - `:marks` — map of mark name => `nil | {open, close} | (mark -> {open, close})`
  - `:tight_lists` — serialize lists without blank lines between items when
    structurally eligible (default: `true`)
  - `:bullet_marker` — marker string for bullet lists (default: `"-"`)
  - `:sanitize_urls` — enforce URL allowlist on links/images (default: `true`)
  - `:allowed_schemes` — allowed URL schemes
  - `:allow_data_images` — allow base64 raster `data:image/...` URLs (default: `false`)
  """
  @spec to_iodata(Node.t() | Fragment.t(), keyword() | Schema.t(), keyword()) :: iodata()
  def to_iodata(node_or_frag, opts_or_schema \\ [], opts \\ [])

  def to_iodata(node_or_frag, opts, []) when is_list(opts) do
    Keyword.validate!(opts, @serialize_opts)
    Serializer.to_iodata(node_or_frag, nil, opts)
  end

  def to_iodata(node_or_frag, %Schema{} = schema, opts) when is_list(opts) do
    Keyword.validate!(opts, @serialize_opts)
    Serializer.to_iodata(node_or_frag, schema, opts)
  end

  def to_iodata(_node_or_frag, %Schema{}, opts) do
    raise ArgumentError, "Expected keyword options, got: #{inspect(opts)}"
  end

  def to_iodata(_node_or_frag, invalid, _opts) do
    raise ArgumentError,
          "Expected keyword options or %ProsemirrorEx.Model.Schema{}, got: #{inspect(invalid)}"
  end

  @doc """
  Serializes a `%Node{}` or `%Fragment{}` to a Markdown string.

  Accepts `to_markdown(doc)`, `to_markdown(doc, opts)`,
  `to_markdown(doc, schema)`, or `to_markdown(doc, schema, opts)`.
  """
  @spec to_markdown(Node.t() | Fragment.t(), keyword() | Schema.t(), keyword()) :: String.t()
  def to_markdown(node_or_frag, opts_or_schema \\ [], opts \\ []) do
    node_or_frag
    |> to_iodata(opts_or_schema, opts)
    |> IO.iodata_to_binary()
  end

  @doc """
  Alias for `to_markdown/3`.

  Accepts `serialize(doc)`, `serialize(doc, opts)`, `serialize(doc, schema)`,
  or `serialize(doc, schema, opts)`.
  """
  @spec serialize(Node.t() | Fragment.t(), keyword() | Schema.t(), keyword()) :: String.t()
  def serialize(node_or_frag, opts_or_schema \\ [], opts \\ []) do
    to_markdown(node_or_frag, opts_or_schema, opts)
  end
end
