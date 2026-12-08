defmodule ProsemirrorEx.TelemetryTest do
  use ExUnit.Case, async: false

  import ProsemirrorEx.TestHelpers

  alias ProsemirrorEx.{Authority, Telemetry}
  alias ProsemirrorEx.Authority.Server
  alias ProsemirrorEx.Model.{Fragment, Schema, Slice}
  alias ProsemirrorEx.Transform
  alias ProsemirrorEx.Transform.{ReplaceStep, Step}

  setup do
    handler_id = "telemetry-test-#{System.unique_integer([:positive])}"
    parent = self()

    events = [
      [:prosemirror_ex, :test, :point],
      [:prosemirror_ex, :test, :span, :start],
      [:prosemirror_ex, :test, :span, :stop],
      [:prosemirror_ex, :test, :span, :exception],
      [:prosemirror_ex, :authority, :receive_steps],
      [:prosemirror_ex, :authority, :steps_since],
      [:prosemirror_ex, :authority_server, :receive_steps, :start],
      [:prosemirror_ex, :authority_server, :receive_steps, :stop],
      [:prosemirror_ex, :authority_server, :receive_steps, :exception],
      [:prosemirror_ex, :authority_server, :get_doc, :start],
      [:prosemirror_ex, :authority_server, :get_doc, :stop],
      [:prosemirror_ex, :authority_server, :steps_since, :start],
      [:prosemirror_ex, :authority_server, :steps_since, :stop],
      [:prosemirror_ex, :authority_server, :transform, :start],
      [:prosemirror_ex, :authority_server, :transform, :stop],
      [:prosemirror_ex, :transform, :step]
    ]

    :telemetry.attach_many(
      handler_id,
      events,
      &__MODULE__.handle_event/4,
      parent
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  def handle_event(event, measurements, metadata, target) do
    send(target, {:telemetry_event, event, measurements, metadata})
  end

  defp make_insert_step(schema, text_str, pos) do
    text_node = Schema.text(schema, text_str)
    slice = Slice.new(Fragment.from(text_node), 0, 0)
    ReplaceStep.new(pos, pos, slice)
  end

  describe "Telemetry wrapper" do
    test "enabled?/0 is true when :telemetry is started and execute/3 delivers events" do
      assert Telemetry.enabled?() == true
      assert :persistent_term.get(:telemetry, nil) != nil

      assert :ok =
               Telemetry.execute(
                 [:prosemirror_ex, :test, :point],
                 %{count: 1},
                 %{tag: "ok"}
               )

      assert_receive {:telemetry_event, [:prosemirror_ex, :test, :point], %{count: 1},
                      %{tag: "ok"}}
    end

    test "span/3 emits :start and :stop with merged metadata, system_time, and matching :telemetry_span_context" do
      result =
        Telemetry.span([:prosemirror_ex, :test, :span], %{op: :work}, fn ->
          {:done, %{status: :ok}}
        end)

      assert result == :done

      assert_receive {:telemetry_event, [:prosemirror_ex, :test, :span, :start],
                      %{monotonic_time: mt, system_time: st},
                      %{op: :work, telemetry_span_context: ctx}}

      assert is_integer(mt)
      assert is_integer(st) and st > 0
      assert is_reference(ctx)

      assert_receive {:telemetry_event, [:prosemirror_ex, :test, :span, :stop],
                      %{duration: dur, monotonic_time: _},
                      %{op: :work, status: :ok, telemetry_span_context: ^ctx}}

      assert is_integer(dur) and dur >= 0
    end

    test "span/3 emits :exception with matching :telemetry_span_context and reraises on error" do
      assert_raise RuntimeError, "boom", fn ->
        Telemetry.span([:prosemirror_ex, :test, :span], %{op: :fail}, fn ->
          raise "boom"
        end)
      end

      assert_receive {:telemetry_event, [:prosemirror_ex, :test, :span, :start], _,
                      %{op: :fail, telemetry_span_context: ctx}}

      assert is_reference(ctx)

      assert_receive {:telemetry_event, [:prosemirror_ex, :test, :span, :exception],
                      %{duration: _},
                      %{
                        op: :fail,
                        kind: :error,
                        reason: %RuntimeError{message: "boom"},
                        telemetry_span_context: ^ctx
                      }}
    end

    test "enabled?/0 short-circuits without hitting :code_server when :telemetry is stopped" do
      assert Telemetry.enabled?() == true

      # Stop :telemetry temporarily to verify enabled?/0 checks telemetry_started?() first
      # without making any calls to :code_server
      Application.stop(:telemetry)

      on_exit(fn ->
        Application.ensure_all_started(:telemetry)
      end)

      code_server_pid = Process.whereis(:code_server)
      {:message_queue_len, _} = Process.info(code_server_pid, :message_queue_len)

      :erlang.trace(self(), true, [:send])

      try do
        assert Telemetry.enabled?() == false
        assert Telemetry.enabled_module() == :disabled
        assert :ok = Telemetry.execute([:prosemirror_ex, :test, :point], %{count: 1}, %{})
        assert :ok = Telemetry.span([:prosemirror_ex, :test, :span], %{}, fn -> {:ok, %{}} end)
      after
        :erlang.trace(self(), false, [:send])
      end

      # Ensure no message was sent to :code_server during the disabled fast-path calls
      refute_received {:trace, _, :send, _, :code_server}
      refute_received {:trace, _, :send, _, ^code_server_pid}

      Application.ensure_all_started(:telemetry)
      assert Telemetry.enabled?() == true
      assert Telemetry.enabled_module() == {:ok, :telemetry}
    end
  end

  describe "Authority & Transform instrumentation" do
    test "Authority.receive_steps/4 and steps_since/2 emit structured telemetry" do
      schema = test_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth = Authority.new(schema, doc_node)
      step = make_insert_step(schema, "!", 6)

      assert {:ok, auth2} = Authority.receive_steps(auth, "c1", 0, [step])

      assert_receive {:telemetry_event, [:prosemirror_ex, :authority, :receive_steps],
                      %{duration: _, step_count: 1}, %{client_id: "c1", version: 1, status: :ok}}

      assert {:error, :version_mismatch} = Authority.receive_steps(auth2, "c2", 0, [step])

      assert_receive {:telemetry_event, [:prosemirror_ex, :authority, :receive_steps],
                      %{duration: _, step_count: 1},
                      %{client_id: "c2", version: 1, status: :error, reason: :version_mismatch}}

      assert {:ok, [_], ["c1"]} = Authority.steps_since(auth2, 0)

      assert_receive {:telemetry_event, [:prosemirror_ex, :authority, :steps_since],
                      %{duration: _, step_count: 1}, %{since: 0, status: :ok}}

      assert {:error, :invalid_version} = Authority.steps_since(auth2, -1)

      assert_receive {:telemetry_event, [:prosemirror_ex, :authority, :steps_since],
                      %{duration: _, step_count: 0},
                      %{since: -1, status: :error, reason: :invalid_version}}
    end

    test "Authority.Server operations emit span events with status and error metadata" do
      schema = test_schema()
      {doc_node, _} = doc([p(["hello"])])
      server = start_supervised!({Server, schema: schema, doc: doc_node})
      step_json = Step.to_json(make_insert_step(schema, "!", 6))

      assert {:ok, 1} = Server.receive_steps(server, "c1", 0, [step_json])

      assert_receive {:telemetry_event,
                      [:prosemirror_ex, :authority_server, :receive_steps, :start], _,
                      %{client_id: "c1", version: 0}}

      assert_receive {:telemetry_event,
                      [:prosemirror_ex, :authority_server, :receive_steps, :stop], %{duration: _},
                      %{client_id: "c1", status: :ok, version: 1, step_count: 1}}

      assert {:error, :version_mismatch} = Server.receive_steps(server, "c2", 0, [step_json])

      assert_receive {:telemetry_event,
                      [:prosemirror_ex, :authority_server, :receive_steps, :stop], %{duration: _},
                      %{client_id: "c2", status: :error, reason: :version_mismatch}}

      assert {_doc, 1} = Server.get_doc(server)

      assert_receive {:telemetry_event, [:prosemirror_ex, :authority_server, :get_doc, :stop], _,
                      %{status: :ok, version: 1}}

      assert {:ok, [^step_json], ["c1"]} = Server.steps_since(server, 0)

      assert_receive {:telemetry_event, [:prosemirror_ex, :authority_server, :steps_since, :stop],
                      _, %{since: 0, status: :ok, step_count: 1}}

      assert {:ok, 2} =
               Server.transform(server, "srv", fn d ->
                 Transform.new(d) |> Transform.insert(7, Schema.text(schema, "?"))
               end)

      assert_receive {:telemetry_event, [:prosemirror_ex, :authority_server, :transform, :stop],
                      _, %{client_id: "srv", status: :ok, version: 2, step_count: 1}}
    end

    test "Transform.maybe_step/2 emits [:prosemirror_ex, :transform, :step]" do
      schema = test_schema()
      {doc_node, _} = doc([p(["hello"])])
      tr = Transform.new(doc_node)

      good_step = make_insert_step(schema, "!", 6)
      {tr2, res1} = Transform.maybe_step(tr, good_step)
      assert res1.failed == nil

      assert_receive {:telemetry_event, [:prosemirror_ex, :transform, :step], %{duration: _},
                      %{step_type: ReplaceStep, status: :ok}}

      bad_step = ReplaceStep.new(999, 999, Slice.empty())
      {_tr3, res2} = Transform.maybe_step(tr2, bad_step)
      assert res2.failed != nil

      assert_receive {:telemetry_event, [:prosemirror_ex, :transform, :step], %{duration: _},
                      %{step_type: ReplaceStep, status: :error, reason: _}}
    end
  end
end
