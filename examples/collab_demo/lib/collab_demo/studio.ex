defmodule CollabDemo.Studio do
  @moduledoc """
  Multi-room OTP document coordinator for **ProsemirrorEx Studio**.

  Showcases the full `ProsemirrorEx` v1.0.0 backend stack with zero database
  and zero external API keys:

  - `:persistent_term` schema caching via `Schema.register/2` (`Tiptap.full_schema/0`)
  - Deterministic `Schema.fingerprint/1` SHA-256 verification
  - Dynamic room supervision (`DynamicSupervisor` + `Registry`) with `CollabDemo.EtsStore`
    crash recovery and periodic snapshots
  - Server-side `Tables`, `Search`, `HTML` XSS sanitization, bidirectional GFM `Markdown` +
    `Transform.diff/2`, `Transform.invert/1` undo, `Extract.toc/2` + `Extract.sections/2`,
    and `Migration.migrate/3`
  """

  alias CollabDemo.EtsStore
  alias ProsemirrorEx.{HTML, Markdown, Migration, Search, Tables, Transform}
  alias ProsemirrorEx.Authority.Broadcaster.PhoenixPubSub
  alias ProsemirrorEx.Authority.Server
  alias ProsemirrorEx.Model.{Fragment, Node, Schema}
  alias ProsemirrorEx.Schema.Tiptap
  alias ProsemirrorEx.Tables.TableMap
  alias ProsemirrorEx.Transform.Step

  @schema_key :collab_demo_studio
  @pubsub CollabDemo.PubSub

  @rooms [
    %{
      id: "v1-launch-spec",
      label: "v1.0 Launch Spec",
      subtitle: "Tables, Task Lists, OT & AI"
    },
    %{
      id: "ai-sandbox",
      label: "AI Co-Author Sandbox",
      subtitle: "Concurrent StreamSession Lab"
    },
    %{
      id: "migration-lab",
      label: "Migration & Diff Lab",
      subtitle: "Upcasters & GFM Round-Trip"
    }
  ]

  @xss_payload ~s|<p><strong>XSS Audit Result:</strong> <img src="javascript:alert('xss')" onerror="alert('xss')"><script>alert('pwned')</script><a href="javascript:alert('evil')">stripped evil link</a> and <a href="https://hexdocs.pm/prosemirror_ex">verified safe HexDocs link</a>.</p>|

  @legacy_v0_doc %{
    "type" => "doc",
    "content" => [
      %{
        "type" => "heading",
        "content" => [
          %{"type" => "text", "text" => "Migrated Legacy v0 Release Memo"}
        ]
      },
      %{
        "type" => "callout",
        "content" => [
          %{
            "type" => "paragraph",
            "content" => [
              %{"type" => "text", "text" => "Upcasted from deprecated "},
              %{
                "type" => "text",
                "text" => "callout + strike_through",
                "marks" => [%{"type" => "strike_through"}]
              },
              %{"type" => "text", "text" => " into canonical Tiptap v1.0 schema."}
            ]
          }
        ]
      },
      %{
        "type" => "tracking_pixel",
        "attrs" => %{"id" => "deprecated-123"}
      }
    ]
  }

  @doc "Registers `Tiptap.full_schema()` into `:persistent_term` at application boot."
  def init_schema! do
    schema = Tiptap.full_schema()
    Schema.register(@schema_key, schema)
    schema
  end

  @doc "Fetches the cached `Tiptap.full_schema()` in ~50 ns via `:persistent_term`."
  def schema do
    case Schema.fetch(@schema_key) do
      {:ok, schema} -> schema
      :error -> init_schema!()
    end
  end

  @doc "Returns the deterministic 64-char SHA-256 hex digest of the studio schema."
  def schema_fingerprint do
    Schema.fingerprint(schema())
  end

  @doc "Lists all built-in Studio rooms."
  def rooms, do: @rooms

  @doc "Returns `true` if `room_id` is a valid Studio room."
  def valid_room?(room_id) when is_binary(room_id) do
    Enum.any?(@rooms, &(&1.id == room_id))
  end

  def valid_room?(_), do: false

  @doc "Returns the PubSub topic for a Studio room."
  def topic(room_id), do: "studio:room:#{room_id}"

  @doc "Returns the Registry via-tuple for a Studio room's `Authority.Server`."
  def via(room_id), do: {:via, Registry, {CollabDemo.RoomRegistry, room_id}}

  @doc "Returns the current live PID of a room's `Authority.Server`, starting it if needed."
  def ensure_room(room_id) when is_binary(room_id) do
    if valid_room?(room_id) do
      do_ensure_room(room_id, 20)
    else
      {:error, :not_found}
    end
  end

  defp do_ensure_room(room_id, attempts) do
    case Registry.lookup(CollabDemo.RoomRegistry, room_id) do
      [{pid, _}] when is_pid(pid) ->
        if Process.alive?(pid) do
          {:ok, pid}
        else
          retry_ensure_room(room_id, attempts)
        end

      [] ->
        case start_room(room_id) do
          {:ok, pid} ->
            if Process.alive?(pid), do: {:ok, pid}, else: retry_ensure_room(room_id, attempts)

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp retry_ensure_room(room_id, attempts) when attempts > 0 do
    Process.sleep(10)
    do_ensure_room(room_id, attempts - 1)
  end

  defp retry_ensure_room(_room_id, 0), do: {:error, :room_unavailable}

  defp start_room(room_id) do
    s = schema()
    doc = initial_doc(room_id, s)

    # Seed an initial snapshot in ETS if this room has never been persisted so
    # even killing the Authority before step 10 recovers cleanly!
    EtsStore.ensure_table()

    if not EtsStore.stats(room_id).has_snapshot do
      EtsStore.save_snapshot(
        %{room_id: room_id, table: :collab_demo_ets_store},
        0,
        Node.to_json(doc)
      )
    end

    child_spec =
      Server.child_spec(
        id: {:studio_room, room_id},
        name: via(room_id),
        schema: s,
        doc: doc,
        broadcaster: {PhoenixPubSub, pubsub: @pubsub, topic: topic(room_id)},
        store: {EtsStore, room_id: room_id, schema: s},
        snapshot_every: 5,
        catch_up_on_mismatch: true,
        max_history: 200
      )

    case DynamicSupervisor.start_child(CollabDemo.RoomSupervisor, child_spec) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Returns the current `{doc_node, version, pid}` for `room_id`."
  def get_state(room_id) do
    with {:ok, pid} <- ensure_room(room_id) do
      {doc, version} = Server.get_doc_node(pid)
      {:ok, doc, version, pid}
    end
  end

  @doc "Builds the rich initial document for each Studio room."
  def initial_doc("ai-sandbox", s) do
    bold = Schema.mark(s, "bold")
    code = Schema.mark(s, "code")

    Schema.node(s, "doc", nil, [
      Schema.node(s, "heading", %{"level" => 1}, [
        Schema.text(s, "AI Co-Author Sandbox")
      ]),
      Schema.node(s, "paragraph", nil, [
        Schema.text(s, "Click "),
        Schema.text(s, "Stream AI Co-Author", [bold]),
        Schema.text(s, " while typing in Alice or Bob (or hit "),
        Schema.text(s, "Human Chaos", [code]),
        Schema.text(
          s,
          "). Every token rebases atomically inside Authority.Server via StreamSession, then promotes into native GFM tables and task lists."
        )
      ]),
      Schema.node(s, "paragraph", nil, [
        Schema.text(s, "Human notes: ")
      ])
    ])
  end

  def initial_doc("migration-lab", s) do
    code = Schema.mark(s, "code")

    Schema.node(s, "doc", nil, [
      Schema.node(s, "heading", %{"level" => 1}, [
        Schema.text(s, "Schema Migration & Diff Lab")
      ]),
      Schema.node(s, "paragraph", nil, [
        Schema.text(s, "Open the "),
        Schema.text(s, "GFM Markdown", [code]),
        Schema.text(s, " tab to edit raw Markdown and broadcast minimal "),
        Schema.text(s, "Transform.diff/2", [code]),
        Schema.text(s, " steps, or open "),
        Schema.text(s, "Outline & Migration", [code]),
        Schema.text(s, " to upcast legacy v0 JSON documents.")
      ])
    ])
  end

  def initial_doc(_room_id, s) do
    bold = Schema.mark(s, "bold")
    italic = Schema.mark(s, "italic")
    code = Schema.mark(s, "code")
    highlight = Schema.mark(s, "highlight", %{"color" => "#fef08a"})

    link =
      Schema.mark(s, "link", %{
        "href" => "https://hexdocs.pm/prosemirror_ex",
        "target" => "_blank",
        "rel" => "noopener noreferrer nofollow",
        "class" => nil
      })

    table =
      Schema.node(s, "table", nil, [
        Schema.node(s, "tableRow", nil, [
          table_cell(s, "tableHeader", "Subsystem"),
          table_cell(s, "tableHeader", "Runtime Deps"),
          table_cell(s, "tableHeader", "Status")
        ]),
        Schema.node(s, "tableRow", nil, [
          table_cell(s, "tableCell", "OT Authority + StreamSession"),
          table_cell(s, "tableCell", "0 required"),
          table_cell(s, "tableCell", "Production v1.0")
        ]),
        Schema.node(s, "tableRow", nil, [
          table_cell(s, "tableCell", "HTML/HEEx + GFM Markdown"),
          table_cell(s, "tableCell", "0 required"),
          table_cell(s, "tableCell", "XSS-Sanitized")
        ])
      ])

    Schema.node(s, "doc", nil, [
      Schema.node(s, "heading", %{"level" => 1}, [
        Schema.text(s, "ProsemirrorEx v1.0 Launch Workbench")
      ]),
      Schema.node(s, "paragraph", nil, [
        Schema.text(s, "Edit live in "),
        Schema.text(s, "Alice", [bold]),
        Schema.text(s, " or "),
        Schema.text(s, "Bob", [bold]),
        Schema.text(s, " — both Tiptap clients sync over "),
        Schema.text(s, "OT steps", [highlight]),
        Schema.text(s, " with "),
        Schema.text(s, "zero required runtime deps", [italic]),
        Schema.text(s, " ("),
        Schema.text(s, "ProsemirrorEx.Authority.Server", [code]),
        Schema.text(s, "). Read the "),
        Schema.text(s, "HexDocs", [link]),
        Schema.text(s, ".")
      ]),
      Schema.node(s, "heading", %{"level" => 2}, [
        Schema.text(s, "Release Readiness Checklist")
      ]),
      Schema.node(s, "taskList", nil, [
        Schema.node(s, "taskItem", %{"checked" => true}, [
          Schema.node(s, "paragraph", nil, [
            Schema.text(s, "34 cross-language JS ProseMirror conformance tests passing")
          ])
        ]),
        Schema.node(s, "taskItem", %{"checked" => true}, [
          Schema.node(s, "paragraph", nil, [
            Schema.text(s, "Race-free AI streaming with GFM table & task-list promotion")
          ])
        ]),
        Schema.node(s, "taskItem", %{"checked" => false}, [
          Schema.node(s, "paragraph", nil, [
            Schema.text(s, "Tag and publish ProsemirrorEx v1.0.0 to Hex.pm")
          ])
        ])
      ]),
      Schema.node(s, "heading", %{"level" => 2}, [
        Schema.text(s, "Live Server-Editable Capability Matrix")
      ]),
      table,
      Schema.node(s, "blockquote", nil, [
        Schema.node(s, "paragraph", nil, [
          Schema.text(
            s,
            "Try clicking Go Offline on Bob, editing both editors concurrently, then clicking Reconnect to watch true OT rebasing converge byte-for-byte."
          )
        ])
      ]),
      Schema.node(s, "codeBlock", %{"language" => "elixir"}, [
        Schema.text(
          s,
          "{:ok, tr} = ProsemirrorEx.Transform.diff(doc_a, doc_b)\n{:safe, heex} = ProsemirrorEx.HTML.to_heex(tr.doc)"
        )
      ])
    ])
  end

  defp table_cell(s, type_name, text) do
    Schema.node(s, type_name, nil, [
      Schema.node(s, "paragraph", nil, [Schema.text(s, text)])
    ])
  end

  # ── Server Superpower Actions ────────────────────────────────────────

  @doc """
  Kills the room's `Authority.Server` process and immediately re-hydrates a fresh
  OTP process from `CollabDemo.EtsStore`, proving zero-data-loss fault tolerance.
  """
  def kill_and_recover!(room_id) do
    with {:ok, old_pid} <- ensure_room(room_id) do
      ref = Process.monitor(old_pid)
      Process.exit(old_pid, :kill)

      receive do
        {:DOWN, ^ref, :process, ^old_pid, _reason} -> :ok
      after
        2_000 -> :ok
      end

      # Wait briefly for DynamicSupervisor restart or start fresh if transient
      new_pid = await_recovered_pid(room_id, old_pid, 25)
      {doc, version} = Server.get_doc_node(new_pid)

      Phoenix.PubSub.broadcast(
        @pubsub,
        topic(room_id),
        {:studio_event,
         %{
           type: :authority_recovered,
           old_pid: inspect(old_pid),
           new_pid: inspect(new_pid),
           version: version
         }}
      )

      {:ok, %{old_pid: old_pid, new_pid: new_pid, version: version, doc: doc}}
    end
  end

  defp await_recovered_pid(room_id, old_pid, attempts) when attempts > 0 do
    case Registry.lookup(CollabDemo.RoomRegistry, room_id) do
      [{pid, _}] when is_pid(pid) and pid != old_pid ->
        if Process.alive?(pid), do: pid, else: retry_recover(room_id, old_pid, attempts)

      _ ->
        case ensure_room(room_id) do
          {:ok, pid} when pid != old_pid -> pid
          _ -> retry_recover(room_id, old_pid, attempts)
        end
    end
  end

  defp await_recovered_pid(room_id, _old_pid, 0) do
    {:ok, pid} = ensure_room(room_id)
    pid
  end

  defp retry_recover(room_id, old_pid, attempts) do
    Process.sleep(15)
    await_recovered_pid(room_id, old_pid, attempts - 1)
  end

  @doc """
  Applies a server-side `ProsemirrorEx.Tables` command (`:add_row`, `:add_col`,
  `:toggle_header`, or `:fix_tables`) to the first table in the document.
  """
  def apply_table_op(room_id, op) when op in [:add_row, :add_col, :toggle_header, :fix_tables] do
    with {:ok, pid} <- ensure_room(room_id) do
      Server.transform(pid, "server:tables", fn doc, %{schema: s} ->
        case find_first_table(doc) do
          {:ok, table_pos, table_node} ->
            run_table_op(doc, table_pos, table_node, op)

          :error ->
            # Insert a fresh 2x3 table at the end if the user deleted the table
            table = Tables.create_table(s, 2, 3, with_header_row: true)
            {:ok, Transform.new(doc) |> Transform.insert(doc.content.size, table)}
        end
      end)
    end
  end

  defp run_table_op(doc, _table_pos, _table_node, :fix_tables) do
    Tables.fix_tables(Transform.new(doc))
  end

  defp run_table_op(doc, table_pos, table_node, op) do
    map = TableMap.get(table_node)
    last_cell_rel = List.last(map.map) || hd(map.map)
    cell_text_pos = table_pos + 1 + last_cell_rel + 2

    case op do
      :add_row -> Tables.add_row_after(Transform.new(doc), cell_text_pos)
      :add_col -> Tables.add_column_after(Transform.new(doc), cell_text_pos)
      :toggle_header -> Tables.toggle_header_row(Transform.new(doc), cell_text_pos)
    end
  end

  defp find_first_table(doc) do
    doc.content.content
    |> Enum.reduce_while({:pos, 0}, fn child, {:pos, offset} ->
      if child.type.name == "table" do
        {:halt, {:ok, offset, child}}
      else
        {:cont, {:pos, offset + Node.node_size(child)}}
      end
    end)
    |> case do
      {:ok, pos, node} -> {:ok, pos, node}
      _ -> :error
    end
  end

  @doc """
  Runs `ProsemirrorEx.Search.replace_all/4` across mark boundaries on the server.
  """
  def search_replace_all(room_id, query, replacement, opts \\ []) do
    query = String.trim(to_string(query || ""))

    if query == "" do
      {:error, :empty_query}
    else
      with {:ok, pid} <- ensure_room(room_id) do
        Server.transform(pid, "server:search", fn doc, _ctx ->
          case Search.find(doc, query, opts) do
            {:ok, []} ->
              {:ok, Transform.new(doc), %{replaced: 0}}

            {:ok, matches} ->
              case Search.replace_all(Transform.new(doc), query, replacement, opts) do
                {:ok, tr} -> {:ok, tr, %{replaced: length(matches)}}
                {:error, reason} -> {:error, reason}
              end

            {:error, reason} ->
              {:error, reason}
          end
        end)
      end
    end
  end

  @doc """
  Server-side undo of the most recent step using `Step.invert/2` + `Transform.invert/1`.
  """
  def server_undo_last(room_id) do
    with {:ok, pid} <- ensure_room(room_id) do
      version = Server.get_version(pid)

      if version == 0 do
        {:error, :nothing_to_undo}
      else
        with {:ok, [last_step_json], _cids} <- Server.steps_since(pid, version - 1) do
          Server.transform(pid, "server:undo", fn doc, %{schema: s, version: current_version} ->
            if current_version != version do
              {:error, :concurrent_change}
            else
              step = Step.from_json(s, last_step_json)

              # Reconstruct the pre-step doc by rebuilding from snapshot or using invert on stored step
              # We can invert cleanly if we fetch the doc before `version - 1` or replay from initial!
              case invert_last_step(room_id, s, doc, step, version) do
                {:ok, inv_step} ->
                  tr = Transform.step(Transform.new(doc), inv_step)
                  {:ok, tr}

                {:error, reason} ->
                  {:error, reason}
              end
            end
          end)
        end
      end
    end
  end

  defp invert_last_step(room_id, s, current_doc, _last_step, target_version) do
    case :ets.lookup(:collab_demo_ets_store, {:room, room_id}) do
      [{_, %{snapshot_doc: snap_json, snapshot_version: snap_v, steps: tail_steps}}]
      when is_map(snap_json) and snap_v < target_version ->
        snap_doc = Node.from_json(s, snap_json)
        prefix_count = target_version - snap_v - 1

        if prefix_count >= 0 and prefix_count < length(tail_steps) do
          {prefix_steps, [target_step_json | _]} = Enum.split(tail_steps, prefix_count)

          doc_before =
            Enum.reduce(prefix_steps, snap_doc, fn sj, acc ->
              Step.apply(Step.from_json(s, sj), acc).doc
            end)

          step = Step.from_json(s, target_step_json)
          {:ok, Step.invert(step, doc_before)}
        else
          # Fallback: compute minimal diff back to snapshot doc
          case Transform.diff(current_doc, snap_doc) do
            {:ok, %{steps: [first | _]}} -> {:ok, first}
            _ -> {:error, :cannot_invert}
          end
        end

      _ ->
        {:error, :history_unavailable}
    end
  end

  @doc """
  Parses an adversarial XSS HTML payload through `ProsemirrorEx.HTML.parse/2`
  (zero-dep sanitizer) and appends the sanitized nodes to the live document.
  """
  def inject_xss_payload(room_id, raw_html \\ @xss_payload) do
    with {:ok, pid} <- ensure_room(room_id) do
      Server.transform(pid, "server:xss-shield", fn doc, %{schema: s} ->
        case HTML.parse(s, raw_html) do
          {:ok, parsed_doc} ->
            sanitized_html = HTML.to_html(parsed_doc)
            blocks = parsed_doc.content.content

            tr =
              Enum.reduce(blocks, Transform.new(doc), fn block, acc ->
                Transform.insert(acc, acc.doc.content.size, block)
              end)

            {:ok, tr, %{raw_html: raw_html, sanitized_html: sanitized_html}}

          {:error, reason} ->
            {:error, reason}
        end
      end)
    end
  end

  @doc "Returns the default adversarial XSS payload used by the XSS Shield demo."
  def default_xss_payload, do: @xss_payload

  @doc """
  Parses edited GFM Markdown and applies ONLY the minimal invertible steps via
  `ProsemirrorEx.Transform.diff/2` inside `Authority.Server.transform/4`.
  """
  def apply_markdown_diff(room_id, markdown_text) when is_binary(markdown_text) do
    with {:ok, pid} <- ensure_room(room_id) do
      Server.transform(pid, "server:md-diff", fn doc, %{schema: s} ->
        case Markdown.parse(s, markdown_text) do
          {:ok, target_doc} ->
            case Transform.diff(doc, target_doc) do
              {:ok, tr} ->
                {:ok, tr, %{step_count: length(Transform.steps(tr))}}

              {:error, reason} ->
                {:error, reason}
            end

          {:error, reason} ->
            {:error, reason}
        end
      end)
    end
  end

  @doc "Returns the legacy v0 JSON payload used in the Schema Migration lab."
  def legacy_v0_doc, do: @legacy_v0_doc

  @doc """
  Runs a real `ProsemirrorEx.Migration` upcaster pipeline on legacy v0 JSON,
  validates against `Tiptap.full_schema()`, and appends the migrated blocks live.
  """
  def migrate_legacy_doc(room_id) do
    s = schema()

    steps = [
      Migration.rename_node("callout", "blockquote"),
      Migration.rename_mark("strike_through", "strike"),
      Migration.set_default_attr("heading", "level", 2),
      Migration.remove_node("tracking_pixel")
    ]

    with {:ok, migrated_doc} <- Migration.migrate(@legacy_v0_doc, steps, s),
         {:ok, pid} <- ensure_room(room_id) do
      Server.transform(pid, "server:migration", fn doc, _ctx ->
        tr =
          Enum.reduce(migrated_doc.content.content, Transform.new(doc), fn block, acc ->
            Transform.insert(acc, acc.doc.content.size, block)
          end)

        {:ok, tr,
         %{
           migrated_json: Node.to_json(migrated_doc),
           step_count: length(Transform.steps(tr))
         }}
      end)
    end
  end

  @doc """
  Fires rapid concurrent human edits (Alice & Bob) at the top of the document
  to prove race-free OT convergence during live AI streaming.
  """
  def fire_human_chaos!(room_id) do
    with {:ok, pid} <- ensure_room(room_id) do
      edits = [
        {"alice", " [Alice live edit]"},
        {"bob", " [Bob live edit]"}
      ]

      Enum.each(edits, fn {author, suffix} ->
        Server.transform(pid, author, fn doc, %{schema: s} ->
          first = Node.child(doc, 0)
          insert_pos = 1 + first.content.size
          tr = Transform.new(doc) |> Transform.insert(insert_pos, Schema.text(s, suffix))
          {:ok, tr}
        end)
      end)

      :ok
    end
  end

  @doc """
  Ensures a trailing empty paragraph exists in the document and returns an inline
  insertion position inside it so `StreamSession.start/4` always has a clean slot.
  """
  def prepare_ai_slot(room_id) do
    with {:ok, pid} <- ensure_room(room_id) do
      case Server.transform(pid, "ai-coauthor", fn doc, %{schema: s} ->
             p = Schema.node(s, "paragraph", nil, Fragment.empty())
             end_pos = doc.content.size
             tr = Transform.new(doc) |> Transform.insert(end_pos, p)
             # Inside the newly inserted empty paragraph: end_pos + 1
             {:ok, tr, %{insert_pos: end_pos + 1}}
           end) do
        {:ok, _version, %{insert_pos: insert_pos}} -> {:ok, pid, insert_pos}
        {:error, reason} -> {:error, reason}
      end
    end
  end
end
