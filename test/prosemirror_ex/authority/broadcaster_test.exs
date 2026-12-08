defmodule ProsemirrorEx.Authority.BroadcasterTest do
  use ExUnit.Case, async: true

  import ProsemirrorEx.TestHelpers

  alias ProsemirrorEx.Authority.Broadcaster
  alias ProsemirrorEx.Authority.Broadcaster.{PhoenixPubSub, Process}
  alias ProsemirrorEx.Authority.Server
  alias ProsemirrorEx.Model.{Fragment, Schema, Slice}
  alias ProsemirrorEx.Transform.{ReplaceStep, Step}

  defmodule InitlessBroadcaster do
    @behaviour Broadcaster

    @impl true
    def broadcast(opts, payload) do
      send(Keyword.fetch!(opts, :target), {:initless, payload})
      :ok
    end
  end

  defmodule FailingInitBroadcaster do
    @behaviour Broadcaster

    @impl true
    def init(_opts), do: {:error, :cannot_connect}

    @impl true
    def broadcast(_state, _payload), do: :ok
  end

  defmodule ErrorRuntimeBroadcaster do
    @behaviour Broadcaster

    @impl true
    def init(opts), do: {:ok, opts}

    @impl true
    def broadcast(_state, _payload), do: {:error, :network_down}
  end

  defmodule RaisingRuntimeBroadcaster do
    @behaviour Broadcaster

    @impl true
    def init(opts), do: {:ok, opts}

    @impl true
    def broadcast(_state, _payload), do: raise("broadcaster crash")
  end

  defp make_step_json(schema, text, pos) do
    ReplaceStep.new(pos, pos, Slice.new(Fragment.from(Schema.text(schema, text)), 0, 0))
    |> Step.to_json()
  end

  describe "Broadcaster.Process" do
    test "validates options and sends {event, payload}" do
      assert {:error, :missing_target} = Process.init([])
      assert {:error, :invalid_target} = Process.init(target: "bad")
      assert {:error, :invalid_event} = Process.init(target: self(), event: "bad")
      assert {:error, :invalid_broadcaster_opts} = Process.init(:not_a_list)
      assert {:error, :invalid_broadcaster_opts} = Process.init(pid: self())
      assert {:error, :invalid_broadcaster_opts} = Process.init(target: self(), tag: :custom)
      assert {:error, :invalid_broadcaster_opts} = Process.init(target: self(), unknown: true)

      {:ok, state} = Process.init(target: self(), event: :custom_event)
      payload = %{version: 1, steps: [%{}], client_ids: ["c1"]}
      assert :ok = Process.broadcast(state, payload)
      assert_receive {:custom_event, ^payload}

      assert :ok = Process.broadcast([target: self()], payload)
      assert_receive {:authority_update, ^payload}

      assert {:error, :invalid_broadcaster_opts} = Process.broadcast([pid: self()], payload)
    end
  end

  describe "Broadcaster.PhoenixPubSub" do
    test "validates configuration explicitly" do
      assert {:error, :missing_pubsub} = PhoenixPubSub.init(topic: "doc:1")
      assert {:error, :missing_topic} = PhoenixPubSub.init(pubsub: MyPubSub)
      assert {:error, :invalid_topic} = PhoenixPubSub.init(pubsub: MyPubSub, topic: "")
      assert {:error, :invalid_topic} = PhoenixPubSub.init(pubsub: MyPubSub, topic: :atom_topic)

      assert {:error, :invalid_event} =
               PhoenixPubSub.init(pubsub: MyPubSub, topic: "doc:1", event: "bad")

      assert {:error, :invalid_broadcaster_opts} =
               PhoenixPubSub.init(pubsub: MyPubSub, topic: "doc:1", tag: :custom)

      assert {:error, :invalid_broadcaster_opts} =
               PhoenixPubSub.init(pubsub: MyPubSub, topic: "doc:1", unknown_opt: true)

      assert {:error, :invalid_broadcaster_opts} = PhoenixPubSub.init(:invalid)
    end

    test "caches resolved PubSub module in init/1 state without hitting :code_server on broadcast" do
      uniq = System.unique_integer([:positive])
      pubsub = Module.concat([__MODULE__, "CachedPubSub#{uniq}"])
      topic = "doc:cached:#{uniq}"

      start_supervised!({Phoenix.PubSub, name: pubsub})
      assert :ok = Phoenix.PubSub.subscribe(pubsub, topic)

      assert {:ok, state} = PhoenixPubSub.init(pubsub: pubsub, topic: topic)
      assert state.pubsub_mod == Phoenix.PubSub

      payload = %{version: 1, steps: [%{"stepType" => "replace"}], client_ids: ["c1"]}
      assert :ok = PhoenixPubSub.broadcast(state, payload)
      assert_receive {:authority_update, ^payload}
    end

    test "broadcasts via Phoenix.PubSub when configured with Authority.Server" do
      uniq = System.unique_integer([:positive])
      pubsub = Module.concat([__MODULE__, "PubSub#{uniq}"])
      topic = "doc:#{uniq}"

      start_supervised!({Phoenix.PubSub, name: pubsub})
      assert :ok = Phoenix.PubSub.subscribe(pubsub, topic)

      schema = test_schema()
      {doc_node, _} = doc([p(["hello"])])

      server =
        start_supervised!(
          {Server,
           schema: schema,
           doc: doc_node,
           broadcaster: {PhoenixPubSub, pubsub: pubsub, topic: topic, event: :doc_steps}}
        )

      step_json = make_step_json(schema, "!", 6)
      assert {:ok, 1} = Server.receive_steps(server, "c1", 0, [step_json])

      assert_receive {:doc_steps, %{version: 1, steps: [^step_json], client_ids: ["c1"]}}
    end
  end

  describe "Authority.Server broadcaster lifecycle & resilience" do
    test "supports optional init/1 and skips broadcast on empty batch or mismatch" do
      schema = test_schema()
      {doc_node, _} = doc([p(["hello"])])

      server =
        start_supervised!(
          {Server,
           schema: schema, doc: doc_node, broadcaster: {InitlessBroadcaster, target: self()}}
        )

      assert {:ok, 0} = Server.receive_steps(server, "c1", 0, [])
      refute_receive {:initless, _}, 50

      step_json = make_step_json(schema, "!", 6)
      assert {:ok, 1} = Server.receive_steps(server, "c1", 0, [step_json])
      assert_receive {:initless, %{version: 1, steps: [^step_json], client_ids: ["c1"]}}

      assert {:error, :version_mismatch} = Server.receive_steps(server, "c2", 0, [step_json])
      refute_receive {:initless, _}, 50
    end

    test "returns {:error, reason} when broadcaster init fails" do
      schema = test_schema()

      # Server.start/1 never links, so init failure requires no trap_exit on OTP 25+
      assert {:error, :cannot_connect} =
               Server.start(schema: schema, broadcaster: FailingInitBroadcaster)

      assert {:error, :missing_pubsub} =
               Server.start(schema: schema, broadcaster: {PhoenixPubSub, []})

      # Server.start_link/1 also surfaces init errors cleanly when trapping exits
      Elixir.Process.flag(:trap_exit, true)

      assert {:error, :cannot_connect} =
               Server.start_link(schema: schema, broadcaster: FailingInitBroadcaster)

      assert {:error, :missing_pubsub} =
               Server.start_link(schema: schema, broadcaster: {PhoenixPubSub, []})
    end

    test "runtime broadcaster errors or raises do not crash server or corrupt state" do
      schema = test_schema()
      {doc_node, _} = doc([p(["hello"])])
      step_json = make_step_json(schema, "!", 6)

      for mod <- [ErrorRuntimeBroadcaster, RaisingRuntimeBroadcaster] do
        srv =
          start_supervised!({Server, schema: schema, doc: doc_node, broadcaster: mod}, id: mod)

        assert {:ok, 1} = Server.receive_steps(srv, "c1", 0, [step_json])
        assert Elixir.Process.alive?(srv)
        {doc_json, 1} = Server.get_doc(srv)
        assert doc_json["content"] != []
      end
    end
  end
end
