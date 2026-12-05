# ProsemirrorEx

[![CI](https://github.com/yammine/prosemirror_ex/actions/workflows/ci.yml/badge.svg)](https://github.com/yammine/prosemirror_ex/actions/workflows/ci.yml)
[![Hex.pm](https://img.shields.io/hexpm/v/prosemirror_ex.svg)](https://hex.pm/packages/prosemirror_ex)

Pure-Elixir port of the [ProseMirror](https://prosemirror.net/) rich-text document model and transform engine, plus a full server-side ecosystem for collaborative editing, HTML/HEEx and Markdown pipelines, tables, search, changesets, AI streaming, schema migrations, and optional Ecto/Phoenix integrations.

**Zero required runtime dependencies on Elixir 1.18+** (using stdlib `JSON`); `:jason` (fallback on Elixir 1.17 or configurable via `:json_library`), `:ecto`, `:phoenix_pubsub`, and `:telemetry` are all completely optional.

## Features

- **Document Model (`ProsemirrorEx.Model`)** — complete port of [prosemirror-model](https://github.com/ProseMirror/prosemirror-model) with UTF-16 position fidelity, wire-format identical JSON serialization, and safe non-raising `ProsemirrorEx.Model.Node.decode/2` & `ProsemirrorEx.Model.Node.validate/1`.
- **Transforms & Diffing (`ProsemirrorEx.Transform`)** — complete port of [prosemirror-transform](https://github.com/ProseMirror/prosemirror-transform) with all 8 built-in invertible, mappable step types plus `Transform.diff/2` (`ProsemirrorEx.Transform.Diff`) to compute minimal steps between two documents.
- **Schemas (`ProsemirrorEx.Schema`)** — built-in `Schema.Basic`, `Schema.List` (including server-side list structural transforms), `Schema.Tiptap` (StarterKit v2 camelCase wire preset), and `Schema.OrderedMap` for custom schema composition.
- **Builder & Testing DSL (`ProsemirrorEx.Builder`, `ProsemirrorEx.Testing`)** — schema-agnostic document builder with `"<a>"` / `"<b>"` UTF-16 position tags and structural transform assertions.
- **Collaborative Editing (`ProsemirrorEx.Authority`)** — pure functional `Authority` core and production `Authority.Server` GenServer with `Phoenix.PubSub` broadcasting, pluggable `Store` persistence, atomic catch-up, `:before_receive` authorization & DoS guardrails, `transform/4` server edits, retry idempotency, and `:telemetry`.
- **XSS-Safe HTML & HEEx (`ProsemirrorEx.HTML`)** — zero-dependency HTML/HEEx serializer (`to_html/2`, `to_iodata/2`, `to_heex/2`) and HTML5-tolerant parser (`parse/3`) with built-in URL and tag sanitization.
- **CommonMark Markdown (`ProsemirrorEx.Markdown`)** — zero-dependency CommonMark parser and serializer supporting Basic, List, Tiptap, and custom schemas.
- **Plain Text & Structured Extraction (`ProsemirrorEx.Text`, `ProsemirrorEx.Extract`)** — plain text extraction, word/character/reading-time stats, headings & nested Table of Contents, links, mentions, and node/mark queries.
- **Tables (`ProsemirrorEx.Tables`)** — server-side port of `prosemirror-tables` with `TableMap`, `fix_tables/1-2`, row/column ops, cell merging/splitting, and header toggles.
- **Search & Replace (`ProsemirrorEx.Search`)** — position-mapped literal and ReDoS-bounded regex search across inline mark boundaries, mark-preserving replacement transforms, and `map_results/3`.
- **Changeset & AI Streaming (`ProsemirrorEx.Changeset`)** — author-attributed change tracking (`prosemirror-changeset` port) plus `Changeset.StreamCursor` for streaming LLM token insertions across concurrent edits.
- **Schema Evolution (`ProsemirrorEx.Migration`)** — composable JSON document upcasters with schema validation for safe multi-version document migrations.
- **Optional Ecto & Telemetry (`ProsemirrorEx.Ecto`, `ProsemirrorEx.Telemetry`)** — `Ecto.ParameterizedType` (`ProsemirrorEx.Ecto.Type`), `Ecto.Changeset` validators (`ProsemirrorEx.Ecto.Validators`), and zero-overhead `:telemetry` events.

## Installation

Add `prosemirror_ex` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:prosemirror_ex, "~> 0.5.0"}
  ]
end
```

## Guides

- [Getting Started](guides/getting_started.md) — schemas, `Builder`, transforms, safe `decode`/`validate`, and `Testing`
- [Collaborative Editing](guides/collaborative_editing.md) — production `Authority.Server`, `PhoenixPubSub`, `Store`, retry idempotency, and **OT vs. CRDT / Yjs** positioning
- [Content Pipelines & AI Workflows](guides/content_pipelines_and_ai.md) — `HTML`/HEEx, `Markdown`, `Text`/`Extract`, `Changeset`, `Transform.diff/2`, and `StreamCursor`
- [Phoenix, Ecto, Tables & Search](guides/phoenix_and_ecto.md) — Phoenix Channels/LiveView, `Ecto.Type` & `Validators`, `:telemetry`, `Tables`, `Search`, and `Schema.List` transforms
- [Custom Schemas & Migrations](guides/custom_schemas_and_migrations.md) — `Schema.Tiptap`, `OrderedMap`, custom node/mark specs, and `Migration` upcasters
- [Changelog](CHANGELOG.md) — release history through `v0.5.0`

## Quick Start

```elixir
alias ProsemirrorEx.{Builder, HTML, Markdown, Search, Text}
alias ProsemirrorEx.Model.{Node, Schema}
alias ProsemirrorEx.Schema.{Basic, List, Tiptap}
alias ProsemirrorEx.Transform.Transform

# Use a built-in preset (Basic, Basic + List, or Tiptap StarterKit v2)
schema = Tiptap.schema()

# Build a document with UTF-16 tag positions
{doc, tags} =
  Builder.node(schema, "doc", [
    Builder.node(schema, "heading", %{"level" => 1}, ["ProsemirrorEx"]),
    Builder.node(schema, "paragraph", [
      "Hello ",
      Builder.mark(schema, "bold", ["<a>world<b>"]),
      "!"
    ])
  ])

# Transform it with invertible, mappable steps
tr =
  Transform.new(doc)
  |> Transform.insert(tags["b"], Schema.text(schema, " from Elixir"))

new_doc = tr.doc

# Render to XSS-safe HTML/HEEx, Markdown, plain text, or wire-format JSON
html = HTML.to_html(new_doc)
{:safe, _heex} = HTML.to_heex(new_doc)
md = Markdown.serialize(new_doc, schema)
words = Text.word_count(new_doc)
json = Node.to_json(new_doc)
{:ok, restored} = Node.decode(schema, json)
```

## Collaborative Editing (`ProsemirrorEx.Authority`)

```elixir
alias ProsemirrorEx.Authority
alias ProsemirrorEx.Authority.Server

# Pure functional core
auth = Authority.new(schema, doc, max_history: 10_000)
{:ok, auth} = Authority.receive_steps(auth, "client-1", 0, steps)
{:ok, missed_steps, client_ids} = Authority.steps_since(auth, 0)

# Production GenServer with PubSub, Store, catch-up, guardrails, and server transforms
{:ok, server} =
  Server.start_link(
    schema: schema,
    doc: doc,
    broadcaster: {Authority.Broadcaster.PhoenixPubSub, pubsub: MyApp.PubSub, topic: "doc:1"},
    store: {MyApp.DocumentStore, doc_id: 1},
    catch_up_on_mismatch: true,
    max_history: 5_000
  )
```

Run the interactive schema demo with `mix run examples/schema_demo.exs` or explore the Phoenix + Tiptap collaborative demo in `examples/collab_demo/`.

## License

MIT
