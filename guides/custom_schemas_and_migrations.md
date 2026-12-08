# Custom Schemas & Migrations

ProseMirror schemas evolve as your editor gains new node types, attributes, or formatting marks. This guide shows how to use the Tiptap preset, compose custom schemas with `ProsemirrorEx.Schema.OrderedMap`, and safely evolve persisted JSON documents using `ProsemirrorEx.Migration`.

## Tiptap StarterKit v3 & Full-Stack Schema (`ProsemirrorEx.Schema.Tiptap`)

If your frontend uses [Tiptap](https://tiptap.dev/), use `ProsemirrorEx.Schema.Tiptap` so your Elixir backend speaks Tiptap's exact camelCase wire names (`bulletList`, `orderedList`, `listItem`, `codeBlock`, `hardBreak`, `horizontalRule`, `taskList`, `taskItem`, `tableRow`, `tableCell`, `tableHeader`, `link`, `bold`, `italic`, `strike`, `underline`, `code`, `highlight`):

```elixir
alias ProsemirrorEx.Model.Schema
alias ProsemirrorEx.Schema.Tiptap

# StarterKit v3 default (includes link & underline; pass link: false / underline: false to omit)
schema = Tiptap.schema()

# Full Tiptap preset: StarterKit v3 + image, taskList/taskItem, highlight, mention & camelCase table
full_schema = Tiptap.full_schema()

# Verify schema identity across nodes or deploys with deterministic SHA-256 fingerprinting
fingerprint = Schema.fingerprint(full_schema)

# Disable or customize individual extensions (accepts atom/string, snake_case/camelCase)
custom_schema =
  Tiptap.schema(
    blockquote: false,
    strike: false,
    task_list: true,
    table: true,
    heading: %{"attrs" => %{"level" => %{"default" => 2, "validate" => "number"}}}
  )
```

To keep compiled `%ProsemirrorEx.Model.Schema{}` ETF payloads compact, DOM serialization/parsing rules are exposed separately via `Tiptap.to_dom/0`, `Tiptap.parse_dom/0`, `Tiptap.dom_nodes/0`, and `Tiptap.dom_marks/0` and resolved automatically by `ProsemirrorEx.HTML`. Pass `dom: true` to `Tiptap.schema/1`, `Tiptap.nodes/1`, or `Tiptap.marks/1` if you want `"toDOM"` / `"parseDOM"` embedded directly in the spec maps.

## Composing Schemas with `ProsemirrorEx.Schema.OrderedMap`

In ProseMirror, **declaration order matters**: the first matching block node in a group becomes the default block type, and mark order determines `MarkType.rank` during serialization.

`ProsemirrorEx.Schema.OrderedMap` is a persistent ordered key-value map modeled after JS `orderedmap`. It implements `Access` and `Enumerable`, so you can pass an `%OrderedMap{}` directly into `ProsemirrorEx.Model.Schema.new/1`:

```elixir
alias ProsemirrorEx.Model.Schema
alias ProsemirrorEx.Schema.{Basic, List, OrderedMap}
alias ProsemirrorEx.Tables

mention_spec = %{
  "inline" => true,
  "group" => "inline",
  "atom" => true,
  "attrs" => %{
    "id" => %{"validate" => "string"},
    "label" => %{"default" => "", "validate" => "string"}
  },
  "leafText" => fn node -> "@#{node.attrs["label"]}" end,
  "toDOM" => fn node ->
    {"span", %{"class" => "mention", "data-id" => node.attrs["id"]}, "@#{node.attrs["label"]}"}
  end,
  "parseDOM" => [
    %{
      "tag" => "span[data-id]",
      "getAttrs" => fn %{attrs: attrs, children: children} ->
        text =
          Enum.map_join(children, fn
            {:text, chunk} -> chunk
            _ -> ""
          end)

        %{"id" => attrs["data-id"], "label" => String.trim_leading(text, "@")}
      end
    }
  ]
}

callout_spec = %{
  "content" => "block+",
  "group" => "block",
  "defining" => true,
  "attrs" => %{"tone" => %{"default" => "info", "validate" => "string"}}
}

nodes =
  Basic.nodes()
  |> List.add_list_nodes("paragraph block*", "block")
  |> Tables.add_table_nodes(table_group: "block", cell_content: "block+")
  |> OrderedMap.from()
  |> OrderedMap.add_after("blockquote", "callout", callout_spec)
  |> OrderedMap.add_after("text", "mention", mention_spec)
  |> OrderedMap.remove("horizontal_rule")

marks =
  Basic.marks()
  |> OrderedMap.from()
  |> OrderedMap.add_to_end("highlight", %{
    "attrs" => %{"color" => %{"default" => "#fff3a3", "validate" => "string"}}
  })

schema = Schema.new(%{"nodes" => nodes, "marks" => marks})
```

Useful `OrderedMap` operations:

- `OrderedMap.from/1` — builds from a tuple list, plain map, existing `OrderedMap`, or `nil`
- `OrderedMap.add_before/4`, `OrderedMap.add_after/4`, `OrderedMap.add_to_start/3`, `OrderedMap.add_to_end/3` — positional insertion
- `OrderedMap.update/4` — update in place (with optional key rename)
- `OrderedMap.remove/2`, `OrderedMap.prepend/2`, `OrderedMap.append/2`, `OrderedMap.subtract/2`
- `Access` (`om["paragraph"]`) and `Enum` support

### Schema Spec Tips

- **Attribute validation**: Add `"validate" => "number"`, `"string"`, `"boolean"`, `"string|null"`, or a custom validation function to attribute specs so `ProsemirrorEx.Model.Node.decode/2` and `ProsemirrorEx.Model.Node.validate/1` catch malformed JSON payloads early.
- **Leaf text**: Define `"leafText"` on custom inline atom nodes (such as `mention` or `emoji`) so `ProsemirrorEx.Text`, `ProsemirrorEx.Extract`, and `ProsemirrorEx.Markdown` render meaningful text automatically.
- **Mark exclusions**: Use `"excludes" => "_"` (as on `code`) to prevent other marks from coexisting on the same text run, or list space-separated mark names.

## Schema Evolution & Document Migrations (`ProsemirrorEx.Migration`)

When you rename a node type, add a required attribute, normalize legacy attribute types, or restructure nested blocks, existing persisted JSON documents may no longer validate against the new `Schema`.

`ProsemirrorEx.Migration` lets you compose pure JSON-to-JSON upcaster functions (`v1 -> v2 -> v3`) — or use its built-in combinators (`walk_nodes`, `walk_marks`, `rename_node`, `rename_mark`, `remove_node`, `remove_mark`, `set_default_attr`, `transform_attr`, and versioned `pipeline`) — and then decode and validate the migrated document against the target schema in one step:

```elixir
alias ProsemirrorEx.Migration

# Upcaster v1 -> v2: rename legacy "callout_box" nodes to "callout" and coerce heading levels
upcast_v1_to_v2 = fn json ->
  json
  |> Migration.rename_node("callout_box", "callout")
  |> Migration.set_default_attr("callout", "tone", "info")
  |> Migration.transform_attr("heading", "level", fn
    level when is_binary(level) ->
      case Integer.parse(level) do
        {int, ""} -> int
        _ -> level
      end

    level ->
      level
  end)
end

# Upcaster v2 -> v3: migrate legacy "strike_through" mark to "strike"
upcast_v2_to_v3 = Migration.rename_mark("strike_through", "strike")

# Run sequential upcasters, then decode and validate against the current schema
case Migration.migrate(legacy_json, [upcast_v1_to_v2, upcast_v2_to_v3], current_schema) do
  {:ok, valid_doc} ->
    {:ok, valid_doc}

  {:error, reason} ->
    # Safely handles invalid inputs, unknown unhandled nodes, invalid content, or bad attrs
    {:error, reason}
end
```

### Best Practices for Upcasters

1. **Make upcasters idempotent**: Running the full upcaster pipeline on an already-migrated document should produce an identical document.
2. **Preserve marks and UTF-16 text**: Transform only the targeted node/mark keys so text content (including emoji / surrogate pairs) and unrelated marks pass through untouched.
3. **Fail safely on corrupted payloads**: `ProsemirrorEx.Migration.migrate/3` validates the final JSON against the target `Schema` and returns `{:error, reason}` without crashing when encountering `nil`, non-map inputs, unhandled unknown nodes, empty required content, or invalid attribute types.
4. **Integrate at read boundaries**: Call `ProsemirrorEx.Migration.migrate/3` inside your `ProsemirrorEx.Authority.Store` `load/1` callback (for transparent on-read upgrades of collaborative docs), configure `upcasters:` on `ProsemirrorEx.Ecto.Type`, or run a schemaless Ecto backfill job before tightening schema constraints.

### Lazy JSONB Migration in `ProsemirrorEx.Ecto.Type` (`upcasters:`)

For zero-downtime deploys on Ecto-backed apps, pass `upcasters:` to `ProsemirrorEx.Ecto.Type` so legacy PostgreSQL `jsonb` rows are upgraded transparently inside `load/3` before decoding and validating against the current schema. Prefer an `{Module, :function, args}` MFA (rather than inline anonymous closures) because Ecto evaluates `field/3` options at compile time:

```elixir
defmodule MyApp.ArticleMigrations do
  alias ProsemirrorEx.Migration

  def upcasters do
    [
      fn json ->
        json
        |> Migration.rename_node("callout_box", "callout")
        |> Migration.set_default_attr("callout", "tone", "info")
      end,
      Migration.rename_mark("strike_through", "strike")
    ]
  end
end

defmodule MyApp.Article do
  use Ecto.Schema

  schema "articles" do
    field :body, ProsemirrorEx.Ecto.Type,
      pm_schema: {MyApp.Schemas, :article, []},
      upcasters: {MyApp.ArticleMigrations, :upcasters, []}
  end
end
```

Whenever Ecto loads an older row, `ProsemirrorEx.Ecto.Type` runs the upcasters in order and returns a valid `%ProsemirrorEx.Model.Node{}` conforming to the latest schema; the next time that record is saved, `dump/3` writes back the upgraded JSONB format automatically.

### Bulk Backfilling Legacy JSONB Rows (Schemaless Ecto Query)

When you want to persist migrated JSONB across every existing row (for example before dropping legacy upcasters or tightening a schema constraint), query the table with a **schemaless** Ecto query rather than loading through the `Ecto.Schema` struct — that way raw legacy JSONB maps are fetched directly even if a row cannot yet load under a stricter schema:

```elixir
import Ecto.Query
alias ProsemirrorEx.{Migration, Model.Node}

def backfill_articles(batch_size \\ 500) do
  schema = MyApp.Schemas.article()
  upcasters = MyApp.ArticleMigrations.upcasters()
  backfill_batch(0, batch_size, schema, upcasters)
end

defp backfill_batch(last_id, batch_size, schema, upcasters) do
  rows =
    from(a in "articles",
      where: a.id > ^last_id and not is_nil(a.body),
      order_by: [asc: a.id],
      limit: ^batch_size,
      select: {a.id, a.body}
    )
    |> MyApp.Repo.all()

  case rows do
    [] ->
      :ok

    batch ->
      Enum.each(batch, fn {id, raw_json} ->
        case Migration.migrate(raw_json, upcasters, schema) do
          {:ok, migrated_doc} ->
            migrated_json = Node.to_json(migrated_doc)

            if migrated_json != raw_json do
              from(a in "articles", where: a.id == ^id)
              |> MyApp.Repo.update_all(set: [body: migrated_json])
            end

          {:error, reason} ->
            Logger.error("Failed to migrate article #{id}: #{inspect(reason)}")
        end
      end)

      {next_id, _} = List.last(batch)
      backfill_batch(next_id, batch_size, schema, upcasters)
  end
end
```
