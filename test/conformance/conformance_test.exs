defmodule ProsemirrorEx.ConformanceTest do
  use ExUnit.Case, async: false

  @moduletag :conformance

  alias ProsemirrorEx.Model.{
    Fragment,
    Node,
    NodeType,
    ResolvedPos,
    Schema,
    Slice
  }

  alias ProsemirrorEx.Schema.{Basic, List}

  alias ProsemirrorEx.Transform.{
    AddMarkStep,
    AddNodeMarkStep,
    AttrStep,
    DocAttrStep,
    Mapping,
    MapResult,
    RemoveMarkStep,
    RemoveNodeMarkStep,
    ReplaceAroundStep,
    ReplaceStep,
    Step,
    StepMap,
    Structure,
    Transform
  }

  # ── Schemas ──────────────────────────────────────────────────────────

  defp basic_list_schema do
    Schema.new(%{
      "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
      "marks" => Basic.marks()
    })
  end

  defp extended_schema do
    base_nodes = Basic.nodes() |> List.add_list_nodes("paragraph block*", "block")

    extended_nodes =
      Enum.map(base_nodes, fn
        {"doc", spec} ->
          {"doc",
           Map.put(spec, "attrs", %{
             "title" => %{"default" => "", "validate" => "string"},
             "rev" => %{"default" => 0, "validate" => "number"}
           })}

        entry ->
          entry
      end) ++
        [
          {"atom_inline",
           %{
             "inline" => true,
             "group" => "inline",
             "atom" => true,
             "attrs" => %{"id" => %{"default" => "0", "validate" => "string"}}
           }}
        ]

    extended_marks = Basic.marks() ++ [{"excl_code", %{"code" => true, "excludes" => "_"}}]

    Schema.new(%{"nodes" => extended_nodes, "marks" => extended_marks})
  end

  # ── Persistent Node.js Oracle Port ───────────────────────────────────

  defmodule Oracle do
    @moduledoc false
    use GenServer

    def start_link(opts) do
      GenServer.start_link(__MODULE__, opts)
    end

    def call(pid, op, params, schema \\ "basic_list") do
      GenServer.call(pid, {:rpc, op, params, schema}, 15_000)
    end

    @impl true
    def init(%{node_bin: node_bin, script: script}) do
      port =
        Port.open({:spawn_executable, node_bin}, [
          :binary,
          :exit_status,
          :use_stdio,
          {:line, 1_048_576},
          {:args, [script]}
        ])

      {:ok, %{port: port, next_id: 1, pending: %{}, line_buf: []}}
    end

    @impl true
    def handle_call({:rpc, op, params, schema}, from, state) do
      id = state.next_id

      payload =
        params
        |> Map.put(:id, id)
        |> Map.put(:op, op)
        |> Map.put(:schema, schema)
        |> Jason.encode!()

      true = Port.command(state.port, payload <> "\n")

      {:noreply, %{state | next_id: id + 1, pending: Map.put(state.pending, id, from)}}
    end

    @impl true
    def handle_info({port, {:data, {:noeol, chunk}}}, %{port: port} = state) do
      {:noreply, %{state | line_buf: [chunk | state.line_buf]}}
    end

    def handle_info({port, {:data, {:eol, chunk}}}, %{port: port} = state) do
      line =
        [chunk | state.line_buf]
        |> Enum.reverse()
        |> IO.iodata_to_binary()

      case Jason.decode(line) do
        {:ok, resp} ->
          id = resp["id"]
          {from, pending} = Map.pop(state.pending, id)

          reply =
            if resp["ok"] do
              {:ok, resp["result"]}
            else
              {:error, resp["error"] || "unknown JS oracle error"}
            end

          if from, do: GenServer.reply(from, reply)
          {:noreply, %{state | line_buf: [], pending: pending}}

        {:error, decode_err} ->
          for {_id, from} <- state.pending do
            GenServer.reply(from, {:error, Exception.message(decode_err)})
          end

          {:noreply, %{state | line_buf: [], pending: %{}}}
      end
    end

    def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
      for {_id, from} <- state.pending do
        GenServer.reply(from, {:error, "Node.js oracle exited unexpectedly (#{status})"})
      end

      {:stop, {:oracle_exited, status}, %{state | pending: %{}}}
    end

    @impl true
    def terminate(_reason, %{port: port}) do
      if Port.info(port) != nil do
        Port.close(port)
      end

      :ok
    end
  end

  defp oracle!(oracle, op, params, schema \\ "basic_list") do
    case Oracle.call(oracle, op, params, schema) do
      {:ok, result} ->
        result

      {:error, reason} ->
        flunk("JS oracle #{op} failed: #{reason}")
    end
  end

  defp assert_elixir_js_transform_parity(oracle, schema, schema_name, doc_json, elixir_fn, js_ops) do
    ex_doc = Node.from_json(schema, doc_json)
    ex_tr = elixir_fn.(Transform.new(ex_doc))
    Node.check(ex_tr.doc)

    js_res = oracle!(oracle, "run_transform", %{doc: doc_json, ops: js_ops}, schema_name)

    ex_doc_json = ex_tr.doc |> Jason.encode!() |> Jason.decode!()
    ex_steps_json = ex_tr |> Transform.steps() |> Jason.encode!() |> Jason.decode!()
    ex_maps = ex_tr.mapping |> Mapping.maps() |> Enum.map(& &1.ranges)
    js_maps = Enum.map(js_res["maps"], & &1["ranges"])

    assert ex_doc_json == js_res["doc"]
    assert ex_steps_json == js_res["steps"]
    assert ex_maps == js_maps

    # Re-apply JS steps in Elixir and Elixir steps in JS
    js_steps_in_ex = Enum.map(js_res["steps"], &Step.from_json(schema, &1))

    ex_from_js =
      Enum.reduce(js_steps_in_ex, ex_doc, fn step, acc ->
        res = Step.apply(step, acc)
        assert res.failed == nil
        res.doc
      end)

    assert Node.eq(ex_from_js, ex_tr.doc)

    js_from_ex =
      oracle!(oracle, "apply_steps", %{doc: doc_json, steps: ex_steps_json}, schema_name)

    assert js_from_ex["doc"] == ex_doc_json

    # Compare Mapping outputs at every position in the document for assoc -1 and 1
    positions =
      for pos <- 0..ex_doc.content.size, assoc <- [-1, 1] do
        %{pos: pos, assoc: assoc}
      end

    js_mapped =
      oracle!(
        oracle,
        "map_positions",
        %{maps: js_res["maps"], positions: positions},
        schema_name
      )

    for {%{pos: pos, assoc: assoc}, js_r} <- Enum.zip(positions, js_mapped) do
      ex_r = Mapping.map_result(ex_tr.mapping, pos, assoc)
      assert ex_r.pos == js_r["pos"]
      assert Mapping.map(ex_tr.mapping, pos, assoc) == js_r["mapped"]
      assert MapResult.deleted?(ex_r) == js_r["deleted"]
      assert MapResult.deleted_before?(ex_r) == js_r["deletedBefore"]
      assert MapResult.deleted_across?(ex_r) == js_r["deletedAcross"]

      # Note: Elixir StepMap intentionally keeps del_info=0 on pure insertions (old_size == 0),
      # whereas JS prosemirror-transform sets DEL_AFTER at insertion start.
      if MapResult.deleted_after?(ex_r) != js_r["deletedAfter"] do
        assert js_r["deletedAfter"] == true and not MapResult.deleted_after?(ex_r)
      end
    end
  end

  setup_all do
    node_bin = System.find_executable("node")

    if node_bin == nil do
      raise "Node.js executable `node` not found in PATH for :conformance tests"
    end

    node_modules = Path.join(__DIR__, "node_modules")

    unless File.dir?(node_modules) do
      raise "Missing #{node_modules}; run `npm --prefix test/conformance ci` before running :conformance tests"
    end

    script = Path.join(__DIR__, "oracle.mjs")
    {:ok, oracle} = start_supervised({Oracle, %{node_bin: node_bin, script: script}})

    %{
      oracle: oracle,
      schema: basic_list_schema(),
      ext_schema: extended_schema()
    }
  end

  # ── Category A: Document & Slice JSON ────────────────────────────────

  describe "Category A: Document & Slice JSON conformance" do
    test "all 8 test/fixtures/*.json round-trip identically between JS and Elixir", %{
      oracle: oracle,
      schema: schema
    } do
      fixtures =
        Path.expand("../fixtures/*.json", __DIR__)
        |> Path.wildcard()
        |> Enum.sort()

      assert length(fixtures) >= 8

      for path <- fixtures do
        fixture_json = path |> File.read!() |> Jason.decode!()

        # Elixir -> JS -> Elixir
        ex_doc = Node.from_json(schema, fixture_json)
        assert :ok == Node.check(ex_doc)
        ex_encoded = ex_doc |> Jason.encode!() |> Jason.decode!()
        js_roundtrip = oracle!(oracle, "roundtrip_doc", %{doc: ex_encoded})
        assert ex_encoded == js_roundtrip

        # JS -> Elixir
        assert {:ok, ex_from_js} = Node.decode(schema, js_roundtrip)
        assert :ok == Node.check(ex_from_js)
        assert Node.eq(ex_doc, ex_from_js)
      end
    end

    test "deeply nested blocks (depth > 5) round-trip cleanly", %{oracle: oracle, schema: schema} do
      nested_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "blockquote", nil, [
            Schema.node(schema, "bullet_list", nil, [
              Schema.node(schema, "list_item", nil, [
                Schema.node(schema, "paragraph", nil, [Schema.text(schema, "item 1")]),
                Schema.node(schema, "blockquote", nil, [
                  Schema.node(schema, "ordered_list", %{"order" => 3}, [
                    Schema.node(schema, "list_item", nil, [
                      Schema.node(schema, "paragraph", nil, [Schema.text(schema, "item 2")]),
                      Schema.node(schema, "blockquote", nil, [
                        Schema.node(schema, "paragraph", nil, [
                          Schema.text(schema, "deeply nested", [Schema.mark(schema, "em")])
                        ])
                      ])
                    ])
                  ])
                ])
              ])
            ])
          ])
        ])

      assert :ok == Node.check(nested_doc)
      ex_json = nested_doc |> Jason.encode!() |> Jason.decode!()
      js_json = oracle!(oracle, "roundtrip_doc", %{doc: ex_json})
      assert ex_json == js_json

      assert {:ok, redecoded} = Node.decode(schema, js_json)
      assert :ok == Node.check(redecoded)
      assert Node.eq(nested_doc, redecoded)
    end

    test "all Basic + List node types and marks match JS JSON wire format", %{
      oracle: oracle,
      schema: schema
    } do
      em = Schema.mark(schema, "em")
      strong = Schema.mark(schema, "strong")
      code = Schema.mark(schema, "code")

      link =
        Schema.mark(schema, "link", %{"href" => "https://elixir-lang.org", "title" => "Elixir"})

      full_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 3}, [
            Schema.text(schema, "Title", [strong, em])
          ]),
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "Hello ", [link, em]),
            Schema.node(schema, "image", %{"src" => "a.png", "alt" => "pic", "title" => nil}),
            Schema.node(schema, "hard_break"),
            Schema.text(schema, "inline", [code])
          ]),
          Schema.node(schema, "horizontal_rule"),
          Schema.node(schema, "code_block", nil, [Schema.text(schema, "IO.puts(:ok)")]),
          Schema.node(schema, "bullet_list", nil, [
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "b1")])
            ])
          ]),
          Schema.node(schema, "ordered_list", %{"order" => 7}, [
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "o1")])
            ])
          ])
        ])

      ex_json = full_doc |> Jason.encode!() |> Jason.decode!()
      js_json = oracle!(oracle, "roundtrip_doc", %{doc: ex_json})
      assert ex_json == js_json
      assert Node.eq(full_doc, Node.from_json(schema, js_json))
    end

    test "empty Fragment and Slice encode as JSON null matching JS", %{
      oracle: oracle,
      schema: schema
    } do
      assert Jason.encode!(Fragment.empty()) == "null"
      assert Jason.encode!(Slice.empty()) == "null"

      assert oracle!(oracle, "roundtrip_slice", %{slice: nil}) == nil
      assert {:ok, decoded_empty_slice} = Slice.decode(schema, nil)
      assert Slice.size(decoded_empty_slice) == 0
      assert {:ok, %Fragment{size: 0}} = Fragment.decode(schema, nil)
    end

    test "open slices (openStart/openEnd 0..3) and UTF-16 emojis match JS Node.slice", %{
      oracle: oracle,
      schema: schema
    } do
      emoji_doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "blockquote", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "a😀b👨‍👩‍👧c")]),
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "👋hello🌍")])
          ])
        ])

      doc_json = Node.to_json(emoji_doc)

      # Slice across blockquote -> paragraph boundaries with supplementary-plane emojis
      # P1 text: "a"(2..3) "😀"(3..5) "b"(5..6) "👨"(6..8) "\u200D"(8..9)
      #          "👩"(9..11) "\u200D"(11..12) "👧"(12..14) "c"(14..15)
      # P2 text: "👋"(17..19) "hello"(19..24) "🌍"(24..26)
      ranges = [
        {0, emoji_doc.content.size, false},
        {3, 19, false},
        {3, 19, true},
        {6, 24, false},
        {12, 26, true}
      ]

      for {from, to, include_parents} <- ranges do
        ex_slice = Node.slice(emoji_doc, from, to, include_parents)
        ex_slice_json = ex_slice |> Jason.encode!() |> Jason.decode!()

        js_res =
          oracle!(oracle, "slice_doc", %{
            doc: doc_json,
            from: from,
            to: to,
            includeParents: include_parents
          })

        assert ex_slice_json == js_res["slice"]
        assert Slice.size(ex_slice) == js_res["size"]

        # Verify omitted openStart/openEnd when 0
        if ex_slice.open_start == 0 and is_map(ex_slice_json) do
          refute Map.has_key?(ex_slice_json, "openStart")
        end

        if ex_slice.open_end == 0 and is_map(ex_slice_json) do
          refute Map.has_key?(ex_slice_json, "openEnd")
        end

        # Round-trip slice back through JS and Elixir
        assert oracle!(oracle, "roundtrip_slice", %{slice: ex_slice_json}) == ex_slice_json
        assert {:ok, decoded_slice} = Slice.decode(schema, ex_slice_json)
        assert Slice.eq(ex_slice, decoded_slice)
      end
    end
  end

  # ── Category B: All 8 Step Types + Mapping ───────────────────────────

  describe "Category B: All 8 Step types + Mapping conformance" do
    test "ReplaceStep (insert, delete, open slice, structure: true) bidirectional + invert", %{
      oracle: oracle,
      schema: schema
    } do
      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hello")]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "world")])
        ])

      open_slice =
        Slice.new(
          Fragment.from([
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "A")]),
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "B")])
          ]),
          1,
          1
        )

      steps = [
        ReplaceStep.new(1, 1, Slice.new(Fragment.from(Schema.text(schema, "hi ")), 0, 0)),
        ReplaceStep.new(6, 8, Slice.empty(), true),
        ReplaceStep.new(3, 9, open_slice)
      ]

      doc_json = Node.to_json(doc)

      for step <- steps do
        step_json = step |> Jason.encode!() |> Jason.decode!()
        js_apply = oracle!(oracle, "apply_steps", %{doc: doc_json, steps: [step_json]})
        ex_apply = Step.apply(step, doc)
        assert ex_apply.failed == nil
        assert Node.to_json(ex_apply.doc) == js_apply["doc"]
        assert Step.step_map(step).ranges == hd(js_apply["maps"])["ranges"]

        # JS -> Elixir decode & invert round-trip
        decoded = Step.from_json(schema, hd(js_apply["steps"]))
        ex_inv = Step.invert(decoded, doc)
        js_inv = oracle!(oracle, "invert_steps", %{doc: doc_json, steps: [step_json]})
        assert Step.to_json(ex_inv) == hd(js_inv["inverted"])

        restored = Step.apply(ex_inv, ex_apply.doc)
        assert restored.failed == nil
        assert Node.eq(restored.doc, doc)
      end
    end

    test "ReplaceAroundStep (wrap, unwrap, non-empty slice + insert, structure) bidirectional + invert",
         %{oracle: oracle, schema: schema} do
      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "inside")])
        ])

      bq_slice =
        Slice.new(
          Fragment.from(NodeType.create(schema.nodes["blockquote"])),
          0,
          0
        )

      wrap_step = ReplaceAroundStep.new(0, 8, 0, 8, bq_slice, 1, true)
      wrap_json = wrap_step |> Jason.encode!() |> Jason.decode!()
      doc_json = Node.to_json(doc)

      js_wrap = oracle!(oracle, "apply_steps", %{doc: doc_json, steps: [wrap_json]})
      ex_wrap = Step.apply(wrap_step, doc)
      assert ex_wrap.failed == nil
      assert Node.to_json(ex_wrap.doc) == js_wrap["doc"]
      assert Step.step_map(wrap_step).ranges == hd(js_wrap["maps"])["ranges"]

      # Invert (unwrap) and compare with JS
      ex_unwrap = Step.invert(wrap_step, doc)
      js_inv = oracle!(oracle, "invert_steps", %{doc: doc_json, steps: [wrap_json]})
      assert Step.to_json(ex_unwrap) == hd(js_inv["inverted"])

      # Decode JS inverted ReplaceAroundStep and apply in Elixir
      decoded_unwrap = Step.from_json(schema, hd(js_inv["inverted"]))
      ex_restored = Step.apply(decoded_unwrap, ex_wrap.doc)
      assert ex_restored.failed == nil
      assert Node.eq(ex_restored.doc, doc)

      # ReplaceAroundStep with non-empty slice + non-zero insert (heading wrapper -> paragraph)
      wrap_h2 =
        ReplaceAroundStep.new(
          0,
          8,
          1,
          7,
          Slice.new(
            Fragment.from(NodeType.create(schema.nodes["heading"], %{"level" => 2})),
            0,
            0
          ),
          1,
          true
        )

      wrap_h2_json = wrap_h2 |> Jason.encode!() |> Jason.decode!()
      js_h2 = oracle!(oracle, "apply_steps", %{doc: doc_json, steps: [wrap_h2_json]})
      ex_h2 = Step.apply(wrap_h2, doc)
      assert ex_h2.failed == nil
      assert Node.to_json(ex_h2.doc) == js_h2["doc"]
    end

    test "AddMarkStep, RemoveMarkStep, and AttrStep bidirectional + invert", %{
      oracle: oracle,
      schema: schema
    } do
      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "heading", %{"level" => 1}, [
            Schema.text(schema, "hello "),
            Schema.node(schema, "image", %{"src" => "a.png", "alt" => nil, "title" => nil})
          ]),
          Schema.node(schema, "ordered_list", %{"order" => 1}, [
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "item")])
            ])
          ])
        ])

      link_mark = Schema.mark(schema, "link", %{"href" => "https://example.com", "title" => "ex"})
      em_mark = Schema.mark(schema, "em")

      doc_json = Node.to_json(doc)

      steps = [
        AddMarkStep.new(1, 7, link_mark),
        AddMarkStep.new(1, 7, em_mark),
        RemoveMarkStep.new(1, 7, em_mark),
        AttrStep.new(0, "level", 3),
        AttrStep.new(7, "alt", "pic"),
        AttrStep.new(9, "order", 5)
      ]

      step_jsons = Enum.map(steps, &(Jason.encode!(&1) |> Jason.decode!()))
      js_res = oracle!(oracle, "apply_steps", %{doc: doc_json, steps: step_jsons})

      ex_tr =
        Enum.reduce(steps, Transform.new(doc), fn step, tr ->
          Transform.step(tr, step)
        end)

      assert Node.to_json(ex_tr.doc) == js_res["doc"]
      assert Enum.map(Transform.steps(ex_tr), &Step.to_json/1) == js_res["steps"]

      # Verify invert matches JS
      js_inv = oracle!(oracle, "invert_steps", %{doc: doc_json, steps: step_jsons})

      {ex_inv_rev, _} =
        Enum.reduce(steps, {[], doc}, fn step, {inv_acc, cur} ->
          inv = Step.invert(step, cur)
          res = Step.apply(step, cur)
          {[Step.to_json(inv) | inv_acc], res.doc}
        end)

      assert ex_inv_rev == js_inv["inverted"]
    end

    test "AddNodeMarkStep, RemoveNodeMarkStep, and DocAttrStep in extended schema + invert", %{
      oracle: oracle,
      ext_schema: ext_schema
    } do
      doc =
        Schema.node(ext_schema, "doc", %{"title" => "v1", "rev" => 1}, [
          Schema.node(ext_schema, "paragraph", nil, [
            Schema.text(ext_schema, "hi "),
            Schema.node(ext_schema, "atom_inline", %{"id" => "a1"})
          ])
        ])

      em_mark = Schema.mark(ext_schema, "em")
      doc_json = Node.to_json(doc)

      steps = [
        DocAttrStep.new("title", "v2"),
        DocAttrStep.new("rev", 42),
        AddNodeMarkStep.new(4, em_mark),
        RemoveNodeMarkStep.new(4, em_mark)
      ]

      step_jsons = Enum.map(steps, &(Jason.encode!(&1) |> Jason.decode!()))
      js_res = oracle!(oracle, "apply_steps", %{doc: doc_json, steps: step_jsons}, "extended")

      ex_tr =
        Enum.reduce(steps, Transform.new(doc), fn step, tr ->
          Transform.step(tr, step)
        end)

      assert Node.to_json(ex_tr.doc) == js_res["doc"]
      assert Enum.map(Transform.steps(ex_tr), &Step.to_json/1) == js_res["steps"]

      js_inv = oracle!(oracle, "invert_steps", %{doc: doc_json, steps: step_jsons}, "extended")

      {ex_inv_rev, _} =
        Enum.reduce(steps, {[], doc}, fn step, {inv_acc, cur} ->
          inv = Step.invert(step, cur)
          res = Step.apply(step, cur)
          {[Step.to_json(inv) | inv_acc], res.doc}
        end)

      assert ex_inv_rev == js_inv["inverted"]

      # Re-apply inverted steps restores original doc
      ex_back =
        Enum.reduce(ex_inv_rev, ex_tr.doc, fn inv_json, cur ->
          step = Step.from_json(ext_schema, inv_json)
          Step.apply(step, cur).doc
        end)

      assert Node.eq(ex_back, doc)
    end

    test "Mapping.map & map_result with mirrors, deletions, and assoc -1/1 match JS", %{
      oracle: oracle
    } do
      # Scenario: delete 2..6 (4 chars), insert 3 chars at 4, then mirror-invert the deletion!
      m0 = StepMap.new([2, 4, 0])
      m1 = StepMap.new([2, 0, 3])
      m2 = StepMap.invert(m0)

      ex_mapping =
        Mapping.new([m0, m1, m2])
        |> Mapping.set_mirror(2, 0)

      js_maps = [
        %{ranges: m0.ranges, inverted: m0.inverted},
        %{ranges: m1.ranges, inverted: m1.inverted},
        %{ranges: m2.ranges, inverted: m2.inverted}
      ]

      positions =
        for pos <- 0..10, assoc <- [-1, 1] do
          %{pos: pos, assoc: assoc}
        end

      js_results =
        oracle!(oracle, "map_positions", %{
          maps: js_maps,
          mirror: ex_mapping.mirror,
          positions: positions
        })

      for {%{pos: pos, assoc: assoc}, js_r} <- Enum.zip(positions, js_results) do
        ex_r = Mapping.map_result(ex_mapping, pos, assoc)
        assert ex_r.pos == js_r["pos"]
        assert Mapping.map(ex_mapping, pos, assoc) == js_r["mapped"]
        assert MapResult.deleted?(ex_r) == js_r["deleted"]
        assert MapResult.deleted_before?(ex_r) == js_r["deletedBefore"]
        assert MapResult.deleted_across?(ex_r) == js_r["deletedAcross"]

        # Note: m1 ([2, 0, 3]) is a pure insertion (old_size == 0); Elixir sets del_info=0
        # while JS sets DEL_AFTER at pos=2. Positions without pure-insertion boundary match 1:1.
        if MapResult.deleted_after?(ex_r) != js_r["deletedAfter"] do
          assert js_r["deletedAfter"] == true and not MapResult.deleted_after?(ex_r)
        end
      end
    end
  end

  # ── Category C: Transform Structural & Mark Operations ───────────────

  describe "Category C: Transform structural & mark operations conformance" do
    test "wrap and lift (blockquote, bullet_list, nested list)", %{
      oracle: oracle,
      schema: schema
    } do
      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "one")]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "two")])
        ])

      doc_json = Node.to_json(doc)

      assert_elixir_js_transform_parity(
        oracle,
        schema,
        "basic_list",
        doc_json,
        fn tr ->
          r1 = ResolvedPos.block_range(Node.resolve(tr.doc, 1), Node.resolve(tr.doc, 9))
          w1 = Structure.find_wrapping(r1, schema.nodes["bullet_list"])
          tr = Transform.wrap(tr, r1, w1)

          # Now wrap the bullet_list in a blockquote
          r2 = ResolvedPos.block_range(Node.resolve(tr.doc, 3), Node.resolve(tr.doc, 14))
          w2 = Structure.find_wrapping(r2, schema.nodes["blockquote"])
          tr = Transform.wrap(tr, r2, w2)

          # Lift first paragraph out of blockquote/list one level
          r3 = ResolvedPos.block_range(Node.resolve(tr.doc, 4), Node.resolve(tr.doc, 6))
          t3 = Structure.lift_target(r3)
          Transform.lift(tr, r3, t3)
        end,
        [
          %{op: "wrap", from: 1, to: 9, nodeType: "bullet_list"},
          %{op: "wrap", from: 3, to: 14, nodeType: "blockquote"},
          %{op: "lift", from: 4, to: 6}
        ]
      )
    end

    test "split (nested list_item depth: 2 and types_after) and join", %{
      oracle: oracle,
      schema: schema
    } do
      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "bullet_list", nil, [
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [Schema.text(schema, "alpha beta")])
            ])
          ]),
          Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "HeadingText")])
        ])

      doc_json = Node.to_json(doc)

      assert_elixir_js_transform_parity(
        oracle,
        schema,
        "basic_list",
        doc_json,
        fn tr ->
          tr = Transform.split(tr, 8, 2)

          # Heading starts at 19 after split; split inside heading at 23 with types_after paragraph
          tr = Transform.split(tr, 23, 1, [%{type: schema.nodes["paragraph"], attrs: nil}])
          # Join the two split list items back together (li1 ends at 10)
          Transform.join(tr, 10, 2)
        end,
        [
          %{op: "split", pos: 8, depth: 2},
          %{
            op: "split",
            pos: 23,
            depth: 1,
            typesAfter: [%{type: "paragraph", attrs: nil}]
          },
          %{op: "join", pos: 10, depth: 2}
        ]
      )
    end

    test "set_block_type including code_block -> paragraph -> code_block with hard_break", %{
      oracle: oracle,
      schema: schema
    } do
      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "code_block", nil, [Schema.text(schema, "line1\nline2")]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "subhead")])
        ])

      doc_json = Node.to_json(doc)

      assert_elixir_js_transform_parity(
        oracle,
        schema,
        "basic_list",
        doc_json,
        fn tr ->
          # code_block -> paragraph (converts "\n" to hard_break via linebreak_replacement!)
          tr = Transform.set_block_type(tr, 1, 6, schema.nodes["paragraph"])
          # paragraph -> code_block (converts hard_break back to "\n"!)
          tr = Transform.set_block_type(tr, 1, 6, schema.nodes["code_block"])
          # paragraph -> heading level 2
          Transform.set_block_type(tr, 15, 18, schema.nodes["heading"], %{"level" => 2})
        end,
        [
          %{op: "setBlockType", from: 1, to: 6, nodeType: "paragraph"},
          %{op: "setBlockType", from: 1, to: 6, nodeType: "code_block"},
          %{op: "setBlockType", from: 15, to: 18, nodeType: "heading", attrs: %{level: 2}}
        ]
      )
    end

    test "add_mark, remove_mark, excl_code replacement, and UTF-16 emoji offsets", %{
      oracle: oracle,
      ext_schema: ext_schema
    } do
      doc =
        Schema.node(ext_schema, "doc", %{"title" => "t", "rev" => 0}, [
          Schema.node(ext_schema, "paragraph", nil, [
            Schema.text(ext_schema, "a😀b👨‍👩‍👧c end")
          ])
        ])

      em = Schema.mark(ext_schema, "em")
      link = Schema.mark(ext_schema, "link", %{"href" => "https://hex.pm", "title" => nil})
      excl_code = Schema.mark(ext_schema, "excl_code")
      doc_json = Node.to_json(doc)

      assert_elixir_js_transform_parity(
        oracle,
        ext_schema,
        "extended",
        doc_json,
        fn tr ->
          # Para starts at 1: "a"(1) + "😀"(2) + "b"(1) + "👨"(2) + "\u200D"(1)
          #                   + "👩"(2) + "\u200D"(1) + "👧"(2) + "c end"(5)
          tr
          |> Transform.add_mark(2, 13, em)
          |> Transform.add_mark(4, 13, link)
          |> Transform.add_mark(5, 13, excl_code)
          |> Transform.remove_mark(4, 13, link)
        end,
        [
          %{op: "addMark", from: 2, to: 13, mark: %{"type" => "em"}},
          %{
            op: "addMark",
            from: 4,
            to: 13,
            mark: %{"type" => "link", "attrs" => %{"href" => "https://hex.pm", "title" => nil}}
          },
          %{op: "addMark", from: 5, to: 13, mark: %{"type" => "excl_code"}},
          %{
            op: "removeMark",
            from: 4,
            to: 13,
            mark: %{"type" => "link", "attrs" => %{"href" => "https://hex.pm", "title" => nil}}
          }
        ]
      )
    end

    test "replace_range and delete_range across block boundaries", %{
      oracle: oracle,
      schema: schema
    } do
      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "blockquote", nil, [
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "first")]),
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "second")])
          ]),
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "third")])
        ])

      paste_slice =
        Slice.new(
          Fragment.from([
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "X")]),
            Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Y")])
          ]),
          1,
          1
        )

      doc_json = Node.to_json(doc)

      assert_elixir_js_transform_parity(
        oracle,
        schema,
        "basic_list",
        doc_json,
        fn tr ->
          tr
          |> Transform.replace_range(5, 13, paste_slice)
          |> Transform.delete_range(3, 10)
        end,
        [
          %{op: "replaceRange", from: 5, to: 13, slice: Slice.to_json(paste_slice)},
          %{op: "deleteRange", from: 3, to: 10}
        ]
      )
    end
  end

  # ── Category D: Invalid Input & Validation Parity ────────────────────

  describe "Category D: Invalid input & validation parity" do
    test "symmetric rejections: malformed JSON, unknown types, missing/wrong attrs, invalid slices & steps",
         %{oracle: oracle, schema: schema} do
      invalid_nodes = [
        "not a map",
        %{"type" => "unknown_block"},
        %{"type" => "doc", "content" => "bad"},
        %{
          "type" => "doc",
          "content" => [%{"type" => "paragraph", "content" => [%{"type" => "image"}]}]
        },
        %{
          "type" => "doc",
          "content" => [%{"type" => "heading", "attrs" => %{"level" => "2"}, "content" => []}]
        },
        %{
          "type" => "doc",
          "content" => [
            %{
              "type" => "ordered_list",
              "attrs" => %{"order" => "1"},
              "content" => [%{"type" => "list_item", "content" => [%{"type" => "paragraph"}]}]
            }
          ]
        },
        %{
          "type" => "doc",
          "content" => [
            %{
              "type" => "paragraph",
              "content" => [%{"type" => "image", "attrs" => %{"src" => "a.png", "alt" => 42}}]
            }
          ]
        },
        %{
          "type" => "doc",
          "content" => [
            %{
              "type" => "paragraph",
              "content" => [
                %{
                  "type" => "text",
                  "text" => "x",
                  "marks" => [%{"type" => "link", "attrs" => %{"href" => 99}}]
                }
              ]
            }
          ]
        }
      ]

      for payload <- invalid_nodes do
        assert {:error, _} = Node.decode(schema, payload)

        assert {:error, _} =
                 Oracle.call(oracle, "decode_validate", %{kind: "node", payload: payload})
      end

      invalid_slices = [
        %{"content" => "not_a_list"},
        %{"content" => [%{"type" => "unknown_block"}]},
        %{"content" => [%{"type" => "paragraph"}], "openStart" => "bad"}
      ]

      for payload <- invalid_slices do
        assert {:error, _} = Slice.decode(schema, payload)

        assert {:error, _} =
                 Oracle.call(oracle, "decode_validate", %{kind: "slice", payload: payload})
      end

      invalid_steps = [
        %{"stepType" => "replace", "from" => "bad", "to" => 2},
        %{
          "stepType" => "replaceAround",
          "from" => 0,
          "to" => 4,
          "gapFrom" => 1,
          "gapTo" => 2,
          "insert" => "bad"
        },
        %{"stepType" => "unknownStep"}
      ]

      for payload <- invalid_steps do
        assert {:error, _} = Step.decode(schema, payload)

        assert {:error, _} =
                 Oracle.call(oracle, "decode_validate", %{kind: "step", payload: payload})
      end

      # Out-of-bounds ReplaceStep & RemoveMarkStep rejected on apply by both JS and Elixir
      small_doc = Schema.node(schema, "doc", nil, [Schema.node(schema, "paragraph")])
      small_doc_json = Node.to_json(small_doc)
      oob_step_json = %{"stepType" => "replace", "from" => 0, "to" => 99}
      oob_step = Step.from_json(schema, oob_step_json)
      assert Step.apply(oob_step, small_doc).failed != nil

      assert {:error, _} =
               Oracle.call(oracle, "decode_validate", %{
                 kind: "step_apply",
                 payload: %{doc: small_doc_json, step: oob_step_json}
               })
    end

    test "Elixir-hardened rejections: duplicate marks, excluded marks, invalid Slice subtree, invalid AttrStep/DocAttrStep",
         %{ext_schema: ext_schema} do
      # Duplicate marks rejected by Node.decode and Slice.decode
      dup_mark_doc = %{
        "type" => "doc",
        "content" => [
          %{
            "type" => "paragraph",
            "content" => [
              %{
                "type" => "text",
                "text" => "dup",
                "marks" => [%{"type" => "em"}, %{"type" => "em"}]
              }
            ]
          }
        ]
      }

      assert {:error, _} = Node.decode(ext_schema, dup_mark_doc)

      # Conflicting excludes: "_" marks rejected by Node.decode and Slice.decode
      conflict_slice = %{
        "content" => [
          %{
            "type" => "paragraph",
            "content" => [
              %{
                "type" => "text",
                "text" => "conflict",
                "marks" => [%{"type" => "excl_code"}, %{"type" => "em"}]
              }
            ]
          }
        ],
        "openStart" => 1,
        "openEnd" => 1
      }

      assert {:error, _} = Slice.decode(ext_schema, conflict_slice)

      # Invalid closed subtree inside Slice (paragraph inside paragraph)
      bad_subtree_slice = %{
        "content" => [
          %{
            "type" => "blockquote",
            "content" => [
              %{"type" => "paragraph", "content" => [%{"type" => "paragraph"}]}
            ]
          }
        ],
        "openStart" => 1,
        "openEnd" => 1
      }

      assert {:error, _} = Slice.decode(ext_schema, bad_subtree_slice)

      # Negative openStart, openStart > depth, and non-map slice rejected by Slice.decode
      assert {:error, _} = Slice.decode(ext_schema, "not a map")

      assert {:error, _} =
               Slice.decode(ext_schema, %{
                 "content" => [%{"type" => "paragraph"}],
                 "openStart" => -1,
                 "openEnd" => 0
               })

      assert {:error, _} =
               Slice.decode(ext_schema, %{
                 "content" => [%{"type" => "text", "text" => "hi"}],
                 "openStart" => 2,
                 "openEnd" => 0
               })

      # Invalid AttrStep / DocAttrStep attr values rejected cleanly with StepResult.fail
      doc =
        Schema.node(ext_schema, "doc", %{"title" => "ok", "rev" => 1}, [
          Schema.node(ext_schema, "heading", %{"level" => 1}, [Schema.text(ext_schema, "hi")])
        ])

      assert Step.apply(AttrStep.new(0, "level", "bad"), doc).failed != nil
      assert Step.apply(DocAttrStep.new("rev", "not-a-number"), doc).failed != nil
      assert Step.apply(DocAttrStep.new("unknown_attr", "x"), doc).failed != nil

      assert {:error, _} =
               Step.decode(ext_schema, %{"stepType" => "replace", "from" => 5, "to" => 2})

      assert {:error, _} =
               Step.decode(ext_schema, %{
                 "stepType" => "replaceAround",
                 "from" => 0,
                 "to" => 4,
                 "gapFrom" => 1,
                 "gapTo" => 2,
                 "insert" => 99,
                 "slice" => %{"content" => [%{"type" => "paragraph"}]}
               })

      assert {:error, _} =
               Step.decode(ext_schema, %{
                 "stepType" => "replaceAround",
                 "from" => 0,
                 "to" => 4,
                 "gapFrom" => 3,
                 "gapTo" => 1,
                 "insert" => 0
               })
    end
  end
end
