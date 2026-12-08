defmodule ProsemirrorEx.AuthorityTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import ProsemirrorEx.TestHelpers

  alias ProsemirrorEx.Authority
  alias ProsemirrorEx.Model.{Fragment, Node, Schema, Slice}
  alias ProsemirrorEx.Transform.{Mapping, ReplaceStep, Step}

  defp make_schema, do: test_schema()

  defp make_insert_step(schema, text_str, pos) do
    text_node = Schema.text(schema, text_str)
    slice = Slice.new(Fragment.from(text_node), 0, 0)
    ReplaceStep.new(pos, pos, slice)
  end

  describe "new/2" do
    test "creates authority with initial doc and version 0" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth = Authority.new(schema, doc_node)

      assert Authority.version(auth) == 0
      assert Node.eq(Authority.doc(auth), doc_node)
      assert Authority.steps(auth) == []
      assert Authority.step_client_ids(auth) == []
    end

    test "creates authority with default doc when doc is nil" do
      schema = make_schema()
      auth = Authority.new(schema)

      assert Authority.version(auth) == 0
      assert Authority.doc(auth) != nil
      assert Authority.doc(auth).type.name == "doc"
    end

    test "supports initial :version option for DB snapshot reloads" do
      schema = make_schema()
      {doc_node, _} = doc([p(["snapshot"])])
      auth = Authority.new(schema, doc_node, version: 42)

      assert Authority.version(auth) == 42
      assert Authority.first_version(auth) == 42
      assert {:ok, [], []} = Authority.steps_since(auth, 42)
      assert {:error, :history_unavailable} = Authority.steps_since(auth, 41)
      assert {:error, :invalid_version} = Authority.steps_since(auth, 43)

      step = make_insert_step(schema, "!", 9)
      assert {:error, :version_mismatch} = Authority.receive_steps(auth, "c1", 0, [step])
      assert {:ok, auth2} = Authority.receive_steps(auth, "c1", 42, [step])
      assert Authority.version(auth2) == 43
      assert Authority.first_version(auth2) == 42
      assert {:ok, [_], ["c1"]} = Authority.steps_since(auth2, 42)
    end

    test "validates :version, :doc, and empty doc creation" do
      schema = make_schema()

      assert_raise ArgumentError, fn ->
        Authority.new(schema, nil, version: -1)
      end

      assert_raise ArgumentError, fn ->
        Authority.new(schema, nil, version: 1.5)
      end

      assert_raise ArgumentError, fn ->
        invalid_doc = Function.identity(%{"type" => "doc"})
        Authority.new(schema, invalid_doc)
      end

      unfillable_cm = %ProsemirrorEx.Model.ContentMatch{
        valid_end: false,
        next: [],
        states: %{0 => %{valid_end: false, edges: [], edge_map: %{}, wrap_cache: %{}}},
        state_id: 0
      }

      unfillable_schema = %{
        schema
        | top_node_type: %{schema.top_node_type | content_match: unfillable_cm}
      }

      assert_raise ArgumentError, fn ->
        Authority.new(unfillable_schema)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Authority.new(schema, nil, max_hist: 10)
      end
    end
  end

  describe "receive_steps/4" do
    test "accepts steps at correct version, updates doc and version" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth = Authority.new(schema, doc_node)

      step = make_insert_step(schema, " world", 6)

      assert {:ok, updated_auth} = Authority.receive_steps(auth, "client1", 0, [step])
      assert Authority.version(updated_auth) == 1

      expected_text = "hello world"
      result_doc = Authority.doc(updated_auth)
      first_child = Node.child(result_doc, 0)
      assert Node.text_content(first_child) == expected_text
    end

    test "rejects steps at stale version with :version_mismatch" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth = Authority.new(schema, doc_node)

      step = make_insert_step(schema, " world", 6)
      {:ok, auth} = Authority.receive_steps(auth, "client1", 0, [step])

      step2 = make_insert_step(schema, "!", 6)
      assert {:error, :version_mismatch} = Authority.receive_steps(auth, "client2", 0, [step2])
    end

    test "version accumulates with multiple batches" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth = Authority.new(schema, doc_node)

      step1 = make_insert_step(schema, " world", 6)
      {:ok, auth} = Authority.receive_steps(auth, "client1", 0, [step1])
      assert Authority.version(auth) == 1

      step2 = make_insert_step(schema, "!", 12)
      {:ok, auth} = Authority.receive_steps(auth, "client1", 1, [step2])
      assert Authority.version(auth) == 2

      result_doc = Authority.doc(auth)
      first_child = Node.child(result_doc, 0)
      assert Node.text_content(first_child) == "hello world!"
    end

    test "accepts multiple steps in a single batch" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth = Authority.new(schema, doc_node)

      step1 = make_insert_step(schema, " world", 6)
      step2 = make_insert_step(schema, "!", 12)

      {:ok, auth} = Authority.receive_steps(auth, "client1", 0, [step1, step2])
      assert Authority.version(auth) == 2
    end

    test "returns :step_failed when step fails to apply" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth = Authority.new(schema, doc_node)

      # Create a step with an invalid position (way beyond document size)
      bad_step = ReplaceStep.new(100, 200, Slice.empty())

      assert {:error, {:step_failed, _message}} =
               Authority.receive_steps(auth, "client1", 0, [bad_step])
    end

    test "tracks client IDs for each step" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth = Authority.new(schema, doc_node)

      step1 = make_insert_step(schema, " world", 6)
      {:ok, auth} = Authority.receive_steps(auth, "client_a", 0, [step1])

      step2 = make_insert_step(schema, "!", 12)
      {:ok, auth} = Authority.receive_steps(auth, "client_b", 1, [step2])

      assert Authority.step_client_ids(auth) == ["client_a", "client_b"]
    end

    test "duplicates client_id for multi-step batches" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth = Authority.new(schema, doc_node)

      step1 = make_insert_step(schema, " world", 6)
      step2 = make_insert_step(schema, "!", 12)

      {:ok, auth} = Authority.receive_steps(auth, "client_a", 0, [step1, step2])
      assert Authority.step_client_ids(auth) == ["client_a", "client_a"]
    end
  end

  describe "steps_since/2" do
    test "returns correct slice of history with client IDs" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth = Authority.new(schema, doc_node)

      step1 = make_insert_step(schema, " world", 6)
      {:ok, auth} = Authority.receive_steps(auth, "client_a", 0, [step1])

      step2 = make_insert_step(schema, "!", 12)
      {:ok, auth} = Authority.receive_steps(auth, "client_b", 1, [step2])

      {:ok, steps, client_ids} = Authority.steps_since(auth, 0)
      assert length(steps) == 2
      assert client_ids == ["client_a", "client_b"]

      {:ok, steps, client_ids} = Authority.steps_since(auth, 1)
      assert length(steps) == 1
      assert client_ids == ["client_b"]

      {:ok, steps, client_ids} = Authority.steps_since(auth, 2)
      assert steps == []
      assert client_ids == []
    end

    test "returns error for negative version" do
      schema = make_schema()
      auth = Authority.new(schema)

      assert {:error, :invalid_version} = Authority.steps_since(auth, -1)
    end

    test "returns error for version beyond current" do
      schema = make_schema()
      auth = Authority.new(schema)

      assert {:error, :invalid_version} = Authority.steps_since(auth, 1)
    end
  end

  describe "doc/1 and version/1" do
    test "doc returns the current document" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth = Authority.new(schema, doc_node)

      assert Node.eq(Authority.doc(auth), doc_node)
    end

    test "version returns the current version" do
      schema = make_schema()
      auth = Authority.new(schema)
      assert Authority.version(auth) == 0
    end
  end

  describe "empty step batches" do
    test "accepting an empty batch is a no-op" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth = Authority.new(schema, doc_node)

      assert {:ok, ^auth} = Authority.receive_steps(auth, "client1", 0, [])
    end
  end

  describe "max_history trimming" do
    test "trims retained steps while keeping version monotonic" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth = Authority.new(schema, doc_node, max_history: 2)

      {:ok, auth} = Authority.receive_steps(auth, "c1", 0, [make_insert_step(schema, " a", 6)])
      {:ok, auth} = Authority.receive_steps(auth, "c2", 1, [make_insert_step(schema, " b", 8)])
      {:ok, auth} = Authority.receive_steps(auth, "c3", 2, [make_insert_step(schema, " c", 10)])

      assert Authority.version(auth) == 3
      assert length(Authority.steps(auth)) == 2
      assert Authority.first_version(auth) == 1
      assert Authority.step_client_ids(auth) == ["c2", "c3"]
    end

    test "steps_since returns :history_unavailable for trimmed versions" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth = Authority.new(schema, doc_node, max_history: 1)

      {:ok, auth} = Authority.receive_steps(auth, "c1", 0, [make_insert_step(schema, " a", 6)])
      {:ok, auth} = Authority.receive_steps(auth, "c2", 1, [make_insert_step(schema, " b", 8)])

      assert {:error, :history_unavailable} = Authority.steps_since(auth, 0)
      assert {:ok, steps, client_ids} = Authority.steps_since(auth, 1)
      assert length(steps) == 1
      assert client_ids == ["c2"]
    end

    test "steps_since still works for versions inside the retained window" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth = Authority.new(schema, doc_node, max_history: 3)

      {:ok, auth} = Authority.receive_steps(auth, "c1", 0, [make_insert_step(schema, " a", 6)])
      {:ok, auth} = Authority.receive_steps(auth, "c2", 1, [make_insert_step(schema, " b", 8)])

      assert {:ok, steps, _} = Authority.steps_since(auth, 0)
      assert length(steps) == 2
      assert Authority.first_version(auth) == 0
    end

    test "rejects invalid max_history" do
      schema = make_schema()

      assert_raise ArgumentError, fn ->
        Authority.new(schema, nil, max_history: 0)
      end
    end

    test "rejects a batch larger than max_history" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth = Authority.new(schema, doc_node, max_history: 2)

      steps = [
        make_insert_step(schema, " a", 6),
        make_insert_step(schema, " b", 8),
        make_insert_step(schema, " c", 10)
      ]

      assert {:error, :batch_too_large} = Authority.receive_steps(auth, "c1", 0, steps)
      assert Authority.version(auth) == 0
    end

    test "steps_since from pre-batch version works after a max-sized batch" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth = Authority.new(schema, doc_node, max_history: 2)

      # Fill history
      {:ok, auth} = Authority.receive_steps(auth, "c1", 0, [make_insert_step(schema, " a", 6)])
      {:ok, auth} = Authority.receive_steps(auth, "c2", 1, [make_insert_step(schema, " b", 8)])

      # Max-sized batch at version 2 — after trim, pre-batch version must still be available
      batch = [
        make_insert_step(schema, " c", 10),
        make_insert_step(schema, " d", 12)
      ]

      assert {:ok, auth} = Authority.receive_steps(auth, "c3", 2, batch)
      assert Authority.version(auth) == 4
      assert {:ok, steps, client_ids} = Authority.steps_since(auth, 2)
      assert length(steps) == 2
      assert client_ids == ["c3", "c3"]
    end
  end

  describe "input validation guards" do
    test "rejects float or non-integer client_version and since" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth = Authority.new(schema, doc_node)

      assert {:error, :invalid_version} = Authority.receive_steps(auth, "c1", 0.0, [])
      assert {:error, :invalid_version} = Authority.receive_steps(auth, "c1", "0", [])
      assert {:error, :invalid_version} = Authority.steps_since(auth, 0.0)
      assert {:error, :invalid_version} = Authority.steps_since(auth, "0")
    end

    test "rejects non-list steps without crashing" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth = Authority.new(schema, doc_node)

      assert {:error, {:step_failed, _msg}} = Authority.receive_steps(auth, "c1", 0, :not_a_list)
    end

    test "rejects unknown options in receive_steps/5 via Keyword.validate!/2" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth = Authority.new(schema, doc_node)

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Authority.receive_steps(auth, "c1", 0, [], idemp_key: "k1")
      end
    end
  end

  describe "O(1) amortized scaling (R2.11)" do
    defp run_authority_steps(schema, doc_node, max_history, n) do
      slice_a = Slice.new(Fragment.from(Schema.text(schema, "a")), 0, 0)
      step = ReplaceStep.new(1, 2, slice_a)
      init_auth = Authority.new(schema, doc_node, max_history: max_history)

      start_reds = elem(Process.info(self(), :reductions), 1)

      {us, final_auth} =
        :timer.tc(fn ->
          Enum.reduce(0..(n - 1), init_auth, fn v, acc ->
            {:ok, next_auth} = Authority.receive_steps(acc, "c1", v, [step])
            next_auth
          end)
        end)

      end_reds = elem(Process.info(self(), :reductions), 1)
      {us, end_reds - start_reds, final_auth}
    end

    test "receive_steps scales in O(1) amortized time with max_history: nil across 10,000 steps" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])

      # Warmup
      _ = run_authority_steps(schema, doc_node, nil, 200)

      {small_us, small_reds, _} = run_authority_steps(schema, doc_node, nil, 1_000)
      {large_us, large_reds, large_auth} = run_authority_steps(schema, doc_node, nil, 10_000)

      assert large_us / max(small_us, 5_000) < 25.0
      assert large_reds / max(small_reds, 1) < 25.0

      assert Authority.version(large_auth) == 10_000
      assert Authority.first_version(large_auth) == 0

      assert {:ok, recent_steps, ["c1", "c1"]} = Authority.steps_since(large_auth, 9_998)
      assert length(recent_steps) == 2

      assert {:ok, all_steps, all_ids} = Authority.steps_since(large_auth, 0)
      assert length(all_steps) == 10_000
      assert length(all_ids) == 10_000
    end

    test "receive_steps scales in O(1) amortized time with max_history: 2_500 across 10,000 steps" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])

      # Warmup
      _ = run_authority_steps(schema, doc_node, 2_500, 200)

      {small_us, small_reds, _} = run_authority_steps(schema, doc_node, 2_500, 1_000)
      {large_us, large_reds, large_auth} = run_authority_steps(schema, doc_node, 2_500, 10_000)

      assert large_us / max(small_us, 5_000) < 25.0
      assert large_reds / max(small_reds, 1) < 25.0

      assert Authority.version(large_auth) == 10_000
      assert Authority.first_version(large_auth) == 7_500

      assert {:error, :history_unavailable} = Authority.steps_since(large_auth, 7_499)
      assert {:ok, recent_steps, ["c1", "c1"]} = Authority.steps_since(large_auth, 9_998)
      assert length(recent_steps) == 2

      assert {:ok, retained_steps, retained_ids} = Authority.steps_since(large_auth, 7_500)
      assert length(retained_steps) == 2_500
      assert length(retained_ids) == 2_500
    end
  end

  describe "warm history hydration (:steps and :step_client_ids)" do
    test "hydrates retained steps and client IDs cleanly" do
      schema = make_schema()
      {doc0, _} = doc([p(["init"])])
      s1 = make_insert_step(schema, " 1", 5)
      doc1 = Step.apply(s1, doc0).doc
      s2 = make_insert_step(schema, " 2", 7)
      doc2 = Step.apply(s2, doc1).doc

      auth =
        Authority.new(schema, doc2,
          version: 10,
          steps: [s1, s2],
          step_client_ids: ["c1", "c2"]
        )

      assert Authority.version(auth) == 10
      assert Authority.first_version(auth) == 8
      assert Authority.steps(auth) == [s1, s2]
      assert Authority.step_client_ids(auth) == ["c1", "c2"]
      assert {:ok, [^s1, ^s2], ["c1", "c2"]} = Authority.steps_since(auth, 8)
    end

    test "validates :steps and :step_client_ids invariants" do
      schema = make_schema()
      {doc_node, _} = doc([p(["init"])])
      s1 = make_insert_step(schema, "!", 5)
      s2 = make_insert_step(schema, "?", 6)

      assert_raise ArgumentError, fn ->
        Authority.new(schema, doc_node, version: 5, steps: :bad, step_client_ids: [])
      end

      assert_raise ArgumentError, fn ->
        Authority.new(schema, doc_node, version: 5, steps: [s1], step_client_ids: :bad)
      end

      assert_raise ArgumentError, fn ->
        Authority.new(schema, doc_node, version: 5, steps: [s1, s2], step_client_ids: ["c1"])
      end

      assert_raise ArgumentError, fn ->
        Authority.new(schema, doc_node,
          version: 1,
          steps: [s1, s2],
          step_client_ids: ["c1", "c2"]
        )
      end

      assert_raise ArgumentError, fn ->
        Authority.new(schema, doc_node,
          version: 5,
          max_history: 1,
          steps: [s1, s2],
          step_client_ids: ["c1", "c2"]
        )
      end

      assert_raise ArgumentError, fn ->
        Authority.new(schema, doc_node,
          version: 2,
          steps: [:not_a_step],
          step_client_ids: ["c1"]
        )
      end
    end
  end

  describe "mapping_since/2 and rebase_steps/3 (R3.10)" do
    test "mapping_since/2 builds mapping and enforces bounds" do
      schema = make_schema()
      {doc0, _} = doc([p(["hello"])])
      auth0 = Authority.new(schema, doc0, max_history: 2)

      s1 = make_insert_step(schema, "XX", 1)
      s2 = make_insert_step(schema, "!", 8)
      s3 = make_insert_step(schema, "?", 9)

      {:ok, auth1} = Authority.receive_steps(auth0, "c1", 0, [s1])
      {:ok, mapping1} = Authority.mapping_since(auth1, 0)
      assert %Mapping{} = mapping1
      assert Mapping.map(mapping1, 6) == 8

      {:ok, mapping_empty} = Authority.mapping_since(auth1, 1)
      assert Mapping.map(mapping_empty, 6) == 6

      assert {:error, :invalid_version} = Authority.mapping_since(auth1, -1)
      assert {:error, :invalid_version} = Authority.mapping_since(auth1, 2)
      assert {:error, :invalid_version} = Authority.mapping_since(auth1, 0.5)

      {:ok, auth3} = Authority.receive_steps(auth1, "c2", 1, [s2, s3])
      assert {:error, :history_unavailable} = Authority.mapping_since(auth3, 0)
    end

    test "rebase_steps/3 composes OT mirror mapping across surviving and dropped steps" do
      schema = make_schema()
      {doc0, _} = doc([p(["abcdef"])])
      auth0 = Authority.new(schema, doc0)

      # Server deletes "bcd" (2..5)
      s_del = ReplaceStep.new(2, 5, Slice.empty())
      {:ok, auth1} = Authority.receive_steps(auth0, "srv", 0, [s_del])

      # Client batch: step 1 replaces strictly inside deleted range (3..4) -> dropped;
      # step 2 inserts "!" at original end (7, adjusted for step 1's +2 shift -> 9)
      client_dropped =
        ReplaceStep.new(3, 4, Slice.new(Fragment.from(Schema.text(schema, "XYZ")), 0, 0))

      client_surviving = make_insert_step(schema, "!", 9)

      {:ok, rebased} = Authority.rebase_steps(auth1, 0, [client_dropped, client_surviving])
      assert length(rebased) == 1

      {:ok, auth2} = Authority.receive_steps(auth1, "cli", 1, rebased)
      assert Node.text_content(Authority.doc(auth2)) == "aef!"

      # Multi-step surviving client batch uses mirror-mapping so step 2 accounts for step 1
      {doc_b0, _} = doc([p(["hello"])])
      auth_b0 = Authority.new(schema, doc_b0)

      {:ok, auth_b1} =
        Authority.receive_steps(auth_b0, "srv", 0, [make_insert_step(schema, "XX", 1)])

      c_step1 = make_insert_step(schema, "!", 6)
      c_step2 = make_insert_step(schema, "?", 7)

      {:ok, [r1, r2]} = Authority.rebase_steps(auth_b1, 0, [c_step1, c_step2])
      {:ok, auth_b2} = Authority.receive_steps(auth_b1, "cli", 1, [r1, r2])
      assert Node.text_content(Authority.doc(auth_b2)) == "XXhello!?"
    end

    test "rebase_steps/3 handles multi-step interleaved edits with drops and empty batches" do
      schema = make_schema()
      {doc0, _} = doc([p(["0123456789"])])
      auth0 = Authority.new(schema, doc0)

      # Empty client steps still validates since bounds
      assert {:ok, []} = Authority.rebase_steps(auth0, 0, [])
      assert {:error, :invalid_version} = Authority.rebase_steps(auth0, 5, [])

      # Server applies 3 steps: prefix "AA", delete "345" (shifted to 6..9), suffix "ZZ"
      s1 = make_insert_step(schema, "AA", 1)
      s2 = ReplaceStep.new(6, 9, Slice.empty())
      s3 = make_insert_step(schema, "ZZ", 10)
      {:ok, auth_srv} = Authority.receive_steps(auth0, "srv", 0, [s1, s2, s3])
      assert Node.text_content(Authority.doc(auth_srv)) == "AA0126789ZZ"

      # Client applies 5 sequential steps against doc0:
      # 1. Insert "b" after "0" (pos 2) -> "0b123456789"
      # 2. Replace "4" (now at pos 6..7) with "X" -> dropped because "345" deleted on server
      # 3. Insert "c" after "b" (pos 3) -> "0bc123X56789"
      # 4. Insert "d" after "8" (pos 12) -> "0bc123X5678d9"
      # 5. Insert "e" after "d" (pos 13) -> "0bc123X5678de9"
      c1 = make_insert_step(schema, "b", 2)
      c2 = ReplaceStep.new(6, 7, Slice.new(Fragment.from(Schema.text(schema, "X")), 0, 0))
      c3 = make_insert_step(schema, "c", 3)
      c4 = make_insert_step(schema, "d", 12)
      c5 = make_insert_step(schema, "e", 13)

      {:ok, rebased} = Authority.rebase_steps(auth_srv, 0, [c1, c2, c3, c4, c5])
      assert length(rebased) == 4

      {:ok, auth_final} = Authority.receive_steps(auth_srv, "cli", 3, rebased)
      assert Node.text_content(Authority.doc(auth_final)) == "AA0bc12678de9ZZ"
    end

    test "rebase_steps/3 handles large multi-step batches without quadratic blowup" do
      schema = make_schema()
      {doc0, _} = doc([p(["start-end"])])
      auth0 = Authority.new(schema, doc0)

      # 50 server insertions at start (pos 1)
      server_steps = for _ <- 1..50, do: make_insert_step(schema, "S", 1)
      {:ok, auth_srv} = Authority.receive_steps(auth0, "srv", 0, server_steps)

      # 50 sequential client insertions at end (initial end pos 10, shifting by +1 each)
      client_steps = for i <- 0..49, do: make_insert_step(schema, "C", 10 + i)

      {:ok, rebased} = Authority.rebase_steps(auth_srv, 0, client_steps)
      assert length(rebased) == 50

      {:ok, auth_final} = Authority.receive_steps(auth_srv, "cli", 50, rebased)

      assert Node.text_content(Authority.doc(auth_final)) ==
               String.duplicate("S", 50) <> "start-end" <> String.duplicate("C", 50)
    end
  end

  describe "retry idempotency (R5.5)" do
    test "deduplicates identical single- and multi-step retries after version advancement" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth0 = Authority.new(schema, doc_node)

      s1 = make_insert_step(schema, " world", 6)
      s2 = make_insert_step(schema, "!", 12)
      s3 = make_insert_step(schema, "?", 13)

      assert {:ok, auth1} =
               Authority.receive_steps(auth0, "c1", 0, [s1, s2], idempotency_key: "req-1")

      assert Authority.version(auth1) == 2

      assert {:ok, auth2} =
               Authority.receive_steps(auth1, "c2", 2, [s3], idempotency_key: "req-2")

      assert Authority.version(auth2) == 3

      # Retrying req-1 at stale version 0 returns auth2 unchanged
      assert {:ok, ^auth2} =
               Authority.receive_steps(auth2, "c1", 0, [s1, s2], idempotency_key: "req-1")

      assert Authority.version(auth2) == 3
      assert {:ok, [^s1, ^s2, ^s3], ["c1", "c1", "c2"]} = Authority.steps_since(auth2, 0)
      assert Node.text_content(Authority.doc(auth2)) == "hello world!?"
    end

    test "returns :idempotency_conflict on different client_id, base_version, or payload" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth0 = Authority.new(schema, doc_node)

      s1 = make_insert_step(schema, "!", 6)
      s_diff = make_insert_step(schema, "?", 6)

      {:ok, auth1} = Authority.receive_steps(auth0, "c1", 0, [s1], idempotency_key: "k1")

      # Different client_id
      assert {:error, :idempotency_conflict} =
               Authority.receive_steps(auth1, "c2", 0, [s1], idempotency_key: "k1")

      # Different base_version (even matching current authority version)
      assert {:error, :idempotency_conflict} =
               Authority.receive_steps(auth1, "c1", 1, [s1], idempotency_key: "k1")

      # Different step payload
      assert {:error, :idempotency_conflict} =
               Authority.receive_steps(auth1, "c1", 0, [s_diff], idempotency_key: "k1")

      # Non-list payload under existing key
      assert {:error, :idempotency_conflict} =
               Authority.receive_steps(auth1, "c1", 0, :not_a_list, idempotency_key: "k1")

      assert Authority.version(auth1) == 1
    end

    test "supports empty batches, nil key, and large (>512B) digest fingerprints" do
      schema = make_schema()
      {doc_node, _} = doc([p(["base"])])
      auth0 = Authority.new(schema, doc_node)

      # Empty batch with idempotency_key is recorded and replays cleanly
      assert {:ok, auth_empty} =
               Authority.receive_steps(auth0, "c1", 0, [], idempotency_key: "empty-1")

      assert Authority.version(auth_empty) == 0

      # Explicit idempotency_key: nil is ignored (not recorded)
      s_nil = make_insert_step(schema, "!", 5)

      assert {:ok, auth1} =
               Authority.receive_steps(auth_empty, "c1", 0, [s_nil], idempotency_key: nil)

      assert {:error, :version_mismatch} =
               Authority.receive_steps(auth1, "c1", 0, [s_nil], idempotency_key: nil)

      # Replay empty batch after version advanced
      assert {:ok, ^auth1} =
               Authority.receive_steps(auth1, "c1", 0, [], idempotency_key: "empty-1")

      assert {:error, :idempotency_conflict} =
               Authority.receive_steps(auth1, "c1", 0, [s_nil], idempotency_key: "empty-1")

      # Large step (> 512 bytes) exercises digest fingerprinting
      big_a = make_insert_step(schema, String.duplicate("a", 700), 6)
      big_b = make_insert_step(schema, String.duplicate("a", 699) <> "b", 6)

      assert {:ok, auth2} =
               Authority.receive_steps(auth1, "c2", 1, [big_a], idempotency_key: "big-key")

      assert {:ok, ^auth2} =
               Authority.receive_steps(auth2, "c2", 1, [big_a], idempotency_key: "big-key")

      assert {:error, :idempotency_conflict} =
               Authority.receive_steps(auth2, "c2", 1, [big_b], idempotency_key: "big-key")
    end

    test "does not record keys from rejected requests (mismatch, step_failed, batch_too_large)" do
      schema = make_schema()
      {doc_node, _} = doc([p(["hello"])])
      auth0 = Authority.new(schema, doc_node, max_history: 1)

      s1 = make_insert_step(schema, "!", 6)
      s2 = make_insert_step(schema, "?", 7)
      bad_step = ReplaceStep.new(100, 200, Slice.empty())

      assert {:error, :version_mismatch} =
               Authority.receive_steps(auth0, "c1", 5, [s1], idempotency_key: "k-reuse")

      assert {:error, :batch_too_large} =
               Authority.receive_steps(auth0, "c1", 0, [s1, s2], idempotency_key: "k-reuse")

      assert {:error, {:step_failed, _}} =
               Authority.receive_steps(auth0, "c1", 0, [bad_step], idempotency_key: "k-reuse")

      # Key was never recorded, so valid attempt with same key succeeds
      assert {:ok, auth1} =
               Authority.receive_steps(auth0, "c1", 0, [s1], idempotency_key: "k-reuse")

      assert Authority.version(auth1) == 1
    end

    test "enforces bounded FIFO eviction via :max_idempotency_keys and validates option" do
      schema = make_schema()
      {doc_node, _} = doc([p(["a"])])

      for bad <- [0, -1, 1.5, "10"] do
        assert_raise ArgumentError, fn ->
          Authority.new(schema, doc_node, max_idempotency_keys: bad)
        end
      end

      auth0 = Authority.new(schema, doc_node, max_idempotency_keys: 2)
      s1 = make_insert_step(schema, "1", 2)
      s2 = make_insert_step(schema, "2", 3)
      s3 = make_insert_step(schema, "3", 4)

      {:ok, auth1} = Authority.receive_steps(auth0, "c1", 0, [s1], idempotency_key: "k1")
      {:ok, auth2} = Authority.receive_steps(auth1, "c2", 1, [s2], idempotency_key: "k2")

      # Repeatedly replaying k1 must not grow the cache or evict k2
      {:ok, auth2} = Authority.receive_steps(auth2, "c1", 0, [s1], idempotency_key: "k1")
      {:ok, auth2} = Authority.receive_steps(auth2, "c1", 0, [s1], idempotency_key: "k1")
      assert map_size(auth2.idempotency_keys) == 2

      # Accepting k3 evicts oldest key k1 (FIFO), retaining k2 and k3
      {:ok, auth3} = Authority.receive_steps(auth2, "c3", 2, [s3], idempotency_key: "k3")
      assert map_size(auth3.idempotency_keys) == 2

      assert {:error, :version_mismatch} =
               Authority.receive_steps(auth3, "c1", 0, [s1], idempotency_key: "k1")

      assert {:ok, ^auth3} =
               Authority.receive_steps(auth3, "c2", 1, [s2], idempotency_key: "k2")

      assert {:ok, ^auth3} =
               Authority.receive_steps(auth3, "c3", 2, [s3], idempotency_key: "k3")

      # Unlimited cache when max_idempotency_keys: nil
      auth_unlim = Authority.new(schema, doc_node, max_idempotency_keys: nil)
      {:ok, auth_u1} = Authority.receive_steps(auth_unlim, "c1", 0, [s1], idempotency_key: "u1")
      {:ok, auth_u2} = Authority.receive_steps(auth_u1, "c2", 1, [s2], idempotency_key: "u2")
      {:ok, auth_u3} = Authority.receive_steps(auth_u2, "c3", 2, [s3], idempotency_key: "u3")
      assert map_size(auth_u3.idempotency_keys) == 3

      assert {:ok, ^auth_u3} =
               Authority.receive_steps(auth_u3, "c1", 0, [s1], idempotency_key: "u1")
    end

    property "deduplicates replays, rejects conflicts, and enforces FIFO eviction invariants" do
      schema = make_schema()
      {doc_node, _} = doc([p(["p"])])

      max_keys_gen = StreamData.one_of([StreamData.constant(nil), StreamData.integer(1..5)])

      op_gen =
        StreamData.tuple({
          StreamData.member_of(["c1", "c2", "c3"]),
          StreamData.string(:alphanumeric, min_length: 1, max_length: 4)
        })

      check all(
              max_keys <- max_keys_gen,
              ops <- StreamData.list_of(op_gen, min_length: 1, max_length: 12)
            ) do
        auth0 = Authority.new(schema, doc_node, max_idempotency_keys: max_keys)

        {final_auth, recorded} =
          ops
          |> Enum.with_index(1)
          |> Enum.reduce({auth0, []}, fn {{cid, chunk}, idx}, {auth, acc} ->
            v = Authority.version(auth)
            pos = 1 + Node.first_child(Authority.doc(auth)).content.size
            step = make_insert_step(schema, chunk, pos)
            key = {:req, idx}

            {:ok, next_auth} =
              Authority.receive_steps(auth, cid, v, [step], idempotency_key: key)

            assert Authority.version(next_auth) == v + 1

            if max_keys != nil do
              assert map_size(next_auth.idempotency_keys) <= max_keys
            end

            {next_auth, acc ++ [{key, cid, v, [step]}]}
          end)

        {evicted, retained} =
          case max_keys do
            nil ->
              {[], recorded}

            limit ->
              split_at = max(0, length(recorded) - limit)
              Enum.split(recorded, split_at)
          end

        for {key, cid, base_v, steps} <- retained do
          assert {:ok, ^final_auth} =
                   Authority.receive_steps(final_auth, cid, base_v, steps, idempotency_key: key)

          other_cid = if cid == "c1", do: "c2", else: "c1"

          assert {:error, :idempotency_conflict} =
                   Authority.receive_steps(final_auth, other_cid, base_v, steps,
                     idempotency_key: key
                   )

          assert {:error, :idempotency_conflict} =
                   Authority.receive_steps(final_auth, cid, base_v + 1, steps,
                     idempotency_key: key
                   )

          alt_step = make_insert_step(schema, "Z!", 1)

          assert {:error, :idempotency_conflict} =
                   Authority.receive_steps(final_auth, cid, base_v, [alt_step],
                     idempotency_key: key
                   )
        end

        for {key, cid, base_v, steps} <- evicted do
          assert {:error, :version_mismatch} =
                   Authority.receive_steps(final_auth, cid, base_v, steps, idempotency_key: key)
        end
      end
    end
  end

  describe "Inspect implementation" do
    test "renders a concise summary without dumping schema or document internals" do
      schema = make_schema()
      {doc_node, _} = doc([p(["secret body text"])])
      auth0 = Authority.new(schema, doc_node, max_history: 10)

      assert inspect(auth0) == "#ProsemirrorEx.Authority<version: 0, steps: 0, max_history: 10>"

      step = make_insert_step(schema, "!", 17)
      {:ok, auth1} = Authority.receive_steps(auth0, "c1", 0, [step])

      inspected = inspect(auth1, limit: :infinity)
      assert inspected == "#ProsemirrorEx.Authority<version: 1, steps: 1, max_history: 10>"
      refute inspected =~ "secret body text"
      refute inspected =~ "schema_data"
    end

    test "Authority struct enforces :schema and :doc keys" do
      assert_raise ArgumentError, fn -> struct!(Authority, []) end
    end
  end
end
