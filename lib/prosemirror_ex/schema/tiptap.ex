defmodule ProsemirrorEx.Schema.Tiptap do
  @moduledoc """
  StarterKit-compatible schema preset matching
  [`@tiptap/starter-kit`](https://tiptap.dev/docs/editor/extensions/functionality/starterkit) v2.

  Uses Tiptap's camelCase wire names (`bulletList`, `orderedList`, `listItem`,
  `codeBlock`, `hardBreak`, `horizontalRule`, `bold`, `italic`, `strike`, `code`)
  so documents edited in a Tiptap frontend round-trip seamlessly through
  `ProsemirrorEx.Model.Schema` and `ProsemirrorEx.Authority`.

  To keep compiled `%ProsemirrorEx.Model.Schema{}` ETF payloads compact
  (`< 250 KB`), `toDOM` and `parseDOM` rules are exposed separately via
  `to_dom/0`, `parse_dom/0`, `dom_nodes/0`, and `dom_marks/0`, and are resolved
  automatically by `ProsemirrorEx.HTML`. Pass `dom: true` to `nodes/1`,
  `marks/1`, or `schema/1` if you explicitly want `"toDOM"` and `"parseDOM"`
  embedded in the schema spec maps.

  ## Usage

      schema = ProsemirrorEx.Schema.Tiptap.schema()

      # Toggle or customize extensions (accepts atom/string and snake_case/camelCase keys):
      custom = ProsemirrorEx.Schema.Tiptap.schema(blockquote: false, strike: false)
  """

  alias ProsemirrorEx.Model.Schema

  @type option_value :: boolean() | map()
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

  @bold_spec %{}
  @italic_spec %{}
  @strike_spec %{}
  @code_mark_spec %{"code" => true, "excludes" => "_"}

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
    {"bold", @bold_spec},
    {"italic", @italic_spec},
    {"strike", @strike_spec},
    {"code", @code_mark_spec}
  ]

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
    "bold" => "bold",
    "italic" => "italic",
    "strike" => "strike",
    "code" => "code"
  }

  @doc """
  StarterKit node specifications as `{name, spec}` tuples for `Schema.new/1`.

  Supports toggling (`false` to omit, `true`/`nil` to keep) or merging spec
  overrides (`%{...}`) via keyword or map options. Accepts both camelCase and
  snake_case keys (e.g. `bullet_list: false` or `bulletList: false`).

  Pass `dom: true` to embed `"toDOM"` and `"parseDOM"` rules in the returned
  specs (default: `false`).
  """
  @spec nodes(options()) :: [{String.t(), map()}]
  def nodes(opts \\ []) do
    normalized = normalize_options(opts)
    entries = apply_options(@default_nodes, normalized)

    if dom_option?(opts) do
      dom = dom_nodes()
      Enum.map(entries, fn {name, spec} -> {name, Map.merge(spec, Map.get(dom, name, %{}))} end)
    else
      entries
    end
  end

  @doc """
  StarterKit mark specifications as `{name, spec}` tuples for `Schema.new/1`.

  Supports toggling (`false` to omit, `true`/`nil` to keep) or merging spec
  overrides (`%{...}`) via keyword or map options.

  Pass `dom: true` to embed `"toDOM"` and `"parseDOM"` rules in the returned
  specs (default: `false`).
  """
  @spec marks(options()) :: [{String.t(), map()}]
  def marks(opts \\ []) do
    normalized = normalize_options(opts)
    entries = apply_options(@default_marks, normalized)

    if dom_option?(opts) do
      dom = dom_marks()
      Enum.map(entries, fn {name, spec} -> {name, Map.merge(spec, Map.get(dom, name, %{}))} end)
    else
      entries
    end
  end

  @doc """
  Builds a compiled `ProsemirrorEx.Model.Schema` using the StarterKit preset.

  Supports the same options as `nodes/1` and `marks/1`. Non-schema StarterKit
  options (such as `:history`, `:dropcursor`, or `:gapcursor`) are ignored.
  """
  @spec schema(options()) :: Schema.t()
  def schema(opts \\ []) do
    Schema.new(%{"nodes" => nodes(opts), "marks" => marks(opts)})
  end

  @doc """
  Individual StarterKit node spec maps keyed by wire name.
  """
  @spec node_specs() :: %{String.t() => map()}
  def node_specs do
    Map.new(@default_nodes)
  end

  @doc """
  Individual StarterKit mark spec maps keyed by wire name.
  """
  @spec mark_specs() :: %{String.t() => map()}
  def mark_specs do
    Map.new(@default_marks)
  end

  @doc """
  Returns the `toDOM` rules for `Schema.Tiptap` nodes and marks.
  """
  @spec to_dom() :: %{nodes: %{String.t() => term()}, marks: %{String.t() => term()}}
  def to_dom do
    %{
      nodes: %{
        "paragraph" => ["p", 0],
        "blockquote" => ["blockquote", 0],
        "horizontalRule" => ["hr"],
        "heading" => &__MODULE__.heading_to_dom/1,
        "codeBlock" => &__MODULE__.code_block_to_dom/1,
        "hardBreak" => ["br"],
        "bulletList" => ["ul", 0],
        "orderedList" => &__MODULE__.ordered_list_to_dom/1,
        "listItem" => ["li", 0]
      },
      marks: %{
        "bold" => ["strong", 0],
        "italic" => ["em", 0],
        "strike" => ["s", 0],
        "code" => ["code", 0]
      }
    }
  end

  @doc """
  Returns the `parseDOM` rules for `Schema.Tiptap` nodes and marks.
  """
  @spec parse_dom() :: %{nodes: %{String.t() => [map()]}, marks: %{String.t() => [map()]}}
  def parse_dom do
    %{
      nodes: %{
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
        "listItem" => [%{"tag" => "li"}]
      },
      marks: %{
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
        "code" => [%{"tag" => "code"}]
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

  defp dom_attrs(%{attrs: attrs}) when is_map(attrs), do: attrs
  defp dom_attrs(%{"attrs" => attrs}) when is_map(attrs), do: attrs
  defp dom_attrs(attrs) when is_map(attrs), do: attrs
  defp dom_attrs(_), do: %{}

  defp dom_option?(opts) when is_list(opts), do: Keyword.get(opts, :dom, false) == true

  defp dom_option?(opts) when is_map(opts) do
    Map.get(opts, :dom, Map.get(opts, "dom", false)) == true
  end

  defp normalize_options(opts) when is_list(opts) do
    Enum.reduce(opts, %{}, &put_normalized_opt/2)
  end

  defp normalize_options(opts) when is_map(opts) and not is_struct(opts) do
    Enum.reduce(opts, %{}, &put_normalized_opt/2)
  end

  defp normalize_options(other) do
    raise ArgumentError, "Expected keyword list or map of options, got: #{inspect(other)}"
  end

  defp put_normalized_opt({raw_key, val}, acc) do
    key_str =
      cond do
        is_atom(raw_key) -> Atom.to_string(raw_key)
        is_binary(raw_key) -> raw_key
        true -> raise ArgumentError, "Invalid option key: #{inspect(raw_key)}"
      end

    case Map.get(@option_aliases, key_str) do
      nil ->
        acc

      canonical ->
        validate_option_value!(canonical, val)
        Map.put(acc, canonical, val)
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

  defp apply_options(entries, normalized) do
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
