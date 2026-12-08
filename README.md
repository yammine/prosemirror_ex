# ProsemirrorEx

[![CI](https://github.com/yammine/prosemirror_ex/actions/workflows/ci.yml/badge.svg)](https://github.com/yammine/prosemirror_ex/actions/workflows/ci.yml)
[![Hex.pm](https://img.shields.io/hexpm/v/prosemirror_ex.svg)](https://hex.pm/packages/prosemirror_ex)
[![HexDocs](https://img.shields.io/badge/hex-docs-lightgreen.svg)](https://hexdocs.pm/prosemirror_ex)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](https://github.com/yammine/prosemirror_ex/blob/master/LICENSE)

Pure-Elixir port of the [ProseMirror](https://prosemirror.net/) rich-text document model and transform engine — plus a complete server-side ecosystem for **Tiptap & ProseMirror collaborative editing**, **XSS-safe HTML/HEEx**, **CommonMark + GFM Markdown**, **server-side tables**, **cross-mark search**, **author-attributed changesets**, **race-free streaming AI co-editing**, **RAG section extraction**, **schema migrations**, and optional **Ecto / Phoenix.PubSub / Telemetry** integrations.

Requires **Elixir 1.18+ / OTP 27+** with **zero required runtime dependencies** (uses Elixir's built-in `JSON` module and `JSON.Encoder` protocol). Verified byte-for-byte against 6 official upstream JavaScript ProseMirror packages via **34 cross-language Node.js conformance tests**.

```mermaid
flowchart LR
  Browser["Tiptap / ProseMirror Client"] <-->|Wire-Compatible JSON Steps| Authority["Authority.Server (180K steps/sec)"]
  AI["LLM Token Stream"] -->|Atomic Rebase| Stream["Authority.StreamSession"]
  Stream --> Authority
  Authority --> Core["Model & Transform (UTF-16 / 8 Invertible Steps / Diff)"]
  Core --> Pipelines["HTML/HEEx · GFM Markdown · Text · Extract (RAG)"]
  Core --> Tools["Tables · Search · Changeset · Migration"]
  Core --> Eco["Optional Ecto · Phoenix.PubSub · Telemetry"]
```

---

## Flagship Showcase — ProsemirrorEx Studio

Explore the full v1.0.0 stack live in **`examples/collab_demo/`** — a zero-database, zero-API-key Phoenix 1.8 LiveView + Channels + Tiptap workbench featuring dual collaborative editors (Alice & Bob), true offline OT rebasing, live concurrent AI co-author streaming (`StreamSession` promoting into native task lists & tables), server-side table/search ops, live HEEx XSS shield, bidirectional GFM Markdown `Transform.diff/2`, RAG section extraction, legacy v0 schema upcasting, and one-click `Kill Authority PID` ETS crash recovery:

![ProsemirrorEx Studio Workbench](assets/studio_screenshot.png)

```bash
cd examples/collab_demo && mix setup && mix phx.server
# Open http://localhost:4002
```

---

## Why ProsemirrorEx v1.0?

| Capability | ProsemirrorEx `v1.0.0` | JS Sidecar / NIF Approach |
|---|---|---|
| **Runtime dependencies** | **0 required** (pure Elixir 1.18+ / OTP 27+) | Node.js / Rust toolchain & IPC serialization |
| **Wire compatibility** | **34 cross-language tests** vs `prosemirror-{model,transform,schema-basic,schema-list,state,tables}` | Native JS, but requires cross-process marshaling |
| **Collaborative Authority** | Native BEAM `GenServer` (**180K steps/sec**, `5.5 us` avg) with OTP supervision, ETS/Postgres `Store`, `Phoenix.PubSub`, and retry idempotency | External process lifecycle & crash coordination |
| **Race-free AI Co-Editing** | First-class `Authority.StreamSession` — atomic rebasing inside `Authority.Server.transform/4`, GFM promotion & 1-step cancel | Complex lock/retry choreography across processes |
| **HTML/HEEx & GFM Markdown** | Built-in zero-dep XSS-sanitized `HTML.to_heex/2` (`{:safe, iodata}`) + CommonMark/GFM tables & task lists | Separate parser + sanitizer + ProseMirror DOM glue |
| **Ecto & RAG Extraction** | `Ecto.Type` / `Ecto.Validators` + UTF-16 `Extract.sections/2` chunks & `Schema.fingerprint/1` | Custom glue code |

---

## Installation

Add `prosemirror_ex` to your `mix.exs`:

```elixir
def deps do
  [
    {:prosemirror_ex, "~> 1.0"}
  ]
end
```

Optional integrations (`:ecto`, `:phoenix_pubsub`, `:telemetry`) activate automatically when present in your application and compile with zero warnings when omitted.

---

## Quick Start

```elixir
alias ProsemirrorEx.{Builder, Extract, HTML, Markdown, Search, Tables, Text, Transform}
alias ProsemirrorEx.Model.{Node, Schema}
alias ProsemirrorEx.Schema.Tiptap

# 1. Full Tiptap v3 + extensions schema (19 nodes, 7 marks) with deterministic SHA-256 fingerprint
schema = Tiptap.full_schema()
Schema.fingerprint(schema)
# => "dc99b9684272716b222c30f4600ae6163b82d35b821f7c0b557473564cd9fe4a"

# 2. Build a document with UTF-16 position tags
{doc, tags} =
  Builder.node(schema, "doc", [
    Builder.node(schema, "heading", %{"level" => 1}, ["ProsemirrorEx"]),
    Builder.node(schema, "paragraph", [
      "Hello ",
      Builder.mark(schema, "bold", ["<a>world<b>"]),
      "!"
    ])
  ])

# 3. Transform with invertible, mappable steps
tr =
  Transform.new(doc)
  |> Transform.insert(tags["b"], Schema.text(schema, " from Elixir"))

new_doc = tr.doc
Node.eq(Transform.invert(tr).doc, doc)
# => true

# 4. XSS-safe HTML/HEEx, GFM Markdown, stats, RAG sections, and wire JSON
HTML.to_html(new_doc)
# => "<h1>ProsemirrorEx</h1><p>Hello <strong>world</strong> from Elixir!</p>"

{:safe, _heex} = HTML.to_heex(new_doc)
Markdown.to_markdown(new_doc, schema: schema)
# => "# ProsemirrorEx\n\nHello **world** from Elixir!"

Text.word_count(new_doc)
# => 5

{:ok, [match]} = Search.find(new_doc, "world from")
match.text
# => "world from"

[section] = Extract.sections(new_doc)
section.path
# => ["ProsemirrorEx"]

{:ok, restored} = Node.decode(schema, Node.to_json(new_doc))
Node.eq(new_doc, restored)
# => true
```

---

## Collaborative Editing & Live AI Co-Authoring

```elixir
alias ProsemirrorEx.Authority.{Server, StreamSession}

# Production OTP GenServer authority with PubSub, durable Store, catch-up, and guardrails
{:ok, server} =
  Server.start_link(
    schema: schema,
    doc: doc,
    broadcaster: {ProsemirrorEx.Authority.Broadcaster.PhoenixPubSub, pubsub: MyApp.PubSub, topic: "doc:1"},
    store: {MyApp.DocumentStore, doc_id: 1},
    catch_up_on_mismatch: true,
    snapshot_every: 50,
    max_history: 5_000
  )

# Race-free LLM streaming: rebases every token atomically against concurrent human edits,
# then promotes raw Markdown into native headings, task lists, and GFM tables!
{:ok, session} =
  StreamSession.stream(server, "ai-coauthor", insert_pos, llm_token_stream,
    format: :markdown,
    on_error: :cancel
  )
```

---

## Verified Performance & Conformance Snapshot

Measured on Elixir 1.20.4 / OTP 29.1.1 (see [Benchmarks & Conformance](guides/benchmarks_and_conformance.md) for full methodology and tables):

- **34/34 cross-language conformance tests** passing against upstream JS `prosemirror-model@1.25.4`, `prosemirror-transform@1.11.0`, `prosemirror-schema-basic@1.2.4`, `prosemirror-schema-list@1.5.1`, `prosemirror-state@1.4.4`, and `prosemirror-tables@1.8.5`.
- **`Authority.Server.receive_steps/4` (JSON GenServer)**: **180.32 K ops/sec** (`5.55 us` avg, `9.09 us` p99).
- **`Schema.fetch!/1` (`:persistent_term` cache)**: **18.30 M ops/sec** (`54.6 ns` avg).
- **100-block rich document pipelines**: JSON round-trip `241 us`, `Markdown.to_markdown` `531 us`, `HTML.to_html` `755 us`, `HTML.to_heex` `825 us`, `Markdown.parse` `1.26 ms`, `Transform.diff` `1.82 ms`, `HTML.parse` `2.39 ms`.
- **Linear scaling (10x ops -> ~10x runtime)**: `Authority.receive_steps` **9.75x**, `Transform.add_step` **10.22x**, `Transform.step` **10.42x**.

---

## Guides & Examples

- [Getting Started](guides/getting_started.md) — schemas, `Builder`, `Transform`, safe `decode`/`validate`, and `Testing`
- [Collaborative Editing](guides/collaborative_editing.md) — `Authority.Server`, `PhoenixPubSub`, `Store`, retry idempotency, `StreamSession`, and **OT vs. CRDT / Yjs** positioning
- [Content Pipelines & AI Workflows](guides/content_pipelines_and_ai.md) — XSS-safe `HTML`/HEEx, CommonMark + GFM `Markdown`, `Text`/`Extract.sections`, `Changeset`, `Transform.diff/2`, and AI streaming
- [Phoenix, Ecto, Tables & Search](guides/phoenix_and_ecto.md) — Phoenix Channels/LiveView, `Ecto.Type` & `Validators`, `:telemetry`, `Tables`, `Search`, and `Schema.List` transforms
- [Custom Schemas & Migrations](guides/custom_schemas_and_migrations.md) — `Schema.Tiptap.full_schema/1`, `Schema.fingerprint/1`, `OrderedMap`, and `Migration` upcasters
- [Benchmarks & Conformance](guides/benchmarks_and_conformance.md) — full Benchee scaling/throughput tables and 34-test JS ProseMirror oracle matrix
- [Upgrading to v1.0.0](guides/upgrading_to_v1.md) — mechanical migration checklist from `v0.5.x`
- [Changelog](CHANGELOG.md) — complete release history through `v1.0.0`

Interactive examples:
- `mix run examples/schema_demo.exs` — zero-dependency CLI showcase of all v1.0.0 subsystems
- `examples/tour.livemd` — interactive Livebook tour (`Mix.install([{:prosemirror_ex, "~> 1.0"}])`)
- `examples/collab_demo/` — **ProsemirrorEx Studio** full Phoenix 1.8 LiveView + Channels + Tiptap workbench

## SemVer Guarantee

Starting with `v1.0.0`, `ProsemirrorEx` strictly adheres to [Semantic Versioning 2.0.0](https://semver.org/). All documented public modules, functions, struct contracts, and ProseMirror JSON wire formats are covered by SemVer stability guarantees; internal decomposition modules marked `@moduledoc false` are private implementation details.

## License

MIT
