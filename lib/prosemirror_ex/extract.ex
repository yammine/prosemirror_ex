defmodule ProsemirrorEx.Extract do
  @moduledoc """
  Structured content extraction for ProseMirror documents: headings / Table of
  Contents (`headings/2`, `toc/2`), heading-aware section chunking
  (`sections/2`), mark spans (`marks/3`), links (`links/2`), mentions
  (`mentions/2`), and general node queries (`nodes/3`).

  All returned positions (`:from`, `:to`) are exact UTF-16 document offsets
  matching `ProsemirrorEx.Model.Node` and `ProsemirrorEx.Transform.Mapping`.

  ## Examples

      iex> alias ProsemirrorEx.{Extract, Markdown}
      iex> alias ProsemirrorEx.Schema.Tiptap
      iex> {:ok, doc} = Markdown.parse(Tiptap.schema(), "# Intro\\n\\nRead [HexDocs](https://hexdocs.pm/prosemirror_ex).")
      iex> Enum.map(Extract.toc(doc), &{&1.level, &1.text, &1.slug})
      [{1, "Intro", "intro"}]
      iex> Enum.map(Extract.links(doc), & &1.href)
      ["https://hexdocs.pm/prosemirror_ex"]
      iex> [section] = Extract.sections(doc)
      iex> section.path
      ["Intro"]
  """

  alias ProsemirrorEx.Model.{Fragment, Mark, MarkType, Node, NodeType}
  alias ProsemirrorEx.Text

  @type heading_entry :: %{
          required(:level) => integer(),
          required(:text) => String.t(),
          required(:slug) => String.t(),
          required(:from) => non_neg_integer(),
          required(:to) => non_neg_integer(),
          required(:attrs) => map(),
          optional(:children) => [heading_entry()]
        }

  @type section_entry :: %{
          heading: String.t() | nil,
          level: integer() | nil,
          slug: String.t() | nil,
          path: [String.t()],
          text: String.t(),
          from: non_neg_integer(),
          to: non_neg_integer(),
          char_count: non_neg_integer(),
          word_count: non_neg_integer()
        }

  @type mark_entry :: %{
          type: String.t(),
          attrs: map(),
          text: String.t(),
          from: non_neg_integer(),
          to: non_neg_integer(),
          mark: Mark.t()
        }

  @type link_entry :: %{
          href: term(),
          title: term(),
          text: String.t(),
          from: non_neg_integer(),
          to: non_neg_integer(),
          attrs: map()
        }

  @type mention_entry :: %{
          id: term(),
          label: String.t(),
          href: term(),
          text: String.t(),
          from: non_neg_integer(),
          to: non_neg_integer(),
          attrs: map()
        }

  @type node_entry :: %{
          required(:node) => Node.t(),
          required(:type) => String.t(),
          required(:attrs) => map(),
          required(:from) => non_neg_integer(),
          required(:to) => non_neg_integer(),
          optional(:text) => String.t()
        }

  @type mark_matcher :: String.t() | [String.t()] | MarkType.t() | (Mark.t() -> boolean())
  @type node_matcher :: String.t() | [String.t()] | NodeType.t() | (Node.t() -> boolean())

  @text_opts [:block_separator, :hard_break_text, :leaf_text]

  @headings_opts [
    :node_names,
    :min_level,
    :max_level,
    :levels,
    :unique_slugs,
    :slug_fn,
    :include_empty,
    :empty_slug
  ]

  @toc_opts [:nested | @headings_opts]

  @sections_opts [
    :node_names,
    :min_level,
    :max_level,
    :unique_slugs,
    :slug_fn,
    :empty_slug,
    :max_chars
    | @text_opts
  ]

  @marks_opts [:coalesce | @text_opts]
  @links_opts [:mark_name | @marks_opts]
  @mentions_opts [:node_names, :mark_name | @marks_opts]
  @nodes_opts [:include_text, :skip_children]

  # ── Headings & Table of Contents ─────────────────────────────────────

  @doc """
  Extracts heading entries from `doc` in document order.

  ## Options
  - `:node_names` — list of heading node type names (default: `["heading"]`).
  - `:min_level` — minimum heading level to include (default: `1`).
  - `:max_level` — maximum heading level to include (default: `6`).
  - `:levels` — explicit list of allowed integer levels (overrides `:min_level`/`:max_level`).
  - `:unique_slugs` — deduplicate identical slugs with `"-2"`, `"-3"`, etc. (default: `true`).
  - `:slug_fn` — custom 1-arity slugifier `(text -> slug)`.
  - `:include_empty` — include headings with empty/whitespace-only text (default: `true`).
  - `:empty_slug` — fallback slug when slugification yields `""` (default: `"section"`).
  """
  @spec headings(Node.t(), keyword()) :: [heading_entry()]
  def headings(doc, opts \\ [])

  def headings(%Node{} = doc, opts) when is_list(opts) do
    Keyword.validate!(opts, @headings_opts)
    do_headings(doc, opts)
  end

  def headings(%Node{}, opts) do
    raise ArgumentError, "Expected keyword options, got: #{inspect(opts)}"
  end

  def headings(other, _opts) do
    raise ArgumentError, "Expected a %ProsemirrorEx.Model.Node{}, got: #{inspect(other)}"
  end

  defp do_headings(doc, opts) do
    node_names = resolve_node_names_opt(opts, ["heading"])
    name_set = MapSet.new(node_names)
    min_level = Keyword.get(opts, :min_level, 1)
    max_level = Keyword.get(opts, :max_level, 6)
    levels = Keyword.get(opts, :levels)
    unique_slugs? = Keyword.get(opts, :unique_slugs, true)
    slug_fn = Keyword.get(opts, :slug_fn)
    include_empty? = Keyword.get(opts, :include_empty, true)
    empty_slug = Keyword.get(opts, :empty_slug, "section")

    {rev_entries, _seen} =
      Node.fold_descendants(doc, {[], MapSet.new()}, fn node, pos, _parent, _idx, {acc, seen} ->
        if MapSet.member?(name_set, Map.get(node.type, :name)) do
          level = heading_level(node)
          text = Text.to_text(node, block_separator: "")

          next_state =
            if heading_included?(level, text, min_level, max_level, levels, include_empty?) do
              base_slug = compute_slug(text, slug_fn, empty_slug)
              {slug, next_seen} = ensure_unique_slug(base_slug, unique_slugs?, seen)

              entry = %{
                level: level,
                text: text,
                slug: slug,
                from: pos,
                to: pos + Node.node_size(node),
                attrs: node.attrs || %{}
              }

              {[entry | acc], next_seen}
            else
              {acc, seen}
            end

          if Node.inline_content(node), do: {:skip, next_state}, else: next_state
        else
          {acc, seen}
        end
      end)

    Enum.reverse(rev_entries)
  end

  @doc """
  Extracts a Table of Contents from `doc`.

  Returns a flat list of heading entries by default (matching `headings/2`), or
  a hierarchical tree with `:children` lists when `nested: true` is passed.
  """
  @spec toc(Node.t(), keyword()) :: [heading_entry()]
  def toc(doc, opts \\ [])

  def toc(%Node{} = doc, opts) when is_list(opts) do
    Keyword.validate!(opts, @toc_opts)
    flat = do_headings(doc, opts)
    if Keyword.get(opts, :nested, false), do: build_nested_toc(flat), else: flat
  end

  def toc(%Node{}, opts) do
    raise ArgumentError, "Expected keyword options, got: #{inspect(opts)}"
  end

  def toc(other, _opts) do
    raise ArgumentError, "Expected a %ProsemirrorEx.Model.Node{}, got: #{inspect(other)}"
  end

  @doc """
  Splits `doc` into ordered, heading-aware sections with exact UTF-16 `{from, to}`
  ranges, hierarchical heading breadcrumb `:path`, plain `:text`, `:char_count`,
  and `:word_count`.

  Content appearing before the first matching heading is emitted as a lead
  section with `heading: nil`, `level: nil`, `slug: nil`, and `path: []`.
  Documents without matching headings yield a single lead section covering all
  blocks (or `[]` when the document has no child nodes).

  Pass `:max_chars` to split oversized sections on top-level block boundaries
  for RAG/indexing pipelines while preserving each chunk's heading metadata,
  breadcrumb `:path`, and exact UTF-16 `{from, to}` positions.

  ## Options
  - `:node_names` — list of heading node type names (default: `["heading"]`).
  - `:min_level` — minimum heading level that starts a section (default: `1`).
  - `:max_level` — maximum heading level that starts a section (default: `6`).
  - `:unique_slugs` — deduplicate identical slugs with `"-2"`, `"-3"`, etc. (default: `true`).
  - `:slug_fn` — custom 1-arity slugifier `(text -> slug)`.
  - `:empty_slug` — fallback slug when slugification yields `""` (default: `"section"`).
  - `:max_chars` — optional positive integer soft character cap for splitting
    oversized sections on block boundaries (default: `nil`).
  - `:block_separator` — separator inserted between blocks (default: `"\\n"`).
  - `:hard_break_text` — string emitted for hard breaks (default: `"\\n"`).
  - `:leaf_text` — leaf text resolver passed to `ProsemirrorEx.Text`.
  """
  @spec sections(Node.t(), keyword()) :: [section_entry()]
  def sections(doc, opts \\ [])

  def sections(%Node{} = doc, opts) when is_list(opts) do
    Keyword.validate!(opts, @sections_opts)
    validate_max_chars!(Keyword.get(opts, :max_chars))
    do_sections(doc, opts)
  end

  def sections(%Node{}, opts) do
    raise ArgumentError, "Expected keyword options, got: #{inspect(opts)}"
  end

  def sections(other, _opts) do
    raise ArgumentError, "Expected a %ProsemirrorEx.Model.Node{}, got: #{inspect(other)}"
  end

  # ── Marks & Links ────────────────────────────────────────────────────

  @doc """
  Extracts mark spans matching `matcher` from `doc`.

  `matcher` may be a mark type name string, a list of mark type name strings,
  a `%MarkType{}`, or a predicate `(Mark.t() -> boolean())`.

  Contiguous sibling nodes carrying an equal matching mark (`Mark.eq/2`) within
  the same parent are coalesced into a single span unless `coalesce: false`.
  Active spans are always flushed at parent boundaries.
  """
  @spec marks(Node.t(), mark_matcher(), keyword()) :: [mark_entry()]
  def marks(doc, matcher, opts \\ [])

  def marks(%Node{} = doc, matcher, opts) when is_list(opts) do
    Keyword.validate!(opts, @marks_opts)
    do_marks(doc, matcher, opts)
  end

  def marks(%Node{}, _matcher, opts) do
    raise ArgumentError, "Expected keyword options, got: #{inspect(opts)}"
  end

  def marks(other, _matcher, _opts) do
    raise ArgumentError, "Expected a %ProsemirrorEx.Model.Node{}, got: #{inspect(other)}"
  end

  defp do_marks(doc, matcher, opts) do
    pred = build_mark_matcher(matcher)
    coalesce? = Keyword.get(opts, :coalesce, true)
    text_opts = Keyword.take(opts, @text_opts)

    entries =
      if Node.is_text(doc) or Node.is_leaf(doc) do
        extract_root_leaf_marks(doc, pred, text_opts)
      else
        scan_container_marks(doc, 0, pred, coalesce?, text_opts, [])
        |> Enum.reverse()
      end

    Enum.sort_by(entries, & &1.from)
  end

  @doc """
  Extracts links from `doc` in document order with exact UTF-16 positions.

  ## Options
  - `:mark_name` — mark name to treat as a link (default: `"link"`).
  - `:coalesce` — merge contiguous sibling nodes sharing the same link mark (default: `true`).
  """
  @spec links(Node.t(), keyword()) :: [link_entry()]
  def links(doc, opts \\ [])

  def links(%Node{} = doc, opts) when is_list(opts) do
    Keyword.validate!(opts, @links_opts)
    mark_name = Keyword.get(opts, :mark_name, "link")

    doc
    |> do_marks(mark_name, opts)
    |> Enum.map(fn entry ->
      %{
        href: Map.get(entry.attrs, "href") || Map.get(entry.attrs, :href),
        title: Map.get(entry.attrs, "title") || Map.get(entry.attrs, :title),
        text: entry.text,
        from: entry.from,
        to: entry.to,
        attrs: entry.attrs
      }
    end)
  end

  def links(%Node{}, opts) do
    raise ArgumentError, "Expected keyword options, got: #{inspect(opts)}"
  end

  def links(other, _opts) do
    raise ArgumentError, "Expected a %ProsemirrorEx.Model.Node{}, got: #{inspect(other)}"
  end

  # ── Mentions ─────────────────────────────────────────────────────────

  @doc """
  Extracts mentions from `doc`, supporting both mention nodes and mention marks.

  ## Options
  - `:node_names` — node type names to treat as mentions (default: `["mention"]`).
  - `:mark_name` — mark name to treat as a mention (default: `"mention"`).
  """
  @spec mentions(Node.t(), keyword()) :: [mention_entry()]
  def mentions(doc, opts \\ [])

  def mentions(%Node{} = doc, opts) when is_list(opts) do
    Keyword.validate!(opts, @mentions_opts)
    node_names = resolve_node_names_opt(opts, ["mention"])
    node_name_set = MapSet.new(node_names)
    mark_name = Keyword.get(opts, :mark_name, "mention")

    node_mentions = collect_node_mentions(doc, node_name_set)
    node_ranges = Enum.map(node_mentions, fn m -> {m.from, m.to} end)

    mark_mentions =
      if is_binary(mark_name) do
        doc
        |> do_marks(mark_name, opts)
        |> reject_enclosed_mark_mentions(node_ranges)
        |> Enum.map(&mark_entry_to_mention/1)
      else
        []
      end

    (node_mentions ++ mark_mentions)
    |> Enum.sort_by(& &1.from)
  end

  def mentions(%Node{}, opts) do
    raise ArgumentError, "Expected keyword options, got: #{inspect(opts)}"
  end

  def mentions(other, _opts) do
    raise ArgumentError, "Expected a %ProsemirrorEx.Model.Node{}, got: #{inspect(other)}"
  end

  # ── General Nodes ────────────────────────────────────────────────────

  @doc """
  Extracts descendant nodes matching `matcher` from `doc` in document order.

  `matcher` may be a node type name string, a list of node type name strings,
  a `%NodeType{}`, or a predicate `(Node.t() -> boolean())`.

  ## Options
  - `:include_text` — include `:text` extracted via `Text.to_text(node, block_separator: "")`
    in each result map (default: `false`).
  - `:skip_children` — do not descend into matched nodes (default: `false`).
  """
  @spec nodes(Node.t(), node_matcher(), keyword()) :: [node_entry()]
  def nodes(doc, matcher, opts \\ [])

  def nodes(%Node{} = doc, matcher, opts) when is_list(opts) do
    Keyword.validate!(opts, @nodes_opts)
    pred = build_node_matcher(matcher)
    include_text? = Keyword.get(opts, :include_text, false)
    skip_children? = Keyword.get(opts, :skip_children, false)

    doc
    |> Node.fold_descendants([], fn node, pos, _parent, _idx, acc ->
      if pred.(node) do
        entry = build_node_entry(node, pos, include_text?)
        if skip_children?, do: {:skip, [entry | acc]}, else: [entry | acc]
      else
        acc
      end
    end)
    |> Enum.reverse()
  end

  def nodes(%Node{}, _matcher, opts) do
    raise ArgumentError, "Expected keyword options, got: #{inspect(opts)}"
  end

  def nodes(other, _matcher, _opts) do
    raise ArgumentError, "Expected a %ProsemirrorEx.Model.Node{}, got: #{inspect(other)}"
  end

  # ── Heading Helpers ──────────────────────────────────────────────────

  defp resolve_node_names_opt(opts, default) do
    case Keyword.fetch(opts, :node_names) do
      {:ok, names} when is_list(names) -> names
      {:ok, name} when is_binary(name) -> [name]
      :error -> default
    end
  end

  defp heading_level(node) do
    attrs = node.attrs || %{}
    raw = Map.get(attrs, "level") || Map.get(attrs, :level) || 1
    if is_integer(raw), do: raw, else: 1
  end

  defp heading_included?(level, text, min_level, max_level, levels, include_empty?) do
    level_ok? =
      if is_list(levels) do
        level in levels
      else
        level >= min_level and level <= max_level
      end

    text_ok? = include_empty? or String.trim(text) != ""
    level_ok? and text_ok?
  end

  defp compute_slug(text, slug_fn, empty_slug) when is_function(slug_fn, 1) do
    slug = slug_fn.(text)
    if is_binary(slug) and slug != "", do: slug, else: empty_slug
  end

  defp compute_slug(text, nil, empty_slug) do
    slug =
      text
      |> String.downcase()
      |> String.replace(~r/[^\p{L}\p{N}\p{M}_]+/u, "-")
      |> String.trim("-")

    if slug == "", do: empty_slug, else: slug
  end

  defp ensure_unique_slug(base, false, seen), do: {base, seen}

  defp ensure_unique_slug(base, true, seen) do
    if MapSet.member?(seen, base) do
      unique = next_unique_slug(base, 2, seen)
      {unique, MapSet.put(seen, unique)}
    else
      {base, MapSet.put(seen, base)}
    end
  end

  defp next_unique_slug(base, n, seen) do
    candidate = "#{base}-#{n}"
    if MapSet.member?(seen, candidate), do: next_unique_slug(base, n + 1, seen), else: candidate
  end

  defp build_nested_toc(entries) do
    {roots, _rest} = collect_toc_children(entries, nil)
    roots
  end

  defp collect_toc_children([], _min_level), do: {[], []}

  defp collect_toc_children([entry | rest], min_level) do
    if min_level != nil and entry.level <= min_level do
      {[], [entry | rest]}
    else
      {children, after_children} = collect_toc_children(rest, entry.level)
      node_with_children = Map.put(entry, :children, children)
      {siblings, remaining} = collect_toc_children(after_children, min_level)
      {[node_with_children | siblings], remaining}
    end
  end

  # ── Section Helpers ──────────────────────────────────────────────────

  defp validate_max_chars!(nil), do: :ok
  defp validate_max_chars!(n) when is_integer(n) and n > 0, do: :ok

  defp validate_max_chars!(other) do
    raise ArgumentError, "Expected positive integer for :max_chars, got: #{inspect(other)}"
  end

  defp do_sections(doc, opts) do
    text_opts = Keyword.take(opts, @text_opts)
    # Fail fast on invalid text options even when doc is empty.
    _ = Text.text_between(doc, 0, 0, text_opts)

    if Node.is_text(doc) or Node.is_leaf(doc) do
      section_for_leaf_root(doc, text_opts)
    else
      section_for_container(doc, opts, text_opts)
    end
  end

  defp section_for_leaf_root(doc, text_opts) do
    size = Node.node_size(doc)

    if size == 0 do
      []
    else
      text = Text.to_text(doc, text_opts)
      [build_section_entry(nil, nil, nil, [], text, 0, size)]
    end
  end

  defp section_for_container(doc, opts, text_opts) do
    children = node_children(doc)

    if children == [] do
      []
    else
      cfg = %{
        name_set: opts |> resolve_node_names_opt(["heading"]) |> MapSet.new(),
        min_level: Keyword.get(opts, :min_level, 1),
        max_level: Keyword.get(opts, :max_level, 6),
        unique_slugs?: Keyword.get(opts, :unique_slugs, true),
        slug_fn: Keyword.get(opts, :slug_fn),
        empty_slug: Keyword.get(opts, :empty_slug, "section"),
        max_chars: Keyword.get(opts, :max_chars),
        block_sep: Keyword.get(text_opts, :block_separator, "\n"),
        text_opts: text_opts,
        heading_text_opts: Keyword.put(text_opts, :block_separator, "")
      }

      raw_sections = group_blocks_into_sections(children, cfg)
      materialize_sections(doc, raw_sections, cfg)
    end
  end

  defp group_blocks_into_sections(children, cfg) do
    init = %{pos: 0, current: nil, sections_rev: [], stack: [], seen: MapSet.new()}

    final =
      Enum.reduce(children, init, fn child, state ->
        child_from = state.pos
        child_to = child_from + Node.node_size(child)
        block = {child, child_from, child_to}

        if section_heading?(child, cfg) do
          start_heading_section(child, block, %{state | pos: child_to}, cfg)
        else
          append_block_to_section(block, %{state | pos: child_to})
        end
      end)

    final_rev =
      if final.current != nil,
        do: [final.current | final.sections_rev],
        else: final.sections_rev

    Enum.reverse(final_rev)
  end

  defp section_heading?(node, cfg) do
    if MapSet.member?(cfg.name_set, Map.get(node.type, :name)) do
      level = heading_level(node)
      level >= cfg.min_level and level <= cfg.max_level
    else
      false
    end
  end

  defp start_heading_section(heading_node, block, state, cfg) do
    level = heading_level(heading_node)
    heading_text = Text.to_text(heading_node, cfg.heading_text_opts)
    base_slug = compute_slug(heading_text, cfg.slug_fn, cfg.empty_slug)
    {slug, next_seen} = ensure_unique_slug(base_slug, cfg.unique_slugs?, state.seen)
    next_stack = push_heading_stack(state.stack, level, heading_text)
    path = next_stack |> Enum.reverse() |> Enum.map(&elem(&1, 1))

    sections_rev =
      if state.current != nil, do: [state.current | state.sections_rev], else: state.sections_rev

    next_current = %{
      heading: heading_text,
      level: level,
      slug: slug,
      path: path,
      blocks_rev: [block]
    }

    %{
      state
      | current: next_current,
        sections_rev: sections_rev,
        stack: next_stack,
        seen: next_seen
    }
  end

  defp append_block_to_section(block, %{current: nil} = state) do
    preamble = %{heading: nil, level: nil, slug: nil, path: [], blocks_rev: [block]}
    %{state | current: preamble}
  end

  defp append_block_to_section(block, %{current: current} = state) do
    %{state | current: %{current | blocks_rev: [block | current.blocks_rev]}}
  end

  defp push_heading_stack(stack, level, heading_text) do
    trimmed = Enum.drop_while(stack, fn {entry_level, _} -> entry_level >= level end)
    [{level, heading_text} | trimmed]
  end

  defp materialize_sections(doc, raw_sections, %{max_chars: nil} = cfg) do
    Enum.map(raw_sections, fn sec ->
      blocks = Enum.reverse(sec.blocks_rev)
      from = elem(hd(blocks), 1)
      to = elem(List.last(blocks), 2)
      text = Text.text_between(doc, from, to, cfg.text_opts)
      build_section_entry(sec.heading, sec.level, sec.slug, sec.path, text, from, to)
    end)
  end

  defp materialize_sections(doc, raw_sections, %{max_chars: max_chars} = cfg) do
    Enum.flat_map(raw_sections, fn sec ->
      blocks = Enum.reverse(sec.blocks_rev)
      ranges = split_blocks_by_max_chars(blocks, max_chars, cfg.block_sep, cfg.text_opts)

      Enum.map(ranges, fn {from, to} ->
        text = Text.text_between(doc, from, to, cfg.text_opts)
        build_section_entry(sec.heading, sec.level, sec.slug, sec.path, text, from, to)
      end)
    end)
  end

  defp split_blocks_by_max_chars(blocks, max_chars, block_sep, text_opts) do
    sep_chars = if is_binary(block_sep), do: String.length(block_sep), else: 0

    {chunks_rev, cur} =
      Enum.reduce(blocks, {[], nil}, fn {node, b_from, b_to}, {acc, cur} ->
        b_text = Text.to_text(node, text_opts)
        b_len = String.length(b_text)
        b_sep? = block_contributes_separator?(node, b_text, text_opts)
        accumulate_chunk_block({b_from, b_to, b_len, b_sep?}, cur, acc, max_chars, sep_chars)
      end)

    final_rev = if cur != nil, do: [{cur.from, cur.to} | chunks_rev], else: chunks_rev
    Enum.reverse(final_rev)
  end

  defp accumulate_chunk_block({b_from, b_to, b_len, b_sep?}, nil, acc, _max_chars, _sep_chars) do
    {acc, %{from: b_from, to: b_to, len: b_len, has_sep?: b_sep?}}
  end

  defp accumulate_chunk_block(
         {b_from, b_to, b_len, b_sep?},
         cur,
         acc,
         max_chars,
         sep_chars
       ) do
    added_sep = if cur.has_sep? and b_sep?, do: sep_chars, else: 0
    candidate_len = cur.len + added_sep + b_len

    if candidate_len > max_chars do
      {[{cur.from, cur.to} | acc], %{from: b_from, to: b_to, len: b_len, has_sep?: b_sep?}}
    else
      {acc, %{cur | to: b_to, len: candidate_len, has_sep?: cur.has_sep? or b_sep?}}
    end
  end

  defp block_contributes_separator?(node, text, text_opts) do
    is_block = Map.get(node.type, :is_block, false)
    is_leaf = Map.get(node.type, :is_leaf, false)

    cond do
      is_block and Node.is_textblock(node) ->
        true

      is_block and is_leaf ->
        text != ""

      is_block ->
        has_separator_descendant?(node_children(node), text_opts)

      true ->
        false
    end
  end

  defp has_separator_descendant?(children, text_opts) do
    Enum.any?(children, fn child ->
      is_block = Map.get(child.type, :is_block, false)
      is_leaf = Map.get(child.type, :is_leaf, false)

      cond do
        is_block and Node.is_textblock(child) -> true
        is_block and is_leaf -> Text.to_text(child, text_opts) != ""
        is_block -> has_separator_descendant?(node_children(child), text_opts)
        true -> false
      end
    end)
  end

  defp build_section_entry(heading, level, slug, path, text, from, to) do
    %{
      heading: heading,
      level: level,
      slug: slug,
      path: path,
      text: text,
      from: from,
      to: to,
      char_count: String.length(text),
      word_count: count_section_words(text)
    }
  end

  defp count_section_words(""), do: 0

  defp count_section_words(text) do
    text
    |> String.split(~r/\s+/u, trim: true)
    |> length()
  end

  # ── Mark Helpers ─────────────────────────────────────────────────────

  defp build_mark_matcher(name) when is_binary(name) do
    fn mark -> Map.get(mark.type, :name) == name end
  end

  defp build_mark_matcher(names) when is_list(names) do
    name_set = MapSet.new(names)
    fn mark -> MapSet.member?(name_set, Map.get(mark.type, :name)) end
  end

  defp build_mark_matcher(%MarkType{name: name}) do
    fn mark -> Map.get(mark.type, :name) == name end
  end

  defp build_mark_matcher(fun) when is_function(fun, 1), do: fun

  defp build_mark_matcher(other) do
    raise ArgumentError, "Invalid mark matcher: #{inspect(other)}"
  end

  defp extract_root_leaf_marks(node, pred, opts) do
    text = Text.to_text(node, opts)
    size = Node.node_size(node)

    node
    |> node_marks()
    |> Enum.filter(pred)
    |> Enum.map(fn mark ->
      %{
        type: Map.get(mark.type, :name),
        attrs: mark.attrs || %{},
        text: text,
        from: 0,
        to: size,
        mark: mark
      }
    end)
  end

  defp scan_container_marks(parent, content_start, pred, coalesce?, opts, acc) do
    children = node_children(parent)

    {final_acc, active_runs, _end_pos} =
      scan_siblings(children, content_start, pred, coalesce?, opts, acc, [])

    flush_runs(active_runs, final_acc)
  end

  defp scan_siblings([], pos, _pred, _coalesce?, _opts, acc, active_runs) do
    {acc, active_runs, pos}
  end

  defp scan_siblings([child | rest], pos, pred, coalesce?, opts, acc, active_runs) do
    size = Node.node_size(child)
    matched = child |> node_marks() |> Enum.filter(pred)

    {acc, active_runs} =
      update_runs_for_child(child, pos, size, matched, coalesce?, opts, acc, active_runs)

    {acc, active_runs} =
      if container_node?(child) do
        flushed_acc = flush_runs(active_runs, acc)
        nested_acc = scan_container_marks(child, pos + 1, pred, coalesce?, opts, flushed_acc)
        {nested_acc, []}
      else
        {acc, active_runs}
      end

    scan_siblings(rest, pos + size, pred, coalesce?, opts, acc, active_runs)
  end

  defp update_runs_for_child(_child, _pos, _size, [], _coalesce?, _opts, acc, active_runs) do
    {flush_runs(active_runs, acc), []}
  end

  defp update_runs_for_child(child, pos, size, matched, false, opts, acc, active_runs) do
    flushed_acc = flush_runs(active_runs, acc)
    child_text = Text.to_text(child, opts)

    next_acc =
      Enum.reduce(matched, flushed_acc, fn mark, inner_acc ->
        [build_mark_entry(mark, child_text, pos, pos + size) | inner_acc]
      end)

    {next_acc, []}
  end

  defp update_runs_for_child(child, pos, size, matched, true, opts, acc, active_runs) do
    child_text = Text.to_text(child, opts)
    child_end = pos + size

    {kept_runs, closed_runs, remaining_marks} =
      partition_active_runs(active_runs, matched, pos, child_end, child_text)

    next_acc = flush_runs(closed_runs, acc)
    new_runs = Enum.map(remaining_marks, &start_run(&1, child_text, pos, child_end))
    {next_acc, kept_runs ++ new_runs}
  end

  defp partition_active_runs(active_runs, matched, pos, child_end, child_text) do
    Enum.reduce(active_runs, {[], [], matched}, fn run, {kept, closed, rem_marks} ->
      case pop_matching_mark(rem_marks, run.mark, pos, run.to) do
        {:ok, _mark, next_rem} ->
          extended = %{run | to: child_end, text_chunks: [child_text | run.text_chunks]}
          {[extended | kept], closed, next_rem}

        :nomatch ->
          {kept, [run | closed], rem_marks}
      end
    end)
    |> then(fn {kept, closed, rem_marks} ->
      {Enum.reverse(kept), Enum.reverse(closed), rem_marks}
    end)
  end

  defp pop_matching_mark(marks, run_mark, pos, run_to) when pos == run_to do
    do_pop_matching_mark(marks, run_mark, [])
  end

  defp pop_matching_mark(_marks, _run_mark, _pos, _run_to), do: :nomatch

  defp do_pop_matching_mark([], _run_mark, _acc), do: :nomatch

  defp do_pop_matching_mark([mark | rest], run_mark, acc) do
    if Mark.eq(run_mark, mark) do
      {:ok, mark, Enum.reverse(acc, rest)}
    else
      do_pop_matching_mark(rest, run_mark, [mark | acc])
    end
  end

  defp start_run(mark, text, from, to) do
    %{mark: mark, from: from, to: to, text_chunks: [text]}
  end

  defp flush_runs([], acc), do: acc

  defp flush_runs(runs, acc) do
    Enum.reduce(runs, acc, fn run, inner_acc ->
      text = run.text_chunks |> Enum.reverse() |> IO.iodata_to_binary()
      [build_mark_entry(run.mark, text, run.from, run.to) | inner_acc]
    end)
  end

  defp build_mark_entry(mark, text, from, to) do
    %{
      type: Map.get(mark.type, :name),
      attrs: mark.attrs || %{},
      text: text,
      from: from,
      to: to,
      mark: mark
    }
  end

  defp node_marks(%Node{marks: marks}) when is_list(marks), do: marks
  defp node_marks(%Node{}), do: []

  defp node_children(%Node{content: %Fragment{content: children}}), do: children
  defp node_children(%Node{content: nil}), do: []

  defp container_node?(%Node{} = node) do
    not Node.is_text(node) and not Node.is_leaf(node) and
      node.content != nil and node.content.size > 0
  end

  # ── Mention Helpers ──────────────────────────────────────────────────

  # Both mark_entries and node_ranges are sorted by :from ascending.
  # Tracking the running maximum end position (max_nt) of all node ranges with
  # nf <= entry.from handles disjoint and nested node mentions in O(N + M) time.
  defp reject_enclosed_mark_mentions(mark_entries, []), do: mark_entries

  defp reject_enclosed_mark_mentions(mark_entries, node_ranges) do
    mark_entries
    |> do_reject_enclosed(node_ranges, nil, [])
    |> Enum.reverse()
  end

  defp do_reject_enclosed([], _node_ranges, _max_nt, acc), do: acc

  defp do_reject_enclosed([entry | rest], node_ranges, max_nt, acc) do
    {next_ranges, next_max_nt} = advance_node_ranges(node_ranges, entry.from, max_nt)

    if next_max_nt != nil and entry.to <= next_max_nt do
      do_reject_enclosed(rest, next_ranges, next_max_nt, acc)
    else
      do_reject_enclosed(rest, next_ranges, next_max_nt, [entry | acc])
    end
  end

  defp advance_node_ranges([{nf, nt} | rest], from, max_nt) when nf <= from do
    next_max_nt = if max_nt == nil or nt > max_nt, do: nt, else: max_nt
    advance_node_ranges(rest, from, next_max_nt)
  end

  defp advance_node_ranges(node_ranges, _from, max_nt), do: {node_ranges, max_nt}

  defp collect_node_mentions(doc, node_name_set) do
    root_match =
      if MapSet.member?(node_name_set, Map.get(doc.type, :name)) do
        [build_node_mention(doc, 0)]
      else
        []
      end

    descendants =
      doc
      |> Node.fold_descendants([], fn node, pos, _parent, _idx, acc ->
        if MapSet.member?(node_name_set, Map.get(node.type, :name)) do
          [build_node_mention(node, pos) | acc]
        else
          acc
        end
      end)
      |> Enum.reverse()

    root_match ++ descendants
  end

  defp build_node_mention(node, pos) do
    attrs = node.attrs || %{}
    text = resolve_mention_text(node, attrs)
    label = resolve_mention_label(attrs, text)

    %{
      id: Map.get(attrs, "id") || Map.get(attrs, :id),
      label: label,
      href: Map.get(attrs, "href") || Map.get(attrs, :href),
      text: text,
      from: pos,
      to: pos + Node.node_size(node),
      attrs: attrs
    }
  end

  defp resolve_mention_text(node, attrs) do
    extracted = Text.to_text(node, block_separator: "")

    cond do
      extracted != "" ->
        extracted

      (content_text = Node.text_content(node)) != "" ->
        content_text

      true ->
        non_empty_string(Map.get(attrs, "label")) ||
          non_empty_string(Map.get(attrs, :label)) ||
          non_empty_string(Map.get(attrs, "id")) ||
          non_empty_string(Map.get(attrs, :id)) ||
          ""
    end
  end

  defp mark_entry_to_mention(entry) do
    attrs = entry.attrs

    %{
      id: Map.get(attrs, "id") || Map.get(attrs, :id),
      label: resolve_mention_label(attrs, entry.text),
      href: Map.get(attrs, "href") || Map.get(attrs, :href),
      text: entry.text,
      from: entry.from,
      to: entry.to,
      attrs: attrs
    }
  end

  defp resolve_mention_label(attrs, fallback) do
    non_empty_string(Map.get(attrs, "label")) ||
      non_empty_string(Map.get(attrs, :label)) ||
      fallback
  end

  defp non_empty_string(nil), do: nil
  defp non_empty_string(""), do: nil
  defp non_empty_string(val) when is_boolean(val), do: nil
  defp non_empty_string(val) when is_binary(val), do: val
  defp non_empty_string(val) when is_number(val) or is_atom(val), do: to_string(val)
  defp non_empty_string(_), do: nil

  # ── Node Helpers ─────────────────────────────────────────────────────

  defp build_node_matcher(name) when is_binary(name) do
    fn node -> Map.get(node.type, :name) == name end
  end

  defp build_node_matcher(names) when is_list(names) do
    name_set = MapSet.new(names)
    fn node -> MapSet.member?(name_set, Map.get(node.type, :name)) end
  end

  defp build_node_matcher(%NodeType{name: name}) do
    fn node -> Map.get(node.type, :name) == name end
  end

  defp build_node_matcher(fun) when is_function(fun, 1), do: fun

  defp build_node_matcher(other) do
    raise ArgumentError, "Invalid node matcher: #{inspect(other)}"
  end

  defp build_node_entry(node, pos, include_text?) do
    entry = %{
      node: node,
      type: Map.get(node.type, :name),
      attrs: node.attrs || %{},
      from: pos,
      to: pos + Node.node_size(node)
    }

    if include_text? do
      Map.put(entry, :text, Text.to_text(node, block_separator: ""))
    else
      entry
    end
  end
end
