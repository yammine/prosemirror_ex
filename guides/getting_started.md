# Getting Started

`ProsemirrorEx` is a pure-Elixir port of the [ProseMirror](https://prosemirror.net/) document model and transform engine, extended with server-side content pipelines (HTML/HEEx, CommonMark Markdown, plain text & structured extraction), tables, search, changesets, AI streaming cursors, schema migrations, optional Ecto/Phoenix integrations, and a production collaborative editing `Authority`.

Requires **Elixir 1.18+ / OTP 27+** and has **zero required runtime dependencies** (using Elixir's built-in `JSON` module and `JSON.Encoder` protocol). Integrations for `:ecto`, `:phoenix_pubsub`, and `:telemetry` are optional and compile cleanly without warnings when omitted.

## Installation

Add `prosemirror_ex` to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:prosemirror_ex, "~> 1.0"}
  ]
end
```

## Architecture Overview

```mermaid
flowchart LR
  Client["JS ProseMirror / Tiptap"] <-->|JSON Steps & Docs| Auth["Authority.Server (OT GenServer)"]
  Auth --> Model["Model (Schema / Node / UTF-16)"]
  Auth --> Transform["Transform (8 Invertible Steps + Diff)"]
  Model --> Pipelines["HTML/HEEx · GFM Markdown · Text · Extract"]
  Transform --> Tools["Tables · Search · Changeset · StreamSession"]
  Model --> Integrations["Migration · Optional Ecto / PubSub / Telemetry"]
```

If you plan to use optional integrations, ensure the corresponding package is in your application's dependencies:

- `{:ecto, "~> 3.11"}` — enables `ProsemirrorEx.Ecto.Type` and `ProsemirrorEx.Ecto.Validators`
- `{:phoenix_pubsub, "~> 2.1"}` — enables `ProsemirrorEx.Authority.Broadcaster.PhoenixPubSub`
- `{:telemetry, "~> 1.2"}` — enables `:telemetry` instrumentation via `ProsemirrorEx.Telemetry`

## Choosing or Defining a Schema

Every ProseMirror document conforms to a `ProsemirrorEx.Model.Schema`. You can use one of the built-in schema presets or construct your own:

```elixir
alias ProsemirrorEx.Model.Schema
alias ProsemirrorEx.Schema.{Basic, List, Tiptap}

# 1. Basic prose schema (headings, paragraphs, blockquote, code_block, images, em, strong, link, code)
basic_schema = Basic.schema()

# 2. Basic schema + ordered/bullet lists (prosemirror-schema-basic + prosemirror-schema-list)
prose_schema =
  Schema.new(%{
    "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
    "marks" => Basic.marks()
  })

# 3. Tiptap StarterKit v3 compatible schema (camelCase wire names, includes link & underline)
tiptap_schema = Tiptap.schema()

# 4. Full Tiptap schema (+ image, taskList/taskItem, highlight, mention, camelCase tables)
full_tiptap = Tiptap.full_schema()

# Deterministic 64-char SHA-256 fingerprint for client/server drift verification
fingerprint = Schema.fingerprint(full_tiptap)
```

See the [Custom Schemas & Migrations](custom_schemas_and_migrations.md) guide for customizing specs with `ProsemirrorEx.Schema.OrderedMap` and writing custom node/mark definitions.

## Building Documents with `ProsemirrorEx.Builder`

While you can construct nodes directly with `ProsemirrorEx.Model.Schema.node/4` and `ProsemirrorEx.Model.Schema.text/3`, `ProsemirrorEx.Builder` provides a concise, schema-agnostic DSL with `"<a>"` / `"<b>"` UTF-16 position tag tracking (modeled after `prosemirror-test-builder`):

```elixir
alias ProsemirrorEx.Builder
alias ProsemirrorEx.Schema.Tiptap

schema = Tiptap.schema()

{doc, tags} =
  Builder.node(schema, "doc", [
    Builder.node(schema, "heading", %{"level" => 1}, ["Welcome"]),
    Builder.node(schema, "paragraph", [
      "Hello ",
      Builder.mark(schema, "bold", ["<a>world<b>"]),
      "!"
    ])
  ])

tags["a"] # => UTF-16 start offset of "world"
tags["b"] # => UTF-16 end offset of "world"
```

You can also extract a map of reusable builder closures for any schema via `Builder.builders/2`, optionally registering shortcut presets such as `h1` or `a`:

```elixir
b =
  Builder.builders(schema, %{
    "h1" => %{"nodeType" => "heading", "level" => 1}
  })

{doc, _tags} =
  b["doc"].(nil, [
    b["h1"].(nil, ["Title"]),
    b["paragraph"].(nil, ["Body copy"])
  ])
```

Pass `check: true` to `Builder.node/5` to validate content against the schema DFA during construction, or `tags: false` when inserting literal strings containing `<word>` tokens.

## Safe Decoding & Validation

Documents exchanged over HTTP, WebSockets, or databases arrive as JSON maps. For untrusted input, prefer the non-raising `ProsemirrorEx.Model.Node.decode/2` and `ProsemirrorEx.Model.Node.validate/1` helpers:

```elixir
alias ProsemirrorEx.Model.Node

# Safe decode — returns {:ok, %Node{}} or {:error, reason} without raising
case Node.decode(schema, untrusted_json) do
  {:ok, doc} ->
    # Also verify full schema content & mark invariants
    case Node.validate(doc) do
      {:ok, valid_doc} -> {:ok, valid_doc}
      {:error, reason} -> {:error, reason}
    end

  {:error, reason} ->
    {:error, reason}
end
```

For trusted internal data, `ProsemirrorEx.Model.Node.from_json/2`, `ProsemirrorEx.Model.Node.to_json/1`, and `ProsemirrorEx.Model.Node.check/1` mirror the JS `prosemirror-model` API directly and produce wire-format identical JSON.

## Transforming Documents

All document mutations run through `ProsemirrorEx.Transform`, which accumulates invertible, serializable `Step` structs and maintains a `ProsemirrorEx.Transform.Mapping` so positions remain valid across edits:

```elixir
alias ProsemirrorEx.Model.Schema
alias ProsemirrorEx.Transform
alias ProsemirrorEx.Transform.{Mapping, Step}

tr =
  Transform.new(doc)
  |> Transform.insert(tags["b"], Schema.text(schema, " from Elixir"))
  |> Transform.add_mark(tags["a"], tags["b"], Schema.mark(schema, "italic"))

# Inspect results
new_doc = tr.doc
steps = Transform.steps(tr)

# Invert the entire transform back to the original document
undo_tr = Transform.invert(tr)

# Map an earlier position through all accumulated steps
new_pos = Mapping.map(tr.mapping, tags["b"])

# Serialize steps for wire transport (compatible with JS prosemirror-transform)
steps_json = Enum.map(steps, &Step.to_json/1)
```

ProseMirror uses a flat integer position coordinate system where text offsets are measured in **UTF-16 code units** (`ProsemirrorEx.Model.Utf16`) to match JavaScript string indexing. Always use UTF-16 offsets (or positions produced by `Builder`, `Extract`, `Search`, or `Mapping`) when indexing into documents containing emoji or non-BMP characters.

## Testing Documents & Transforms

`ProsemirrorEx.Testing` ships public structural assertion helpers that work both inside `ExUnit` test suites and in standalone scripts with zero `Kernel` import conflicts:

```elixir
import ProsemirrorEx.Testing
alias ProsemirrorEx.{Builder, Transform}
alias ProsemirrorEx.Model.Schema
alias ProsemirrorEx.Schema.Basic

schema = Basic.schema()

before_built =
  Builder.node(schema, "doc", [
    Builder.node(schema, "paragraph", ["Hello <a>world<b>"])
  ])

expected_built =
  Builder.node(schema, "doc", [
    Builder.node(schema, "paragraph", [
      "Hello ",
      Builder.mark(schema, "strong", ["<a>world<b>"])
    ])
  ])

tr =
  before_built
  |> unwrap()
  |> Transform.new()
  |> Transform.add_mark(tag(before_built, :a), tag(before_built, :b), Schema.mark(schema, "strong"))

# Verifies structural equality, schema validity, step invertibility, and mapped tags
assert_transform(tr, expected_built, tags(before_built))
```

Key helpers in `ProsemirrorEx.Testing`:

- `unwrap/1` — unwraps a `{node, tags}` builder tuple or passes `%Node{}` through
- `tag/2` and `tags/1` — read UTF-16 tag positions from builder output
- `assert_eq/2` — structural equality with readable `ProsemirrorEx.Model.Node.debug_string/1` diffs
- `assert_valid/1` — asserts `ProsemirrorEx.Model.Node.validate/1` succeeds
- `assert_transform/3` — verifies output document equality, step invertibility (applying inverted steps recovers the original document), and mapped tag positions
