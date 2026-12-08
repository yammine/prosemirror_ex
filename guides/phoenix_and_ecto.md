# Phoenix, Ecto, Tables & Search

This guide covers integrating `ProsemirrorEx` into Phoenix and Ecto applications, attaching `:telemetry` handlers, and using the built-in server-side `Tables`, `Search`, and `Schema.List` transform suites.

## Phoenix Channels & LiveView

### Collaborative Channel Flow

Wire a Phoenix Channel to `ProsemirrorEx.Authority.Server` and `ProsemirrorEx.Authority.Broadcaster.PhoenixPubSub`. Subscribe to the PubSub topic **before** reading the initial document snapshot (so no updates are missed during join), handle `"steps_since"` for reconnect rebasing, forward `"idempotencyKey"` for timeout-safe retries, and verify version contiguity on incoming broadcasts before pushing to clients.

First, define a race-safe supervisor lookup helper so concurrent `join/3` calls for the same `doc_id` converge on one authority process (see [Collaborative Editing — Single-Owner Rule](collaborative_editing.md) for multi-node clustering with Horde/Syn and `:stale_authority` fencing; see `examples/collab_demo/` for the complete **ProsemirrorEx Studio** LiveView + Channels workbench):

```elixir
defmodule MyApp.DocSupervisor do
  def ensure_started!(doc_id) do
    spec = {ProsemirrorEx.Authority.Server, doc_server_opts(doc_id)}

    case DynamicSupervisor.start_child(MyApp.DocumentSupervisor, spec) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
    end
  end

  defp doc_server_opts(doc_id) do
    [
      name: {:via, Registry, {MyApp.DocRegistry, doc_id}},
      schema: MyApp.Schemas.article(),
      store: {MyApp.DocumentStore, doc_id: doc_id},
      broadcaster:
        {ProsemirrorEx.Authority.Broadcaster.PhoenixPubSub,
         pubsub: MyApp.PubSub, topic: "doc:#{doc_id}"},
      catch_up_on_mismatch: true
    ]
  end
end
```

Then wire your Channel using the same wire protocol as `examples/collab_demo` (`"steps"`, `"steps_since"`, `"doc_reset"`, `"clientID"`, `"clientIDs"`, and `"idempotencyKey"`):

```elixir
defmodule MyAppWeb.DocChannel do
  use Phoenix.Channel

  alias ProsemirrorEx.Authority.Server

  @impl true
  def join("doc:" <> doc_id, _params, socket) do
    :ok = Phoenix.PubSub.subscribe(MyApp.PubSub, "doc:#{doc_id}")
    server = MyApp.DocSupervisor.ensure_started!(doc_id)
    {doc_json, version} = Server.get_doc(server)

    socket =
      socket
      |> assign(:doc_id, doc_id)
      |> assign(:server, server)
      |> assign(:last_version, version)

    {:ok, %{"doc" => doc_json, "version" => version}, socket}
  end

  @impl true
  def handle_in(
        "steps",
        %{"version" => version, "steps" => steps, "clientID" => client_id} = payload,
        socket
      ) do
    opts =
      case Map.get(payload, "idempotencyKey") || Map.get(payload, "idempotency_key") do
        nil -> []
        key -> [idempotency_key: key]
      end

    case Server.receive_steps(socket.assigns.server, client_id, version, steps, opts) do
      {:ok, new_version} ->
        {:reply, {:ok, %{"version" => new_version}}, socket}

      {:error,
       {:version_mismatch, %{version: head, steps: steps_json, client_ids: client_ids}}} ->
        {:reply,
         {:error,
          %{
            "reason" => "version_mismatch",
            "version" => head,
            "steps" => steps_json,
            "clientIDs" => client_ids
          }}, socket}

      {:error, :history_unavailable} ->
        {doc_json, current_version} = Server.get_doc(socket.assigns.server)

        {:reply,
         {:error,
          %{
            "reason" => "history_unavailable",
            "doc" => doc_json,
            "version" => current_version
          }}, assign(socket, :last_version, current_version)}

      {:error, reason} ->
        {:reply, {:error, %{"reason" => format_reason(reason)}}, socket}

      {:error, reason, message} ->
        {:reply, {:error, %{"reason" => format_reason(reason), "message" => message}}, socket}
    end
  end

  def handle_in("steps_since", %{"version" => version}, socket) do
    case Server.steps_since(socket.assigns.server, version) do
      {:ok, steps_json, client_ids} ->
        head_version = version + length(steps_json)
        last_version = max(socket.assigns.last_version, head_version)

        {:reply,
         {:ok,
          %{
            "version" => head_version,
            "steps" => steps_json,
            "clientIDs" => client_ids
          }}, assign(socket, :last_version, last_version)}

      {:error, :history_unavailable} ->
        {doc_json, current_version} = Server.get_doc(socket.assigns.server)

        {:reply,
         {:error,
          %{
            "reason" => "history_unavailable",
            "doc" => doc_json,
            "version" => current_version
          }}, assign(socket, :last_version, current_version)}

      {:error, reason} ->
        {:reply, {:error, %{"reason" => format_reason(reason)}}, socket}
    end
  end

  @impl true
  def handle_info({:authority_update, %{version: new_v, steps: steps, client_ids: ids}}, socket) do
    last_v = socket.assigns.last_version
    expected_v = last_v + length(steps)

    cond do
      new_v <= last_v ->
        # Duplicate or older broadcast received while joining — ignore safely
        {:noreply, socket}

      new_v == expected_v ->
        push(socket, "steps", %{"version" => new_v, "steps" => steps, "clientIDs" => ids})
        {:noreply, assign(socket, :last_version, new_v)}

      new_v > expected_v ->
        # Gap detected (e.g. dropped or reordered PubSub message across nodes) —
        # fetch all contiguous steps from the authority before pushing to the client.
        case Server.steps_since(socket.assigns.server, last_v) do
          {:ok, missed_steps, missed_ids} ->
            head_v = last_v + length(missed_steps)

            push(socket, "steps", %{
              "version" => head_v,
              "steps" => missed_steps,
              "clientIDs" => missed_ids
            })

            {:noreply, assign(socket, :last_version, head_v)}

          {:error, :history_unavailable} ->
            {doc_json, head_v} = Server.get_doc(socket.assigns.server)
            push(socket, "doc_reset", %{"doc" => doc_json, "version" => head_v})
            {:noreply, assign(socket, :last_version, head_v)}
        end

      true ->
        # Partial overlap (joined mid-batch): drop already-applied prefix
        overlap = expected_v - new_v

        push(socket, "steps", %{
          "version" => new_v,
          "steps" => Enum.drop(steps, overlap),
          "clientIDs" => Enum.drop(ids, overlap)
        })

        {:noreply, assign(socket, :last_version, new_v)}
    end
  end

  defp format_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_reason({reason, _detail}) when is_atom(reason), do: Atom.to_string(reason)
  defp format_reason(reason), do: inspect(reason)
end
```

### Companion Tiptap / `prosemirror-collab` JS Client

On the browser side, reuse the same `"idempotencyKey"` across push timeouts, rebase offline edits via `"steps_since"` on reconnect instead of destroying the editor, and handle `"history_unavailable"` / `"doc_reset"` snapshots cleanly (see `examples/collab_demo/assets/js/app.js` for the complete working client):

```javascript
import { Editor, Extension } from "@tiptap/core"
import StarterKit from "@tiptap/starter-kit"
import { collab, sendableSteps, receiveTransaction, getVersion } from "prosemirror-collab"
import { Step } from "prosemirror-transform"

const Collaboration = Extension.create({
  name: "collaboration",
  addOptions() { return { version: 0, clientID: null } },
  addProseMirrorPlugins() {
    return [collab({ version: this.options.version, clientID: this.options.clientID })]
  },
})

let editor = null
let sending = false
let pendingBatch = null

function applySteps(targetVersion, rawSteps, rawClientIDs) {
  const cur = getVersion(editor.state)
  const start = targetVersion - rawSteps.length
  if (targetVersion <= cur || start > cur) return
  const offset = cur - start
  const steps = rawSteps.slice(offset).map((j) => Step.fromJSON(editor.schema, j))
  editor.view.dispatch(receiveTransaction(editor.state, steps, rawClientIDs.slice(offset)))
}

channel.join().receive("ok", (data) => {
  if (!editor) {
    mountEditor(data.doc, data.version)
  } else if (data.version < getVersion(editor.state)) {
    mountEditor(data.doc, data.version)
  } else if (data.version > getVersion(editor.state)) {
    // Rebase offline edits in place via steps_since (preserves cursor & unconfirmed steps)
    channel.push("steps_since", { version: getVersion(editor.state) })
      .receive("ok", (res) => { applySteps(res.version, res.steps, res.clientIDs); trySend() })
      .receive("error", (err) => mountEditor(err.doc || data.doc, err.version ?? data.version))
  } else {
    trySend()
  }
})

channel.on("doc_reset", ({ doc, version }) => mountEditor(doc, version))
channel.on("steps", ({ version, steps, clientIDs }) => {
  applySteps(version, steps, clientIDs)
  if (pendingBatch && getVersion(editor.state) > pendingBatch.version) {
    pendingBatch = null
    sending = false
  }
  trySend()
})

function trySend() {
  if (sending || !editor) return
  const sendable = pendingBatch ? null : sendableSteps(editor.state)
  if (!pendingBatch && !sendable) return

  const batch = pendingBatch || (pendingBatch = {
    version: sendable.version,
    steps: sendable.steps,
    stepsJSON: sendable.steps.map((s) => s.toJSON()),
    idempotencyKey: crypto.randomUUID(),
  })

  sending = true
  channel.push("steps", {
    version: batch.version,
    steps: batch.stepsJSON,
    clientID,
    idempotencyKey: batch.idempotencyKey,
  })
    .receive("ok", ({ version }) => {
      if (pendingBatch !== batch) return
      // Confirm locally before unlocking `sending` to avoid phx_reply vs PubSub race
      if (getVersion(editor.state) === batch.version && version === batch.version + batch.steps.length) {
        const ids = batch.steps.map(() => clientID)
        editor.view.dispatch(receiveTransaction(editor.state, batch.steps, ids))
      }
      pendingBatch = null
      sending = false
      trySend()
    })
    .receive("error", (data) => {
      if (pendingBatch !== batch) return
      pendingBatch = null
      sending = false
      if (data.reason === "version_mismatch" && data.steps) {
        applySteps(data.version, data.steps, data.clientIDs)
        setTimeout(trySend, 50)
      } else if (data.reason === "history_unavailable" && data.doc) {
        mountEditor(data.doc, data.version)
      }
    })
    .receive("timeout", () => {
      // Keep `pendingBatch` (and its idempotencyKey) intact for safe retry
      if (pendingBatch === batch) {
        sending = false
        setTimeout(trySend, 1000)
      }
    })
}
```

### Rendering ProseMirror Documents in LiveView / HEEx

Use `ProsemirrorEx.HTML.to_heex/2` to render sanitized `{:safe, iodata}` directly in Phoenix 1.8 HEEx templates without calling `Phoenix.HTML.raw/1`:

```heex
<article class="prose">
  {ProsemirrorEx.HTML.to_heex(@article.body)}
</article>
```

> #### Protecting Live Editor Mounts with `phx-update="ignore"` {: .warning}
>
> When mounting a live ProseMirror or Tiptap editor inside a LiveView, always place `phx-update="ignore"` on the editor container element (with a stable DOM `id`). Otherwise, LiveView DOM patches will wipe out ProseMirror's `contenteditable` DOM tree and selection on every server re-render.

### Zero-Dependency JSON (Elixir 1.18+ / OTP 27+)

`ProsemirrorEx` requires **Elixir 1.18+ / OTP 27+** and uses Elixir's built-in stdlib `JSON` module by default with **zero required runtime dependencies** (including `JSON.Encoder` implementations on all model and step structs):

```elixir
json_string = JSON.encode!(doc)
{:ok, decoded} = JSON.decode(json_string)
```

If your application uses a custom JSON library or NIF encoder, you can optionally override the adapter module used by `ProsemirrorEx.JSON`:

```elixir
config :prosemirror_ex, :json_library, MyApp.CustomJSON
```

> #### Upgraded Phoenix 1.7 Apps Using `Jason` {: .info}
>
> Phoenix 1.8 defaults new apps to `config :phoenix, :json_library, JSON`, which encodes `%ProsemirrorEx.Model.Node{}` and `Step` structs directly via their `JSON.Encoder` implementations. If your upgraded Phoenix 1.7 application still configures `config :phoenix, :json_library, Jason`, either switch `:phoenix`'s `:json_library` to `JSON` (recommended on Elixir 1.18+) or pass plain maps from `ProsemirrorEx.Model.Node.to_json/1` / `ProsemirrorEx.Transform.Step.to_json/1` to Phoenix responses and Channels (as `Authority.Server.get_doc/1` already does).

## Optional Ecto Integration (`ProsemirrorEx.Ecto`)

When `:ecto` is present in your project's dependencies, `ProsemirrorEx.Ecto.Type` and `ProsemirrorEx.Ecto.Validators` are compiled automatically.

### `ProsemirrorEx.Ecto.Type`

Store ProseMirror documents in PostgreSQL `jsonb` (or `:map`) columns while casting, validating, and hydrating `%ProsemirrorEx.Model.Node{}` structs automatically.

> #### Schema Caching Warning {: .warning}
>
> `Ecto.Schema.field/3` reserves the `:schema` option for the Ecto schema module itself, so pass your ProseMirror schema under `:pm_schema`.
>
> **Cache the compiled schema** behind your MFA resolver (for example with `Schema.register/2` / `Schema.fetch!/1` in `:persistent_term`, initialized once in `Application.start/2`). Do **not** call `Schema.new/1` directly inside the MFA function — Ecto invokes the resolver on every `cast`/`load`/`dump`, so an uncached `Schema.new/1` would recompile every DFA on every row returned by `Repo.all/1`!

```elixir
defmodule MyApp.Schemas do
  alias ProsemirrorEx.Model.Schema
  alias ProsemirrorEx.Schema.{Basic, List}

  # Call MyApp.Schemas.init() once in Application.start/2
  def init do
    schema =
      Schema.new(%{
        "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
        "marks" => Basic.marks()
      })

    Schema.register(:article, schema)
  end

  # O(1) :persistent_term lookup — zero recompilation and zero heap copy per row
  def article, do: Schema.fetch!(:article)
end
```

`ProsemirrorEx.Ecto.Type`'s `cast/2` callback validates constraints configured on the field and returns detailed `{:error, [message: ..., reason: ...]}` metadata directly to `Ecto.Changeset` (including Gettext interpolation keys such as `%{max_bytes}` and `%{max_depth}`). Because `cast/2` already enforces field-level constraints, **do not duplicate** `:non_empty`, `:max_bytes`, or `:max_depth` in both `field :body` and `validate_document/3`. Put invariants that always apply to the column on `field :body`, and use `validate_document/3` in changesets only for context-specific rules (such as restricting `allowed_nodes` / `allowed_marks` for a comment or guest submission changeset, or validating raw `:map` columns):

```elixir
defmodule MyApp.Article do
  use Ecto.Schema
  import Ecto.Changeset
  import ProsemirrorEx.Ecto.Validators

  schema "articles" do
    field :title, :string

    field :body, ProsemirrorEx.Ecto.Type,
      pm_schema: {MyApp.Schemas, :article, []},
      allow_nil: false,
      non_empty: true,
      max_bytes: 512_000,
      max_depth: 32

    timestamps()
  end

  def changeset(article, attrs) do
    article
    |> cast(attrs, [:title, :body])
    |> validate_required([:title, :body])
  end

  # Context-specific subset validation without repeating field-level size/depth checks
  def guest_changeset(article, attrs) do
    article
    |> changeset(attrs)
    |> validate_document(:body,
      allowed_nodes: ~w(doc paragraph blockquote bullet_list ordered_list list_item text hard_break),
      allowed_marks: ~w(em strong code)
    )
  end
end
```

### LiveView Forms with a Hidden Input & `phx-hook`

When editing a `ProsemirrorEx.Ecto.Type` field inside a standard LiveView `<.form>`, serialize the field value into a hidden input with `ProsemirrorEx.Ecto.Type.form_value(@form[:body].value)` — it encodes `%Node{}` and JSON maps once while passing raw JSON strings through untouched after a failed `phx-change` cast (and `nil` as `""`):

```heex
<.form for={@form} phx-change="validate" phx-submit="save">
  <div id="article-body-editor" phx-hook="ProseMirrorEditor" phx-update="ignore">
    <input
      type="hidden"
      id={@form[:body].id}
      name={@form[:body].name}
      value={ProsemirrorEx.Ecto.Type.form_value(@form[:body].value)}
    />
    <div data-editor-mount></div>
  </div>

  <.error :for={msg <- Enum.map(@form[:body].errors, &translate_error/1)}>{msg}</.error>
</.form>
```

In your `ProseMirrorEditor` hook, read the initial JSON from the hidden `<input>` in `mounted()`, and on each editor update write `JSON.stringify(editor.getJSON())` back to `input.value` and dispatch `input.dispatchEvent(new Event("input", { bubbles: true }))` so LiveView's `phx-change` and `phx-submit` stay synchronized.

### Standalone `ProsemirrorEx.Ecto.Validators`

All validators work with both `ProsemirrorEx.Ecto.Type` fields (auto-discovering the schema) and plain `:map` fields (by passing `schema: schema`):

- `validate_document/3` — full schema validation plus optional `:non_empty`, `:max_bytes`, `:max_depth`, `:allowed_nodes`, `:allowed_marks`, `:require_top_node`
- `validate_not_empty/3` — rejects whitespace-only documents (while treating non-linebreak leaf nodes like `image` as non-empty)
- `validate_max_bytes/4` — enforces maximum serialized JSON byte size
- `validate_max_depth/4` — guards against deeply nested payloads
- `validate_allowed_nodes/4` and `validate_allowed_marks/4` — restrict a field to a subset of the schema's node or mark types (e.g., rich comments vs. full articles)

## Observability (`ProsemirrorEx.Telemetry`)

When `:telemetry` is installed and started, `ProsemirrorEx` emits structured events with zero overhead when absent:

| Event | Measurements | Key Metadata |
| --- | --- | --- |
| `[:prosemirror_ex, :transform, :step]` | `%{duration: native}` | step type and result metadata |
| `[:prosemirror_ex, :authority, :receive_steps]` | `%{duration: native, step_count: n}` | `:client_id`, `:version`, `:status`, optional `:reason` |
| `[:prosemirror_ex, :authority, :steps_since]` | `%{duration: native, step_count: n}` | `:since`, `:status`, optional `:reason` |
| `[:prosemirror_ex, :authority_server, :receive_steps, :start \| :stop \| :exception]` | `%{monotonic_time: t}` / `%{duration: d}` | `:client_id`, `:version`, `:status`, optional `:reason` |
| `[:prosemirror_ex, :authority_server, :transform, :start \| :stop \| :exception]` | `%{monotonic_time: t}` / `%{duration: d}` | `:client_id`, `:status` |
| `[:prosemirror_ex, :authority_server, :get_doc, :start \| :stop \| :exception]` | `%{monotonic_time: t}` / `%{duration: d}` | `:version`, `:status` |
| `[:prosemirror_ex, :authority_server, :steps_since, :start \| :stop \| :exception]` | `%{monotonic_time: t}` / `%{duration: d}` | `:since`, `:status` |

Attach handlers in your application supervision tree or `Telemetry.Metrics` definitions just as you do for Phoenix and Ecto.

## Server-Side Tables (`ProsemirrorEx.Tables`)

`ProsemirrorEx.Tables` ports `prosemirror-tables` to pure Elixir `Transform` commands:

```elixir
alias ProsemirrorEx.{Tables, Transform}
alias ProsemirrorEx.Model.Schema
alias ProsemirrorEx.Schema.Basic

# Add table, table_row, table_cell, and table_header nodes to any schema
schema =
  Schema.new(%{
    "nodes" => Basic.nodes() |> Tables.add_table_nodes(table_group: "block", cell_content: "block+"),
    "marks" => Basic.marks()
  })

# Create a 3x3 table with a header row
table = Tables.create_table(schema, 3, 3, with_header_row: true)
doc = Schema.node(schema, "doc", nil, [table])

# Apply structural table transforms (return {:ok, tr} | {:error, reason}; ! variants also exist)
{:ok, tr} =
  doc
  |> Transform.new()
  |> Tables.add_row_after(4)

{:ok, tr} = Tables.add_column_after(tr, 4)
{:ok, tr} = Tables.toggle_header_row(tr, 4)

# Repair malformed colspans/rowspans (e.g. after pasting or migrations)
{:ok, repaired_tr} = Tables.fix_tables(tr.doc)
```

Available operations include `add_row_before/2`, `add_row_after/2`, `delete_row/2`, `add_column_before/2`, `add_column_after/2`, `delete_column/2`, `merge_cells/2-3`, `split_cell/2`, `split_cell_with_type/3`, `set_cell_attr/4`, `toggle_header/3`, `toggle_header_row/2`, `toggle_header_column/2`, `toggle_header_cell/2`, `fix_tables/1-2`, and `ProsemirrorEx.Tables.TableMap` for direct grid inspection.

## Search & Replace (`ProsemirrorEx.Search`)

`ProsemirrorEx.Search` ports `prosemirror-search` with exact UTF-16 offsets, seamless matching across inline mark boundaries (`em`, `strong`, `link`), ReDoS-bounded regex execution, and mark-preserving replacement transforms:

```elixir
alias ProsemirrorEx.Search

# Literal or regex search with optional whole_word, case_sensitive, from/to, max_time_ms, and node filter
{:ok, results} = Search.find(doc, "prosemirror", case_sensitive: false, whole_word: true)

# Regex replace with capture group interpolation ($&, $1, $$) or 1-arity callback
{:ok, tr} = Search.replace_all(doc, ~r/v(\d+)\.(\d+)/, "release $1.$2")

# Keep earlier search results aligned after applying other edits
mapped_results = Search.map_results(results, tr.mapping)
```

## List Transforms (`ProsemirrorEx.Schema.List`)

In addition to `ordered_list/0`, `bullet_list/0`, `list_item/0`, and `add_list_nodes/2-4`, `ProsemirrorEx.Schema.List` provides pure server-side list structural transforms matching `prosemirror-schema-list`:

```elixir
alias ProsemirrorEx.Schema.List, as: ListSchema
alias ProsemirrorEx.Transform

tr = Transform.new(doc)

{:ok, tr} = ListSchema.wrap_in_list(tr, {from, to}, schema.nodes["bullet_list"])
{:ok, tr} = ListSchema.split_list_item(tr, split_pos, schema.nodes["list_item"])
{:ok, tr} = ListSchema.sink_list_item(tr, item_pos, schema.nodes["list_item"])
{:ok, tr} = ListSchema.lift_list_item(tr, item_pos, schema.nodes["list_item"])
```

Every transform returns `{:ok, tr} | {:error, reason}` (with raising `!` variants available).
