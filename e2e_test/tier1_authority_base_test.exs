defmodule ProsemirrorEx.E2E.Tier1AuthorityBaseTest do
  use ExUnit.Case, async: true

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.Authority
  alias ProsemirrorEx.Authority.Server
  alias ProsemirrorEx.E2EHelper
  alias ProsemirrorEx.Model.{Fragment, Node, Schema, Slice}
  alias ProsemirrorEx.Transform.{AddMarkStep, AttrStep, Mapping, ReplaceStep, Step}

  @moduletag :e2e
  @moduletag :tier1
  @moduletag :m1_base

  test "Authority tracks versions, doc state, client IDs, and initial :version snapshot option" do
    schema = E2EHelper.basic_schema()

    auth0 = Authority.new(schema)
    assert Authority.version(auth0) == 0
    assert Authority.first_version(auth0) == 0
    E2EHelper.assert_valid_doc!(Authority.doc(auth0))

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hello")])
      ])

    auth10 = Authority.new(schema, doc, version: 10)
    assert Authority.version(auth10) == 10
    assert Authority.first_version(auth10) == 10
    assert Node.eq(Authority.doc(auth10), doc)

    s1 = ReplaceStep.new(6, 6, Slice.new(Fragment.from(Schema.text(schema, "!")), 0, 0))
    {:ok, auth11} = Authority.receive_steps(auth10, "client_a", 10, [s1])
    assert Authority.version(auth11) == 11
    assert Authority.first_version(auth11) == 10
    assert Node.text_content(Authority.doc(auth11)) == "hello!"

    s2 = ReplaceStep.new(1, 1, Slice.new(Fragment.from(Schema.text(schema, ">> ")), 0, 0))
    s3 = AddMarkStep.new(4, 9, Schema.mark(schema, "em"))
    {:ok, auth13} = Authority.receive_steps(auth11, "client_b", 11, [s2, s3])
    assert Authority.version(auth13) == 13
    assert {:ok, steps, ids} = Authority.steps_since(auth13, 10)
    assert length(steps) == 3
    assert ids == ["client_a", "client_b", "client_b"]
  end

  test "Authority.Server handles multi-client submission, :version_mismatch, rebase, and convergence" do
    schema = E2EHelper.basic_schema()

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hello world")])
      ])

    server = start_supervised!({Server, schema: schema, doc: doc})

    # Client A inserts "!" at end (pos 12) at version 0
    step_a = ReplaceStep.new(12, 12, Slice.new(Fragment.from(Schema.text(schema, "!")), 0, 0))
    assert {:ok, 1} = Server.receive_steps(server, "client_a", 0, [Step.to_json(step_a)])

    # Client B prepared an insertion at pos 1 ("Hey ") against stale version 0
    step_b = ReplaceStep.new(1, 1, Slice.new(Fragment.from(Schema.text(schema, "Hey ")), 0, 0))

    assert {:error, :version_mismatch} =
             Server.receive_steps(server, "client_b", 0, [Step.to_json(step_b)])

    # Client B catches up, maps its pending step through missed server steps, and retries at version 1
    {:ok, missed_json, _ids} = Server.steps_since(server, 0)
    assert length(missed_json) == 1

    mapping =
      Enum.reduce(missed_json, Mapping.new(), fn s_json, map_acc ->
        s = Step.from_json(schema, s_json)
        Mapping.append_map(map_acc, Step.step_map(s))
      end)

    rebased_b = Step.map(step_b, mapping)
    assert rebased_b != nil

    assert {:ok, 2} = Server.receive_steps(server, "client_b", 1, [Step.to_json(rebased_b)])

    {doc_json, version} = Server.get_doc(server)
    assert version == 2
    final_doc = E2EHelper.doc_from_json!(schema, doc_json)
    E2EHelper.assert_valid_doc!(final_doc)
    assert Node.text_content(final_doc) == "Hey hello world!"
  end

  test "Authority.Server.steps_since/2 enables late-joiner catch-up and full document reconstruction" do
    schema = E2EHelper.basic_schema()
    em = Schema.mark(schema, "em")

    initial_doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Title")])
      ])

    server = start_supervised!({Server, schema: schema, doc_json: Node.to_json(initial_doc)})

    # Batch 1: ReplaceStep appending "!" to heading
    s1 = ReplaceStep.new(6, 6, Slice.new(Fragment.from(Schema.text(schema, "!")), 0, 0))
    assert {:ok, 1} = Server.receive_steps(server, "c1", 0, [Step.to_json(s1)])

    # Batch 2: AddMarkStep on heading text + AttrStep changing level to 2
    s2 = AddMarkStep.new(1, 7, em)
    s3 = AttrStep.new(0, "level", 2)
    assert {:ok, 3} = Server.receive_steps(server, "c2", 1, [Step.to_json(s2), Step.to_json(s3)])

    assert {:ok, [], []} = Server.steps_since(server, 3)
    assert {:ok, tail_steps, tail_ids} = Server.steps_since(server, 1)
    assert length(tail_steps) == 2
    assert tail_ids == ["c2", "c2"]

    assert {:ok, all_steps, all_ids} = Server.steps_since(server, 0)
    assert length(all_steps) == 3
    assert all_ids == ["c1", "c2", "c2"]

    # Replay from v0 onto initial_doc and verify exact match with Server.get_doc/1
    replayed_doc =
      Enum.reduce(all_steps, initial_doc, fn step_json, acc_doc ->
        step = Step.from_json(schema, step_json)
        res = Step.apply(step, acc_doc)
        assert res.doc != nil
        res.doc
      end)

    {server_doc_json, 3} = Server.get_doc(server)
    assert Node.eq(replayed_doc, E2EHelper.doc_from_json!(schema, server_doc_json))
  end

  test "Authority.Server.subscribe/1 and unsubscribe/1 broadcast {:authority_update, payload} and clean up on :DOWN" do
    schema = E2EHelper.basic_schema()

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "base")])
      ])

    server = start_supervised!({Server, schema: schema, doc: doc})

    assert :ok = Server.subscribe(server)

    # Spawn a second subscriber that receives one update then exits
    parent = self()

    ephemeral =
      spawn(fn ->
        assert :ok = Server.subscribe(server)
        send(parent, :ephemeral_subscribed)

        receive do
          {:authority_update, _} -> :ok
        end
      end)

    assert_receive :ephemeral_subscribed, 500

    s1 = ReplaceStep.new(5, 5, Slice.new(Fragment.from(Schema.text(schema, " 1")), 0, 0))
    s2 = ReplaceStep.new(7, 7, Slice.new(Fragment.from(Schema.text(schema, " 2")), 0, 0))
    s1_json = Step.to_json(s1)
    s2_json = Step.to_json(s2)

    assert {:ok, 2} = Server.receive_steps(server, "c1", 0, [s1_json, s2_json])

    assert_receive {:authority_update,
                    %{version: 2, steps: [^s1_json, ^s2_json], client_ids: ["c1", "c1"]}},
                   500

    # Wait briefly for ephemeral subscriber exit and :DOWN cleanup
    ref = Process.monitor(ephemeral)
    assert_receive {:DOWN, ^ref, :process, ^ephemeral, _}, 500

    # Empty batch and version_mismatch do not broadcast
    assert {:ok, 2} = Server.receive_steps(server, "c1", 2, [])
    assert {:error, :version_mismatch} = Server.receive_steps(server, "c2", 0, [s1_json])
    refute_receive {:authority_update, _}, 50

    # Unsubscribe stops notifications while server continues working
    assert :ok = Server.unsubscribe(server)
    s3 = ReplaceStep.new(9, 9, Slice.new(Fragment.from(Schema.text(schema, "!")), 0, 0))
    assert {:ok, 3} = Server.receive_steps(server, "c3", 2, [Step.to_json(s3)])
    refute_receive {:authority_update, _}, 50
    assert Server.get_version(server) == 3
  end

  test "Authority and Authority.Server enforce max_history retention and advance first_version/1" do
    schema = E2EHelper.basic_schema()

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "a")])
      ])

    server = start_supervised!({Server, schema: schema, doc: doc, max_history: 2})
    assert Server.first_version(server) == 0

    s1 =
      Step.to_json(
        ReplaceStep.new(2, 2, Slice.new(Fragment.from(Schema.text(schema, "b")), 0, 0))
      )

    s2 =
      Step.to_json(
        ReplaceStep.new(3, 3, Slice.new(Fragment.from(Schema.text(schema, "c")), 0, 0))
      )

    s3 =
      Step.to_json(
        ReplaceStep.new(4, 4, Slice.new(Fragment.from(Schema.text(schema, "d")), 0, 0))
      )

    # Batch of size == max_history succeeds and keeps pre-batch version 0 queryable
    assert {:ok, 2} = Server.receive_steps(server, "c1", 0, [s1, s2])
    assert Server.first_version(server) == 0
    assert {:ok, [^s1, ^s2], ["c1", "c1"]} = Server.steps_since(server, 0)

    # One more step trims version 0 out of the 2-step window
    assert {:ok, 3} = Server.receive_steps(server, "c2", 2, [s3])
    assert Server.get_version(server) == 3
    assert Server.first_version(server) == 1
    assert {:error, :history_unavailable} = Server.steps_since(server, 0)
    assert {:ok, [^s2, ^s3], ["c1", "c2"]} = Server.steps_since(server, 1)
  end
end
