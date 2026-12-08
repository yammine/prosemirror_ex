defmodule CollabDemoWeb.StudioLive do
  use CollabDemoWeb, :live_view

  alias CollabDemo.{AiCoauthor, EtsStore, Studio}
  alias ProsemirrorEx.{Changeset, Extract, HTML, Markdown, Text}
  alias ProsemirrorEx.Model.Node
  alias ProsemirrorEx.Transform.Step

  @default_room "v1-launch-spec"

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       rooms: Studio.rooms(),
       room_id: nil,
       subscribed_topic: nil,
       schema: Studio.schema(),
       schema_fingerprint: Studio.schema_fingerprint(),
       doc: nil,
       version: 0,
       authority_pid: nil,
       recovered_flash: false,
       ets_stats: %{snapshot_version: 0, persisted_version: 0, tail_steps: 0, has_snapshot: false},
       stats: %{words: 0, chars: 0, reading_time_minutes: 1},
       toc: [],
       sections: [],
       links: [],
       valid_doc?: true,
       html_source: "",
       markdown_draft: "",
       markdown_dirty: false,
       last_diff_steps: nil,
       active_tab: "ot",
       step_log: [],
       changeset: nil,
       changes_summary: [],
       ai_status: :idle,
       ai_progress: {0, 0},
       ai_task_pid: nil,
       search_query: "ProsemirrorEx",
       search_replacement: "ProsemirrorEx v1.0",
       last_xss: nil,
       last_migration: nil,
       banner: nil
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    requested = Map.get(params, "room_id", @default_room)
    room_id = if Studio.valid_room?(requested), do: requested, else: @default_room

    if room_id == socket.assigns.room_id and socket.assigns.doc != nil do
      {:noreply, socket}
    else
      socket = switch_room_subscription(socket, room_id)
      {:ok, doc, version, pid} = Studio.get_state(room_id)

      {:noreply,
       socket
       |> assign(
         room_id: room_id,
         authority_pid: inspect(pid),
         recovered_flash: false,
         step_log: [],
         changeset: Changeset.create(doc),
         changes_summary: [],
         markdown_dirty: false,
         last_diff_steps: nil,
         last_xss: nil,
         last_migration: nil,
         ai_status: :idle,
         ai_progress: {0, 0},
         ai_task_pid: nil,
         banner: nil
       )
       |> sync_doc_assigns(doc, version, force_markdown: true)}
    end
  end

  @impl true
  def handle_event("select_tab", %{"tab" => tab}, socket)
      when tab in ["ot", "heex", "markdown", "extract"] do
    {:noreply, assign(socket, :active_tab, tab)}
  end

  def handle_event("switch_room", %{"room" => room_id}, socket) do
    if Studio.valid_room?(room_id) do
      {:noreply, push_patch(socket, to: ~p"/rooms/#{room_id}")}
    else
      {:noreply, socket}
    end
  end

  def handle_event("start_ai", _params, socket) do
    case AiCoauthor.start_stream(socket.assigns.room_id) do
      {:ok, task_pid} ->
        {:noreply,
         assign(socket,
           ai_status: :streaming,
           ai_task_pid: task_pid,
           banner:
             {:info,
              "AI Co-Author streaming via StreamSession — try typing or clicking Human Chaos right now!"}
         )}

      {:error, reason} ->
        {:noreply, assign(socket, banner: {:error, "AI stream failed: #{inspect(reason)}"})}
    end
  end

  def handle_event("cancel_ai", _params, socket) do
    AiCoauthor.cancel_stream(socket.assigns.ai_task_pid)

    {:noreply,
     assign(socket,
       banner: {:info, "Sent atomic cancel signal to StreamSession.cancel/1..."}
     )}
  end

  def handle_event("human_chaos", _params, socket) do
    :ok = Studio.fire_human_chaos!(socket.assigns.room_id)

    {:noreply,
     assign(socket,
       banner:
         {:success,
          "Fired concurrent Alice & Bob edits at the top of the document — OT rebased cleanly!"}
     )}
  end

  def handle_event("table_op", %{"op" => op_str}, socket) do
    op =
      case op_str do
        "add_row" -> :add_row
        "add_col" -> :add_col
        "toggle_header" -> :toggle_header
        "fix_tables" -> :fix_tables
        _ -> nil
      end

    if op do
      case Studio.apply_table_op(socket.assigns.room_id, op) do
        {:ok, version} ->
          {:noreply,
           assign(socket,
             banner: {:success, "Server Tables.#{op}/2 committed atomically at v#{version}."}
           )}

        {:error, reason} ->
          {:noreply, assign(socket, banner: {:error, "Table op error: #{inspect(reason)}"})}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("search_replace", %{"query" => query, "replacement" => replacement}, socket) do
    socket = assign(socket, search_query: query, search_replacement: replacement)

    case Studio.search_replace_all(socket.assigns.room_id, query, replacement,
           case_sensitive: false
         ) do
      {:ok, version, %{replaced: 0}} ->
        {:noreply,
         assign(socket,
           banner: {:info, "Search.replace_all/4 found 0 matches for \"#{query}\" (v#{version})."}
         )}

      {:ok, version, %{replaced: count}} ->
        {:noreply,
         assign(socket,
           banner:
             {:success,
              "Search.replace_all/4 replaced #{count} match(es) across mark boundaries at v#{version}."}
         )}

      {:error, :empty_query} ->
        {:noreply, assign(socket, banner: {:error, "Enter a search query first."})}

      {:error, reason} ->
        {:noreply, assign(socket, banner: {:error, "Search error: #{inspect(reason)}"})}
    end
  end

  def handle_event("kill_authority", _params, socket) do
    case Studio.kill_and_recover!(socket.assigns.room_id) do
      {:ok, %{old_pid: old_pid, new_pid: new_pid, version: version, doc: doc}} ->
        {:noreply,
         socket
         |> assign(
           authority_pid: inspect(new_pid),
           recovered_flash: true,
           banner:
             {:success,
              "Killed Authority #{inspect(old_pid)} — OTP recovered fresh #{inspect(new_pid)} at v#{version} from ETS with zero lost edits!"}
         )
         |> sync_doc_assigns(doc, version)}

      {:error, reason} ->
        {:noreply, assign(socket, banner: {:error, "Recovery failed: #{inspect(reason)}"})}
    end
  end

  def handle_event("server_undo", _params, socket) do
    case Studio.server_undo_last(socket.assigns.room_id) do
      {:ok, version} ->
        {:noreply,
         assign(socket,
           banner:
             {:success,
              "Server inverted and rolled back the last step cleanly (now v#{version})."}
         )}

      {:error, reason} ->
        {:noreply, assign(socket, banner: {:error, "Server undo skipped: #{inspect(reason)}"})}
    end
  end

  def handle_event("launch_xss", _params, socket) do
    case Studio.inject_xss_payload(socket.assigns.room_id) do
      {:ok, version, %{raw_html: raw, sanitized_html: sanitized}} ->
        {:noreply,
         assign(socket,
           active_tab: "heex",
           last_xss: %{raw: raw, sanitized: sanitized, version: version},
           banner:
             {:success,
              "XSS Shield neutralized <script>, onerror, and javascript: URLs via HTML.parse/2 at v#{version}."}
         )}

      {:error, reason} ->
        {:noreply, assign(socket, banner: {:error, "XSS audit failed: #{inspect(reason)}"})}
    end
  end

  def handle_event("markdown_change", %{"markdown" => md}, socket) do
    {:noreply, assign(socket, markdown_draft: md, markdown_dirty: true)}
  end

  def handle_event("reset_markdown", _params, socket) do
    md = Markdown.to_markdown(socket.assigns.doc, schema: socket.assigns.schema)
    {:noreply, assign(socket, markdown_draft: md, markdown_dirty: false)}
  end

  def handle_event("apply_markdown_diff", %{"markdown" => md}, socket) do
    case Studio.apply_markdown_diff(socket.assigns.room_id, md) do
      {:ok, version, %{step_count: count}} ->
        {:noreply,
         assign(socket,
           markdown_dirty: false,
           last_diff_steps: count,
           banner:
             {:success,
              "Transform.diff/2 computed #{count} minimal OT step(s) from GFM Markdown and synced live at v#{version}."}
         )}

      {:error, reason} ->
        {:noreply, assign(socket, banner: {:error, "Markdown diff error: #{inspect(reason)}"})}
    end
  end

  def handle_event("migrate_legacy", _params, socket) do
    case Studio.migrate_legacy_doc(socket.assigns.room_id) do
      {:ok, version, %{migrated_json: migrated_json, step_count: count}} ->
        {:noreply,
         assign(socket,
           active_tab: "extract",
           last_migration: %{
             version: version,
             step_count: count,
             migrated_json: JSON.encode!(migrated_json)
           },
           banner:
             {:success,
              "Migration.migrate/3 upcasted legacy v0 JSON (callout -> blockquote, strike_through -> strike, stripped tracking_pixel) at v#{version}."}
         )}

      {:error, reason} ->
        {:noreply, assign(socket, banner: {:error, "Migration failed: #{inspect(reason)}"})}
    end
  end

  def handle_event("dismiss_banner", _params, socket) do
    {:noreply, assign(socket, banner: nil)}
  end

  @impl true
  def handle_info(
        {:authority_update, %{version: version, steps: steps, client_ids: cids}},
        socket
      ) do
    {:ok, doc, live_version, pid} = Studio.get_state(socket.assigns.room_id)
    schema = socket.assigns.schema

    new_entries =
      steps
      |> Enum.zip(cids)
      |> Enum.with_index(version - length(steps) + 1)
      |> Enum.map(fn {{step_json, cid}, v} ->
        %{
          version: v,
          client_id: format_client_id(cid),
          step_type: Map.get(step_json, "stepType", "step"),
          json: JSON.encode!(step_json)
        }
      end)
      |> Enum.reverse()

    step_log = Enum.take(new_entries ++ socket.assigns.step_log, 16)

    {next_cs, changes_summary} =
      advance_changeset(socket.assigns.changeset, doc, schema, steps, cids)

    {:noreply,
     socket
     |> assign(
       authority_pid: inspect(pid),
       step_log: step_log,
       changeset: next_cs,
       changes_summary: changes_summary
     )
     |> sync_doc_assigns(doc, live_version)}
  end

  def handle_info({:ai_stream, %{status: :streaming, streamed: s, total: t}}, socket) do
    {:noreply, assign(socket, ai_status: :streaming, ai_progress: {s, t})}
  end

  def handle_info({:ai_stream, %{status: :finished, total: t, version: v}}, socket) do
    {:noreply,
     assign(socket,
       ai_status: :idle,
       ai_progress: {t, t},
       ai_task_pid: nil,
       banner:
         {:success,
          "AI Co-Author finished (#{t} chunks) and promoted raw Markdown into native heading, task list & table at v#{v}!"}
     )}
  end

  def handle_info({:ai_stream, %{status: :cancelled, version: v}}, socket) do
    {:noreply,
     assign(socket,
       ai_status: :idle,
       ai_progress: {0, 0},
       ai_task_pid: nil,
       banner:
         {:info,
          "StreamSession.cancel/1 rolled back the AI insertion cleanly in 1 atomic step (now v#{v}) — human edits intact!"}
     )}
  end

  def handle_info({:ai_stream, %{status: :error, reason: reason}}, socket) do
    {:noreply,
     assign(socket,
       ai_status: :idle,
       ai_task_pid: nil,
       banner: {:error, "AI Co-Author error: #{reason}"}
     )}
  end

  def handle_info({:studio_event, %{type: :authority_recovered, new_pid: new_pid}}, socket) do
    {:ok, doc, version, _pid} = Studio.get_state(socket.assigns.room_id)

    {:noreply,
     socket
     |> assign(authority_pid: new_pid, recovered_flash: true)
     |> sync_doc_assigns(doc, version)}
  end

  def handle_info(_other, socket), do: {:noreply, socket}

  defp switch_room_subscription(socket, new_room_id) do
    new_topic = Studio.topic(new_room_id)

    if connected?(socket) do
      if old = socket.assigns.subscribed_topic do
        Phoenix.PubSub.unsubscribe(CollabDemo.PubSub, old)
      end

      Phoenix.PubSub.subscribe(CollabDemo.PubSub, new_topic)
    end

    assign(socket, subscribed_topic: new_topic)
  end

  defp sync_doc_assigns(socket, doc, version, opts \\ []) do
    schema = socket.assigns.schema
    force_md? = Keyword.get(opts, :force_markdown, false)

    md =
      if force_md? or not socket.assigns.markdown_dirty do
        Markdown.to_markdown(doc, schema: schema)
      else
        socket.assigns.markdown_draft
      end

    assign(socket,
      doc: doc,
      version: version,
      ets_stats: EtsStore.stats(socket.assigns.room_id),
      stats: Text.stats(doc),
      toc: Extract.toc(doc),
      sections: Extract.sections(doc, max_chars: 260),
      links: Extract.links(doc),
      valid_doc?: match?({:ok, _}, Node.validate(doc)),
      html_source: HTML.to_html(doc),
      markdown_draft: md
    )
  end

  defp advance_changeset(nil, doc, _schema, _steps, _cids) do
    {Changeset.create(doc), []}
  end

  defp advance_changeset(cs, new_doc, schema, steps_json, cids) do
    maps =
      Enum.map(steps_json, fn sj ->
        sj |> then(&Step.from_json(schema, &1)) |> Step.step_map()
      end)

    step_data = Enum.map(cids, &format_client_id/1)

    next_cs = Changeset.add_steps(cs, new_doc, maps, step_data)

    summary =
      next_cs.changes
      |> Enum.take(12)
      |> Enum.map(fn change ->
        inserted_authors =
          change.inserted
          |> Enum.map(& &1.data)
          |> Enum.uniq()

        deleted_authors =
          change.deleted
          |> Enum.map(& &1.data)
          |> Enum.uniq()

        %{
          from_b: change.from_b,
          to_b: change.to_b,
          inserted_len: change.to_b - change.from_b,
          deleted_len: change.to_a - change.from_a,
          authors: Enum.uniq(inserted_authors ++ deleted_authors)
        }
      end)

    {next_cs, summary}
  rescue
    _ -> {Changeset.create(new_doc), []}
  end

  defp format_client_id(cid) when is_binary(cid), do: cid
  defp format_client_id(cid), do: inspect(cid)

  defp author_badge_class("alice" <> _), do: "badge badge-alice"
  defp author_badge_class("bob" <> _), do: "badge badge-bob"
  defp author_badge_class("ai-" <> _), do: "badge badge-ai"
  defp author_badge_class("server:" <> _), do: "badge badge-server"
  defp author_badge_class(_), do: "badge badge-neutral"

  defp short_fp(fp) when is_binary(fp), do: String.slice(fp, 0, 12)
  defp short_fp(_), do: ""

  @impl true
  def render(assigns) do
    ~H"""
    <div class="studio-shell">
      <header class="studio-header">
        <div class="brand-group">
          <div class="brand-logo" aria-hidden="true">
            <svg viewBox="0 0 28 28" width="24" height="24" fill="none">
              <rect x="2" y="2" width="24" height="24" rx="7" fill="url(#pmg)" />
              <path d="M8.5 19.5V8.5h5.2a3.3 3.3 0 0 1 0 6.6H8.5" stroke="#fff" stroke-width="2.3" stroke-linecap="round" stroke-linejoin="round" />
              <circle cx="19.5" cy="18.5" r="2.2" fill="#a5f3fc" />
              <defs>
                <linearGradient id="pmg" x1="2" y1="2" x2="26" y2="26" gradientUnits="userSpaceOnUse">
                  <stop stop-color="#4f46e5" />
                  <stop offset="1" stop-color="#0ea5e9" />
                </linearGradient>
              </defs>
            </svg>
          </div>
          <div>
            <div class="brand-title-row">
              <h1>ProsemirrorEx Studio</h1>
              <span class="pill pill-version">v1.0.0</span>
              <span class="pill pill-zero">0 Runtime Deps</span>
            </div>
            <p class="brand-subtitle">
              Full-stack Elixir ProseMirror + Tiptap OT Authority, Race-Free AI Streaming, HEEx XSS Shield &amp; GFM Diff
            </p>
          </div>
        </div>

        <nav class="room-switcher" aria-label="Studio Rooms">
          <button
            :for={room <- @rooms}
            type="button"
            phx-click="switch_room"
            phx-value-room={room.id}
            class={["room-pill", @room_id == room.id && "active"]}
          >
            <span class="room-pill-label">{room.label}</span>
          </button>
        </nav>

        <div class="telemetry-strip">
          <div class="metric-chip" title="Current OT Authority version">
            <span class="metric-label">Version</span>
            <span class="metric-value" data-testid="authority-version">v{@version}</span>
          </div>
          <div class="metric-chip" title={"Deterministic Schema.fingerprint/1 SHA-256: #{@schema_fingerprint}"}>
            <span class="metric-label">Schema SHA-256</span>
            <code class="metric-value" data-testid="schema-fingerprint">{short_fp(@schema_fingerprint)}</code>
          </div>
          <div
            class={["metric-chip", @recovered_flash && "metric-chip-recovered"]}
            title="Live GenServer PID for this room's Authority.Server"
          >
            <span class="metric-label">Authority PID</span>
            <code class="metric-value" data-testid="authority-pid">{@authority_pid}</code>
          </div>
          <div class="metric-chip" title="CollabDemo.EtsStore persistence state">
            <span class="metric-label">ETS Store</span>
            <span class="metric-value">snap v{@ets_stats.snapshot_version} · +{@ets_stats.tail_steps}</span>
          </div>
          <div class="metric-chip" title="Live ProsemirrorEx.Text.stats/1">
            <span class="metric-label">Text Stats</span>
            <span class="metric-value">{@stats.words}w · {@stats.chars}c</span>
          </div>
        </div>
      </header>

      <section class="action-ribbon" aria-label="Server Superpowers">
        <div class="action-group">
          <span class="group-label">AI &amp; OT</span>
          <button
            type="button"
            class="btn btn-primary"
            phx-click="start_ai"
            disabled={@ai_status == :streaming}
            data-testid="btn-stream-ai"
          >
            <%= if @ai_status == :streaming do %>
              Streaming AI ({elem(@ai_progress, 0)}/{elem(@ai_progress, 1)})...
            <% else %>
              Stream AI Co-Author
            <% end %>
          </button>
          <button
            type="button"
            class="btn btn-secondary"
            phx-click="human_chaos"
            data-testid="btn-human-chaos"
          >
            Human Chaos Edit
          </button>
          <button
            type="button"
            class="btn btn-ghost"
            phx-click="cancel_ai"
            disabled={@ai_status != :streaming}
            data-testid="btn-cancel-ai"
          >
            Cancel AI
          </button>
        </div>

        <div class="action-group">
          <span class="group-label">Server Tables</span>
          <button type="button" class="btn btn-secondary" phx-click="table_op" phx-value-op="add_row" data-testid="btn-add-row">
            + Row
          </button>
          <button type="button" class="btn btn-secondary" phx-click="table_op" phx-value-op="add_col" data-testid="btn-add-col">
            + Col
          </button>
          <button type="button" class="btn btn-secondary" phx-click="table_op" phx-value-op="toggle_header">
            Toggle Header
          </button>
          <button type="button" class="btn btn-secondary" phx-click="table_op" phx-value-op="fix_tables">
            Fix Tables
          </button>
        </div>

        <form class="action-group search-form" phx-submit="search_replace">
          <span class="group-label">Search</span>
          <input
            type="text"
            name="query"
            value={@search_query}
            placeholder="Find text..."
            aria-label="Search query"
            class="input-compact"
          />
          <input
            type="text"
            name="replacement"
            value={@search_replacement}
            placeholder="Replace with..."
            aria-label="Replacement text"
            class="input-compact"
          />
          <button type="submit" class="btn btn-secondary" data-testid="btn-search-replace">
            Replace All
          </button>
        </form>

        <div class="action-group action-group-end">
          <button
            type="button"
            class="btn btn-danger"
            phx-click="kill_authority"
            data-testid="btn-kill-authority"
            title="Kills the Authority.Server process with Process.exit(:kill) to prove ETS crash recovery"
          >
            Kill Authority PID
          </button>
        </div>
      </section>

      <div :if={@banner} class={["status-banner", "banner-#{elem(@banner, 0)}"]} data-testid="studio-banner">
        <span>{elem(@banner, 1)}</span>
        <button type="button" class="banner-close" phx-click="dismiss_banner" aria-label="Dismiss">
          &times;
        </button>
      </div>

      <main class="workspace-grid">
        <section class="editors-column" aria-label="Collaborative Tiptap Editors">
          <div class="editors-pair">
            <div
              id={"editor-wrap-alice-#{@room_id}"}
              class="editor-card"
              phx-hook="TiptapStudioEditor"
              phx-update="ignore"
              data-room={@room_id}
              data-client-prefix="alice"
              data-author-label="Alice"
            >
              <div class="editor-card-header">
                <div class="author-identity">
                  <span class="avatar-dot avatar-alice"></span>
                  <span class="author-name">Alice</span>
                  <span class="status-pill" data-role="status">connecting...</span>
                </div>
                <button type="button" class="btn-offline" data-role="offline-toggle" data-testid="alice-offline-toggle">
                  Go Offline
                </button>
              </div>
              <div class="editor-toolbar" data-role="toolbar">
                <button type="button" data-cmd="bold" title="Bold"><b>B</b></button>
                <button type="button" data-cmd="italic" title="Italic"><i>I</i></button>
                <button type="button" data-cmd="underline" title="Underline"><u>U</u></button>
                <button type="button" data-cmd="strike" title="Strike"><s>S</s></button>
                <button type="button" data-cmd="highlight" title="Highlight">Hi</button>
                <button type="button" data-cmd="code" title="Inline Code">&lt;/&gt;</button>
                <span class="tb-sep"></span>
                <button type="button" data-cmd="h2" title="Heading 2">H2</button>
                <button type="button" data-cmd="bulletList" title="Bullet List">&bull; List</button>
                <button type="button" data-cmd="taskList" title="Task List">&#9745; Task</button>
                <span class="tb-sep"></span>
                <button type="button" data-cmd="undo" title="Undo (Ctrl+Z)">&#8630;</button>
                <button type="button" data-cmd="redo" title="Redo (Ctrl+Shift+Z)">&#8631;</button>
              </div>
              <div class="editor-mount" data-role="editor" data-testid="editor-alice"></div>
            </div>

            <div
              id={"editor-wrap-bob-#{@room_id}"}
              class="editor-card"
              phx-hook="TiptapStudioEditor"
              phx-update="ignore"
              data-room={@room_id}
              data-client-prefix="bob"
              data-author-label="Bob"
            >
              <div class="editor-card-header">
                <div class="author-identity">
                  <span class="avatar-dot avatar-bob"></span>
                  <span class="author-name">Bob</span>
                  <span class="status-pill" data-role="status">connecting...</span>
                </div>
                <button type="button" class="btn-offline" data-role="offline-toggle" data-testid="bob-offline-toggle">
                  Go Offline
                </button>
              </div>
              <div class="editor-toolbar" data-role="toolbar">
                <button type="button" data-cmd="bold" title="Bold"><b>B</b></button>
                <button type="button" data-cmd="italic" title="Italic"><i>I</i></button>
                <button type="button" data-cmd="underline" title="Underline"><u>U</u></button>
                <button type="button" data-cmd="strike" title="Strike"><s>S</s></button>
                <button type="button" data-cmd="highlight" title="Highlight">Hi</button>
                <button type="button" data-cmd="code" title="Inline Code">&lt;/&gt;</button>
                <span class="tb-sep"></span>
                <button type="button" data-cmd="h2" title="Heading 2">H2</button>
                <button type="button" data-cmd="bulletList" title="Bullet List">&bull; List</button>
                <button type="button" data-cmd="taskList" title="Task List">&#9745; Task</button>
                <span class="tb-sep"></span>
                <button type="button" data-cmd="undo" title="Undo (Ctrl+Z)">&#8630;</button>
                <button type="button" data-cmd="redo" title="Redo (Ctrl+Shift+Z)">&#8631;</button>
              </div>
              <div class="editor-mount" data-role="editor" data-testid="editor-bob"></div>
            </div>
          </div>
        </section>

        <aside class="inspector-column" aria-label="LiveView Server Inspector">
          <div class="inspector-tabs" role="tablist">
            <button
              type="button"
              role="tab"
              phx-click="select_tab"
              phx-value-tab="ot"
              class={["tab-btn", @active_tab == "ot" && "active"]}
              data-testid="tab-ot"
            >
              OT Wire &amp; Changeset
            </button>
            <button
              type="button"
              role="tab"
              phx-click="select_tab"
              phx-value-tab="heex"
              class={["tab-btn", @active_tab == "heex" && "active"]}
              data-testid="tab-heex"
            >
              HEEx SSR &amp; XSS
            </button>
            <button
              type="button"
              role="tab"
              phx-click="select_tab"
              phx-value-tab="markdown"
              class={["tab-btn", @active_tab == "markdown" && "active"]}
              data-testid="tab-markdown"
            >
              GFM Markdown
            </button>
            <button
              type="button"
              role="tab"
              phx-click="select_tab"
              phx-value-tab="extract"
              class={["tab-btn", @active_tab == "extract" && "active"]}
              data-testid="tab-extract"
            >
              Outline &amp; Migration
            </button>
          </div>

          <div class="inspector-body">
            <%= case @active_tab do %>
              <% "ot" -> %>
                <div class="panel-section">
                  <div class="panel-header-row">
                    <h3>Changeset Attribution</h3>
                    <button
                      type="button"
                      class="btn btn-xs btn-secondary"
                      phx-click="server_undo"
                      disabled={@version == 0}
                      data-testid="btn-server-undo"
                    >
                      Server Undo Last Step
                    </button>
                  </div>
                  <%= if @changes_summary == [] do %>
                    <p class="empty-hint">
                      Edit in Alice or Bob, or click <strong>Stream AI Co-Author</strong> to inspect live <code>ProsemirrorEx.Changeset</code> author spans.
                    </p>
                  <% else %>
                    <div class="changeset-list">
                      <div :for={ch <- @changes_summary} class="changeset-item">
                        <span class="mono-range">[{ch.from_b}..{ch.to_b}]</span>
                        <span class="delta-pos">+{ch.inserted_len}</span>
                        <span class="delta-neg">-{ch.deleted_len}</span>
                        <span :for={author <- ch.authors} class={author_badge_class(author)}>
                          {author}
                        </span>
                      </div>
                    </div>
                  <% end %>
                </div>

                <div class="panel-section">
                  <div class="panel-header-row">
                    <h3>Live OT Step Wire Log</h3>
                    <span class="muted-count">{length(@step_log)} recent</span>
                  </div>
                  <%= if @step_log == [] do %>
                    <p class="empty-hint">
                      Waiting for OT steps on <code>doc:studio:{@room_id}</code>...
                    </p>
                  <% else %>
                    <div class="step-log" data-testid="ot-step-log">
                      <div :for={entry <- @step_log} class="step-entry">
                        <div class="step-entry-meta">
                          <span class="step-v">v{entry.version}</span>
                          <span class={author_badge_class(entry.client_id)}>{entry.client_id}</span>
                          <code class="step-type">{entry.step_type}</code>
                        </div>
                        <pre class="step-json">{entry.json}</pre>
                      </div>
                    </div>
                  <% end %>
                </div>

              <% "heex" -> %>
                <div class="panel-section">
                  <div class="panel-header-row">
                    <h3>XSS Sanitization Shield</h3>
                    <button
                      type="button"
                      class="btn btn-xs btn-danger"
                      phx-click="launch_xss"
                      data-testid="btn-launch-xss"
                    >
                      Launch XSS Attack
                    </button>
                  </div>
                  <p class="panel-desc">
                    Live server-side rendering via <code>ProsemirrorEx.HTML.to_heex/1</code> (zero external HTML parser deps).
                  </p>
                  <div :if={@last_xss} class="xss-report" data-testid="xss-report">
                    <div class="xss-row">
                      <span class="xss-label xss-bad">Attack Payload:</span>
                      <code>{@last_xss.raw}</code>
                    </div>
                    <div class="xss-row">
                      <span class="xss-label xss-good">Sanitized Output:</span>
                      <code>{@last_xss.sanitized}</code>
                    </div>
                  </div>
                </div>

                <div class="panel-section">
                  <h3>Rendered HEEx Preview</h3>
                  <div class="heex-preview" data-testid="heex-preview">
                    {HTML.to_heex(@doc)}
                  </div>
                </div>

                <div class="panel-section">
                  <h3>Raw HTML Output</h3>
                  <pre class="code-block" data-testid="raw-html-output">{@html_source}</pre>
                </div>

              <% "markdown" -> %>
                <div class="panel-section">
                  <div class="panel-header-row">
                    <h3>GFM Markdown &harr; Transform.diff/2</h3>
                    <span :if={@last_diff_steps != nil} class="pill pill-zero" data-testid="diff-step-count">
                      Last diff: {@last_diff_steps} OT step(s)
                    </span>
                  </div>
                  <p class="panel-desc">
                    Edit GFM Markdown directly (including pipe tables &amp; <code>- [x]</code> task lists). Submitting computes minimal invertible steps via <code>Transform.diff/2</code> and broadcasts live to Alice &amp; Bob.
                  </p>
                  <form phx-submit="apply_markdown_diff" phx-change="markdown_change" class="md-form">
                    <textarea
                      name="markdown"
                      rows="15"
                      class="md-textarea"
                      data-testid="markdown-textarea"
                    >{@markdown_draft}</textarea>
                    <div class="md-actions">
                      <button type="submit" class="btn btn-primary" data-testid="btn-apply-markdown">
                        Apply Minimal Diff
                      </button>
                      <button type="button" class="btn btn-ghost" phx-click="reset_markdown">
                        Sync from Live Doc
                      </button>
                    </div>
                  </form>
                </div>

              <% "extract" -> %>
                <div class="panel-section">
                  <div class="panel-header-row">
                    <h3>Schema Health &amp; Outline</h3>
                    <span class={["pill", if(@valid_doc?, do: "pill-zero", else: "pill-warn")]}>
                      {if @valid_doc?, do: "Node.validate/1: OK", else: "Invalid"}
                    </span>
                  </div>
                  <ul class="toc-list" data-testid="toc-list">
                    <li :for={item <- @toc} class={"toc-item toc-level-#{item.level}"}>
                      <span class="toc-badge">H{item.level}</span>
                      <span>{item.text}</span>
                      <code class="toc-pos">[{item.from}..{item.to}]</code>
                    </li>
                  </ul>
                </div>

                <div class="panel-section">
                  <div class="panel-header-row">
                    <h3>RAG Sections (Extract.sections/2)</h3>
                    <span class="muted-count">{length(@sections)} chunks</span>
                  </div>
                  <div class="rag-list" data-testid="rag-sections">
                    <div :for={sec <- @sections} class="rag-card">
                      <div class="rag-meta">
                        <span class="rag-path">
                          {if sec.path == [], do: "(Document Root)", else: Enum.join(sec.path, " / ")}
                        </span>
                        <code class="mono-range">UTF-16 [{sec.from}..{sec.to}]</code>
                      </div>
                      <p class="rag-text">{sec.text}</p>
                    </div>
                  </div>
                </div>

                <div class="panel-section">
                  <div class="panel-header-row">
                    <h3>Schema Migration Lab</h3>
                    <button
                      type="button"
                      class="btn btn-xs btn-primary"
                      phx-click="migrate_legacy"
                      data-testid="btn-migrate-legacy"
                    >
                      Migrate Legacy v0 JSON
                    </button>
                  </div>
                  <p class="panel-desc">
                    Upcasts deprecated <code>callout</code> &rarr; <code>blockquote</code>, <code>strike_through</code> &rarr; <code>strike</code>, adds default heading <code>level</code>, and strips <code>tracking_pixel</code> via <code>ProsemirrorEx.Migration.migrate/3</code>.
                  </p>
                  <div :if={@last_migration} class="migration-result" data-testid="migration-result">
                    <span class="xss-label xss-good">
                      Migrated &amp; validated at v{@last_migration.version} ({@last_migration.step_count} steps):
                    </span>
                    <pre class="code-block">{@last_migration.migrated_json}</pre>
                  </div>
                </div>
            <% end %>
          </div>
        </aside>
      </main>
    </div>
    """
  end
end
