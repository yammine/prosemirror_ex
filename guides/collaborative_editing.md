# Collaborative Editing

`ProsemirrorEx` implements the server-side central authority described in the [ProseMirror Collaborative Editing Guide](https://prosemirror.net/docs/guides/collab/). Browser clients run `prosemirror-collab` (or Tiptap's ProseMirror collab integration) and exchange wire-format JSON steps with your Elixir backend.

The collaborative subsystem is split into two layers:

- `ProsemirrorEx.Authority` — a pure, immutable functional core with zero process overhead.
- `ProsemirrorEx.Authority.Server` — a production `GenServer` wrapper providing JSON boundaries, pluggable broadcasting (`Phoenix.PubSub` or local processes), durable persistence hooks, atomic catch-up, authorization & DoS guardrails, server-initiated atomic transforms, retry idempotency, `:telemetry`, and idle-timeout / hibernation lifecycle management.

## Functional Core (`ProsemirrorEx.Authority`)

Use `ProsemirrorEx.Authority` directly when you manage concurrency in your own process, test step conflict logic, or embed an authority inside another state machine:

```elixir
alias ProsemirrorEx.Authority

# Create an authority with bounded history (mirrors the official demo's MAX_STEP_HISTORY)
auth = Authority.new(schema, doc, max_history: 10_000)

# Accept a batch of %Step{} structs at the current version
{:ok, auth} = Authority.receive_steps(auth, "client-1", 0, steps)

# Reject concurrent stale edits
{:error, :version_mismatch} = Authority.receive_steps(auth, "client-2", 0, stale_steps)

# Fetch missed steps for client catch-up
{:ok, missed_steps, client_ids} = Authority.steps_since(auth, 0)

# Or build a Mapping directly from a past version to HEAD
{:ok, mapping} = Authority.mapping_since(auth, 0)
```

When `max_history` trims older steps past a client's requested version, `Authority.steps_since/2` returns `{:error, :history_unavailable}` — signal the client to reload the full snapshot from `Authority.doc/1` and `Authority.version/1`.

You can also hydrate an authority from a persisted snapshot and recent step log using `:version`, `:steps`, and `:step_client_ids` in `Authority.new/3`.

## Production `ProsemirrorEx.Authority.Server`

`ProsemirrorEx.Authority.Server` serializes all concurrent edits for a document through a single BEAM process, keeping step ordering deterministic and schema-valid.

### Supervising Document Servers

`Authority.Server.child_spec/1` uses `restart: :transient` by default and derives its child `:id` from `:id`, then `:name`, so multiple document servers can live under a `DynamicSupervisor`:

```elixir
# Register static compiled schemas once at application boot (e.g. in Application.start/2)
# so thousands of Authority.Server processes share the immutable schema via :persistent_term
# with zero per-process heap copying:
ProsemirrorEx.Model.Schema.register(:article, MyApp.Schemas.build_article())

DynamicSupervisor.start_child(
  MyApp.DocumentSupervisor,
  {ProsemirrorEx.Authority.Server,
   name: {:via, Registry, {MyApp.DocRegistry, doc_id}},
   schema: ProsemirrorEx.Model.Schema.fetch!(:article),
   store: {MyApp.DocumentStore, doc_id: doc_id},
   hydrate: :async,
   snapshot_every: 200,
   crash_on_store_error: true,
   broadcaster:
     {ProsemirrorEx.Authority.Broadcaster.PhoenixPubSub,
      pubsub: MyApp.PubSub, topic: "doc:#{doc_id}"},
   max_history: 5_000,
   catch_up_on_mismatch: true,
   max_steps_per_batch: 100,
   max_step_bytes: 65_536,
   idle_timeout: :timer.minutes(15),
   hibernate_after: :timer.seconds(30)}
)
```

Key production lifecycle options:

- `hydrate: :async` — runs `Store.load/1` asynchronously via `handle_continue(:hydrate, state)` instead of blocking `DynamicSupervisor.start_child/2` on database I/O during cluster cold starts or deploys. If async hydration fails, the server exits gracefully with `{:shutdown, {:hydration_failed, reason}}` so `restart: :transient` does not tight-loop the supervisor. (Defaults to `:sync` for backwards compatibility.)
- `snapshot_every: N` — invokes `Store.save_snapshot/3` automatically every `N` accepted steps and on graceful shutdown (`terminate/2` / idle eviction) so future hydrations stay fast. When both `:store` and `:snapshot_every` are configured, `Authority.Server` automatically calls `Process.flag(:trap_exit, true)` so graceful supervisor shutdowns run `terminate/2` and flush unsnapshotted steps.
- `crash_on_store_error: true` — stops the server with `{:store_error, detail}` on ambiguous `Store.append_steps/5` (or `append_steps/4`) exceptions, exits, or invalid returns so the supervisor can rehydrate from durable storage (defaults to `false`, which catches exceptions/exits for a clean in-memory rollback).
- `:idle_timeout` + `restart: :transient` — inactive documents hibernate after `:hibernate_after` and exit `:normal` after `:idle_timeout` (only when no calls are queued and no local subscribers are attached) without being restarted by the supervisor, rehydrating cleanly from `:store` on the next user visit.
- `Schema.register/2` / `Schema.fetch!/1` — caches compiled static schemas in `:persistent_term` so passing the same schema to 10,000 `Authority.Server` processes shares one read-only copy instead of copying the schema into each process heap.

#### Scaling Multi-Doc Supervisors & Idle-Shutdown Races

For large multi-document deployments (thousands of active documents), place a `PartitionSupervisor` in front of `DynamicSupervisor` and route each `doc_id` to its partition so `start_child/2` traffic and supervisor restart budgets are sharded instead of bottlenecking on a single supervisor process:

```elixir
# In Application.start/2 children:
{PartitionSupervisor, child_spec: DynamicSupervisor, name: MyApp.DocumentSupervisors}

# Starting a document server in its partition:
DynamicSupervisor.start_child(
  {:via, PartitionSupervisor, {MyApp.DocumentSupervisors, doc_id}},
  {ProsemirrorEx.Authority.Server, doc_server_opts(doc_id)}
)
```

When using `:idle_timeout` alongside `:snapshot_every`, a new caller can race with an idle `Authority.Server` that has just entered `terminate/2` to flush its final snapshot. Because `GenServer.call/3` exits with `:normal` or `:noproc` if the target shuts down before replying, wrap on-demand calls in a small helper that catches `:noproc` / `:normal` exits and retries once against a freshly started authority:

```elixir
def with_doc_server(doc_id, fun, retries \\ 1) do
  server = ensure_started!(doc_id)

  try do
    fun.(server)
  catch
    :exit, {reason, _call} when reason in [:noproc, :normal] and retries > 0 ->
      with_doc_server(doc_id, fun, retries - 1)
  end
end
```

> #### Multi-Node Clustering Warning {: .warning}
>
> **Never** pair a node-local Elixir `Registry` (`{:via, Registry, ...}`) with `Phoenix.PubSub` across **2 or more BEAM nodes** without single-writer routing!
>
> Behind a load balancer, two nodes using a local `Registry` will each start an independent `Authority.Server` for the same `doc_id`, accept diverging steps at the same version `V -> V + 1`, broadcast both over `Phoenix.PubSub`, and corrupt collaborative state.
>
> For multi-node deployments, you **must** combine **both**:
>
> 1. **Cluster-wide single-writer routing** — register and route each `doc_id` to a single authority process across the cluster using `Horde.Registry` / `Horde.DynamicSupervisor`, `Syn`, `:global`, or consistent hashing across a distributed supervisor.
> 2. **Database optimistic version fencing (`expected_version`)** — enforce a unique/optimistic version constraint in your `Store.append_steps/4` or `Store.append_steps/5` (where `expected_version = new_version - length(steps_json)`) so that even during a brief netsplit, a fenced-out zombie authority cannot write stale steps. When your store detects a version conflict or lost lease, return `{:error, :stale_authority}`: `Authority.Server` immediately stops itself gracefully with reason `{:shutdown, {:stale_authority, version}}` (preventing `restart: :transient` from respawning a duplicate owner) and returns `{:error, :stale_authority}` to the caller so clients reconnect to the current authoritative owner.

### Pluggable Broadcasting (`Authority.Broadcaster`)

By default, local processes can subscribe via `Authority.Server.subscribe/2` (receiving `{:authority_update, %{version: v, steps: steps_json, client_ids: ids}}` messages, automatically cleaned up on subscriber exit).

For Phoenix applications (and multi-node clusters using single-writer authority routing as described above), pass `ProsemirrorEx.Authority.Broadcaster.PhoenixPubSub`:

```elixir
broadcaster: {
  ProsemirrorEx.Authority.Broadcaster.PhoenixPubSub,
  pubsub: MyApp.PubSub,
  topic: "doc:#{doc_id}",
  event: :authority_update
}
```

When `:phoenix_pubsub` is not installed, `PhoenixPubSub` fails explicitly with `{:error, {:phoenix_pubsub_unavailable, reason}}` instead of raising `UndefinedFunctionError`.

### Persistence & Warm Hydration (`Authority.Store`)

Implement `ProsemirrorEx.Authority.Store` to load snapshots/step logs on startup and durably persist every accepted batch before broadcasting:

```elixir
defmodule MyApp.DocumentStore do
  @behaviour ProsemirrorEx.Authority.Store

  @impl true
  def init(opts), do: {:ok, %{doc_id: Keyword.fetch!(opts, :doc_id)}}

  @impl true
  def load(%{doc_id: doc_id}) do
    case MyApp.Docs.fetch_snapshot(doc_id) do
      nil ->
        {:ok, nil}

      %{doc_json: doc_json, version: version, recent_steps: steps, client_ids: ids} ->
        {:ok, %{doc_json: doc_json, version: version, steps: steps, step_client_ids: ids}}
    end
  end

  @impl true
  def append_steps(%{doc_id: doc_id}, new_version, steps_json, client_ids, doc_json) do
    expected_version = new_version - length(steps_json)

    # Enforce optimistic version fencing in SQL (e.g. WHERE version = $expected_version).
    # Return {:error, :stale_authority} if another node already advanced the row!
    MyApp.Docs.persist_batch(doc_id, expected_version, new_version, steps_json, client_ids, doc_json)
  end

  @impl true
  def save_snapshot(%{doc_id: doc_id}, version, doc_json) do
    MyApp.Docs.save_snapshot(doc_id, version, doc_json)
  end
end
```

Failure semantics for `append_steps`:

- **Step-log stores (`append_steps/4`)**: If your store only appends step rows on every edit and persists full snapshots periodically via `save_snapshot/3` + `snapshot_every: N`, implement the 4-arity `append_steps(state, new_version, steps_json, client_ids)` callback instead of `append_steps/5`. `Authority.Server` detects 4-arity stores automatically and skips serializing the full document via `ProsemirrorEx.Model.Node.to_json/1` on every keystroke batch between periodic snapshots.
- `{:error, :stale_authority}` — signals that this server was fenced out by a newer authority (e.g. after a netsplit or failover). `Authority.Server` skips broadcasting, replies `{:error, :stale_authority}`, and **stops itself** cleanly so a supervisor / router can rehydrate from durable storage.
- `{:error, reason}` — explicit clean rejection before commit; `Authority.Server` rolls back in-memory state, skips broadcasting, and returns `{:error, {:store_failed, reason}}`.
- Ambiguous store crashes / timeouts (exceptions, exits, or invalid returns when persistence outcome is unknown) — by default (`crash_on_store_error: false`), `Authority.Server` catches store exceptions/exits, rolls back in-memory state cleanly, and returns `{:error, {:store_failed, detail}}`. In production with durable storage, configure `crash_on_store_error: true` so ambiguous DB timeouts or crashes stop the server with `{:store_error, detail}` and let your supervisor rehydrate from durable storage instead of serving potentially stale in-memory state. (Note: when both `:store` and `:snapshot_every` are configured, `Authority.Server` also automatically enables `Process.flag(:trap_exit, true)` so graceful shutdowns run `terminate/2` and flush pending snapshots.)

### Atomic Catch-Up on Version Mismatch

With `catch_up_on_mismatch: true`, a client that submits steps at a stale (but still in-window) version receives all missed steps inline in the error response, saving a round-trip:

```elixir
case Authority.Server.receive_steps(server, client_id, client_version, steps_json) do
  {:ok, new_version} ->
    {:reply, {:ok, %{version: new_version}}, socket}

  {:error, {:version_mismatch, %{version: head, steps: missed, client_ids: ids}}} ->
    {:reply, {:error, %{"reason" => "version_mismatch", "version" => head, "steps" => missed, "clientIDs" => ids}}, socket}

  {:error, :history_unavailable} ->
    {doc_json, version} = Authority.Server.get_doc(server)
    {:reply, {:error, %{"reason" => "history_unavailable", "doc" => doc_json, "version" => version}}, socket}
end
```

### Authorization & DoS Guardrails

Protect your document server before JSON steps are ever deserialized:

- `:before_receive` — a `fun/1`, `fun/2`, or `{mod, fun, args}` hook invoked with `%{client_id, version, steps, doc, authority_version}`. Return `:ok` to proceed or `{:error, reason}` to reject unauthorized editors, read-only guests, or disallowed step types.
- `:max_steps_per_batch` — caps the number of steps accepted in a single call (`{:error, :batch_too_large}`).
- `:max_step_bytes` — caps individual serialized step payload sizes (`{:error, :step_too_large}`).

```elixir
before_receive: fn %{client_id: client_id, steps: steps} ->
  if MyApp.Auth.can_edit?(client_id) and length(steps) <= 50 do
    :ok
  else
    {:error, :unauthorized}
  end
end
```

### Server-Initiated Atomic Transforms (`transform/4`) & AI Streaming (`StreamSession`)

```mermaid
sequenceDiagram
  participant Alice as Alice (Tiptap)
  participant Auth as Authority.Server (GenServer)
  participant AI as Authority.StreamSession
  participant Bob as Bob (Tiptap)
  Alice->>Auth: receive_steps(v0, [stepA])
  Auth-->>Alice: {:ok, 1}
  Auth-->>Bob: PubSub {:authority_update, v1, [stepA]}
  AI->>Auth: transform/4 (atomic rebase + push token)
  Auth-->>AI: {:ok, 2, meta}
  Auth-->>Alice: PubSub {:authority_update, v2, [aiStep]}
  Auth-->>Bob: PubSub {:authority_update, v2, [aiStep]}
```

Background jobs, webhooks, moderation tools, and AI streaming workers can edit a live collaborative document atomically without racing client steps using `Authority.Server.transform/4` (1-arity `fn doc -> ... end` or 2-arity `fn doc, %{version: v, schema: s, mapping_since: fun} -> ... end`):

```elixir
alias ProsemirrorEx.Authority.Server
alias ProsemirrorEx.Model.Schema
alias ProsemirrorEx.Transform

{:ok, new_version} =
  Server.transform(server, "ai-assistant", fn current_doc, %{schema: schema} ->
    tr =
      Transform.new(current_doc)
      |> Transform.insert(
        current_doc.content.size - 1,
        Schema.text(schema, " [reviewed]")
      )

    {:ok, tr}
  end)
```

For token-by-token streaming LLM edits, use `ProsemirrorEx.Authority.StreamSession`, which wraps `StreamCursor` + 2-arity `Authority.Server.transform/4` for zero-race rebasing, optional `format: :markdown` rich block promotion, and 1-step `cancel/1` rollback.

If the transform produces zero steps, `transform/4` returns `{:ok, current_version}` (or `{:ok, current_version, meta}` when returning a 3-tuple `{:ok, tr, meta}`) without bumping the version or broadcasting. Otherwise, steps are persisted through `:store` and broadcast to all connected clients just like any client edit. All error returns use normalized 2-tuples (e.g. `{:error, {:step_failed, message}}`, `{:error, {:invalid_step, message}}`).

### Retry Idempotency

Mobile and flaky WebSocket clients frequently retry a `receive_steps` call after a network timeout even though the server already committed the batch. Pass an `:idempotency_key` option to `Authority.receive_steps` or `Authority.Server.receive_steps`:

```elixir
opts = [idempotency_key: "req-9f3c2a1b"]

# First delivery commits steps and advances version 0 -> 1
{:ok, 1} = Authority.Server.receive_steps(server, "client-1", 0, steps_json, opts)

# Even after another client advances the server to version 2...
{:ok, 2} = Authority.Server.receive_steps(server, "client-2", 1, other_steps_json)

# ...an identical retry from client-1 returns the originally accepted version (1)
# without duplicating steps, advancing the version, or emitting another broadcast:
{:ok, 1} = Authority.Server.receive_steps(server, "client-1", 0, steps_json, opts)

# Reusing the same idempotency_key with a different client_id or step payload is rejected:
{:error, _conflict} = Authority.Server.receive_steps(server, "client-2", 0, steps_json, opts)
```

---

## Operational Transformation (`Authority`) vs. CRDT / Yjs

A common architectural question when building collaborative rich-text editors on Elixir + Phoenix is whether to use **Operational Transformation (OT)** via `ProsemirrorEx.Authority` or a **CRDT** library such as **Yjs** (`y-prosemirror`). Both converge on the same ProseMirror document, but they optimize for different product constraints.

### Architectural Trade-offs

| Dimension | OT via `ProsemirrorEx.Authority` | CRDT via Yjs (`y-prosemirror`) |
| --- | --- | --- |
| **Source of truth** | Central Elixir `Authority.Server` process validates every step against the `Schema` before acceptance. | Decentralized peer state; peers merge binary updates without a central gatekeeper. |
| **Schema enforcement & security** | Strict server-side `Schema` validation, `:before_receive` authorization, and per-step inspection on every edit. | Structural constraints are enforced client-side or require re-validating the materialized ProseMirror doc. |
| **Audit trails & history** | Native linear version integers (`v0, v1, v2, ...`) and compact, human-inspectable ProseMirror JSON steps (`ReplaceStep`, `AddMarkStep`, `AttrStep`). | Compact binary update logs; mapping individual character-level CRDT ops back to semantic ProseMirror steps is harder. |
| **Memory & wire footprint** | Stores only the current document plus a bounded `max_history` ring of steps — no tombstones accumulating over years of editing. | Retains CRDT tombstones/metadata in the shared Y.Doc state (requires periodic snapshotting/GC strategies for long-lived docs). |
| **Offline & peer-to-peer editing** | Supports short disconnects (clients rebase unconfirmed local steps on reconnect via `prosemirror-collab`), but long offline merges can discard or conflict with stale structural edits. | First-class multi-day offline editing, local-first apps, and peer-to-peer / multi-region active-active sync. |
| **Server-initiated & AI edits** | First-class: `Authority.Server.transform/4`, `Transform.diff/2`, and `StreamCursor` run natively in Elixir on the exact same BEAM node. | Typically requires running a JS/Rust Yjs runtime (e.g., NIF/Port/Node sidecar) to mutate the `Y.Doc` from the server. |
| **Database integration** | Direct `jsonb` storage via `ProsemirrorEx.Ecto.Type`, SQL indexing on extracted text/headings, and atomic `Authority.Store` persistence. | Typically stored as opaque binary blobs alongside a separately projected JSON/HTML column for querying. |

### When to Choose `ProsemirrorEx.Authority` (OT)

Choose OT with `ProsemirrorEx.Authority` when:

- Your application is primarily online (SaaS wikis, CMS, legal/financial docs, collaborative forms, live support/CRM notes).
- You need **authoritative server-side schema validation**, fine-grained authorization (`:before_receive`), and clean versioned step logs.
- Your backend performs **server-side transforms** — streaming LLM edits (`StreamCursor`), moderation/redaction, automated link unfurling, or diffing external Markdown/HTML imports into live sessions.
- You want a **100% Elixir / BEAM** architecture with zero Node.js sidecars or Rust NIF build pipelines.

### When to Choose CRDT / Yjs

Choose a CRDT like Yjs when:

- **Offline-first** collaboration (editing on flights or intermittent mobile connections for hours/days with automatic merge on reconnect) is a core requirement.
- You need **decentralized / peer-to-peer** sync (WebRTC) or multi-region active-active writes without routing a document to a single regional authority node.

### Hybrid Interop Patterns

Even if you choose Yjs (`y-prosemirror`) for browser-to-browser real-time sync, `ProsemirrorEx` pairs cleanly with it on the Elixir backend:

1. **Snapshot validation & persistence**: Periodically export the materialized ProseMirror JSON from Yjs and validate/store it through `ProsemirrorEx.Model.Node.decode/2` and `ProsemirrorEx.Ecto.Type`.
2. **Server-side rendering & content pipelines**: Render Yjs-exported ProseMirror JSON directly to XSS-safe HEEx (`ProsemirrorEx.HTML.to_heex/2`), CommonMark (`ProsemirrorEx.Markdown.to_markdown/2`), full-text search indexes (`ProsemirrorEx.Text.to_text/2`), and TOCs (`ProsemirrorEx.Extract.toc/2`).
3. **Schema migrations & diffs**: Run `ProsemirrorEx.Migration` upcasters on persisted JSON snapshots and compute semantic diffs with `ProsemirrorEx.Transform.Diff` or `ProsemirrorEx.Changeset` for version history UIs.
