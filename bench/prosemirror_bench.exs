# ProsemirrorEx Performance & Scaling Benchmarks
#
# Measures:
#   1. Bounded / linear (non-quadratic) scaling across 100 vs 1,000 operations:
#      - Transform.add_step/3 (O(1) step & doc accumulation)
#      - Transform.step/2 (full ReplaceStep apply + accumulate)
#      - Mapping.append_map/2 (O(1) step map append)
#      - Mapping.map/2 (linear position mapping across N step maps)
#      - Authority.receive_steps/4 (O(1) amortized queue append across N batches)
#   2. Representative large-document operations (~100 blocks of rich prose):
#      - JSON round-trip (Node.to_json/1 + Node.from_json/2)
#      - HTML.to_html/1 and HTML.parse/2
#      - Markdown.to_markdown/2 and Markdown.parse/2
#      - Transform.diff/2
#
# Usage:
#   mix run bench/prosemirror_bench.exs
#
# Configuration via environment variables:
#   BENCH_WARMUP=0.2       Warmup duration in seconds (default: 0.2)
#   BENCH_TIME=0.5         Measurement duration in seconds (default: 0.5)
#   BENCH_MEMORY_TIME=0.0  Memory measurement duration in seconds (default: 0.0)

alias ProsemirrorEx.{Authority, HTML, Markdown}
alias ProsemirrorEx.Model.{Fragment, Node, Schema, Slice}
alias ProsemirrorEx.Schema.{Basic, List}
alias ProsemirrorEx.Transform
alias ProsemirrorEx.Transform.{Mapping, ReplaceStep, Step, StepMap}

defmodule ProsemirrorEx.Bench.Fixtures do
  @moduledoc false

  def parse_float_env(var, default) do
    case System.get_env(var) do
      nil ->
        default

      raw ->
        case Float.parse(raw) do
          {val, _} when val >= 0.0 -> val
          _ -> default
        end
    end
  end

  def schema do
    Schema.new(%{
      "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
      "marks" => Basic.marks()
    })
  end

  def seed_doc(schema) do
    Schema.node(schema, "doc", nil, [
      Schema.node(schema, "paragraph", nil, [
        Schema.text(schema, "seed document text")
      ])
    ])
  end

  def constant_replace_step(schema) do
    ReplaceStep.new(
      1,
      2,
      Slice.new(Fragment.from(Schema.text(schema, "s")), 0, 0)
    )
  end

  def scaling_input(schema, count) do
    doc = seed_doc(schema)
    step = constant_replace_step(schema)
    %{doc: next_doc} = Step.apply(step, doc)
    step_map = StepMap.new([1, 0, 1])

    mapping =
      Enum.reduce(1..count, Mapping.new(), fn _idx, acc ->
        Mapping.append_map(acc, step_map)
      end)

    %{
      count: count,
      doc: doc,
      next_doc: next_doc,
      step: step,
      step_map: step_map,
      mapping: mapping,
      auth: Authority.new(schema, doc)
    }
  end

  def large_doc(schema, section_count \\ 20) do
    strong = Schema.mark(schema, "strong")
    em = Schema.mark(schema, "em")
    code = Schema.mark(schema, "code")
    link = Schema.mark(schema, "link", %{"href" => "https://prosemirror.net"})

    blocks =
      Enum.flat_map(1..section_count, fn idx ->
        heading =
          Schema.node(schema, "heading", %{"level" => 2}, [
            Schema.text(schema, "Section #{idx}: Collaborative Editing Architecture")
          ])

        paragraph =
          Schema.node(schema, "paragraph", nil, [
            Schema.text(schema, "Paragraph #{idx} discusses "),
            Schema.text(schema, "immutable document trees", [strong]),
            Schema.text(schema, ", invertible "),
            Schema.text(schema, "Transform", [code]),
            Schema.text(schema, " steps, and "),
            Schema.text(schema, "operational transformation", [em]),
            Schema.text(schema, " as described in "),
            Schema.text(schema, "ProseMirror", [link]),
            Schema.text(schema, " for server-side Elixir workflows.")
          ])

        list =
          Schema.node(schema, "bullet_list", nil, [
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [
                Schema.text(schema, "Step validation and schema conformance (#{idx}.1)")
              ])
            ]),
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [
                Schema.text(schema, "Position mapping and mirror recovery (#{idx}.2)")
              ])
            ])
          ])

        quote_block =
          Schema.node(schema, "blockquote", nil, [
            Schema.node(schema, "paragraph", nil, [
              Schema.text(
                schema,
                "Quoted note #{idx}: steps remain compact, serializable, and deterministic."
              )
            ])
          ])

        code_block =
          Schema.node(schema, "code_block", nil, [
            Schema.text(schema, "tr = Transform.new(doc) |> Transform.insert(1, text_node)")
          ])

        [heading, paragraph, list, quote_block, code_block]
      end)

    Schema.node(schema, "doc", nil, blocks)
  end

  def modified_large_doc(schema, doc) do
    # Mutate blocks within a bounded window so Transform.diff/2 exercises
    # prefix/suffix trimming across the full document plus DP block alignment
    # and inline Myers diffing.
    children = doc.content.content
    mid = div(length(children), 2)
    strong = Schema.mark(schema, "strong")

    updated =
      children
      |> Enum.with_index()
      |> Enum.map(fn {node, idx} ->
        cond do
          idx == mid - 4 ->
            Schema.node(schema, "paragraph", nil, [
              Schema.text(schema, "Revised opening section with "),
              Schema.text(schema, "updated emphasis", [strong]),
              Schema.text(schema, " for realistic diff benchmarking.")
            ])

          idx == mid ->
            Schema.node(schema, "heading", %{"level" => 2}, [
              Schema.text(schema, "Updated Section: Collaborative Editing Benchmarks")
            ])

          idx == mid + 4 ->
            Schema.node(schema, "code_block", nil, [
              Schema.text(schema, "{:ok, tr} = Transform.diff(doc_a, doc_b)")
            ])

          true ->
            node
        end
      end)

    Schema.node(schema, "doc", nil, updated)
  end

  def print_scaling_ratios(suite) do
    IO.puts(
      "\n=== Scaling Summary (1,000 ops / 100 ops average runtime ratio; ~10x = linear) ==="
    )

    suite.scenarios
    |> Enum.group_by(& &1.name)
    |> Enum.sort_by(fn {name, _} -> name end)
    |> Enum.each(fn {name, scenarios} ->
      by_input =
        Map.new(scenarios, fn s -> {s.input_name, s.run_time_data.statistics.average} end)

      with avg_100 when is_number(avg_100) and avg_100 > 0 <- Map.get(by_input, "100 ops"),
           avg_1000 when is_number(avg_1000) <- Map.get(by_input, "1,000 ops") do
        ratio = Float.round(avg_1000 / avg_100, 2)
        IO.puts("  #{String.pad_trailing(name, 38)} #{ratio}x")
      end
    end)

    IO.puts("")
  end
end

warmup = ProsemirrorEx.Bench.Fixtures.parse_float_env("BENCH_WARMUP", 0.2)
time = ProsemirrorEx.Bench.Fixtures.parse_float_env("BENCH_TIME", 0.5)
memory_time = ProsemirrorEx.Bench.Fixtures.parse_float_env("BENCH_MEMORY_TIME", 0.0)

schema = ProsemirrorEx.Bench.Fixtures.schema()

scaling_inputs = %{
  "100 ops" => ProsemirrorEx.Bench.Fixtures.scaling_input(schema, 100),
  "1,000 ops" => ProsemirrorEx.Bench.Fixtures.scaling_input(schema, 1_000)
}

IO.puts("Running Suite 1: Bounded / Linear Scaling (100 vs 1,000 ops)")

scaling_suite =
  Benchee.run(
    %{
      "Transform.add_step" => fn %{doc: doc, next_doc: next_doc, step: step, count: count} ->
        Enum.reduce(1..count, Transform.new(doc), fn _idx, tr ->
          Transform.add_step(tr, step, next_doc)
        end)
      end,
      "Transform.step (apply + accumulate)" => fn %{doc: doc, step: step, count: count} ->
        Enum.reduce(1..count, Transform.new(doc), fn _idx, tr ->
          Transform.step(tr, step)
        end)
      end,
      "Mapping.append_map" => fn %{step_map: step_map, count: count} ->
        Enum.reduce(1..count, Mapping.new(), fn _idx, mapping ->
          Mapping.append_map(mapping, step_map)
        end)
      end,
      "Mapping.map" => fn %{mapping: mapping} ->
        Mapping.map(mapping, 10)
      end,
      "Authority.receive_steps" => fn %{auth: auth, step: step, count: count} ->
        Enum.reduce(0..(count - 1), auth, fn version, acc ->
          {:ok, next_auth} = Authority.receive_steps(acc, "bench-client", version, [step])
          next_auth
        end)
      end
    },
    inputs: scaling_inputs,
    warmup: warmup,
    time: time,
    memory_time: memory_time,
    print: [fast_warning: false]
  )

ProsemirrorEx.Bench.Fixtures.print_scaling_ratios(scaling_suite)

large_doc = ProsemirrorEx.Bench.Fixtures.large_doc(schema, 20)
large_doc_v2 = ProsemirrorEx.Bench.Fixtures.modified_large_doc(schema, large_doc)
large_html = HTML.to_html(large_doc)
large_markdown = Markdown.to_markdown(large_doc, schema: schema)

IO.puts(
  "Running Suite 2: Large-Document Operations " <>
    "(#{length(large_doc.content.content)} top-level blocks, " <>
    "doc size=#{large_doc.content.size}, " <>
    "html=#{byte_size(large_html)}B, md=#{byte_size(large_markdown)}B)"
)

Benchee.run(
  %{
    "JSON round-trip (to_json + from_json)" => fn ->
      large_doc
      |> Node.to_json()
      |> then(&Node.from_json(schema, &1))
    end,
    "HTML.to_html" => fn ->
      HTML.to_html(large_doc)
    end,
    "HTML.parse" => fn ->
      {:ok, _doc} = HTML.parse(schema, large_html)
    end,
    "Markdown.to_markdown" => fn ->
      Markdown.to_markdown(large_doc, schema: schema)
    end,
    "Markdown.parse" => fn ->
      {:ok, _doc} = Markdown.parse(schema, large_markdown)
    end,
    "Transform.diff" => fn ->
      {:ok, _tr} = Transform.diff(large_doc, large_doc_v2)
    end
  },
  warmup: warmup,
  time: time,
  memory_time: memory_time,
  print: [fast_warning: false]
)
