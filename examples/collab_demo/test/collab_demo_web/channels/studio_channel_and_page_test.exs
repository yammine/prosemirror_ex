defmodule CollabDemoWeb.StudioChannelAndPageTest do
  use ExUnit.Case, async: false

  import Phoenix.ChannelTest
  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, html_response: 2]

  @endpoint CollabDemoWeb.Endpoint

  alias CollabDemo.{EtsStore, Studio}
  alias CollabDemoWeb.{DocChannel, UserSocket}

  setup do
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

  test "GET / renders ProsemirrorEx Studio with Alice & Bob editors, schema fingerprint, and inspector tabs" do
    conn = get(build_conn(), "/")
    html = html_response(conn, 200)

    assert html =~ "ProsemirrorEx Studio"
    assert html =~ "v1.0.0"
    assert html =~ "editor-wrap-alice-v1-launch-spec"
    assert html =~ "editor-wrap-bob-v1-launch-spec"
    assert html =~ String.slice(Studio.schema_fingerprint(), 0, 12)
    assert html =~ "Stream AI Co-Author"
    assert html =~ "Kill Authority PID"
    assert html =~ "/assets/css/app.css"
    assert html =~ "/assets/js/app.js"
  end

  test "GET /rooms/ai-sandbox switches active Studio room" do
    conn = get(build_conn(), "/rooms/ai-sandbox")
    html = html_response(conn, 200)

    assert html =~ "editor-wrap-alice-ai-sandbox"
    assert html =~ "editor-wrap-bob-ai-sandbox"
  end

  test "DocChannel joins doc:studio:v1-launch-spec with full schema fingerprint and rejects unknown studio rooms" do
    {:ok, socket} = connect(UserSocket, %{})

    assert {:ok,
            %{
              "doc" => doc_json,
              "version" => 0,
              "schemaFingerprint" => fp
            }, _socket} = subscribe_and_join(socket, DocChannel, "doc:studio:v1-launch-spec")

    assert fp == Studio.schema_fingerprint()
    assert Enum.any?(doc_json["content"], &(&1["type"] == "table"))
    assert Enum.any?(doc_json["content"], &(&1["type"] == "taskList"))

    assert {:error, %{"reason" => "not_found"}} =
             subscribe_and_join(socket, DocChannel, "doc:studio:does-not-exist")
  end
end
