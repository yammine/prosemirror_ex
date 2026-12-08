# Changelog

All notable changes to `ProsemirrorEx` are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.0.0] - 2026-12-08

First SemVer-stable release of `ProsemirrorEx` — featuring an audited, streamlined public API surface, comprehensive security/DoS/UTF-16/JS-parity hardening, full-stack Tiptap & GFM Markdown support, deterministic schema fingerprinting, race-free AI streaming sessions, 34 cross-language JS ProseMirror conformance tests, and the **ProsemirrorEx Studio** LiveView workbench.

See [Upgrading from v0.5.0 to v1.0.0](guides/upgrading_to_v1.md) for the complete migration checklist.

### Breaking Changes (SemVer v1.0 API Freeze)

- **Unified `ProsemirrorEx.Transform`**: Moved the `Transform` struct and functions from `ProsemirrorEx.Transform.Transform` directly into `ProsemirrorEx.Transform` (deleting `ProsemirrorEx.Transform.Transform` and the deprecated `ProsemirrorEx.Transform.StepRegistry` no-op shim). Added `Transform.invert/1`, standardized `Transform.diff/2-3` to return `{:ok, tr} | {:error, reason}` alongside raising `Transform.diff!/2-3` (removing `Diff.diff_result/3`), and cleaned up `set_block_type/3-5`.
- **Normalized Return Tuples & Signatures**:
  - `Authority` and `Authority.Server` now return normalized 2-tuple errors (`{:error, {:step_failed, msg}}`, `{:error, {:invalid_step, msg}}`) instead of 3-tuples.
  - `Search.find/3`, `find_next/3-4`, and `find_prev/3-4` now return `{:ok, result} | {:error, reason}` (with raising `find!/3`, `find_next!/3-4`, `find_prev!/3-4`).
  - `Markdown.to_markdown/2` and `Markdown.to_iodata/2` now accept `(node_or_frag, opts \\ [])` with `schema:` in `opts` (matching `HTML.to_html/2`).
  - `ProsemirrorEx.Model.Node.fold_nodes_between/5` and `ProsemirrorEx.Model.Fragment.fold_nodes_between/5` now follow standard `(acc, fun)` argument order.
  - Renamed `Testing.node` to `ProsemirrorEx.Testing.unwrap/1` (eliminating `Kernel.node/1` import collisions) and `MarkType.is_in_set` to `ProsemirrorEx.Model.MarkType.find_in_set/2`.
  - Pruned redundant function aliases, option synonyms, and duplicate result map keys across `Builder`, `Testing`, `HTML`, `Markdown`, `Text`, `Extract`, `Search`, `Tables`, `Changeset`, `Schema.List`, `Migration`, `Ecto`, and `Broadcaster`.
- **Pruned Public vs. Internal ExDoc Surface**: Marked 16 internal decomposition modules (`Tables.{Schema,Util,FixTables,RowCol,Cells}`, `HTML.{Parser,Serializer,Sanitizer}`, `Markdown.{Parser,BlockParser,InlineParser,Serializer,SchemaMap}`, `Changeset.Diff`, `Model.{Replace,Diff}`) as `@moduledoc false`, moving full documentation onto their public facades.
- **`Schema.Tiptap` v3 Defaults**: `Tiptap.schema/1` now enables `"link"` and `"underline"` by default (pass `link: false` / `underline: false` to omit) and validates unknown option keys strictly.

### Added

- **`ProsemirrorEx.Authority.StreamSession`**: Zero-dependency, race-free streaming AI/LLM co-authoring over `Authority.Server` (`start/4`, `push/2`, `finish/2` with `format: :markdown`, `cancel/1`, `accumulated_text/1`, `stream/5`).
- **`Authority.Server` Context Transforms & Helpers**: 2-arity `transform(server, client_id, fn doc, %{version, schema, mapping_since} -> ... end)` with optional 3-tuple `{:ok, tr, meta}` returns, plus `get_doc_node/1-2`, `mapping_since/2-3`, `rebase_steps/3-4`, and `schema_fingerprint/1-2`.
- **`ProsemirrorEx.Model.Schema.fingerprint/1`**: Deterministic 64-character lowercase SHA-256 hex digest over canonical schema structure (independent of `toDOM`/`parseDOM`/`leafText`) for client/server and multi-node drift verification.
- **Full-Stack `ProsemirrorEx.Schema.Tiptap`**: Opt-in `image`, `taskList`/`taskItem`, `highlight`, `mention`, and camelCase `table` (`Tables.add_table_nodes(..., naming: :camel_case)`) plus one-call `Tiptap.full_schema/1`, `full_nodes/1`, and `full_marks/1` with full HTML/HEEx DOM support.
- **GitHub Flavored Markdown (GFM) in `ProsemirrorEx.Markdown`**: Full linear-time GFM pipe tables (auto-mapping both snake_case and camelCase table schemas), GFM task lists (`- [ ]` / `- [x]`), and bare URL autolinks (`https://`, `http://`, `www.`) with URL sanitization.
- **`ProsemirrorEx.Extract.sections/2`**: Heading-breadcrumb-aware, `:max_chars`-bounded RAG chunk extraction with exact UTF-16 `{from, to}` offsets.
- **Protocols, Raising Helpers & Struct Ergonomics**: Compact `Inspect` implementations on `NodeType`, `MarkType`, `ContentMatch`, `Transform`, `Mapping`, and `OrderedMap`; `Collectable` on `OrderedMap`; `@opaque` on `Authority.t` & `OrderedMap.t`; `@enforce_keys` on core structs; `Step.unregister_json_id/1` & `Step.decode!/2-3`; `Node`/`Fragment`/`Mark`/`Slice` `decode!/2-3`; `Tables.fix_table!/3`; `Migration.migrate!/3`; `Authority.schema/1`.
- **ProsemirrorEx Studio (`examples/collab_demo/`) & Examples**: Full Phoenix 1.8 LiveView + Channels + Tiptap collaborative workbench with ETS crash recovery, offline OT rebasing, live AI streaming, XSS shield, GFM Markdown diffing, and RAG/migration inspection; plus `examples/tour.livemd` Livebook notebook and modernized zero-dep `examples/schema_demo.exs`.
- **Expanded Conformance, Benchmarks & Docs**: 34 cross-language JS conformance tests (adding `prosemirror-tables@1.8.5`, `prosemirror-state@1.4.4`, `prosemirror-schema-list@1.5.1`, `Step.map`/`Step.merge`, `Structure` queries, `Transform.diff!`, and `Tiptap.full_schema()`), Suite 3 full-stack Benchee benchmarks with `BENCH_MARKDOWN=1`, runnable `iex>` doctests across all 13 public facades, ExDoc Mermaid support, SVG logo, and `guides/upgrading_to_v1.md` + `guides/benchmarks_and_conformance.md`.

### Security & Bug Fixes

- **UTF-16 Surrogate Protection**: Guarded `ReplaceStep`, `ReplaceAroundStep`, `AddMarkStep`, and `RemoveMarkStep` against surrogate-splitting positions (`StepResult.fail/1`) and prevented illegal empty text nodes in `ProsemirrorEx.Model.Node.cut/3`.
- **Linear-Time Parsers & DoS Guards**: Eliminated O(N²) complexity and added `max_depth` caps in the HTML and Markdown inline parsers; eliminated bignum DoS in numeric HTML entity decoding; capped `TableMap` grid cells (`max_cells: 10_000`) with safe `TableMap.fetch/1-2`; enforced `max_depth: 128` across decoders, `Authority.Server`, and `Migration`; enforced document-wide `:max_time_ms` ReDoS budget in `Search`; enforced `max_id_bytes` on all `Authority.Server` client/idempotency terms; enforced `String.valid?/1` UTF-8 checks at decode & text boundaries.
- **JS `StepMap` Parity**: Aligned `StepMap.do_map` `deleted_after?` bitmasks on pure insertions (`old_size == 0`) with upstream `prosemirror-transform@1.11.0`.
- **Parser, Table, StreamCursor & Ecto Fixes**: Fixed CSS selector combinators (` `, `>`, `:not(...)`), `contentElement`, compound inline style matching, `<input type="checkbox">` preservation, and additional raw-text/URL XSS attrs in `HTML`; fixed `StreamCursor` `allowed_marks` filtering, multi-block `replace/3`, `cancel/2`, and terminal-state immutability in `map/2`; fixed atomic multi-attr span repair in `Tables.fix_tables` and required attrs in `Schema.List.sink_list_item`; removed forward-incompatible `Keyword.validate!` on Ecto field opts in `ProsemirrorEx.Ecto.Type.init/1`; hardened `Authority.rebase_steps/3` to linear O(M+S).

## [0.5.0] - 2026-12-05

### Changed

- **Elixir 1.18+ / OTP 27+ & Zero Required Runtime Dependencies**
  - Raised the minimum supported runtime to **Elixir 1.18+ / OTP 27+** and dropped the `:jason` dependency in favor of Elixir's built-in `JSON` module (with `JSON.Encoder` implementations on all model and step structs, and optional `:json_library` override via `ProsemirrorEx.JSON`).
  - `prosemirror_ex` now ships with **zero required runtime dependencies** (`:ecto`, `:phoenix_pubsub`, and `:telemetry` are all optional).

### Added

- **HTML & HEEx Pipelines (`ProsemirrorEx.HTML`)**
  - Zero-dependency, XSS-safe HTML/HEEx serializer (`to_html/2`, `to_iodata/2`, `to_heex/2` returning `{:safe, iodata}`) and HTML5-tolerant parser (`parse/3`, `parse!/3`).
  - Built-in HTML sanitizer stripping dangerous elements (`<script>`, `<style>`, `<svg>`, `<math>`, `<iframe>`, etc.), event-handler attributes, and obfuscated disallowed URL schemes on both parse and serialize paths.
- **CommonMark Markdown (`ProsemirrorEx.Markdown`)**
  - Zero-dependency CommonMark-aligned parser (`parse/3`, `parse!/3`) and serializer (`serialize/1-3`, `to_iodata/1-3`) with automatic schema role mapping across `Schema.Basic`, `Schema.List`, `Schema.Tiptap`, and custom schemas.
- **Plain Text & Structured Extraction (`ProsemirrorEx.Text`, `ProsemirrorEx.Extract`)**
  - `Text`: `to_text/2`, `text_between/3-5`, `word_count/2`, `char_count/2`, `reading_time/2`, and `stats/2` with UTF-16 position consistency and `leafText` support.
  - `Extract`: `headings/2`, nested `toc/2` with unique slugs, `links/2`, `mentions/2`, `marks/3`, `nodes/3`, and `nodes_by_type/3`.
- **Tables (`ProsemirrorEx.Tables`)**
  - Server-side port of `prosemirror-tables`: `add_table_nodes/1-2`, `create_table/3-4`, `TableMap`, `fix_tables/1-2`, row/column insertion & deletion, cell merge/split, `set_cell_attr/4`, and header toggles.
- **Search & Replace (`ProsemirrorEx.Search`)**
  - Server-side port of `prosemirror-search`: literal and ReDoS-bounded `%Regex{}` search across mark boundaries, mark-preserving `replace/4`, `replace_next/4`, `replace_all/4` with capture interpolation, and `map_results/3` position tracking.
- **Changeset, Document Diff & AI Streaming (`ProsemirrorEx.Changeset`, `ProsemirrorEx.Transform.Diff`, `ProsemirrorEx.Changeset.StreamCursor`)**
  - `ProsemirrorEx.Changeset` port of `prosemirror-changeset` with author-attributed `Change` and `Span` tracking.
  - `ProsemirrorEx.Transform.Diff` / `Transform.diff/2` computing minimal, valid, invertible `Transform` step sequences between two documents.
  - `ProsemirrorEx.Changeset.StreamCursor` for streaming token-by-token AI/LLM insertions that rebase safely across concurrent collaborative edits, returning consistent tagged `{:ok, tr, cursor} | {:error, reason}` tuples from `insert/3`, `replace/3`, and `cancel/2`.
- **Builder & Testing DSL (`ProsemirrorEx.Builder`, `ProsemirrorEx.Testing`)**
  - Schema-agnostic document builder with `"<a>"` / `"<b>"` UTF-16 position tag tracking (`Builder.node/2-5`, `Builder.mark/3-4`, `Builder.builders/2`).
  - Public structural testing helpers (`assert_eq/2`, `assert_valid/1`, `assert_transform/2-3`, `ist/2-3`, `tag/2`) usable inside or outside `ExUnit`.
- **Schema Enhancements (`ProsemirrorEx.Schema.Tiptap`, `ProsemirrorEx.Schema.OrderedMap`, `ProsemirrorEx.Schema.List`)**
  - `Schema.Tiptap` StarterKit v2 preset with camelCase wire names and customizable extension options.
  - `Schema.OrderedMap` persistent ordered map implementing `Access` and `Enumerable` for schema composition.
  - Pure server-side list structural transforms in `Schema.List`: `wrap_in_list/3-5`, `wrap_range_in_list/3-4`, `split_list_item/3-4`, `lift_list_item/3`, and `sink_list_item/3`.
- **Schema Migrations (`ProsemirrorEx.Migration`)**
  - Composable sequential JSON document upcasters with schema decoding and validation.
- **Production Authority Features (`ProsemirrorEx.Authority`, `ProsemirrorEx.Authority.Server`)**
  - Pluggable `Authority.Broadcaster` behaviour with `Broadcaster.Process` and optional `Broadcaster.PhoenixPubSub`.
  - Pluggable `Authority.Store` behaviour for durable step persistence, periodic/shutdown snapshots (`:snapshot_every`), async hydration (`hydrate: :async`), `{:error, :stale_authority}` fencing stops, and warm hydration (`:steps` / `:step_client_ids`).
  - Atomic catch-up on version mismatch (`catch_up_on_mismatch: true`), `:before_receive` authorization hooks, `:max_steps_per_batch` / `:max_step_bytes` DoS guardrails, `Authority.Server.transform/4`, `:idle_timeout` / `:hibernate_after`, and retry idempotency (`idempotency_key:`).
  - `Authority.mapping_since/2` helper.
- **API Ergonomics, BEAM Memory & Performance Hardening**
  - Fail-fast `Keyword.validate!/2` option validation on public `HTML`, `Markdown`, `Search`, and `StreamCursor` entrypoints.
  - Centralized `ProsemirrorEx.Model.Utf16.splits_surrogate?/2` and refc binary leak prevention (`:binary.copy/1` on retained sub-binaries in `Utf16.slice/3`, `HTML.Parser`, `HTML.Sanitizer`, `Markdown.BlockParser`, and `Search`).
  - Zero-copy run-slicing inline escaping and nested iodata composition in the `ProsemirrorEx.Markdown` serializer.
  - Opt-in `:persistent_term` schema caching (`Schema.register/2`, `Schema.fetch/1`, `Schema.fetch!/1`, `Schema.unregister/1`) and elimination of packed schema ETF compression.
- **Optional Ecto & Telemetry Integrations (`ProsemirrorEx.Ecto`, `ProsemirrorEx.Telemetry`)**
  - Optional `ProsemirrorEx.Ecto.Type` parameterized type and `ProsemirrorEx.Ecto.Validators` (`validate_document/3`, `validate_not_empty/3`, `validate_max_bytes/4`, `validate_max_depth/4`, `validate_allowed_nodes/4`, `validate_allowed_marks/4`).
  - Optional zero-overhead `:telemetry` instrumentation across `Transform`, `Authority`, and `Authority.Server`.
- **Safe Model Decoding & Validation**
  - Non-raising `ProsemirrorEx.Model.Node.decode/2` and `ProsemirrorEx.Model.Node.validate/1` helpers for untrusted JSON payloads.
- **Documentation, Benchmarks & Conformance**
  - Comprehensive ExDoc guides in `guides/` (including OT vs. CRDT / Yjs positioning).
  - Benchee benchmark suite in `bench/`.
  - Cross-language Node.js ProseMirror conformance suite in `test/conformance/` and expanded CI workflow (format, warnings-as-errors, tests, Credo, Dialyzer, Node.js conformance).

## [0.4.0] - 2026-03-01

### Changed

- Exhaustive design, performance, and completeness refactor across `Model`, `Transform`, and `Authority`.
- O(1) amortized queue internals in `Authority` and linear-time `Transform` / `Mapping` step accumulation.
- Hardened UTF-16 code-unit handling (`ProsemirrorEx.Model.Utf16`) and direct pattern-matched built-in step dispatch in `ProsemirrorEx.Transform.Step` (with serialized custom step registration via `Step.json_id/2`).
- Improved Dialyzer typespecs and ExDoc module grouping.

## [0.3.0] - 2026-02-15

### Added

- Production `ProsemirrorEx.Authority` and `ProsemirrorEx.Authority.Server` collaborative editing features: bounded `max_history`, `:version` snapshot initialization, `:doc_json` boundary support, unique `child_spec/1` IDs, and `subscribe/1` notifications.
- Convenience schema builders: `ProsemirrorEx.Schema.Basic` and `ProsemirrorEx.Schema.List` (`add_list_nodes/2-3`).

## [0.2.0] - 2026-02-01

### Added

- `ProsemirrorEx.Model.Node.fold_descendants/3` for functional document traversal.
- Phoenix + Tiptap collaborative editing example application under `examples/collab_demo`.
- Hex.pm package metadata and CI matrix across Elixir/OTP versions.

## [0.1.0] - 2026-01-15

### Added

- Initial Elixir port of `prosemirror-model` (`Schema`, `Node`, `Fragment`, `Mark`, `NodeType`, `MarkType`, `ContentMatch`, `ResolvedPos`, `Slice`, `NodeRange`, `Replace`, `Diff`, `Utf16`).
- Initial Elixir port of `prosemirror-transform` (`Transform`, `Step`, `StepResult`, `StepMap`, `Mapping`, `Mappable`, all 8 built-in step types, `Replace` Fitter algorithm, `Structure`, and `Mark` helpers).
- Byte-for-byte JSON wire-format compatibility with JS ProseMirror libraries.
- Initial functional `ProsemirrorEx.Authority` and `ProsemirrorEx.Authority.Server`.
