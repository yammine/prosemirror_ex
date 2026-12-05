defmodule ProsemirrorEx.Schema.Basic do
  @moduledoc """
  Node and mark specifications from
  [`prosemirror-schema-basic`](https://github.com/ProseMirror/prosemirror-schema-basic).

  This is the CommonMark-oriented schema minus list nodes (see
  `ProsemirrorEx.Schema.List`).

  To keep compiled `%ProsemirrorEx.Model.Schema{}` ETF payloads compact
  (`< 250 KB`), `toDOM` and `parseDOM` rules are exposed separately via
  `to_dom/0`, `parse_dom/0`, `dom_nodes/0`, and `dom_marks/0`, and are resolved
  automatically by `ProsemirrorEx.HTML`. Pass `dom: true` to `nodes/1`,
  `marks/1`, or `schema/1` if you explicitly want `"toDOM"` and `"parseDOM"`
  keys embedded in the schema spec maps.

  ## Usage

      schema = ProsemirrorEx.Schema.Basic.schema()

      doc =
        ProsemirrorEx.Model.Schema.node(schema, "doc", nil, [
          ProsemirrorEx.Model.Schema.node(schema, "paragraph", nil, [
            ProsemirrorEx.Model.Schema.text(schema, "hello")
          ])
        ])
  """

  alias ProsemirrorEx.HTML.Sanitizer
  alias ProsemirrorEx.Model.Schema

  @doc_spec %{"content" => "block+"}

  @paragraph_spec %{
    "content" => "inline*",
    "group" => "block"
  }

  @blockquote_spec %{
    "content" => "block+",
    "group" => "block",
    "defining" => true
  }

  @horizontal_rule_spec %{"group" => "block"}

  @heading_spec %{
    "attrs" => %{"level" => %{"default" => 1, "validate" => "number"}},
    "content" => "inline*",
    "group" => "block",
    "defining" => true
  }

  @code_block_spec %{
    "content" => "text*",
    "marks" => "",
    "group" => "block",
    "code" => true,
    "defining" => true
  }

  @text_spec %{"group" => "inline"}

  @image_spec %{
    "inline" => true,
    "attrs" => %{
      "src" => %{"validate" => "string"},
      "alt" => %{"default" => nil, "validate" => "string|null"},
      "title" => %{"default" => nil, "validate" => "string|null"}
    },
    "group" => "inline",
    "draggable" => true
  }

  @hard_break_spec %{
    "inline" => true,
    "group" => "inline",
    "selectable" => false,
    "linebreakReplacement" => true
  }

  @link_spec %{
    "attrs" => %{
      "href" => %{"validate" => "string"},
      "title" => %{"default" => nil, "validate" => "string|null"}
    },
    "inclusive" => false
  }

  @em_spec %{}
  @strong_spec %{}
  @code_mark_spec %{"code" => true}

  @doc """
  Node specifications as `{name, spec}` tuples for `Schema.new/1`.

  Pass `dom: true` to embed `"toDOM"` and `"parseDOM"` rules directly in each
  spec map (default: `false`, preserving compact ETF size).
  """
  @spec nodes(keyword()) :: [{String.t(), map()}]
  def nodes(opts \\ []) when is_list(opts) do
    opts = Keyword.validate!(opts, dom: false)

    base = [
      {"doc", @doc_spec},
      {"paragraph", @paragraph_spec},
      {"blockquote", @blockquote_spec},
      {"horizontal_rule", @horizontal_rule_spec},
      {"heading", @heading_spec},
      {"code_block", @code_block_spec},
      {"text", @text_spec},
      {"image", @image_spec},
      {"hard_break", @hard_break_spec}
    ]

    if Keyword.fetch!(opts, :dom) do
      dom = dom_nodes()
      Enum.map(base, fn {name, spec} -> {name, Map.merge(spec, Map.get(dom, name, %{}))} end)
    else
      base
    end
  end

  @doc """
  Mark specifications as `{name, spec}` tuples for `Schema.new/1`.

  Pass `dom: true` to embed `"toDOM"` and `"parseDOM"` rules directly in each
  spec map (default: `false`, preserving compact ETF size).
  """
  @spec marks(keyword()) :: [{String.t(), map()}]
  def marks(opts \\ []) when is_list(opts) do
    opts = Keyword.validate!(opts, dom: false)

    base = [
      {"link", @link_spec},
      {"em", @em_spec},
      {"strong", @strong_spec},
      {"code", @code_mark_spec}
    ]

    if Keyword.fetch!(opts, :dom) do
      dom = dom_marks()
      Enum.map(base, fn {name, spec} -> {name, Map.merge(spec, Map.get(dom, name, %{}))} end)
    else
      base
    end
  end

  @doc """
  A compiled schema with the basic node and mark types.

  Pass `dom: true` to embed `"toDOM"` and `"parseDOM"` rules in the compiled
  schema specs (default: `false`).
  """
  @spec schema(keyword()) :: Schema.t()
  def schema(opts \\ []) when is_list(opts) do
    opts = Keyword.validate!(opts, dom: false)
    Schema.new(%{"nodes" => nodes(opts), "marks" => marks(opts)})
  end

  @doc """
  Individual node spec maps keyed by name, for extending or composing schemas.
  """
  @spec node_specs() :: %{String.t() => map()}
  def node_specs do
    %{
      "doc" => @doc_spec,
      "paragraph" => @paragraph_spec,
      "blockquote" => @blockquote_spec,
      "horizontal_rule" => @horizontal_rule_spec,
      "heading" => @heading_spec,
      "code_block" => @code_block_spec,
      "text" => @text_spec,
      "image" => @image_spec,
      "hard_break" => @hard_break_spec
    }
  end

  @doc """
  Individual mark spec maps keyed by name, for extending or composing schemas.
  """
  @spec mark_specs() :: %{String.t() => map()}
  def mark_specs do
    %{
      "link" => @link_spec,
      "em" => @em_spec,
      "strong" => @strong_spec,
      "code" => @code_mark_spec
    }
  end

  @doc """
  Returns the `toDOM` rules for `Schema.Basic` nodes and marks.
  """
  @spec to_dom() :: %{nodes: %{String.t() => term()}, marks: %{String.t() => term()}}
  def to_dom do
    %{
      nodes: %{
        "paragraph" => ["p", 0],
        "blockquote" => ["blockquote", 0],
        "horizontal_rule" => ["hr"],
        "heading" => &__MODULE__.heading_to_dom/1,
        "code_block" => ["pre", ["code", 0]],
        "image" => &__MODULE__.image_to_dom/1,
        "hard_break" => ["br"]
      },
      marks: %{
        "link" => &__MODULE__.link_to_dom/2,
        "em" => ["em", 0],
        "strong" => ["strong", 0],
        "code" => ["code", 0]
      }
    }
  end

  @doc """
  Returns the `parseDOM` rules for `Schema.Basic` nodes and marks.
  """
  @spec parse_dom() :: %{nodes: %{String.t() => [map()]}, marks: %{String.t() => [map()]}}
  def parse_dom do
    %{
      nodes: %{
        "paragraph" => [%{"tag" => "p"}],
        "blockquote" => [%{"tag" => "blockquote"}],
        "horizontal_rule" => [%{"tag" => "hr"}],
        "heading" => [
          %{"tag" => "h1", "attrs" => %{"level" => 1}},
          %{"tag" => "h2", "attrs" => %{"level" => 2}},
          %{"tag" => "h3", "attrs" => %{"level" => 3}},
          %{"tag" => "h4", "attrs" => %{"level" => 4}},
          %{"tag" => "h5", "attrs" => %{"level" => 5}},
          %{"tag" => "h6", "attrs" => %{"level" => 6}}
        ],
        "code_block" => [%{"tag" => "pre", "preserveWhitespace" => "full"}],
        "image" => [%{"tag" => "img[src]", "getAttrs" => &__MODULE__.image_attrs/1}],
        "hard_break" => [%{"tag" => "br"}]
      },
      marks: %{
        "link" => [%{"tag" => "a[href]", "getAttrs" => &__MODULE__.link_attrs/1}],
        "em" => [
          %{"tag" => "i"},
          %{"tag" => "em"},
          %{"style" => "font-style=italic"},
          %{"style" => "font-style=normal", "clearMark" => &__MODULE__.clear_em?/1}
        ],
        "strong" => [
          %{"tag" => "strong"},
          %{"tag" => "b", "getAttrs" => &__MODULE__.b_attrs/1},
          %{"style" => "font-weight=400", "clearMark" => &__MODULE__.clear_strong?/1},
          %{"style" => "font-weight", "getAttrs" => &__MODULE__.bold_font_weight_attrs/1}
        ],
        "code" => [%{"tag" => "code"}]
      }
    }
  end

  @doc """
  Combined `%{"toDOM" => ..., "parseDOM" => ...}` maps keyed by basic node name.
  """
  @spec dom_nodes() :: %{String.t() => map()}
  def dom_nodes do
    %{nodes: to_nodes} = to_dom()
    %{nodes: parse_nodes} = parse_dom()

    Map.new(to_nodes, fn {name, to_rule} ->
      {name, %{"toDOM" => to_rule, "parseDOM" => Map.fetch!(parse_nodes, name)}}
    end)
  end

  @doc """
  Combined `%{"toDOM" => ..., "parseDOM" => ...}` maps keyed by basic mark name.
  """
  @spec dom_marks() :: %{String.t() => map()}
  def dom_marks do
    %{marks: to_marks} = to_dom()
    %{marks: parse_marks} = parse_dom()

    Map.new(to_marks, fn {name, to_rule} ->
      {name, %{"toDOM" => to_rule, "parseDOM" => Map.fetch!(parse_marks, name)}}
    end)
  end

  @doc false
  @spec heading_to_dom(map()) :: list()
  def heading_to_dom(node) do
    level = clamp_heading_level(node.attrs["level"])
    ["h#{level}", 0]
  end

  @doc false
  @spec image_to_dom(map()) :: list()
  def image_to_dom(node) do
    [
      "img",
      %{
        "src" => node.attrs["src"],
        "alt" => node.attrs["alt"],
        "title" => node.attrs["title"]
      }
    ]
  end

  @doc false
  @spec link_to_dom(map(), boolean()) :: list()
  def link_to_dom(mark, _inline) do
    [
      "a",
      %{
        "href" => mark.attrs["href"],
        "title" => mark.attrs["title"]
      },
      0
    ]
  end

  @doc false
  @spec image_attrs(map()) :: map() | false
  def image_attrs(dom) do
    attrs = dom_attrs(dom)

    case Sanitizer.sanitize_url(Map.get(attrs, "src")) do
      nil ->
        false

      safe_src ->
        %{
          "src" => safe_src,
          "alt" => Map.get(attrs, "alt"),
          "title" => Map.get(attrs, "title")
        }
    end
  end

  @doc false
  @spec link_attrs(map()) :: map() | false
  def link_attrs(dom) do
    attrs = dom_attrs(dom)

    case Sanitizer.sanitize_url(Map.get(attrs, "href")) do
      nil ->
        false

      safe_href ->
        %{
          "href" => safe_href,
          "title" => Map.get(attrs, "title")
        }
    end
  end

  @doc false
  @spec b_attrs(map()) :: nil | false
  def b_attrs(dom) do
    style = dom |> dom_attrs() |> Map.get("style", "")

    if is_binary(style) and Regex.match?(~r/(?:^|;)\s*font-weight\s*:\s*normal\b/i, style) do
      false
    else
      nil
    end
  end

  @doc false
  @spec bold_font_weight_attrs(term()) :: nil | false
  def bold_font_weight_attrs(value) when is_binary(value) do
    if Regex.match?(~r/\A(bold(er)?|[5-9]\d{2,})\z/i, String.trim(value)), do: nil, else: false
  end

  def bold_font_weight_attrs(_), do: false

  @doc false
  @spec clear_em?(map()) :: boolean()
  def clear_em?(%{type: %{name: "em"}}), do: true
  def clear_em?(_), do: false

  @doc false
  @spec clear_strong?(map()) :: boolean()
  def clear_strong?(%{type: %{name: "strong"}}), do: true
  def clear_strong?(_), do: false

  defp clamp_heading_level(level) when is_integer(level) and level in 1..6, do: level
  defp clamp_heading_level(level) when is_integer(level) and level < 1, do: 1
  defp clamp_heading_level(level) when is_integer(level) and level > 6, do: 6
  defp clamp_heading_level(_), do: 1

  defp dom_attrs(%{attrs: attrs}) when is_map(attrs), do: attrs
  defp dom_attrs(%{"attrs" => attrs}) when is_map(attrs), do: attrs
  defp dom_attrs(attrs) when is_map(attrs), do: attrs
  defp dom_attrs(_), do: %{}
end
