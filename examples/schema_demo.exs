# ProsemirrorEx v1.0.0 End-to-End Interactive Showcase Script
#
# Run with zero external runtime dependencies:
#   mix run examples/schema_demo.exs

alias ProsemirrorEx.{
  Authority,
  Builder,
  Extract,
  HTML,
  Markdown,
  Migration,
  Search,
  Tables,
  Text,
  Transform
}

alias ProsemirrorEx.Model.{Node, Schema}
alias ProsemirrorEx.Schema.Tiptap
alias ProsemirrorEx.Transform.Step

IO.puts("=== ProsemirrorEx v1.0.0 — Full-Stack Server-Side Showcase ===\n")

# 1. Full Tiptap v3 + Extensions Schema + Deterministic SHA-256 Fingerprint
schema = Tiptap.full_schema()
Schema.register(:demo_tiptap_full, schema)
fp = Schema.fingerprint(schema)

IO.puts("1. Schema.Tiptap.full_schema()")

IO.puts(
  "   Nodes (#{map_size(schema.nodes)}): #{schema.nodes |> Map.keys() |> Enum.sort() |> Enum.join(", ")}"
)

IO.puts(
  "   Marks (#{map_size(schema.marks)}): #{schema.marks |> Map.keys() |> Enum.sort() |> Enum.join(", ")}"
)

IO.puts("   SHA-256 fingerprint: #{fp}\n")

# 2. Build a rich document with Builder & UTF-16 position tags
{doc_v1, tags} =
  Builder.node(schema, "doc", [
    Builder.node(schema, "heading", %{"level" => 1}, ["ProsemirrorEx v1.0 Launch"]),
    Builder.node(schema, "paragraph", [
      "Pure Elixir rich text with ",
      Builder.mark(schema, "bold", ["<a>zero runtime deps<b>"]),
      " and OT collaboration."
    ]),
    Builder.node(schema, "taskList", [
      Builder.node(schema, "taskItem", %{"checked" => true}, [
        Builder.node(schema, "paragraph", ["34 JS ProseMirror conformance tests"])
      ]),
      Builder.node(schema, "taskItem", %{"checked" => false}, [
        Builder.node(schema, "paragraph", ["Publish v1.0.0 to Hex"])
      ])
    ]),
    Tables.create_table(schema, 2, 2, with_header_row: true)
  ])

{:ok, _} = Node.validate(doc_v1)

IO.puts("2. Builder + Transform + Invertible Undo")
IO.puts("   Tagged span <a>..<b>: #{tags["a"]}..#{tags["b"]}")

tr =
  Transform.new(doc_v1)
  |> Transform.add_mark(
    tags["a"],
    tags["b"],
    Schema.mark(schema, "highlight", %{"color" => "#fef08a"})
  )
  |> Tables.add_row_after!(doc_v1.content.size - 3)

inv_tr = Transform.invert(tr)
true = Node.eq(inv_tr.doc, doc_v1)

IO.puts(
  "   Applied #{length(Transform.steps(tr))} step(s); Transform.invert/1 restored original doc? #{Node.eq(inv_tr.doc, doc_v1)}\n"
)

# 3. Zero-dependency XSS-Safe HTML & Phoenix HEEx + GFM Markdown Round-Trip
xss_html =
  ~s|<p><strong>Audit:</strong> <script>alert(1)</script><img src="javascript:alert(1)" onerror="evil()"><a href="https://hexdocs.pm/prosemirror_ex">HexDocs</a></p>|

{:ok, sanitized_doc} = HTML.parse(schema, xss_html)
{:safe, heex_iodata} = HTML.to_heex(sanitized_doc)

gfm = Markdown.to_markdown(tr.doc, schema: schema)
{:ok, parsed_gfm} = Markdown.parse(schema, gfm)
{:ok, diff_tr} = Transform.diff(doc_v1, parsed_gfm)

IO.puts("3. XSS-Safe HTML/HEEx & GFM Markdown")
IO.puts("   Sanitized HEEx: #{IO.iodata_to_binary(heex_iodata)}")
IO.puts("   GFM Markdown (#{byte_size(gfm)} bytes):\n")
IO.puts(gfm)

IO.puts(
  "\n   Transform.diff/2 computed #{length(Transform.steps(diff_tr))} minimal OT step(s).\n"
)

# 4. Cross-Mark Search & Replace, Plain Text Stats & RAG Sections
{:ok, search_tr} =
  Search.replace_all(Transform.new(tr.doc), "zero runtime deps", "0 required runtime deps")

stats = Text.stats(search_tr.doc)
sections = Extract.sections(search_tr.doc, max_chars: 200)

IO.puts("4. Search, Text.stats/1 & Extract.sections/2 (RAG Chunks)")

IO.puts(
  "   Stats: #{stats.words} words, #{stats.chars} chars, ~#{stats.reading_time_minutes} min read"
)

IO.puts("   Extracted #{length(sections)} RAG section(s):")

for sec <- sections do
  IO.puts("   - #{inspect(sec.path)} UTF-16 [#{sec.from}..#{sec.to}] (#{sec.char_count} chars)")
end

# 5. Collaborative Authority + Wire JSON Serialization (stdlib JSON!)
auth0 = Authority.new(schema, doc_v1)
{:ok, auth1} = Authority.receive_steps(auth0, "alice", 0, Transform.steps(tr))
step_wire_json = tr |> Transform.steps() |> hd() |> Step.to_json() |> JSON.encode!()

IO.puts("\n5. Collaborative Authority & Stdlib JSON Wire Format")
IO.puts("   Authority version: v#{Authority.version(auth1)}")
IO.puts("   First OT step JSON: #{step_wire_json}\n")

# 6. Composable Schema Migration (v0 JSON -> v1.0 Tiptap Schema)
legacy_v0 = %{
  "type" => "doc",
  "content" => [
    %{
      "type" => "callout",
      "content" => [
        %{
          "type" => "paragraph",
          "content" => [
            %{
              "type" => "text",
              "text" => "Upcasted cleanly!",
              "marks" => [%{"type" => "strike_through"}]
            }
          ]
        }
      ]
    }
  ]
}

{:ok, migrated} =
  Migration.migrate(
    legacy_v0,
    [
      Migration.rename_node("callout", "blockquote"),
      Migration.rename_mark("strike_through", "strike")
    ],
    schema
  )

IO.puts("6. Schema Migration")
IO.puts("   Migrated HTML: #{HTML.to_html(migrated)}")
IO.puts("\n=== Done! All ProsemirrorEx v1.0.0 subsystems verified cleanly. ===")

Schema.unregister(:demo_tiptap_full)
