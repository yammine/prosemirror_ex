defmodule ProsemirrorEx.Markdown do
  @moduledoc """
  Zero-dependency, CommonMark & GFM Markdown parser and serializer for
  `ProsemirrorEx` documents.

  Supports `ProsemirrorEx.Schema.Basic`, `ProsemirrorEx.Schema.List`,
  `ProsemirrorEx.Schema.Tiptap`, `ProsemirrorEx.Tables`, and custom schemas
  (including `leafText` leaf nodes and `:nodes`/`:marks` overrides), with XSS
  URL sanitization via `ProsemirrorEx.HTML.sanitize_url/2`.

  ## Usage

      schema = ProsemirrorEx.Schema.Tiptap.schema()
      {:ok, doc} = ProsemirrorEx.Markdown.parse(schema, "# Hello **world**")
      md = ProsemirrorEx.Markdown.to_markdown(doc)

  ## Examples

      iex> alias ProsemirrorEx.Markdown
      iex> alias ProsemirrorEx.Schema.Tiptap
      iex> schema = Tiptap.full_schema()
      iex> {:ok, doc} = Markdown.parse(schema, "# Launch\\n\\n- [x] Ship **v1.0**\\n")
      iex> Markdown.to_markdown(doc, schema: schema)
      "# Launch\\n\\n- [x] Ship **v1.0**"
  """

  alias ProsemirrorEx.Markdown.{Parser, Serializer}
  alias ProsemirrorEx.Model.{Fragment, Node, Schema}

  @parse_opts [
    :nodes,
    :marks,
    :max_nesting,
    :max_inline_nesting,
    :strikethrough,
    :gfm_tables,
    :task_lists,
    :autolinks,
    :softbreak,
    :sanitize_urls,
    :allowed_schemes,
    :allow_data_images
  ]

  @serialize_opts [
    :schema,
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
  - `:max_nesting` — maximum block container nesting depth (default: `100`)
  - `:max_inline_nesting` — maximum inline emphasis/formatting nesting depth
    (default: `100`)
  - `:strikethrough` — `:auto` (default, enabled when schema has a strike mark),
    `true`, or `false`
  - `:gfm_tables` — `:auto` (default, enabled when schema has table node roles),
    `true`, or `false`
  - `:task_lists` — `:auto` (default, enabled when schema has `:task_list` and
    `:task_item` roles), `true`, or `false`
  - `:autolinks` — `:auto` (default, enabled when schema has a `:link` mark),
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
  Serializes a `%Node{}` or `%Fragment{}` to Markdown iodata.

  ## Options
  - `:schema` — optional `%ProsemirrorEx.Model.Schema{}` (inferred automatically
    from `%Node{}`; pass explicitly when serializing a `%Fragment{}` with
    schema-dependent roles)
  - `:nodes` — map of node name => `(node -> iodata)` override function
  - `:marks` — map of mark name => `nil | {open, close} | (mark -> {open, close})`
  - `:tight_lists` — serialize lists without blank lines between items when
    structurally eligible (default: `true`)
  - `:bullet_marker` — marker string for bullet lists (default: `"-"`)
  - `:sanitize_urls` — enforce URL allowlist on links/images (default: `true`)
  - `:allowed_schemes` — allowed URL schemes
  - `:allow_data_images` — allow base64 raster `data:image/...` URLs (default: `false`)
  """
  @spec to_iodata(Node.t() | Fragment.t(), keyword()) :: iodata()
  def to_iodata(node_or_frag, opts \\ [])

  def to_iodata(node_or_frag, opts) when is_list(opts) do
    Keyword.validate!(opts, @serialize_opts)
    {schema, serializer_opts} = Keyword.pop(opts, :schema)

    unless is_nil(schema) or match?(%Schema{}, schema) do
      raise ArgumentError,
            "Expected :schema option to be a %ProsemirrorEx.Model.Schema{} or nil, got: #{inspect(schema)}"
    end

    Serializer.to_iodata(node_or_frag, schema, serializer_opts)
  end

  def to_iodata(_node_or_frag, invalid) do
    raise ArgumentError, "Expected keyword options, got: #{inspect(invalid)}"
  end

  @doc """
  Serializes a `%Node{}` or `%Fragment{}` to a Markdown string.

  Accepts the same options as `to_iodata/2`.
  """
  @spec to_markdown(Node.t() | Fragment.t(), keyword()) :: String.t()
  def to_markdown(node_or_frag, opts \\ []) do
    node_or_frag
    |> to_iodata(opts)
    |> IO.iodata_to_binary()
  end
end
