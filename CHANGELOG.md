# Changelog

All notable changes to `ProsemirrorEx` are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.5.0] - 2026-12-05

### Changed

- **Elixir 1.18+ / OTP 27+ & Zero Required Runtime Dependencies**
  - Raised the minimum supported runtime to **Elixir 1.18+ / OTP 27+** and dropped the `:jason` dependency in favor of Elixir's built-in `JSON` module (with `JSON.Encoder` implementations on all model and step structs, and optional `:json_library` override via `ProsemirrorEx.JSON`).
  - `prosemirror_ex` now ships with **zero required runtime dependencies** (`:ecto`, `:phoenix_pubsub`, and `:telemetry` are all optional).

### Added

- **HTML & HEEx Pipelines (`ProsemirrorEx.HTML`)**
  - Zero-dependency, XSS-safe HTML/HEEx serializer (`to_html/2`, `to_iodata/2`, `to_heex/2` returning `{:safe, iodata}`) and HTML5-tolerant parser (`parse/3`, `parse!/3`).
  - Built-in `ProsemirrorEx.HTML.Sanitizer` stripping dangerous elements (`<script>`, `<style>`, `<svg>`, `<math>`, `<iframe>`, etc.), event-handler attributes, and obfuscated disallowed URL schemes on both parse and serialize paths.
- **CommonMark Markdown (`ProsemirrorEx.Markdown`)**
  - Zero-dependency CommonMark-aligned parser (`parse/3`, `parse!/3`) and serializer (`serialize/1-3`, `to_iodata/1-3`) with automatic schema role mapping across `Schema.Basic`, `Schema.List`, `Schema.Tiptap`, and custom schemas.
- **Plain Text & Structured Extraction (`ProsemirrorEx.Text`, `ProsemirrorEx.Extract`)**
  - `Text`: `to_text/2`, `text_between/4-5`, `word_count/2`, `char_count/2`, `reading_time/2`, and `stats/2` with UTF-16 position consistency and `leafText` support.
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
  - Schema-agnostic document builder with `"<a>"` / `"<b>"` UTF-16 position tag tracking (`Builder.node/2-5`, `Builder.mark/2-4`, `Builder.builders/2`).
  - Public structural testing helpers (`assert_eq/2`, `assert_valid/1`, `assert_transform/3-4`, `ist/2-3`, `tag/2`) usable inside or outside `ExUnit`.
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
  - Zero-copy run-slicing inline escaping and nested iodata composition in `ProsemirrorEx.Markdown.Serializer`.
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
