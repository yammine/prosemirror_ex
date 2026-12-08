# ProsemirrorEx Studio (`examples/collab_demo`)

Interactive, zero-database, zero-API-key Phoenix 1.8 LiveView + Channels + Tiptap workbench showcasing the full **ProsemirrorEx v1.0.0** backend stack.

## What It Demonstrates

1. **Multi-Room OTP OT Authority (`ProsemirrorEx.Authority.Server` + `DynamicSupervisor` + `Registry` + `EtsStore`)**:
   - Registers `ProsemirrorEx.Schema.Tiptap.full_schema()` in `:persistent_term` (`Schema.register/2`) and verifies the deterministic SHA-256 `Schema.fingerprint/1`.
   - Click **Kill Authority PID** to terminate the live room's `Authority.Server` with `Process.exit(:kill)` and watch OTP + `CollabDemo.EtsStore` hydrate a brand-new PID at the exact same version with zero lost edits.
2. **Dual Full-Schema Tiptap Editors (Alice & Bob) with True Offline OT Rebasing**:
   - Full formatting toolbar (Bold, Italic, Underline, Strike, Highlight, Inline Code, Heading, Bullet List, Task List) plus real per-user collaborative Undo/Redo (`prosemirror-history` + `prosemirror-collab`).
   - Click **Go Offline** on Bob, edit concurrently in both Alice and Bob, then click **Reconnect** to watch `prosemirror-collab` + `Authority.Server` rebase offline local steps byte-for-byte.
3. **Race-Free Live AI Co-Author Streaming (`ProsemirrorEx.Authority.StreamSession`)**:
   - Click **Stream AI Co-Author** and fire **Human Chaos Edit** (or type manually) mid-stream. Every token rebases atomically inside `Authority.Server.transform/4`, then promotes raw streamed GFM Markdown into a native ProseMirror heading, interactive `taskList`, and `table` via `StreamSession.finish(session, format: :markdown)` — or click **Cancel AI** for 1-step rollback.
4. **Server-Side Tables & Cross-Mark Search (`ProsemirrorEx.Tables` & `ProsemirrorEx.Search`)**:
   - Execute `+ Row`, `+ Col`, `Toggle Header`, `Fix Tables`, and cross-mark `Search.replace_all/4` directly on the server and watch both browsers update live over WebSockets.
5. **LiveView 4-Tab Server Inspector**:
   - **OT Wire & Changeset**: Live step JSON log, `ProsemirrorEx.Changeset` author attribution spans, and **Server Undo Last Step**.
   - **HEEx SSR & XSS Shield**: Zero-dependency `ProsemirrorEx.HTML.to_heex/1` preview + one-click **Launch XSS Attack** stripping `<script>`, `onerror`, and `javascript:` links.
   - **GFM Markdown <-> `Transform.diff/2`**: Bidirectional GFM Markdown editor (tables + task lists) computing minimal invertible OT steps.
   - **Outline, RAG & Migration**: `Extract.toc/2`, `Extract.sections/2` UTF-16 RAG chunks, `Node.validate/1` health, and interactive legacy v0 -> v1 `Migration.migrate/3` upcaster.

## Running Locally

```bash
cd examples/collab_demo
mix setup
mix phx.server
```

Then open [http://localhost:4002](http://localhost:4002).

## Running Tests

```bash
cd examples/collab_demo
mix format --check-formatted
mix compile --warnings-as-errors
mix assets.build
mix test
```
