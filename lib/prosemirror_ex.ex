defmodule ProsemirrorEx do
  @moduledoc """
  Pure-Elixir port of the ProseMirror rich-text document model and transform
  engine, plus a server-side ecosystem for collaborative editing, content
  pipelines, tables, search, changesets, AI streaming, schema migrations, and
  optional Ecto/Phoenix/Telemetry integrations.

  Maintains wire-format JSON compatibility with the JavaScript ProseMirror and
  Tiptap ecosystems on **Elixir 1.18+ / OTP 27+** with **zero required runtime
  dependencies** (using Elixir's built-in `JSON` module and `JSON.Encoder`
  protocol).

  ## Subsystems

  - `ProsemirrorEx.Model` — immutable document tree (`Node`, `Fragment`, `Mark`,
    `Schema`, `NodeType`, `MarkType`, `ContentMatch`, `ResolvedPos`, `Slice`,
    `Utf16`, and safe `ProsemirrorEx.Model.Node.decode/2` /
    `ProsemirrorEx.Model.Node.validate/1`).
  - `ProsemirrorEx.Transform` — invertible, mappable transformation `Step`s,
    high-level `Transform` operations (`Replace`, `Structure`, `Mark`), and
    minimal document diffing (`ProsemirrorEx.Transform.Diff`).
  - `ProsemirrorEx.Schema` — built-in presets and schema composition utilities
    (`ProsemirrorEx.Schema.Basic`, `ProsemirrorEx.Schema.List` with server-side
    list transforms, `ProsemirrorEx.Schema.Tiptap` StarterKit v3 + opt-in
    `full_schema/1`, and `ProsemirrorEx.Schema.OrderedMap`).
  - `ProsemirrorEx.Builder` & `ProsemirrorEx.Testing` — schema-agnostic document
    builder with `"<a>"` / `"<b>"` UTF-16 tag tracking and structural assertions.
  - `ProsemirrorEx.Authority`, `ProsemirrorEx.Authority.Server`, &
    `ProsemirrorEx.Authority.StreamSession` — central collaborative editing
    authority (functional core + production `GenServer` with pluggable
    `Broadcaster`, durable `Store`, catch-up, authorization hooks, atomic server
    transforms, retry idempotency, and race-free AI streaming sessions).
  - `ProsemirrorEx.HTML` — zero-dependency, XSS-safe HTML/HEEx serializer
    (`to_html/2`, `to_iodata/2`, `to_heex/2`) and HTML5-tolerant parser.
  - `ProsemirrorEx.Markdown` — zero-dependency CommonMark + GFM (pipe tables,
    task lists, autolinks) parser and serializer supporting `Basic`, `List`,
    `Tiptap`, and custom schemas.
  - `ProsemirrorEx.Text` & `ProsemirrorEx.Extract` — plain-text extraction,
    reading stats, headings/TOC, RAG-ready `sections/2`, links, mentions, and
    node/mark queries.
  - `ProsemirrorEx.Tables` — server-side `prosemirror-tables` port (`TableMap`,
    `fix_tables/1-2`, row/column ops, cell merge/split, header toggles).
  - `ProsemirrorEx.Search` — position-mapped literal and ReDoS-bounded regex
    search and mark-preserving replacement across inline mark boundaries.
  - `ProsemirrorEx.Changeset` & `ProsemirrorEx.Changeset.StreamCursor` —
    author-attributed change tracking (`prosemirror-changeset` port) and
    streaming AI/LLM insertion cursors across concurrent edits.
  - `ProsemirrorEx.Migration` — composable JSON document upcasters with schema
    validation for multi-version document evolution.
  - `ProsemirrorEx.Ecto` *(optional)* — `Ecto.ParameterizedType`
    (`ProsemirrorEx.Ecto.Type`) and `Ecto.Changeset` validators
    (`ProsemirrorEx.Ecto.Validators`).
  - `ProsemirrorEx.Telemetry` *(optional)* — zero-overhead `:telemetry` events
    and spans across `Transform`, `Authority`, and `Authority.Server`.
  - `ProsemirrorEx.JSON` — zero-dependency JSON adapter built on Elixir 1.18+
    stdlib `JSON` (optionally overridable via `:json_library`), with
    `JSON.Encoder` implementations on model and step structs.
  """
end
