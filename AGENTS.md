# ProsemirrorEx — Agent Context

Pure-Elixir port of the ProseMirror rich-text editor framework (`v0.5.0`), providing the document model, transform engine, schema presets, server-side content pipelines (HTML/HEEx, CommonMark Markdown, plain text & extraction), tables, search, changesets/AI streaming, schema migrations, optional Ecto/Phoenix/Telemetry integrations, and a production collaborative editing `Authority`. Maintains wire-format JSON compatibility with the JS ProseMirror & Tiptap ecosystem.

**Zero required runtime dependencies on Elixir 1.18+** (uses Elixir's built-in `JSON` via `ProsemirrorEx.JSON`); `:jason` (optional fallback for Elixir 1.17), `:ecto`, `:phoenix_pubsub`, and `:telemetry` are all optional.

## Architecture

### ProsemirrorEx.Model (`prosemirror-model` port)

Immutable document model. All types are structs. Documents are trees of `Node` structs containing `Fragment` children and `Mark` inline annotations. A `Schema` defines node/mark types and validates content.

| Module | Purpose | When to look here |
|--------|---------|-------------------|
| `Model.Schema` | Schema construction, node/mark/text factory, opt-in `Schema.register/2` caching | Creating schemas, content/mark rules, `:persistent_term` caching |
| `Model.Node` | Document node (block or inline), `decode/2`, `validate/1`, `from_json/2`, `to_json/1` | Document traversal, slicing, safe decoding |
| `Model.Fragment` | Ordered child collection | Child lists, cutting, appending |
| `Model.Mark` | Inline formatting (`em`, `strong`, `link`, `bold`, etc.) | Mark set operations, add/remove/compare |
| `Model.NodeType` | Node type definition from schema | Content validation, node creation, attrs |
| `Model.MarkType` | Mark type definition from schema | Mark creation, exclusion rules |
| `Model.ContentMatch` | DFA-based content expression engine | Content validation, `fill_before`, `find_wrapping` |
| `Model.ResolvedPos` | Rich position context in a document | Position resolution, depth, parent, marks at pos |
| `Model.Slice` | Document fragment with open depths | Cut/paste operations, replacements |
| `Model.Replace` | Core replace algorithm | `Node.replace/4` internals |
| `Model.CompareDeep` | Deep equality for plain maps/lists | Attribute comparison |
| `Model.Diff` | Fragment diff detection | Finding where two fragments diverge |
| `Model.NodeRange` | Block range within a parent | Structural operations (lift, wrap) |
| `Model.Utf16` | UTF-16 code-unit length, slicing, byte offset conversion | Text offsets matching JS String semantics |
| `Model.RangeError` / `Model.ReplaceError` | Out-of-bounds & replace exceptions | Position/fragment/replace error handling |

### ProsemirrorEx.Transform (`prosemirror-transform` port)

Document transformation via invertible, mappable, JSON-serializable steps.

| Module | Purpose | When to look here |
|--------|---------|-------------------|
| `Transform.Transform` | Main orchestrator, accumulates steps, `diff/2-3` | All document mutations and chaining |
| `Transform.Step` | Step behaviour, direct built-in dispatch & custom JSON registry | Custom step types, step deserialization |
| `Transform.StepRegistry` | Backwards-compatible `ensure_registered/0` no-op shim | Legacy callers |
| `Transform.StepResult` | Step application result (`ok`/`fail`) | Handling step outcomes |
| `Transform.StepMap` | Position change triples from one step | Understanding how positions shift |
| `Transform.Mapping` | Chains StepMaps with mirror recovery | Collaborative editing, rebasing, undo |
| `Transform.Mappable` | Protocol for position mapping | Implementing custom mappers |
| `Transform.ReplaceStep` | `ReplaceStep` + `ReplaceAroundStep` | Content replacement internals |
| `Transform.MarkStep` | `AddMarkStep`, `RemoveMarkStep`, `AddNodeMarkStep`, `RemoveNodeMarkStep` | Mark step internals |
| `Transform.AttrStep` | `AttrStep`, `DocAttrStep` | Node and document attribute changes |
| `Transform.Replace` | Fitter algorithm, `replace_range`, `delete_range` | WYSIWYG-aware content fitting |
| `Transform.Structure` | `lift`, `wrap`, `split`, `join`, `set_block_type`, etc. | Structural document operations |
| `Transform.Mark` | `add_mark`, `remove_mark`, `clear_incompatible` | Mark transform helpers |
| `Transform.Diff` | `diff/2-3`, `diff_result/2-3` | Computing minimal invertible steps between two docs |

### ProsemirrorEx.Schema & Builder / Testing

| Module | Purpose |
|--------|---------|
| `Schema.Basic` | `nodes/0`, `marks/0`, `schema/0`, plus separate `to_dom/0`, `parse_dom/0`, `dom_nodes/0`, `dom_marks/0` |
| `Schema.List` | `add_list_nodes/2-4`, DOM rules, plus server-side list transforms (`wrap_in_list`, `split_list_item`, `lift_list_item`, `sink_list_item`) |
| `Schema.Tiptap` | StarterKit v2 preset with camelCase wire names (`bulletList`, `orderedList`, `listItem`, `codeBlock`, `hardBreak`, `horizontalRule`, `bold`, `italic`, `strike`, `code`) and per-extension options |
| `Schema.OrderedMap` | Persistent ordered key-value map (`Access` + `Enumerable`) for positional schema composition |
| `Builder` | Schema-agnostic document builder with `"<a>"` / `"<b>"` UTF-16 position tags (`node/2-5`, `mark/3-4`, `builders/1-2`) |
| `Testing` | Public structural assertion helpers (`assert_eq/2`, `assert_valid/1`, `assert_transform/2-3`, `ist/2-3`, `node/1`, `tag/2`, `tags/1`) |

### Collaborative Editing (`ProsemirrorEx.Authority`)

Server-side OT central authority (counterpart to `prosemirror-collab` / Tiptap clients).

| Module | Purpose |
|--------|---------|
| `Authority` | Pure functional core: `new/2-3`, `receive_steps/4-5`, `steps_since/2`, `mapping_since/2`, `first_version/1`, bounded `max_history`, snapshot/log hydration, retry `idempotency_key` |
| `Authority.Server` | Production GenServer: JSON boundary, `:transient` supervision `child_spec/1`, `hydrate: :async`, `:snapshot_every`, `{:error, :stale_authority}` fencing, `catch_up_on_mismatch`, `:before_receive` auth hook, `:max_steps_per_batch` / `:max_step_bytes` guardrails, atomic `transform/3-4`, `:idle_timeout` / `:hibernate_after`, retry idempotency |
| `Authority.Broadcaster` | Behaviour + `Broadcaster.Process` (local subscribers with monitor cleanup) and `Broadcaster.PhoenixPubSub` (optional `:phoenix_pubsub`) |
| `Authority.Store` | Behaviour (`init/1`, `load/1`, `append_steps/5`, `save_snapshot/3`) for durable persistence and warm hydration |

**Suite note:** Client-side editor packages (`prosemirror-state`, `prosemirror-view`, `prosemirror-collab`, keymap/history) are intentionally not ported.

### Content Pipelines, Tables, Search, Changeset, Migration, Ecto & Telemetry

| Subsystem | Modules | Purpose |
|-----------|---------|---------|
| **JSON** | `JSON` | Zero-dependency JSON adapter auto-selecting Elixir 1.18+ stdlib `JSON` with optional `Jason` fallback on Elixir 1.17 (configurable via `:json_library`) |
| **HTML & HEEx** | `HTML`, `HTML.Serializer`, `HTML.Parser`, `HTML.Sanitizer` | Zero-dependency XSS-safe `to_html/2`, `to_iodata/2`, `to_heex/2` (`{:safe, iodata}`) and HTML5-tolerant `parse/3` with tag/attr/URL sanitization |
| **Markdown** | `Markdown`, `Markdown.Parser`, `BlockParser`, `InlineParser`, `Serializer`, `SchemaMap` | Zero-dependency CommonMark parser and serializer auto-mapping Basic, List, Tiptap, and custom schemas |
| **Text & Extract** | `Text`, `Extract` | Plain text (`to_text/2`, `text_between/3-5`), stats (`word_count`, `char_count`, `reading_time`, `stats`), and structured extraction (`headings`, `toc` flat/nested, `links`, `mentions`, `marks`, `nodes_by_type`) |
| **Tables** | `Tables`, `Tables.Schema`, `TableMap`, `Util`, `FixTables`, `RowCol`, `Cells` | Server-side `prosemirror-tables` port: schema helpers, `create_table`, `TableMap`, `fix_tables`, row/col ops, merge/split, `set_cell_attr`, header toggles |
| **Search** | `Search`, `Search.Query`, `Search.Result` | Server-side `prosemirror-search` port: literal & ReDoS-bounded regex search across mark boundaries, mark-preserving replace with capture interpolation, `map_results/2-3` |
| **Changeset & AI** | `Changeset`, `Change`, `Span`, `Changeset.Diff`, `StreamCursor` | `prosemirror-changeset` author attribution + `StreamCursor` for streaming LLM insertions across concurrent edits |
| **Migration** | `Migration` | Composable JSON upcaster combinators (`rename_node`, `rename_mark`, `remove_node`, `remove_mark`, `set_default_attr`, `transform_attr`, `walk_nodes`, `walk_marks`, `pipeline`) + schema decode/validate via `migrate/3` |
| **Ecto** *(optional)* | `Ecto.Type`, `Ecto.Validators`, `Ecto.Validation` | `Ecto.ParameterizedType` (`:pm_schema`, size/depth/node/mark/empty checks) and `Ecto.Changeset` validators (`validate_document`, `validate_not_empty`, `validate_max_bytes`, `validate_max_depth`, `validate_allowed_nodes`, `validate_allowed_marks`) |
| **Telemetry** *(optional)* | `Telemetry` | Zero-overhead `:telemetry` spans & events across `Transform`, `Authority`, and `Authority.Server` |

## File Layout

```
lib/
├── prosemirror_ex.ex                   # Top-level library @moduledoc
└── prosemirror_ex/
    ├── authority.ex                    # Pure functional collaborative authority
    ├── authority/
    │   ├── broadcaster.ex              # Broadcaster behaviour
    │   ├── broadcaster/
    │   │   ├── phoenix_pubsub.ex       # Optional Phoenix.PubSub broadcaster
    │   │   └── process.ex              # Local process subscriber broadcaster
    │   ├── server.ex                   # Production GenServer authority
    │   └── store.ex                    # Persistence/hydration behaviour
    ├── builder.ex                      # Schema-agnostic document builder DSL
    ├── changeset.ex                    # prosemirror-changeset port
    ├── changeset/
    │   ├── change.ex                   # Change struct & merge logic
    │   ├── diff.ex                     # Token diffing for changesets
    │   ├── span.ex                     # Attributed Span struct
    │   └── stream_cursor.ex            # Streaming AI/LLM insertion cursor
    ├── ecto/                           # Optional Ecto integration (guarded by Code.ensure_loaded?)
    │   ├── type.ex                     # Ecto.ParameterizedType
    │   ├── validation.ex               # Shared size/depth/allowlist validation
    │   └── validators.ex               # Ecto.Changeset validators
    ├── extract.ex                      # Headings, TOC, links, mentions, nodes/marks extraction
    ├── html.ex                         # Public HTML/HEEx facade
    ├── html/
    │   ├── parser.ex                   # Zero-dep HTML5-tolerant parser
    │   ├── sanitizer.ex                # Tag/attr/URL XSS sanitizer
    │   └── serializer.ex               # HTML & {:safe, iodata} HEEx serializer
    ├── json.ex                         # Zero-dep JSON adapter (stdlib JSON / optional Jason)
    ├── markdown.ex                     # Public CommonMark facade
    ├── markdown/
    │   ├── block_parser.ex             # CommonMark block parser
    │   ├── inline_parser.ex            # CommonMark inline parser
    │   ├── parser.ex                   # Document assembly from AST
    │   ├── schema_map.ex               # Role mapping across Basic/List/Tiptap/custom
    │   └── serializer.ex               # CommonMark serializer
    ├── migration.ex                    # JSON document upcasters & migrate/3
    ├── model.ex                        # Model namespace @moduledoc
    ├── model/                          # prosemirror-model port (17 modules)
    │   ├── compare_deep.ex
    │   ├── content_match.ex
    │   ├── diff.ex
    │   ├── fragment.ex
    │   ├── mark.ex
    │   ├── mark_type.ex
    │   ├── node.ex
    │   ├── node_range.ex
    │   ├── node_type.ex
    │   ├── protocols.ex                # Inspect.Algebra, String.Chars, JSON.Encoder, optional Jason.Encoder
    │   ├── range_error.ex
    │   ├── replace.ex
    │   ├── replace_error.ex
    │   ├── resolved_pos.ex
    │   ├── schema.ex
    │   ├── slice.ex
    │   └── utf16.ex
    ├── schema.ex                       # Schema namespace @moduledoc
    ├── schema/
    │   ├── basic.ex                    # Basic prose schema + DOM rules
    │   ├── list.ex                     # List schema + server-side list transforms
    │   ├── ordered_map.ex              # Persistent ordered map
    │   └── tiptap.ex                   # Tiptap StarterKit v2 preset + DOM rules
    ├── search.ex                       # Public Search & Replace facade
    ├── search/
    │   ├── query.ex                    # Literal & ReDoS-bounded regex engine
    │   └── result.ex                   # Search match Result struct
    ├── tables.ex                       # Public Tables facade
    ├── tables/
    │   ├── cells.ex                    # Merge/split/attrs/header cell ops
    │   ├── fix_tables.ex               # Table grid normalization & repair
    │   ├── row_col.ex                  # Row & column add/delete ops
    │   ├── schema.ex                   # Table node specs & DOM rules
    │   ├── table_map.ex                # TableMap grid & Rect
    │   └── util.ex                     # Cell selection & table lookup helpers
    ├── telemetry.ex                    # Optional :telemetry instrumentation
    ├── testing.ex                      # Public structural test assertions
    ├── text.ex                         # Plain text extraction & stats
    ├── transform.ex                    # Transform namespace @moduledoc
    └── transform/                      # prosemirror-transform port (17 modules)
        ├── attr_step.ex                # AttrStep, DocAttrStep
        ├── diff.ex                     # Minimal invertible document diff
        ├── map_result.ex
        ├── mappable.ex
        ├── mapping.ex
        ├── mark.ex
        ├── mark_step.ex
        ├── protocols.ex                # JSON.Encoder & optional Jason.Encoder for all 8 Step structs
        ├── replace.ex
        ├── replace_step.ex
        ├── step.ex
        ├── step_map.ex
        ├── step_registry.ex
        ├── step_result.ex
        ├── structure.ex
        ├── transform.ex
        └── transform_error.ex

guides/                                 # ExDoc user guides (included in Hex package)
├── getting_started.md
├── collaborative_editing.md            # Includes OT vs. CRDT / Yjs positioning
├── content_pipelines_and_ai.md
├── phoenix_and_ecto.md
└── custom_schemas_and_migrations.md

bench/
└── prosemirror_bench.exs               # Benchee scaling & large-doc benchmark suite

examples/
├── schema_demo.exs                     # Standalone interactive schema demo
└── collab_demo/                        # Phoenix + Tiptap real-time collab demo app

test/                                   # Unit, property, fixture & JS conformance tests
├── conformance/                        # Cross-language Node.js ProseMirror oracle suite
├── fixtures/                           # Wire-format ProseMirror JSON fixtures
├── support/test_helpers.ex             # Internal test schema & tagged builders
└── prosemirror_ex/                     # Mirror of lib/ module tests

e2e_test/                               # Tiered E2E & regression test suite (Tiers 1–4)
docs/superpowers/                       # Design specs & implementation plans
```

## Key Concepts

- **Position Model**: Flat integer positions. Non-leaf nodes contribute an opening and closing token (each = 1). Text offsets use **UTF-16 code units** (`ProsemirrorEx.Model.Utf16`) to match JS string indexing. Position `0` is before the first child of the root.
- **Content Expressions**: Node specs use expressions like `"paragraph+"`, `"inline*"`, `"heading block*"`, compiled to an immutable DFA via `ContentMatch.parse/2`.
- **Steps & Transforms**: All mutations go through `Step` structs — invertible (undo), mappable (collab), and JSON-serializable. `Transform` accumulates steps and maintains a `Mapping`.
- **Wire Format**: Byte-for-byte compatible with JS ProseMirror. Documents serialize via `Node.to_json/1` / `Node.from_json/2` (or safe non-raising `Node.decode/2` + `Node.validate/1`). Steps serialize via `Step.to_json/1` / `Step.from_json/2` with `"stepType"`.
- **Optional Dependencies**: Zero required runtime dependencies on Elixir 1.18+ (`ProsemirrorEx.JSON` uses stdlib `JSON`). `:jason` (Elixir 1.17 fallback), `:ecto` (`ProsemirrorEx.Ecto.*`), `:phoenix_pubsub` (`Authority.Broadcaster.PhoenixPubSub`), and `:telemetry` (`ProsemirrorEx.Telemetry`) all compile cleanly when absent.

## Testing, Docs & Benchmarks

```bash
mix test                                # Unit + property suite (1,809 passed: 39 properties, 1,770 tests; +17 :conformance when Node deps installed)
mix test e2e_test/                      # Tiered E2E suite (189 tests across Tiers 1–4)
mix test test/prosemirror_ex/model/     # Model tests
mix test test/prosemirror_ex/transform/ # Transform & Diff tests
mix test test/prosemirror_ex/authority* # Authority, Server, Broadcaster & Store tests
mix test test/prosemirror_ex/schema/    # Basic, List, Tiptap, OrderedMap & DOM rules tests

# Cross-language JS ProseMirror conformance suite
npm --prefix test/conformance ci && mix test --only conformance

# Phoenix + Tiptap collaborative demo (22 tests)
cd examples/collab_demo && mix test

# Quality gates & docs
mix format --check-formatted
mix compile --warnings-as-errors
MIX_ENV=dev mix docs --warnings-as-errors
mix credo --strict
mix dialyzer

# Benchee scaling & large-document benchmarks
mix run bench/prosemirror_bench.exs
```

### Test Helpers & Fixtures
- `ProsemirrorEx.Testing` (public) and `test/support/test_helpers.ex` (internal) provide schema builders, `"<a>"` / `"<b>"` tag tracking, and structural equality/transform assertions. Note: when importing `ProsemirrorEx.Testing`, use `import Kernel, except: [node: 1]` if calling `node/1` unqualified.
- `test/fixtures/*.json` — real ProseMirror document JSON fixtures for wire round-trip testing.

## Common Tasks

### Build a document and apply transforms
```elixir
alias ProsemirrorEx.Builder
alias ProsemirrorEx.Model.Schema
alias ProsemirrorEx.Schema.Tiptap
alias ProsemirrorEx.Transform.Transform

schema = Tiptap.schema()

{doc, tags} =
  Builder.node(schema, "doc", [
    Builder.node(schema, "paragraph", ["Hello <a>world<b>"])
  ])

tr =
  Transform.new(doc)
  |> Transform.insert(tags["b"], Schema.text(schema, "!"))
  |> Transform.add_mark(tags["a"], tags["b"], Schema.mark(schema, "bold"))

new_doc = tr.doc
```

### Safely decode & validate untrusted JSON
```elixir
with {:ok, json} <- ProsemirrorEx.JSON.decode(json_string),
     {:ok, doc} <- ProsemirrorEx.Model.Node.decode(schema, json),
     {:ok, valid_doc} <- ProsemirrorEx.Model.Node.validate(doc) do
  {:ok, valid_doc}
end
```

### Convert between HTML/HEEx, Markdown, and plain text
```elixir
html = ProsemirrorEx.HTML.to_html(doc)
{:safe, heex} = ProsemirrorEx.HTML.to_heex(doc)
{:ok, parsed_html_doc} = ProsemirrorEx.HTML.parse(schema, html)
md = ProsemirrorEx.Markdown.serialize(doc, schema)
{:ok, parsed_md_doc} = ProsemirrorEx.Markdown.parse(schema, md)
plain = ProsemirrorEx.Text.to_text(doc)
```

### Apply steps from JSON / map positions
```elixir
step = ProsemirrorEx.Transform.Step.from_json(schema, step_json)
result = ProsemirrorEx.Transform.Step.apply(step, doc)
if result.doc, do: result.doc, else: raise result.failed

new_pos = ProsemirrorEx.Transform.Mapping.map(tr.mapping, old_pos)
```

## Design Decisions

- **TextNode as Node with non-nil `:text`** — no separate struct; pattern match on `:text`
- **Pure immutable `ContentMatch` DFA** — DFA states live in an immutable `:states` map by state ID (no ETS tables)
- **Compact Schema ETF payloads (zero `binary_to_term`)** — `Schema` & `ContentMatch` store plain-Elixir `:schema_data` tuples (zero zlib packing or `:erlang.binary_to_term` anywhere in `lib/`), with opt-in `:persistent_term` caching via `Schema.register/2` / `fetch/1` / `fetch!/1` / `unregister/1`. `Schema.Basic`, `Schema.List`, `Schema.Tiptap`, and `Tables` keep `toDOM`/`parseDOM` rules separate via `to_dom/0`, `parse_dom/0`, `dom_nodes/0`, `dom_marks/0` (auto-resolved by `ProsemirrorEx.HTML`), with opt-in `dom: true`
- **Direct Step dispatch & custom registry** — `Step.from_json/2-3` and `Step.decode/2-3` pattern-match all 8 built-in `stepType` strings, accept stateless `custom_steps:` maps, and support `Step.json_id/2` via a node-local ETS table (`:ets.insert_new/2`)
- **Transform extensibility** — functions pattern-match on map keys (`%{doc: _, steps: _, ...}`), not `%Transform{}`, so custom transaction structs can extend it
- **Mappable protocol** — `StepMap` and `Mapping` implement `ProsemirrorEx.Transform.Mappable`
- **Linear-time accumulation** — `Transform` and `Mapping` accumulate in O(1) per step; `Authority` uses an `:queue` with bounded `max_history` (trimmed versions return `:history_unavailable`) and bounded FIFO idempotency keys
- **Zero-dependency HTML/Markdown & ReDoS-safe Search** — custom HTML5-tolerant parser/sanitizer and CommonMark parser/serializer with no external parser deps; regex search runs with bounded execution guards
