# ProsemirrorEx — Agent Context

Pure-Elixir port of the ProseMirror rich-text editor framework (`v1.0.0`), providing the document model, transform engine, schema presets (`Basic`, `List`, full `Tiptap` v3 + extensions), server-side content pipelines (HTML/HEEx, CommonMark + GFM Markdown, plain text & RAG section extraction), tables, search, changesets, race-free AI streaming (`Authority.StreamSession`), schema migrations, optional Ecto/Phoenix/Telemetry integrations, and a production collaborative editing `Authority`. Maintains byte-for-byte wire-format JSON compatibility with the JS ProseMirror & Tiptap ecosystem, verified by 34 cross-language Node.js conformance tests.

Requires **Elixir 1.18+ / OTP 27+** with **zero required runtime dependencies** (uses Elixir's built-in `JSON` via `ProsemirrorEx.JSON` and `JSON.Encoder`); `:ecto`, `:phoenix_pubsub`, and `:telemetry` are all optional.

## Architecture

### ProsemirrorEx.Model (`prosemirror-model` port)

Immutable document model. All types are structs. Documents are trees of `Node` structs containing `Fragment` children and `Mark` inline annotations. A `Schema` defines node/mark types and validates content.

| Module | Purpose | When to look here |
|--------|---------|-------------------|
| `Model.Schema` | Schema construction, node/mark/text factory, `fingerprint/1` SHA-256, opt-in `register/2` `:persistent_term` caching | Creating schemas, content/mark rules, drift detection |
| `Model.Node` | Document node (block or inline), `decode/2`, `decode!/2`, `validate/1`, `from_json/2`, `to_json/1` | Document traversal, slicing, safe decoding |
| `Model.Fragment` | Ordered child collection (`decode/2`, `decode!/2`, `fold_nodes_between/5`) | Child lists, cutting, appending |
| `Model.Mark` | Inline formatting (`em`, `strong`, `link`, `bold`, `underline`, `highlight`, etc.) | Mark set operations, add/remove/compare |
| `Model.NodeType` | Node type definition from schema | Content validation, node creation, attrs |
| `Model.MarkType` | Mark type definition from schema (`find_in_set/2`) | Mark creation, exclusion rules |
| `Model.ContentMatch` | Pure immutable DFA content expression engine | Content validation, `fill_before`, `find_wrapping` |
| `Model.ResolvedPos` | Rich position context in a document | Position resolution, depth, parent, marks at pos |
| `Model.Slice` | Document fragment with open depths (`decode/2`, `decode!/2`) | Cut/paste operations, replacements |
| `Model.NodeRange` | Block range within a parent | Structural operations (lift, wrap) |
| `Model.Utf16` | UTF-16 code-unit length, slicing, surrogate boundary checks | Text offsets matching JS String semantics |
| `Model.RangeError` / `Model.ReplaceError` | Out-of-bounds & replace exceptions | Position/fragment/replace/surrogate error handling |

### ProsemirrorEx.Transform (`prosemirror-transform` port)

Document transformation via invertible, mappable, JSON-serializable steps.

| Module | Purpose | When to look here |
|--------|---------|-------------------|
| `Transform` | Main struct & orchestrator: accumulates steps, `invert/1`, `diff/2-3` (`{:ok, tr}`), `diff!/2-3` | All document mutations and chaining |
| `Transform.Step` | Step behaviour, direct built-in dispatch, `decode/2-3`, `decode!/2-3`, `json_id/2`, `unregister_json_id/1` | Custom step types, step deserialization |
| `Transform.StepResult` | Step application result (`ok`/`fail`) | Handling step outcomes |
| `Transform.StepMap` | Position change triples from one step (exact JS `prosemirror-transform@1.11.0` bitmasks) | Understanding how positions shift |
| `Transform.Mapping` | Chains StepMaps with mirror recovery | Collaborative editing, rebasing, undo |
| `Transform.Mappable` | Protocol for position mapping | Implementing custom mappers |
| `Transform.ReplaceStep` | `ReplaceStep` + `ReplaceAroundStep` (with UTF-16 surrogate guards) | Content replacement internals |
| `Transform.MarkStep` | `AddMarkStep`, `RemoveMarkStep`, `AddNodeMarkStep`, `RemoveNodeMarkStep` | Mark step internals |
| `Transform.AttrStep` | `AttrStep`, `DocAttrStep` | Node and document attribute changes |
| `Transform.Replace` | Fitter algorithm, `replace_range`, `delete_range` | WYSIWYG-aware content fitting |
| `Transform.Structure` | `lift`, `wrap`, `split`, `join`, `set_block_type`, `set_node_markup`, structure queries | Structural document operations |
| `Transform.Mark` | `add_mark`, `remove_mark`, `clear_incompatible` | Mark transform helpers |
| `Transform.Diff` | `diff/2-3`, `diff!/2-3` | Computing minimal invertible steps between two docs |

### ProsemirrorEx.Schema & Builder / Testing

| Module | Purpose |
|--------|---------|
| `Schema.Basic` | `nodes/0-1`, `marks/0-1`, `schema/0-1`, plus separate `to_dom/0`, `parse_dom/0`, `dom_nodes/0`, `dom_marks/0` |
| `Schema.List` | `add_list_nodes/2-4`, DOM rules, plus server-side list transforms (`wrap_in_list`, `split_list_item`, `lift_list_item`, `sink_list_item`) |
| `Schema.Tiptap` | StarterKit v3 preset (default includes `link` & `underline`) plus opt-in `image`, `taskList`/`taskItem`, `highlight`, `mention`, camelCase `table`, and one-call `full_schema/1` |
| `Schema.OrderedMap` | `@opaque` persistent ordered key-value map (`Access`, `Enumerable`, `Collectable`, compact `Inspect`) |
| `Builder` | Schema-agnostic document builder with `"<a>"` / `"<b>"` UTF-16 position tags (`node/2-5`, `mark/3-4`, `builders/1-2`) |
| `Testing` | Public structural assertion helpers (`assert_eq/2`, `assert_valid/1`, `assert_transform/2-3`, `unwrap/1`, `tag/2`, `tags/1`) — zero `Kernel` import collisions |

### Collaborative Editing (`ProsemirrorEx.Authority`)

Server-side OT central authority (counterpart to `prosemirror-collab` / Tiptap clients).

| Module | Purpose |
|--------|---------|
| `Authority` | `@opaque` pure functional core: `new/2-3`, `receive_steps/4-5`, `steps_since/2`, `mapping_since/2`, `rebase_steps/3`, `schema/1`, `first_version/1`, bounded `max_history`, snapshot/log hydration, retry `idempotency_key`, normalized 2-tuple errors |
| `Authority.Server` | Production GenServer: JSON boundary, `:transient` `child_spec/1`, `hydrate: :async`, `:snapshot_every`, `{:error, :stale_authority}` fencing, `catch_up_on_mismatch`, `:before_receive` auth hook, `:max_steps_per_batch` / `:max_step_bytes` / `:max_depth` guardrails, 1- & 2-arity `transform/3-4` with optional 3-tuple `{:ok, tr, meta}`, `get_doc_node/1-2`, `mapping_since/2-3`, `rebase_steps/3-4`, `schema_fingerprint/1-2`, `:idle_timeout` / `:hibernate_after`, retry idempotency |
| `Authority.StreamSession` | Race-free streaming AI/LLM co-authoring over `Authority.Server` (`start/4`, `push/2`, `finish/2` with `format: :markdown`, `cancel/1`, `accumulated_text/1`, `stream/5`) |
| `Authority.Broadcaster` | Behaviour + `Broadcaster.Process` (local subscribers with monitor cleanup) and `Broadcaster.PhoenixPubSub` (optional `:phoenix_pubsub`) |
| `Authority.Store` | Behaviour (`init/1`, `load/1`, `append_steps/4-5`, `save_snapshot/3`) for durable persistence and warm hydration |

**Suite note:** Client-side editor packages (`prosemirror-state`, `prosemirror-view`, `prosemirror-collab`, keymap/history) are intentionally not ported.

### Content Pipelines, Tables, Search, Changeset, Migration, Ecto & Telemetry

Internal decomposition modules (`Tables.{Schema,Util,FixTables,RowCol,Cells}`, `HTML.{Parser,Serializer,Sanitizer}`, `Markdown.{Parser,BlockParser,InlineParser,Serializer,SchemaMap}`, `Changeset.Diff`, `Model.{Replace,Diff}`) are marked `@moduledoc false` and excluded from the SemVer public contract; always use their public facades:

| Subsystem | Public Modules | Purpose |
|-----------|----------------|---------|
| **JSON** | `JSON` | Zero-dependency JSON adapter built on Elixir 1.18+ stdlib `JSON` (optionally overridable via `:json_library`) |
| **HTML & HEEx** | `HTML` | Zero-dependency XSS-safe `to_html/2`, `to_iodata/2`, `to_heex/2` (`{:safe, iodata}`) and linear-time HTML5-tolerant `parse/3` with CSS combinators, task checkboxes, and tag/attr/URL sanitization |
| **Markdown** | `Markdown` | Zero-dependency linear-time CommonMark + GFM (pipe tables, task lists, bare URL autolinks) parser (`parse/3`) and serializer (`to_markdown/2`, `to_iodata/2`) auto-mapping Basic, List, Tiptap, Tables, and custom schemas |
| **Text & Extract** | `Text`, `Extract` | Plain text (`to_text/2`, `text_between/3-4`), stats (`word_count`, `char_count`, `reading_time`, `stats`), and structured extraction (`headings`, `toc`, RAG-ready `sections/2` with UTF-16 `{from, to}`, `links`, `mentions`, `marks`, `nodes`, `nodes_by_type`) |
| **Tables** | `Tables`, `Tables.TableMap`, `Tables.TableMap.Rect` | Server-side `prosemirror-tables` port (snake_case & camelCase): schema helpers, `create_table`, bounded `TableMap.get/1` & `fetch/1-2`, `fix_tables/1-2`, row/col ops, merge/split, `set_cell_attr`, header toggles |
| **Search** | `Search`, `Search.Query`, `Search.Result` | Server-side `prosemirror-search` port: literal & ReDoS-budgeted (`:max_time_ms`) regex search (`find/3` returning `{:ok, _}`, `find!/3`, early-exit `find_next`, reverse-scan `find_prev`), mark-preserving replace, `map_results/2-3` |
| **Changeset & AI** | `Changeset`, `Change`, `Span`, `StreamCursor` | `prosemirror-changeset` author attribution + `StreamCursor` for streaming LLM insertions across concurrent edits |
| **Migration** | `Migration` | Composable JSON upcaster combinators (`rename_node`, `rename_mark`, `remove_node`, `remove_mark`, `set_default_attr`, `transform_attr`, `walk_nodes`, `walk_marks`, `pipeline`) + schema decode/validate via `migrate/3` & `migrate!/3` |
| **Ecto** *(optional)* | `Ecto`, `Ecto.Type`, `Ecto.Validators` | `Ecto.ParameterizedType` (`:pm_schema`, size/depth/node/mark/empty checks) and `Ecto.Changeset` validators |
| **Telemetry** *(optional)* | `Telemetry` | Zero-overhead `:telemetry` spans & events across `Transform`, `Authority`, and `Authority.Server` |

## Testing, Docs & Benchmarks

```bash
mix test --exclude conformance          # Unit + property + doctest suite
mix test --exclude conformance e2e_test/ # Tiered E2E suite (Tiers 1–4, incl. zero-dep isolated compile)
npm --prefix test/conformance ci && npm --prefix test/conformance test
PROSEMIRROR_CONFORMANCE=1 mix test --only conformance  # 34 cross-language JS ProseMirror conformance tests

# ProsemirrorEx Studio (Phoenix 1.8 LiveView + Channels + Tiptap workbench)
cd examples/collab_demo && mix assets.build && mix format --check-formatted && mix compile --warnings-as-errors && mix test

# Quality gates, docs & Hex packaging
mix format --check-formatted
mix compile --warnings-as-errors
MIX_ENV=dev mix docs --warnings-as-errors
mix credo --strict
mix dialyzer
mix hex.build
mix run examples/schema_demo.exs

# Benchee scaling, large-doc & ecosystem benchmarks
BENCH_MARKDOWN=1 mix run bench/prosemirror_bench.exs
```

## Common Tasks

### Build a document and apply transforms
```elixir
alias ProsemirrorEx.{Builder, Transform}
alias ProsemirrorEx.Model.Schema
alias ProsemirrorEx.Schema.Tiptap

schema = Tiptap.full_schema()

{doc, tags} =
  Builder.node(schema, "doc", [
    Builder.node(schema, "paragraph", ["Hello <a>world<b>"])
  ])

tr =
  Transform.new(doc)
  |> Transform.insert(tags["b"], Schema.text(schema, "!"))
  |> Transform.add_mark(tags["a"], tags["b"], Schema.mark(schema, "bold"))

new_doc = tr.doc
undo_tr = Transform.invert(tr)
```

### Convert between HTML/HEEx, GFM Markdown, and plain text
```elixir
html = ProsemirrorEx.HTML.to_html(doc)
{:safe, heex} = ProsemirrorEx.HTML.to_heex(doc)
{:ok, parsed_html_doc} = ProsemirrorEx.HTML.parse(schema, html)
md = ProsemirrorEx.Markdown.to_markdown(doc, schema: schema)
{:ok, parsed_md_doc} = ProsemirrorEx.Markdown.parse(schema, md)
plain = ProsemirrorEx.Text.to_text(doc)
sections = ProsemirrorEx.Extract.sections(doc, max_chars: 1_000)
```
