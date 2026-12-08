defmodule CollabDemo.StudioTest do
  use ExUnit.Case, async: false

  alias CollabDemo.{AiCoauthor, EtsStore, Studio}
  alias ProsemirrorEx.Authority.Server
  alias ProsemirrorEx.HTML
  alias ProsemirrorEx.Model.Node

  setup do
    # Terminate any active AI tasks and reset rooms cleanly for deterministic assertions
    for pid <- Task.Supervisor.children(CollabDemo.AiTaskSupervisor) do
      Task.Supervisor.terminate_child(CollabDemo.AiTaskSupervisor, pid)
    end

    for room <- Studio.rooms() do
      case Registry.lookup(CollabDemo.RoomRegistry, room.id) do
        [{pid, _}] ->
          ref = Process.monitor(pid)
          DynamicSupervisor.terminate_child(CollabDemo.RoomSupervisor, pid)

          receive do
            {:DOWN, ^ref, :process, ^pid, _} -> :ok
          after
            1_000 -> :ok
          end

        [] ->
          :ok
      end

      EtsStore.clear(room.id)
    end

    :ok
  end

  describe "EtsStore & OTP crash recovery" do
    test "kill_and_recover!/1 kills Authority PID and hydrates identical doc & version from ETS" do
      {:ok, doc0, 0, pid0} = Studio.get_state("v1-launch-spec")
      assert Node.validate(doc0) == {:ok, doc0}

      {:ok, 1} = Studio.apply_table_op("v1-launch-spec", :add_row)
      {:ok, doc_before, 1, ^pid0} = Studio.get_state("v1-launch-spec")

      {:ok, %{old_pid: ^pid0, new_pid: pid1, version: 1, doc: doc_after}} =
        Studio.kill_and_recover!("v1-launch-spec")

      assert pid1 != pid0
      assert Process.alive?(pid1)
      refute Process.alive?(pid0)
      assert Node.eq(doc_before, doc_after)
      assert Server.get_version(pid1) == 1
    end
  end

  describe "Server superpowers" do
    test "apply_table_op/2 executes add_row, add_col, toggle_header, and fix_tables" do
      assert {:ok, v1} = Studio.apply_table_op("v1-launch-spec", :add_row)
      assert v1 >= 1
      assert {:ok, v2} = Studio.apply_table_op("v1-launch-spec", :add_col)
      assert v2 > v1
      assert {:ok, v3} = Studio.apply_table_op("v1-launch-spec", :toggle_header)
      assert v3 > v2
      assert {:ok, _v4} = Studio.apply_table_op("v1-launch-spec", :fix_tables)
    end

    test "search_replace_all/4 replaces matches across mark boundaries" do
      {:ok, _v, %{replaced: count}} =
        Studio.search_replace_all("v1-launch-spec", "Alice", "Alice-v1")

      assert count >= 1
      {:ok, doc, _v, _pid} = Studio.get_state("v1-launch-spec")
      assert Node.text_content(doc) =~ "Alice-v1"
    end

    test "inject_xss_payload/1 strips script, onerror, and javascript: href" do
      {:ok, _v, %{sanitized_html: sanitized}} = Studio.inject_xss_payload("v1-launch-spec")

      refute sanitized =~ "<script"
      refute sanitized =~ "onerror"
      refute sanitized =~ "javascript:"
      assert sanitized =~ "https://hexdocs.pm/prosemirror_ex"

      {:ok, doc, _v, _pid} = Studio.get_state("v1-launch-spec")
      full_html = HTML.to_html(doc)
      refute full_html =~ "<script"
      refute full_html =~ "onerror"
    end

    test "apply_markdown_diff/2 computes minimal steps from GFM Markdown" do
      md = """
      # Diff Updated Title

      - [x] Shipped v1.0
      - [ ] Next milestone

      | A | B |
      | --- | --- |
      | 1 | 2 |
      """

      {:ok, version, %{step_count: count}} = Studio.apply_markdown_diff("migration-lab", md)
      assert version >= 1
      assert count >= 1

      {:ok, doc, ^version, _pid} = Studio.get_state("migration-lab")
      assert Node.text_content(doc) =~ "Diff Updated Title"
      assert Node.text_content(doc) =~ "Shipped v1.0"
    end

    test "migrate_legacy_doc/1 upcasts callout, strike_through, heading level, and strips tracking_pixel" do
      {:ok, _version, %{migrated_json: migrated_json}} =
        Studio.migrate_legacy_doc("migration-lab")

      types = Enum.map(migrated_json["content"], & &1["type"])
      assert types == ["heading", "blockquote"]
      assert hd(migrated_json["content"])["attrs"]["level"] == 2
    end

    test "server_undo_last/1 inverts the most recent step cleanly" do
      {:ok, doc0, 0, _pid} = Studio.get_state("ai-sandbox")
      :ok = Studio.fire_human_chaos!("ai-sandbox")
      {:ok, doc_after_chaos, v_chaos, _pid} = Studio.get_state("ai-sandbox")
      assert v_chaos == 2
      refute Node.eq(doc0, doc_after_chaos)

      assert {:ok, v_undo} = Studio.server_undo_last("ai-sandbox")
      assert v_undo == 3
      {:ok, doc_undone, 3, _pid} = Studio.get_state("ai-sandbox")
      assert Node.text_content(doc_undone) =~ "[Alice live edit]"
      refute Node.text_content(doc_undone) =~ "[Bob live edit]"
    end
  end

  describe "AiCoauthor StreamSession" do
    test "streams GFM Markdown concurrently with human chaos and promotes into native taskList & table" do
      Phoenix.PubSub.subscribe(CollabDemo.PubSub, Studio.topic("ai-sandbox"))

      {:ok, _task_pid} = AiCoauthor.start_stream("ai-sandbox", chunk_delay_ms: 5)
      :ok = Studio.fire_human_chaos!("ai-sandbox")

      assert_receive {:ai_stream, %{status: :finished, format: :markdown}}, 5_000

      {:ok, doc, _v, _pid} = Studio.get_state("ai-sandbox")
      text = Node.text_content(doc)
      assert text =~ "[Alice live edit]"
      assert text =~ "[Bob live edit]"
      assert text =~ "AI Co-Author Release Audit"

      node_types = Enum.map(doc.content.content, & &1.type.name)
      assert "taskList" in node_types
      assert "table" in node_types
    end

    test "cancel_stream/1 atomically rolls back streamed tokens without losing human edits" do
      Phoenix.PubSub.subscribe(CollabDemo.PubSub, Studio.topic("ai-sandbox"))

      {:ok, task_pid} = AiCoauthor.start_stream("ai-sandbox", chunk_delay_ms: 40)
      assert_receive {:ai_stream, %{status: :streaming, streamed: 1}}, 2_000

      :ok = Studio.fire_human_chaos!("ai-sandbox")
      :ok = AiCoauthor.cancel_stream(task_pid)

      assert_receive {:ai_stream, %{status: :cancelled}}, 2_000

      {:ok, doc, _v, _pid} = Studio.get_state("ai-sandbox")
      text = Node.text_content(doc)
      assert text =~ "[Alice live edit]"
      assert text =~ "[Bob live edit]"
      refute text =~ "Release Audit"
    end
  end
end
