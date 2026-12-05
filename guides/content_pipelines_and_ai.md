# Content Pipelines & AI Workflows

Beyond collaborative editing, `ProsemirrorEx` provides a complete zero-dependency toolkit for converting ProseMirror documents to and from HTML, HEEx, Markdown, and plain text, extracting structured metadata, attributing changes, diffing document revisions, and streaming AI/LLM output into live documents.

## XSS-Safe HTML & HEEx (`ProsemirrorEx.HTML`)

`ProsemirrorEx.HTML` implements both an HTML/HEEx serializer and an HTML5-tolerant parser with zero third-party parser dependencies (`:floki`, `:html_entities`, etc. are not needed).

### Serializing to HTML and Phoenix HEEx

```elixir
alias ProsemirrorEx.HTML

# HTML binary string
html = HTML.to_html(doc)

# Iodata (zero-copy friendly for sockets/HTTP responses)
iodata = HTML.to_iodata(doc)

# Safe tuple for Phoenix HEEx templates — no Phoenix.HTML.raw/1 needed!
safe_heex = HTML.to_heex(doc)
# => {:safe, [...]}
```

Security guarantees enforced automatically on both parse and serialize paths (`ProsemirrorEx.HTML.Sanitizer`):

- Escapes `&`, `<`, `>`, `"`, and `'` in all text nodes and double-quoted attribute values.
- Strips dangerous elements (`<script>`, `<style>`, `<svg>`, `<math>`, `<iframe>`, `<object>`, `<embed>`, `<form>`, etc.) and their subtrees, plus `on*` event handlers and unsafe attributes (`srcdoc`, `formaction`, `xlink:href`).
- Normalizes HTML entities and strips ASCII control/whitespace obfuscation before checking URL attributes (`href`, `src`) against allowed schemes (`["http", "https", "mailto", "tel"]` and relative URLs by default).

### Parsing HTML into a Schema

```elixir
{:ok, doc} = HTML.parse(schema, "<h1>Release Notes</h1><p>Read the <a href=\"https://example.com\">guide</a>.</p>")

# Customize serialization or parsing with explicit overrides
custom_html =
  HTML.to_html(doc,
    nodes: %{"heading" => fn node -> {"h#{node.attrs["level"]}", %{"class" => "prose-h"}, 0} end},
    allowed_schemes: ["https", "mailto"],
    allow_data_images: false
  )
```

`ProsemirrorEx.HTML` resolves DOM rules automatically for `Schema.Basic`, `Schema.List`, `Schema.Tiptap`, and `ProsemirrorEx.Tables`, as well as any custom `"toDOM"` / `"parseDOM"` rules in your schema specs.

## CommonMark Markdown (`ProsemirrorEx.Markdown`)

`ProsemirrorEx.Markdown` provides a zero-dependency CommonMark-aligned parser and serializer that automatically maps roles across `Schema.Basic`, `Schema.List`, `Schema.Tiptap`, and custom schemas:

```elixir
alias ProsemirrorEx.Markdown
alias ProsemirrorEx.Schema.Tiptap

schema = Tiptap.schema()

# Parse Markdown into a validated ProseMirror %Node{}
{:ok, doc} =
  Markdown.parse(schema, """
  # Changelog

  - Supports **bold**, *italic*, ~~strikethrough~~, and `code`
  - Sanitizes [unsafe links](javascript:alert(1)) automatically
  """)

# Serialize back to Markdown (or iodata via Markdown.to_iodata/3)
md = Markdown.serialize(doc, schema, tight_lists: true, bullet_marker: "-")
```

Use `:nodes` and `:marks` options on `parse/3` and `serialize/3` to bind custom node/mark names or override serialization for custom block/inline nodes.

## Plain Text, Stats & Structured Extraction

### `ProsemirrorEx.Text`

Extract search-indexable plain text and document statistics with full UTF-16 position consistency:

```elixir
alias ProsemirrorEx.Text

plain = Text.to_text(doc, block_separator: "\n")
slice = Text.text_between(doc, 1, 20)

Text.word_count(doc)               # => integer word count
Text.char_count(doc, unit: :utf16) # => :graphemes | :codepoints | :utf16 | :bytes | :non_whitespace
Text.reading_time(doc, wpm: 220)   # => estimated minutes (or reading_unit: :seconds)

Text.stats(doc)
# => %{
#   words: ...,
#   chars: ...,
#   codepoints: ...,
#   graphemes: ...,
#   utf16_chars: ...,
#   non_whitespace_chars: ...,
#   reading_time: ...,
#   reading_time_minutes: ...,
#   reading_time_seconds: ...
# }
```

Custom leaf nodes (such as mentions or embeds) are supported via `"leafText"` in the node spec or the `:leaf_text` option (string, 1-arity function, or `%{node_name => resolver}` map).

### `ProsemirrorEx.Extract`

Extract structured document metadata with exact UTF-16 `:pos`, `:from`, and `:to` offsets:

```elixir
alias ProsemirrorEx.Extract

# Flat heading list with deduplicated URL slugs
headings = Extract.headings(doc, min_level: 1, max_level: 3)

# Nested Table of Contents tree (with :children)
toc = Extract.toc(doc, nested: true)

# Links, mentions, arbitrary mark spans, and node queries
links = Extract.links(doc)
mentions = Extract.mentions(doc)
code_spans = Extract.marks(doc, "code")
images = Extract.nodes_by_type(doc, "image")
```

## Change Attribution (`ProsemirrorEx.Changeset`)

`ProsemirrorEx.Changeset` ports `prosemirror-changeset`, tracking fine-grained deleted and inserted `ProsemirrorEx.Changeset.Span`s across multiple steps and authors:

```elixir
alias ProsemirrorEx.Changeset
alias ProsemirrorEx.Model.Schema
alias ProsemirrorEx.Transform.Transform

cs = Changeset.create(doc_v0)

tr_alice = Transform.new(doc_v0) |> Transform.insert(1, Schema.text(schema, "Intro: "))
cs = Changeset.add_steps(cs, tr_alice, %{author: "alice"})

tr_bob = Transform.new(tr_alice.doc) |> Transform.delete(1, 7)
cs = Changeset.add_steps(cs, tr_bob, %{author: "bob"})

# Inspect attributed Change ranges (fromA/toA, fromB/toB, deleted/inserted Spans)
cs.changes
```

Pass a custom 2-arity `combine` function to `Changeset.create/2` to control when adjacent edits by the same author merge into a single span.

## Document Diffing (`ProsemirrorEx.Transform.Diff`)

When an external system (such as a Markdown import, CMS sync, or full-document LLM rewrite) produces a target document `doc_b`, `ProsemirrorEx.Transform.Transform.diff/3` (delegating to `ProsemirrorEx.Transform.Diff.diff/3`) computes a minimal, valid, invertible `Transform` from `doc_a` to `doc_b`:

```elixir
alias ProsemirrorEx.Transform.{Diff, Transform}

# Raises on incompatible schemas; use Diff.diff_result/3 for {:ok, tr} | {:error, reason}
tr = Transform.diff(old_doc, new_doc)

# Apply an LLM Markdown rewrite cleanly into a live collaborative document
{:ok, rewritten_doc} = ProsemirrorEx.Markdown.parse(schema, llm_markdown)

{:ok, _version} =
  ProsemirrorEx.Authority.Server.transform(server, "llm-rewriter", fn current_doc ->
    Diff.diff_result(current_doc, rewritten_doc)
  end)
```

Because `Transform.diff/2` emits granular ProseMirror steps (`ReplaceStep`, `AddMarkStep`, `RemoveMarkStep`, `AttrStep`, etc.), connected clients preserve selections and undo history outside the modified regions.

## Streaming AI / LLM Edits (`ProsemirrorEx.Changeset.StreamCursor`)

When streaming token-by-token completions from an LLM into a document that human collaborators are editing concurrently, `ProsemirrorEx.Changeset.StreamCursor` tracks the insertion anchor and cursor position in UTF-16 coordinates and maps them cleanly across interleaved edits:

```elixir
alias ProsemirrorEx.Changeset.StreamCursor

# 1. Place the streaming cursor at a valid inline UTF-16 position
cursor = StreamCursor.new(doc, insert_pos)

# 2. Insert each incoming UTF-8 token chunk
{:ok, tr1, cursor} = StreamCursor.insert(cursor, doc, "Hello ")
doc = tr1.doc

# 3. If a human collaborator edits concurrently, map the cursor through their transform/mapping!
cursor = StreamCursor.map(cursor, human_tr)

# 4. Continue streaming at the rebased position (unless cursor.deleted == true)
case StreamCursor.insert(cursor, doc_after_human, "world!") do
  {:ok, tr2, cursor} ->
    doc = tr2.doc
    # Finalize when the LLM finishes, or call StreamCursor.replace/3 (returning
    # {:ok, tr, cursor}) to swap in rich formatted nodes, or StreamCursor.cancel/2
    # (returning {:ok, tr, cursor}) to cleanly delete the streamed range.
    cursor = StreamCursor.finalize(cursor)
    {:ok, doc, cursor}

  {:error, :cursor_deleted} ->
    # A collaborator deleted the region containing the cursor — stop streaming gracefully
    :aborted
end
```

### Driving `StreamCursor` Inside `Authority.Server`

Pair `StreamCursor` with `Authority.Server.transform/4` and `Authority.Server.subscribe/1` (or `Authority.mapping_since/2`) so each token batch is applied atomically at HEAD while concurrent human steps rebase the cursor:

1. Start the stream at the current authority version and initialize `cursor = StreamCursor.new(doc, pos)`.
2. For each incoming LLM chunk (or buffered ~50–100ms batch of tokens), call `Authority.Server.transform/4`:
   - If the authority version advanced since the last chunk, map `cursor` through the intervening steps' `Mapping` before calling `StreamCursor.insert/3`.
   - Return `{:ok, tr}` to commit and broadcast the chunk to all editors.
3. On stream completion, optionally parse the accumulated Markdown and replace the streamed `StreamCursor.range/1` with rich structured nodes via `StreamCursor.replace/3`, then call `StreamCursor.finalize/1`. On error or user cancellation, call `StreamCursor.cancel/2` to remove partial output in a single invertible step.
