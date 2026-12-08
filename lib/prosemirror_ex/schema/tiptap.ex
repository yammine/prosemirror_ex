defmodule ProsemirrorEx.Schema.Tiptap do
  @moduledoc """
  StarterKit-compatible schema preset matching
  [`@tiptap/starter-kit`](https://tiptap.dev/docs/editor/extensions/functionality/starterkit) v3
  plus first-class opt-in Tiptap extensions (`image`, `taskList`/`taskItem`,
  `highlight`, `mention`, and camelCase `table`).

  Uses Tiptap's camelCase wire names (`bulletList`, `orderedList`, `listItem`,
  `codeBlock`, `hardBreak`, `horizontalRule`, `taskList`, `taskItem`,
  `tableRow`, `tableCell`, `tableHeader`, `link`, `bold`, `italic`, `strike`,
  `underline`, `code`, `highlight`) so documents edited in a Tiptap frontend
  round-trip seamlessly through `ProsemirrorEx.Model.Schema`,
  `ProsemirrorEx.HTML`, `ProsemirrorEx.Markdown`, and `ProsemirrorEx.Authority`.

  By default, `schema/1` enables StarterKit v3 nodes and marks (including
  `link` and `underline`, both disableable via `link: false` / `underline: false`).
  Opt-in extensions (`image`, `task_list`/`taskList`, `highlight`, `mention`,
  `table`) can be toggled individually or enabled all at once via
  `full_schema/1`.

  To keep compiled `%ProsemirrorEx.Model.Schema{}` ETF payloads compact
  (`< 250 KB`), `toDOM` and `parseDOM` rules are exposed separately via
  `to_dom/0`, `parse_dom/0`, `dom_nodes/0`, and `dom_marks/0`, and are resolved
  automatically by `ProsemirrorEx.HTML`. Pass `dom: true` to `nodes/1`,
  `marks/1`, `schema/1`, `full_nodes/1`, `full_marks/1`, or `full_schema/1` if
  you explicitly want `"toDOM"` and `"parseDOM"` embedded in the schema spec
  maps.

  ## Usage

      # StarterKit v3 default (includes link & underline)
      schema = ProsemirrorEx.Schema.Tiptap.schema()

      # Toggle or enable opt-in extensions (accepts atom/string and snake_case/camelCase keys):
      custom = ProsemirrorEx.Schema.Tiptap.schema(blockquote: false, image: true, task_list: true)

      # All StarterKit + opt-in extensions in one call:
      full = ProsemirrorEx.Schema.Tiptap.full_schema()

  ## Examples

      iex> alias ProsemirrorEx.Model.Schema
      iex> alias ProsemirrorEx.Schema.Tiptap
      iex> schema = Tiptap.full_schema()
      iex> Map.has_key?(schema.nodes, "taskList") and Map.has_key?(schema.nodes, "table")
      true
      iex> byte_size(Schema.fingerprint(schema))
      64
  """

  alias ProsemirrorEx.HTML.Sanitizer
  alias ProsemirrorEx.Model.Schema
  alias ProsemirrorEx.Tables.Schema, as: TablesSchema

  @type option_value :: boolean() | map() | nil
  @type options :: keyword(option_value()) | %{optional(atom() | String.t()) => option_value()}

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
    "attrs" => %{"language" => %{"default" => nil, "validate" => "string|null"}},
    "content" => "text*",
    "marks" => "",
    "group" => "block",
    "code" => true,
    "defining" => true
  }

  @text_spec %{"group" => "inline"}

  @hard_break_spec %{
    "inline" => true,
    "group" => "inline",
    "selectable" => false,
    "linebreakReplacement" => true
  }

  @bullet_list_spec %{
    "content" => "listItem+",
    "group" => "block list"
  }

  @ordered_list_spec %{
    "attrs" => %{"start" => %{"default" => 1, "validate" => "number"}},
    "content" => "listItem+",
    "group" => "block list"
  }

  @list_item_spec %{
    "content" => "paragraph block*",
    "defining" => true
  }

  @image_spec %{
    "inline" => true,
    "group" => "inline",
    "atom" => true,
    "draggable" => true,
    "attrs" => %{
      "src" => %{"default" => nil, "validate" => "string|null"},
      "alt" => %{"default" => nil, "validate" => "string|null"},
      "title" => %{"default" => nil, "validate" => "string|null"}
    }
  }

  @task_list_spec %{
    "group" => "block",
    "content" => "taskItem+"
  }

  @task_item_spec %{
    "content" => "paragraph block*",
    "defining" => true,
    "attrs" => %{
      "checked" => %{"default" => false, "validate" => "boolean"}
    }
  }

  @mention_spec %{
    "inline" => true,
    "group" => "inline",
    "atom" => true,
    "attrs" => %{
      "id" => %{"default" => nil, "validate" => "string|null"},
      "label" => %{"default" => nil, "validate" => "string|null"}
    },
    "leafText" => &__MODULE__.mention_leaf_text/1
  }

  @link_spec %{
    "attrs" => %{
      "href" => %{"default" => nil, "validate" => "string|null"},
      "target" => %{"default" => "_blank", "validate" => "string|null"},
      "rel" => %{"default" => "noopener noreferrer nofollow", "validate" => "string|null"},
      "class" => %{"default" => nil, "validate" => "string|null"}
    },
    "inclusive" => false
  }

  @bold_spec %{}
  @italic_spec %{}
  @strike_spec %{}
  @underline_spec %{}
  @code_mark_spec %{"code" => true, "excludes" => "_"}

  @highlight_spec %{
    "attrs" => %{
      "color" => %{"default" => nil, "validate" => "string|null"}
    }
  }

  @default_nodes [
    {"doc", @doc_spec},
    {"paragraph", @paragraph_spec},
    {"blockquote", @blockquote_spec},
    {"horizontalRule", @horizontal_rule_spec},
    {"heading", @heading_spec},
    {"codeBlock", @code_block_spec},
    {"text", @text_spec},
    {"hardBreak", @hard_break_spec},
    {"bulletList", @bullet_list_spec},
    {"orderedList", @ordered_list_spec},
    {"listItem", @list_item_spec}
  ]

  @default_marks [
    {"link", @link_spec},
    {"bold", @bold_spec},
    {"italic", @italic_spec},
    {"strike", @strike_spec},
    {"underline", @underline_spec},
    {"code", @code_mark_spec}
  ]

  @opt_in_marks [
    {"highlight", @highlight_spec}
  ]

  @full_opt_in_defaults %{
    "image" => true,
    "taskList" => true,
    "mention" => true,
    "table" => true,
    "highlight" => true
  }

  @option_aliases %{
    "doc" => "doc",
    "document" => "doc",
    "paragraph" => "paragraph",
    "blockquote" => "blockquote",
    "horizontal_rule" => "horizontalRule",
    "horizontalRule" => "horizontalRule",
    "heading" => "heading",
    "code_block" => "codeBlock",
    "codeBlock" => "codeBlock",
    "text" => "text",
    "hard_break" => "hardBreak",
    "hardBreak" => "hardBreak",
    "bullet_list" => "bulletList",
    "bulletList" => "bulletList",
    "ordered_list" => "orderedList",
    "orderedList" => "orderedList",
    "list_item" => "listItem",
    "listItem" => "listItem",
    "image" => "image",
    "task_list" => "taskList",
    "taskList" => "taskList",
    "task_item" => "taskItem",
    "taskItem" => "taskItem",
    "mention" => "mention",
    "table" => "table",
    "table_row" => "tableRow",
    "tableRow" => "tableRow",
    "table_cell" => "tableCell",
    "tableCell" => "tableCell",
    "table_header" => "tableHeader",
    "tableHeader" => "tableHeader",
    "link" => "link",
    "bold" => "bold",
    "italic" => "italic",
    "strike" => "strike",
    "underline" => "underline",
    "code" => "code",
    "highlight" => "highlight"
  }

  @noop_options MapSet.new([
                  "history",
                  "dropcursor",
                  "drop_cursor",
                  "gapcursor",
                  "gap_cursor",
                  "undo_redo",
                  "undoRedo",
                  "trailing_node",
                  "trailingNode",
                  "list_keymap",
                  "listKeymap"
                ])

  @doc """
  StarterKit node specifications as `{name, spec}` tuples for `Schema.new/1`.

  Supports toggling default nodes (`false` to omit, `true`/`nil` to keep),
  enabling opt-in extensions (`image: true`, `task_list: true`/`taskList: true`,
  `mention: true`, `table: true`), or merging spec overrides (`%{...}`) via
  keyword or map options. Accepts both camelCase and snake_case keys.

  Pass `dom: true` to embed `"toDOM"` and `"parseDOM"` rules in the returned
  specs (default: `false`).

  Raises `ArgumentError` on unknown option keys or invalid option values.
  """
  @spec nodes(options()) :: [{String.t(), map()}]
  def nodes(opts \\ []) do
    {normalized, dom?} = normalize_options(opts)
    build_nodes(normalized, dom?)
  end

  @doc """
  StarterKit mark specifications as `{name, spec}` tuples for `Schema.new/1`.

  Includes `link`, `bold`, `italic`, `strike`, `underline`, and `code` by
  default, with opt-in `highlight: true`. Supports toggling (`false` to omit,
  `true`/`nil` to keep) or merging spec overrides (`%{...}`) via keyword or map
  options.

  Pass `dom: true` to embed `"toDOM"` and `"parseDOM"` rules in the returned
  specs (default: `false`).

  Raises `ArgumentError` on unknown option keys or invalid option values.
  """
  @spec marks(options()) :: [{String.t(), map()}]
  def marks(opts \\ []) do
    {normalized, dom?} = normalize_options(opts)
    build_marks(normalized, dom?)
  end

  @doc """
  Builds a compiled `ProsemirrorEx.Model.Schema` using the StarterKit v3 preset.

  Supports the same options as `nodes/1` and `marks/1`. JS-only StarterKit
  options (`:history`, `:dropcursor`, `:gapcursor`, `:undo_redo`/`:undoRedo`,
  `:trailing_node`/`:trailingNode`, `:list_keymap`/`:listKeymap`) are accepted
  as no-ops; unknown option keys raise `ArgumentError`.
  """
  @spec schema(options()) :: Schema.t()
  def schema(opts \\ []) do
    {normalized, dom?} = normalize_options(opts)

    Schema.new(%{
      "nodes" => build_nodes(normalized, dom?),
      "marks" => build_marks(normalized, dom?)
    })
  end

  @doc """
  Node specifications for `full_schema/1`: StarterKit nodes plus `image`,
  `taskList`/`taskItem`, `mention`, and camelCase `table` (`table`, `tableRow`,
  `tableCell`, `tableHeader`), while still honoring any option overrides in
  `opts` (e.g. `table: false` or `task_list: false`).
  """
  @spec full_nodes(options()) :: [{String.t(), map()}]
  def full_nodes(opts \\ []) do
    {normalized, dom?} = normalize_options(opts)
    build_nodes(merge_full_defaults(normalized), dom?)
  end

  @doc """
  Mark specifications for `full_schema/1`: StarterKit marks (`link`, `bold`,
  `italic`, `strike`, `underline`, `code`) plus `highlight`, while still
  honoring any option overrides in `opts`.
  """
  @spec full_marks(options()) :: [{String.t(), map()}]
  def full_marks(opts \\ []) do
    {normalized, dom?} = normalize_options(opts)
    build_marks(merge_full_defaults(normalized), dom?)
  end

  @doc """
  Builds a compiled `ProsemirrorEx.Model.Schema` enabling StarterKit plus all
  built-in Tiptap extensions (`link`, `underline`, `image`, `taskList`/`taskItem`,
  `table`/`tableRow`/`tableCell`/`tableHeader`, `highlight`, and `mention`).

  Any extension can still be disabled or customized via `opts` (e.g.
  `full_schema(table: false, highlight: false, dom: true)`).
  """
  @spec full_schema(options()) :: Schema.t()
  def full_schema(opts \\ []) do
    {normalized, dom?} = normalize_options(opts)
    merged = merge_full_defaults(normalized)
    Schema.new(%{"nodes" => build_nodes(merged, dom?), "marks" => build_marks(merged, dom?)})
  end

  @doc """
  Individual Tiptap node spec maps keyed by wire name (StarterKit + opt-in
  extensions).
  """
  @spec node_specs() :: %{String.t() => map()}
  def node_specs do
    all_nodes =
      @default_nodes ++
        [
          {"image", @image_spec},
          {"taskList", @task_list_spec},
          {"taskItem", @task_item_spec},
          {"mention", @mention_spec}
        ] ++
        camel_table_nodes()

    Map.new(all_nodes)
  end

  @doc """
  Individual Tiptap mark spec maps keyed by wire name (StarterKit + opt-in
  extensions).
  """
  @spec mark_specs() :: %{String.t() => map()}
  def mark_specs do
    Map.new(@default_marks ++ @opt_in_marks)
  end

  @doc """
  Returns the `toDOM` rules for `Schema.Tiptap` nodes and marks (including
  opt-in extensions and camelCase table nodes).
  """
  @spec to_dom() :: %{nodes: %{String.t() => term()}, marks: %{String.t() => term()}}
  def to_dom do
    table_to_dom = TablesSchema.to_dom(naming: :camel_case).nodes

    %{
      nodes:
        Map.merge(
          %{
            "paragraph" => ["p", 0],
            "blockquote" => ["blockquote", 0],
            "horizontalRule" => ["hr"],
            "heading" => &__MODULE__.heading_to_dom/1,
            "codeBlock" => &__MODULE__.code_block_to_dom/1,
            "hardBreak" => ["br"],
            "bulletList" => ["ul", 0],
            "orderedList" => &__MODULE__.ordered_list_to_dom/1,
            "listItem" => ["li", 0],
            "image" => &__MODULE__.image_to_dom/1,
            "taskList" => {"ul", %{"data-type" => "taskList"}, 0},
            "taskItem" => &__MODULE__.task_item_to_dom/1,
            "mention" => &__MODULE__.mention_to_dom/1
          },
          table_to_dom
        ),
      marks: %{
        "link" => &__MODULE__.link_to_dom/2,
        "bold" => ["strong", 0],
        "italic" => ["em", 0],
        "strike" => ["s", 0],
        "underline" => ["u", 0],
        "code" => ["code", 0],
        "highlight" => &__MODULE__.highlight_to_dom/2
      }
    }
  end

  @doc """
  Returns the `parseDOM` rules for `Schema.Tiptap` nodes and marks (including
  opt-in extensions and camelCase table nodes).
  """
  @spec parse_dom() :: %{nodes: %{String.t() => [map()]}, marks: %{String.t() => [map()]}}
  def parse_dom do
    table_parse_dom = TablesSchema.parse_dom(naming: :camel_case).nodes

    %{
      nodes:
        Map.merge(
          %{
            "paragraph" => [%{"tag" => "p"}],
            "blockquote" => [%{"tag" => "blockquote"}],
            "horizontalRule" => [%{"tag" => "hr"}],
            "heading" => [
              %{"tag" => "h1", "attrs" => %{"level" => 1}},
              %{"tag" => "h2", "attrs" => %{"level" => 2}},
              %{"tag" => "h3", "attrs" => %{"level" => 3}},
              %{"tag" => "h4", "attrs" => %{"level" => 4}},
              %{"tag" => "h5", "attrs" => %{"level" => 5}},
              %{"tag" => "h6", "attrs" => %{"level" => 6}}
            ],
            "codeBlock" => [
              %{
                "tag" => "pre",
                "preserveWhitespace" => "full",
                "getAttrs" => &__MODULE__.code_block_attrs/1
              }
            ],
            "hardBreak" => [%{"tag" => "br"}],
            "bulletList" => [%{"tag" => "ul"}],
            "orderedList" => [%{"tag" => "ol", "getAttrs" => &__MODULE__.ordered_list_attrs/1}],
            "listItem" => [%{"tag" => "li"}],
            "image" => [%{"tag" => "img[src]", "getAttrs" => &__MODULE__.image_attrs/1}],
            "taskList" => [
              %{"tag" => ~s(ul[data-type="taskList"]), "priority" => 51},
              %{
                "tag" => "ul",
                "priority" => 51,
                "getAttrs" => &__MODULE__.github_task_list_attrs/1
              }
            ],
            "taskItem" => [
              %{
                "tag" => ~s(li[data-type="taskItem"]),
                "priority" => 51,
                "getAttrs" => &__MODULE__.task_item_attrs/1
              },
              %{
                "tag" => "li[data-checked]",
                "priority" => 51,
                "getAttrs" => &__MODULE__.task_item_attrs/1
              },
              %{
                "tag" => "li",
                "context" => "taskList/",
                "priority" => 51,
                "getAttrs" => &__MODULE__.task_item_attrs/1
              }
            ],
            "mention" => [
              %{
                "tag" => ~s(span[data-type="mention"]),
                "getAttrs" => &__MODULE__.mention_attrs/1
              }
            ]
          },
          table_parse_dom
        ),
      marks: %{
        "link" => [%{"tag" => "a[href]", "getAttrs" => &__MODULE__.link_attrs/1}],
        "bold" => [
          %{"tag" => "strong"},
          %{"tag" => "b", "getAttrs" => &__MODULE__.b_attrs/1},
          %{"style" => "font-weight=400", "clearMark" => &__MODULE__.clear_bold?/1},
          %{"style" => "font-weight", "getAttrs" => &__MODULE__.bold_font_weight_attrs/1}
        ],
        "italic" => [
          %{"tag" => "em"},
          %{"tag" => "i"},
          %{"style" => "font-style=italic"},
          %{"style" => "font-style=normal", "clearMark" => &__MODULE__.clear_italic?/1}
        ],
        "strike" => [
          %{"tag" => "s"},
          %{"tag" => "del"},
          %{"tag" => "strike"},
          %{"style" => "text-decoration=line-through"},
          %{"style" => "text-decoration-line=line-through"}
        ],
        "underline" => [
          %{"tag" => "u"},
          %{"style" => "text-decoration=underline"},
          %{"style" => "text-decoration-line=underline"}
        ],
        "code" => [%{"tag" => "code"}],
        "highlight" => [%{"tag" => "mark", "getAttrs" => &__MODULE__.highlight_attrs/1}]
      }
    }
  end

  @doc """
  Combined `%{"toDOM" => ..., "parseDOM" => ...}` maps keyed by Tiptap node name.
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
  Combined `%{"toDOM" => ..., "parseDOM" => ...}` maps keyed by Tiptap mark name.
  """
  @spec dom_marks() :: %{String.t() => map()}
  def dom_marks do
    %{marks: to_marks} = to_dom()
    %{marks: parse_marks} = parse_dom()

    Map.new(to_marks, fn {name, to_rule} ->
      {name, %{"toDOM" => to_rule, "parseDOM" => Map.fetch!(parse_marks, name)}}
    end)
  end

  # ── DOM Serialization / Parsing Callbacks ────────────────────────────

  @doc false
  @spec heading_to_dom(map()) :: list()
  def heading_to_dom(node) do
    level = clamp_heading_level(node.attrs["level"])
    ["h#{level}", 0]
  end

  @doc false
  @spec code_block_to_dom(map()) :: list()
  def code_block_to_dom(node) do
    case node.attrs["language"] do
      lang when is_binary(lang) and lang != "" ->
        ["pre", ["code", %{"class" => "language-#{lang}"}, 0]]

      _ ->
        ["pre", ["code", 0]]
    end
  end

  @doc false
  @spec ordered_list_to_dom(map()) :: list()
  def ordered_list_to_dom(node) do
    start = node.attrs["start"]

    if is_integer(start) and start != 1 do
      ["ol", %{"start" => start}, 0]
    else
      ["ol", 0]
    end
  end

  @doc false
  @spec image_to_dom(map()) :: list()
  def image_to_dom(node) do
    attrs = Map.get(node, :attrs) || %{}

    [
      "img",
      %{
        "src" => attrs["src"],
        "alt" => attrs["alt"],
        "title" => attrs["title"]
      }
    ]
  end

  @doc false
  @spec task_item_to_dom(map()) :: tuple()
  def task_item_to_dom(node) do
    checked = (Map.get(node, :attrs) || %{})["checked"] == true
    {"li", %{"data-type" => "taskItem", "data-checked" => to_string(checked)}, 0}
  end

  @doc false
  @spec mention_leaf_text(map()) :: String.t()
  def mention_leaf_text(node) do
    attrs = Map.get(node, :attrs) || %{}
    display = attrs["label"] || attrs["id"] || ""
    "@#{display}"
  end

  @doc false
  @spec mention_to_dom(map()) :: tuple()
  def mention_to_dom(node) do
    attrs = Map.get(node, :attrs) || %{}
    id = attrs["id"]
    label = attrs["label"]
    display = label || id || ""

    dom_attrs =
      %{"data-type" => "mention", "data-id" => id, "class" => "mention"}
      |> maybe_put_non_nil("data-label", label)

    {"span", dom_attrs, "@#{display}"}
  end

  @doc false
  @spec link_to_dom(map(), boolean()) :: list()
  def link_to_dom(mark, _inline) do
    attrs = Map.get(mark, :attrs) || %{}

    [
      "a",
      %{
        "href" => attrs["href"],
        "target" => attrs["target"],
        "rel" => attrs["rel"],
        "class" => attrs["class"]
      },
      0
    ]
  end

  @doc false
  @spec highlight_to_dom(map(), boolean()) :: list()
  def highlight_to_dom(mark, _inline) do
    case (Map.get(mark, :attrs) || %{})["color"] do
      color when is_binary(color) and color != "" ->
        ["mark", %{"data-color" => color}, 0]

      _ ->
        ["mark", 0]
    end
  end

  @doc false
  @spec code_block_attrs(map()) :: map()
  def code_block_attrs(dom) do
    lang = extract_code_language(dom)
    %{"language" => lang}
  end

  @doc false
  @spec ordered_list_attrs(map()) :: map()
  def ordered_list_attrs(dom) do
    start_val = dom |> dom_attrs() |> Map.get("start")
    %{"start" => parse_start_attr(start_val)}
  end

  @doc false
  @spec image_attrs(map(), keyword()) :: map() | false
  def image_attrs(dom, url_opts \\ []) do
    attrs = dom_attrs(dom)

    case Sanitizer.sanitize_url(Map.get(attrs, "src"), url_opts) do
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
  @spec github_task_list_attrs(map()) :: map() | false
  def github_task_list_attrs(%{children: children}) when is_list(children) do
    has_task_item? =
      Enum.any?(children, fn
        %{kind: :element, tag: "li", attrs: attrs} when is_map(attrs) ->
          Map.has_key?(attrs, "data-checked") or Map.get(attrs, "data-type") == "taskItem"

        _ ->
          false
      end)

    if has_task_item?, do: %{}, else: false
  end

  def github_task_list_attrs(_), do: false

  @doc false
  @spec task_item_attrs(map()) :: map()
  def task_item_attrs(dom) do
    checked = dom |> dom_attrs() |> Map.get("data-checked") |> parse_checked_attr()
    %{"checked" => checked}
  end

  @doc false
  @spec mention_attrs(map()) :: map()
  def mention_attrs(dom) do
    attrs = dom_attrs(dom)
    id = Map.get(attrs, "data-id")

    label =
      case Map.get(attrs, "data-label") do
        val when is_binary(val) and val != "" -> val
        _ -> extract_mention_label_from_children(dom, id)
      end

    %{"id" => id, "label" => label}
  end

  @doc false
  @spec link_attrs(map(), keyword()) :: map() | false
  def link_attrs(dom, url_opts \\ []) do
    attrs = dom_attrs(dom)

    case Sanitizer.sanitize_url(Map.get(attrs, "href"), url_opts) do
      nil ->
        false

      safe_href ->
        %{"href" => safe_href}
        |> maybe_copy_attr(attrs, "target")
        |> maybe_copy_attr(attrs, "rel")
        |> maybe_copy_attr(attrs, "class")
    end
  end

  @doc false
  @spec highlight_attrs(map()) :: map()
  def highlight_attrs(dom) do
    attrs = dom_attrs(dom)

    color =
      case Map.get(attrs, "data-color") do
        c when is_binary(c) and c != "" -> c
        _ -> extract_bg_color_from_style(Map.get(attrs, "style"))
      end

    %{"color" => color}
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
  @spec clear_bold?(map()) :: boolean()
  def clear_bold?(%{type: %{name: "bold"}}), do: true
  def clear_bold?(_), do: false

  @doc false
  @spec clear_italic?(map()) :: boolean()
  def clear_italic?(%{type: %{name: "italic"}}), do: true
  def clear_italic?(_), do: false

  # ── Private Helpers ──────────────────────────────────────────────────

  defp build_nodes(normalized, dom?) do
    base_entries = apply_default_options(@default_nodes, normalized)
    opt_in_entries = build_opt_in_nodes(normalized)
    entries = base_entries ++ opt_in_entries

    if dom? do
      dom = dom_nodes()
      Enum.map(entries, fn {name, spec} -> {name, Map.merge(spec, Map.get(dom, name, %{}))} end)
    else
      entries
    end
  end

  defp build_opt_in_nodes(normalized) do
    task_list_enabled? = enabled_opt_in?(Map.get(normalized, "taskList"))
    table_enabled? = enabled_opt_in?(Map.get(normalized, "table"))

    single_opt_ins =
      apply_opt_in_entry("image", @image_spec, Map.get(normalized, "image")) ++
        apply_opt_in_entry("taskList", @task_list_spec, Map.get(normalized, "taskList")) ++
        apply_dependent_opt_in(
          "taskItem",
          @task_item_spec,
          Map.get(normalized, "taskItem"),
          task_list_enabled?
        ) ++
        apply_opt_in_entry("mention", @mention_spec, Map.get(normalized, "mention"))

    table_entries =
      camel_table_nodes()
      |> Enum.flat_map(fn {name, spec} ->
        apply_dependent_opt_in(name, spec, Map.get(normalized, name), table_enabled?)
      end)

    single_opt_ins ++ table_entries
  end

  defp build_marks(normalized, dom?) do
    base_entries = apply_default_options(@default_marks, normalized)

    opt_in_entries =
      Enum.flat_map(@opt_in_marks, fn {name, spec} ->
        apply_opt_in_entry(name, spec, Map.get(normalized, name))
      end)

    entries = base_entries ++ opt_in_entries

    if dom? do
      dom = dom_marks()
      Enum.map(entries, fn {name, spec} -> {name, Map.merge(spec, Map.get(dom, name, %{}))} end)
    else
      entries
    end
  end

  defp camel_table_nodes do
    TablesSchema.table_nodes(table_group: "block", cell_content: "block+", naming: :camel_case)
  end

  defp merge_full_defaults(normalized) do
    Enum.reduce(@full_opt_in_defaults, normalized, fn {k, v}, acc ->
      case Map.fetch(acc, k) do
        :error -> Map.put(acc, k, v)
        {:ok, nil} -> Map.put(acc, k, v)
        {:ok, _} -> acc
      end
    end)
  end

  defp enabled_opt_in?(true), do: true
  defp enabled_opt_in?(override) when is_map(override), do: true
  defp enabled_opt_in?(_), do: false

  defp apply_opt_in_entry(name, spec, true), do: [{name, spec}]

  defp apply_opt_in_entry(name, spec, override) when is_map(override) do
    [{name, Map.merge(spec, stringify_keys(override))}]
  end

  defp apply_opt_in_entry(_name, _spec, _other), do: []

  defp apply_dependent_opt_in(_name, _spec, false, _parent_enabled?), do: []
  defp apply_dependent_opt_in(name, spec, true, _parent_enabled?), do: [{name, spec}]

  defp apply_dependent_opt_in(name, spec, override, _parent_enabled?) when is_map(override) do
    [{name, Map.merge(spec, stringify_keys(override))}]
  end

  defp apply_dependent_opt_in(name, spec, nil, true), do: [{name, spec}]
  defp apply_dependent_opt_in(_name, _spec, nil, false), do: []

  defp clamp_heading_level(level) when is_integer(level) and level in 1..6, do: level
  defp clamp_heading_level(level) when is_integer(level) and level < 1, do: 1
  defp clamp_heading_level(level) when is_integer(level) and level > 6, do: 6
  defp clamp_heading_level(_), do: 1

  defp parse_start_attr(nil), do: 1
  defp parse_start_attr(val) when is_integer(val) and val >= 0, do: val

  defp parse_start_attr(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n >= 0 -> n
      _ -> 1
    end
  end

  defp parse_start_attr(_), do: 1

  defp parse_checked_attr(true), do: true

  defp parse_checked_attr(val) when is_binary(val),
    do: String.downcase(String.trim(val)) == "true"

  defp parse_checked_attr(_), do: false

  defp extract_code_language(%{children: children}) when is_list(children) do
    Enum.find_value(children, fn
      %{tag: "code", attrs: attrs} when is_map(attrs) ->
        class_str = Map.get(attrs, "class", "")
        extract_lang_from_class(class_str)

      _ ->
        nil
    end)
  end

  defp extract_code_language(_), do: nil

  defp extract_lang_from_class(class_str) when is_binary(class_str) do
    case Regex.run(~r/(?:^|\s)language-([^\s]+)/, class_str) do
      [_, lang] when lang != "" -> lang
      _ -> nil
    end
  end

  defp extract_lang_from_class(_), do: nil

  defp extract_mention_label_from_children(%{children: children}, id) when is_list(children) do
    text = children |> collect_dom_text() |> String.trim()

    stripped =
      case text do
        <<"@", rest::binary>> -> rest
        other -> other
      end

    if stripped != "" and stripped != id, do: stripped, else: nil
  end

  defp extract_mention_label_from_children(_dom, _id), do: nil

  defp collect_dom_text(children) do
    children
    |> Enum.map(fn
      {:text, str} when is_binary(str) -> str
      %{children: nested} when is_list(nested) -> collect_dom_text(nested)
      _ -> ""
    end)
    |> IO.iodata_to_binary()
  end

  defp extract_bg_color_from_style(style) when is_binary(style) do
    style
    |> String.split(";")
    |> Enum.find_value(fn decl ->
      case String.split(decl, ":", parts: 2) do
        [prop, val] ->
          extract_bg_color_decl(prop, val)

        _ ->
          nil
      end
    end)
  end

  defp extract_bg_color_from_style(_), do: nil

  defp extract_bg_color_decl(prop, val) do
    if prop |> String.trim() |> String.downcase() == "background-color" do
      cleaned =
        val
        |> String.replace(~r/\s*!\s*important\s*\z/i, "")
        |> String.trim()

      if cleaned != "", do: cleaned, else: nil
    end
  end

  defp maybe_put_non_nil(map, _key, nil), do: map
  defp maybe_put_non_nil(map, key, val), do: Map.put(map, key, val)

  defp maybe_copy_attr(acc, attrs, key) do
    case Map.fetch(attrs, key) do
      {:ok, val} -> Map.put(acc, key, val)
      :error -> acc
    end
  end

  defp dom_attrs(%{attrs: attrs}) when is_map(attrs), do: attrs
  defp dom_attrs(%{"attrs" => attrs}) when is_map(attrs), do: attrs
  defp dom_attrs(attrs) when is_map(attrs), do: attrs
  defp dom_attrs(_), do: %{}

  defp normalize_options(opts) when is_list(opts) do
    Enum.reduce(opts, {%{}, false}, &put_normalized_opt/2)
  end

  defp normalize_options(opts) when is_map(opts) and not is_struct(opts) do
    Enum.reduce(opts, {%{}, false}, &put_normalized_opt/2)
  end

  defp normalize_options(other) do
    raise ArgumentError, "Expected keyword list or map of options, got: #{inspect(other)}"
  end

  defp put_normalized_opt({raw_key, val}, {acc, dom?}) do
    key_str =
      cond do
        is_atom(raw_key) -> Atom.to_string(raw_key)
        is_binary(raw_key) -> raw_key
        true -> raise ArgumentError, "Invalid option key: #{inspect(raw_key)}"
      end

    cond do
      key_str == "dom" ->
        unless is_boolean(val) do
          raise ArgumentError,
                "Invalid option value for :dom: expected boolean, got: #{inspect(val)}"
        end

        {acc, val}

      Map.has_key?(@option_aliases, key_str) ->
        canonical = Map.fetch!(@option_aliases, key_str)
        validate_option_value!(canonical, val)
        {Map.put(acc, canonical, val), dom?}

      MapSet.member?(@noop_options, key_str) ->
        validate_option_value!(key_str, val)
        {acc, dom?}

      true ->
        raise ArgumentError,
              "Unknown option #{inspect(raw_key)} for ProsemirrorEx.Schema.Tiptap"
    end
  end

  defp put_normalized_opt(other, _acc) do
    raise ArgumentError, "Invalid option entry: #{inspect(other)}"
  end

  defp validate_option_value!(_key, val) when is_boolean(val) or is_nil(val), do: :ok

  defp validate_option_value!(_key, val) when is_map(val) and not is_struct(val), do: :ok

  defp validate_option_value!(key, val) do
    raise ArgumentError,
          "Invalid option value for #{inspect(key)}: expected boolean, nil, or map, got: #{inspect(val)}"
  end

  defp apply_default_options(entries, normalized) do
    Enum.flat_map(entries, fn {name, spec} ->
      case Map.fetch(normalized, name) do
        :error ->
          [{name, spec}]

        {:ok, true} ->
          [{name, spec}]

        {:ok, nil} ->
          [{name, spec}]

        {:ok, false} ->
          []

        {:ok, override} when is_map(override) ->
          [{name, Map.merge(spec, stringify_keys(override))}]
      end
    end)
  end

  defp stringify_keys(map) do
    Map.new(map, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), v}
      {k, v} -> {k, v}
    end)
  end
end
