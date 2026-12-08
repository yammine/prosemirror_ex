# Upgrading from v0.5.0 to v1.0.0

`ProsemirrorEx` v1.0.0 freezes a clean, consistent, SemVer-stable public API surface, hardens untrusted input & DoS boundaries across all parsers and steps, and adds first-class full-stack Tiptap, GFM Markdown, `Schema.fingerprint/1`, `Extract.sections/2`, and race-free AI `Authority.StreamSession`.

This guide lists every breaking change from `v0.5.x` and its exact mechanical replacement.

---

## 1. Unified `ProsemirrorEx.Transform` Module

The redundant `ProsemirrorEx.Transform.Transform` module stutter has been eliminated — the struct and all transform functions now live directly on `ProsemirrorEx.Transform` (matching `ProsemirrorEx.Authority` and `ProsemirrorEx.Changeset`).

| `v0.5.x` | `v1.0.0` |
|---|---|
| `alias ProsemirrorEx.Transform.Transform` | `alias ProsemirrorEx.Transform` |
| `%ProsemirrorEx.Transform.Transform{}` | `%ProsemirrorEx.Transform{}` |
| `Transform.diff(a, b)` (raised on error) | `Transform.diff(a, b)` -> `{:ok, tr} \| {:error, reason}` (or `Transform.diff!(a, b)`) |
| `ProsemirrorEx.Transform.Diff.diff_result(a, b)` | `ProsemirrorEx.Transform.diff(a, b)` |
| `ProsemirrorEx.Transform.StepRegistry.ensure_registered()` | Removed (no-op shim no longer needed; built-in steps dispatch directly and custom steps use `Step.json_id/2` / `Step.unregister_json_id/1`) |

New in v1.0.0:
- `Transform.invert/1` — computes the complete inverse `Transform` for an entire step sequence.
- `Transform.set_block_type/3-5` — clean arities without mid-signature default ambiguities.

---

## 2. Normalized Return Tuples & Error Shapes

| Area | `v0.5.x` | `v1.0.0` |
|---|---|---|
| `Authority` & `Authority.Server` | 3-tuples `{:error, :step_failed, msg}` and `{:error, :invalid_step, msg}` | Normalized 2-tuples `{:error, {:step_failed, msg}}` and `{:error, {:invalid_step, msg}}` |
| `Search.find/3`, `find_next/4`, `find_prev/4` | Returned list / match directly or raised | Return `{:ok, result} \| {:error, reason}` (raising variants: `Search.find!/3`, `find_next!/4`, `find_prev!/4`) |
| `Markdown.to_markdown/2` & `to_iodata/2` | `Markdown.serialize(doc, schema, opts)` | `Markdown.to_markdown(doc, opts)` & `Markdown.to_iodata(doc, opts)` (pass `schema: schema` in `opts`, matching `HTML.to_html/2`) |
| `ProsemirrorEx.Model.Node.fold_nodes_between/5` & `ProsemirrorEx.Model.Fragment.fold_nodes_between/5` | `(..., fun, acc)` | `(..., acc, fun)` (matching `Enum.reduce/3` and `ProsemirrorEx.Model.Node.fold_descendants/3`) |
| `Testing.node/1` | Collided with `Kernel.node/1` | Renamed to `Testing.unwrap/1` (`import ProsemirrorEx.Testing` now requires zero `import Kernel, except: ...`) |
| `MarkType.is_in_set/2` | Returned `%Mark{} \| nil` despite `is_*` name | Renamed to `MarkType.find_in_set/2` |

---

## 3. Pruned Duplicate Aliases & Option Synonyms

To keep the v1.0.0 SemVer contract small and unambiguous, redundant function aliases and option synonyms were removed in favor of one canonical name:

| Removed Alias | Canonical v1.0.0 Function |
|---|---|
| `Builder.for_schema/2` | `Builder.builders/2` |
| `Testing.find_tags/1`, `assert_doc_valid/1`, `ist/3` | `Testing.tags/1`, `assert_valid/1`, `assert_transform/3` |
| `Text.plain_text/2` | `Text.to_text/2` |
| `HTML.from_html/3` | `HTML.parse/3` |
| `Markdown.from_markdown/3`, `Markdown.serialize/3` | `Markdown.parse/3`, `Markdown.to_markdown/2` |
| `Search.search/3`, `find_all/3`, `map_matches/3` | `Search.find/3`, `Search.map_results/3` |
| `Tables.TableMap.compute/1` | `Tables.TableMap.get/1` (or safe `Tables.TableMap.fetch/1-2`) |
| `Changeset.new/2`, `simplify_changes/3` | `Changeset.create/2`, `Changeset.simplify/3` |
| `StreamCursor.create/3` | `StreamCursor.new/3` |
| `Schema.List.wrap_range_in_list/4` | `Schema.List.wrap_in_list/4` |

Redundant result map keys (such as duplicate `:pos` alongside `:from`/`:to` in `Extract` results) were removed so every position-bearing map consistently exposes UTF-16 `:from` and `:to`.

---

## 4. `Schema.Tiptap` v3 Defaults & Full-Stack Preset

`ProsemirrorEx.Schema.Tiptap.schema/1` now matches `@tiptap/starter-kit` v3 defaults by enabling `"link"` and `"underline"` marks out of the box (pass `link: false` / `underline: false` for strict StarterKit v2 mark sets).

Opt-in Tiptap extensions (`image`, `taskList`/`taskItem`, `highlight`, `mention`, camelCase `table`) can be toggled individually on `Tiptap.schema/1` or enabled together via `Tiptap.full_schema/1`. Unknown options now raise `ArgumentError` (while known JS-only StarterKit options like `history: false` or `gapcursor: false` remain accepted no-ops).

---

## 5. Security, DoS & Strict Validation Guards

- **UTF-16 surrogate safety**: `ReplaceStep`, `ReplaceAroundStep`, `AddMarkStep`, and `RemoveMarkStep` now reject positions that split a UTF-16 surrogate pair with `StepResult.fail/1`; `ProsemirrorEx.Model.Node.cut/3` raises `ReplaceError` instead of producing illegal empty text nodes.
- **Bounded nesting & table grids**: `ProsemirrorEx.Model.Node.decode/2`, `ProsemirrorEx.Model.Fragment.decode/2`, `ProsemirrorEx.Model.Slice.decode/2`, `ProsemirrorEx.Transform.Step.decode/2`, `ProsemirrorEx.Authority.Server`, and `ProsemirrorEx.Migration.walk_nodes/2` enforce `max_depth: 128` by default; `ProsemirrorEx.Tables.TableMap` enforces `max_cells: 10_000` by default; `ProsemirrorEx.Search` enforces a document-wide `:max_time_ms` (default `500` ms) ReDoS budget.
- **Valid UTF-8**: `ProsemirrorEx.Model.Node.decode/2`, `ProsemirrorEx.Model.Slice.decode/2`, `ProsemirrorEx.Model.Schema.text/3`, and `ProsemirrorEx.Search.replace/4` reject invalid UTF-8 binaries cleanly rather than failing later during JSON encoding.
- **Internal decomposition modules**: 16 internal helper modules under `Tables.*`, `HTML.*`, `Markdown.*`, `Changeset.Diff`, and `Model.{Replace,Diff}` are marked `@moduledoc false` and excluded from the SemVer public contract. Use their documented public facades (`ProsemirrorEx.Tables`, `ProsemirrorEx.HTML`, `ProsemirrorEx.Markdown`, `ProsemirrorEx.Changeset`, `ProsemirrorEx.Model.Node`, `ProsemirrorEx.Model.Fragment`).
