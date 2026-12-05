# Phoenix, Ecto, Tables & Search

This guide covers integrating `ProsemirrorEx` into Phoenix and Ecto applications, attaching `:telemetry` handlers, and using the built-in server-side `Tables`, `Search`, and `Schema.List` transform suites.

## Phoenix Channels & LiveView

### Collaborative Channel Flow

Wire a Phoenix Channel to `ProsemirrorEx.Authority.Server` and `ProsemirrorEx.Authority.Broadcaster.PhoenixPubSub`. Subscribe to the PubSub topic **before** reading the initial document snapshot (so no updates are missed during join) and verify version contiguity on incoming broadcasts before pushing to clients:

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

    {:ok, %{doc: doc_json, version: version}, socket}
  end

  @impl true
  def handle_in("push_steps", %{"version" => version, "steps" => steps, "client_id" => cid}, socket) do
    case Server.receive_steps(socket.assigns.server, cid, version, steps) do
      {:ok, new_version} ->
        {:reply, {:ok, %{version: new_version}}, socket}

      {:error, {:version_mismatch, catch_up}} ->
        {:reply, {:error, Map.put(catch_up, :reason, "version_mismatch")}, socket}

      {:error, reason} ->
        {:reply, {:error, %{reason: inspect(reason)}}, socket}

      {:error, reason, message} ->
        {:reply, {:error, %{reason: inspect(reason), message: message}}, socket}
    end
  end

  @impl true
  def handle_info({:authority_update, %{version: new_v, steps: steps} = payload}, socket) do
    last_v = socket.assigns.last_version
    expected_v = last_v + length(steps)

    cond do
      new_v <= last_v ->
        # Duplicate or older broadcast received while joining — ignore safely
        {:noreply, socket}

      new_v == expected_v ->
        # Contiguous update — push immediately
        push(socket, "new_steps", payload)
        {:noreply, assign(socket, :last_version, new_v)}

      true ->
        # Gap detected (e.g. dropped or reordered PubSub message across nodes) —
        # fetch all contiguous steps from the authority before pushing to the client.
        case Server.steps_since(socket.assigns.server, last_v) do
          {:ok, missed_steps, client_ids} ->
            head_v = last_v + length(missed_steps)
            push(socket, "new_steps", %{version: head_v, steps: missed_steps, client_ids: client_ids})
            {:noreply, assign(socket, :last_version, head_v)}

          {:error, :history_unavailable} ->
            {doc_json, head_v} = Server.get_doc(socket.assigns.server)
            push(socket, "reload", %{doc: doc_json, version: head_v})
            {:noreply, assign(socket, :last_version, head_v)}
        end
    end
  end
end
```

### Rendering ProseMirror Documents in LiveView / HEEx

Use `ProsemirrorEx.HTML.to_heex/2` to render sanitized `{:safe, iodata}` directly in HEEx templates without calling `Phoenix.HTML.raw/1`:

```heex
<article class="prose">
  <%= ProsemirrorEx.HTML.to_heex(@article.body) %>
</article>
```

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
    |> validate_document(:body,
      max_bytes: 512_000,
      max_depth: 32,
      allowed_nodes: ~w(doc paragraph heading blockquote bullet_list ordered_list list_item code_block text hard_break),
      allowed_marks: ~w(em strong code link)
    )
  end
end
```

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
alias ProsemirrorEx.Model.Schema
alias ProsemirrorEx.Schema.Basic
alias ProsemirrorEx.Tables
alias ProsemirrorEx.Transform.Transform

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

# Literal or regex search with optional whole_word, case_sensitive, from/to, and node filter
results = Search.find(doc, "prosemirror", case_sensitive: false, whole_word: true)

# Regex replace with capture group interpolation ($&, $1, $$) or 1-arity callback
{:ok, tr} = Search.replace_all(doc, ~r/v(\d+)\.(\d+)/, "release $1.$2")

# Keep earlier search results aligned after applying other edits
mapped_results = Search.map_results(results, tr.mapping)
```

## List Transforms (`ProsemirrorEx.Schema.List`)

In addition to `ordered_list/0`, `bullet_list/0`, `list_item/0`, and `add_list_nodes/2-4`, `ProsemirrorEx.Schema.List` provides pure server-side list structural transforms matching `prosemirror-schema-list`:

```elixir
alias ProsemirrorEx.Schema.List, as: ListSchema
alias ProsemirrorEx.Transform.Transform

tr = Transform.new(doc)

{:ok, tr} = ListSchema.wrap_in_list(tr, {from, to}, schema.nodes["bullet_list"])
{:ok, tr} = ListSchema.split_list_item(tr, split_pos, schema.nodes["list_item"])
{:ok, tr} = ListSchema.sink_list_item(tr, item_pos, schema.nodes["list_item"])
{:ok, tr} = ListSchema.lift_list_item(tr, item_pos, schema.nodes["list_item"])
```

Every transform returns `{:ok, tr} | {:error, reason}` (with raising `!` variants available).
