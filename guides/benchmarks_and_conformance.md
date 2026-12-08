# Benchmarks & JS Conformance

`ProsemirrorEx` v1.0.0 backs its claims of JavaScript ProseMirror wire-format parity and production BEAM throughput with two automated verification suites run in CI:

1. **Cross-Language JS ProseMirror Conformance Suite (`test/conformance/`)** — 34 end-to-end ExUnit tests asserting byte-for-byte parity against a live Node.js oracle running 6 official upstream ProseMirror npm packages.
2. **Benchee Performance & Linear Scaling Suite (`bench/prosemirror_bench.exs`)** — 3 suites proving O(N) linear scaling, sub-millisecond large-document pipelines, and >180K steps/sec live `Authority.Server` throughput.

---

## Cross-Language JS ProseMirror Conformance

Every test in `test/conformance/conformance_test.exs` spawns a persistent Node.js oracle (`test/conformance/oracle.mjs`) executing the official upstream packages pinned in `test/conformance/package.json`:

| Upstream JS Package | Pinned Version | Verified Elixir Surface |
|---|---:|---|
| `prosemirror-model` | `1.25.4` | `Model.{Schema,Node,Fragment,Mark,Slice,ResolvedPos,Utf16}` |
| `prosemirror-transform` | `1.11.0` | All 8 `Step` types, `Step.map`, `Step.merge`, `Step.invert`, `Mapping`, `MapResult`, `Replace`, `Structure`, `Mark`, `Transform.diff!` |
| `prosemirror-schema-basic` | `1.2.4` | `Schema.Basic` nodes, marks, attrs, wire JSON |
| `prosemirror-schema-list` | `1.5.1` | `Schema.List` (`wrap_in_list`, `split_list_item`, `sink_list_item`, `lift_list_item`) |
| `prosemirror-state` | `1.4.4` | `EditorState` / `TextSelection` command oracle harness |
| `prosemirror-tables` | `1.8.5` | `Tables.TableMap`, `fix_tables`, `add/delete` row & col, `merge_cells`, `split_cell`, `toggle_header_*`, `set_cell_attr` |

### Conformance Coverage (34 Tests across 7 Categories)

| Category | Verified Guarantees |
|---|---|
| **A. Document & Slice JSON** | All 8 fixture JSON docs, deep nesting (>5 levels), full Basic+List nodes/marks, empty `Fragment`/`Slice` -> `null`, open slices with UTF-16 supplementary-plane emojis (`😀`, ZWJ sequences), `tables` spans & `colwidth`, and full 19-node/7-mark `Tiptap.full_schema()` wire round-trip |
| **B. All 8 Step Types & Mapping** | Bidirectional JSON round-trip & inversion for `ReplaceStep`, `ReplaceAroundStep`, `AddMarkStep`, `RemoveMarkStep`, `AttrStep`, `DocAttrStep`, `AddNodeMarkStep`, `RemoveNodeMarkStep`; `Step.map/2` over pure insertions, deletions & mirrors; `Step.merge/2`; exact `MapResult` bitmasks (`deleted`, `deletedBefore`, `deletedAfter`, `deletedAcross`) including pure-insertion parity (`old_size == 0`) |
| **C. Structural, Mark & Diff Ops** | `wrap`, `lift`, `split`, `join`, `set_block_type` (incl. `linebreakReplacement`), `set_node_markup`, `add_mark`/`remove_mark`/`excludes: "_"`, `replace_range`, `delete_range`, all 7 `Structure` queries (`can_split`, `can_join`, `lift_target`, `find_wrapping`, `join_point`, `insert_point`, `drop_point`), and replaying Elixir `Transform.diff!/2` steps & inversions in JS |
| **D. Validation & Surrogate Safety** | Symmetric rejection of malformed nodes, slices, marks, steps, out-of-bounds applications, duplicate/excluded marks, invalid closed subtrees, plus Elixir-hardened UTF-16 surrogate-splitting step guards |
| **E. `prosemirror-schema-list`** | Exact document parity for `wrap_in_list`, `split_list_item` (middle & nested empty item), `sink_list_item`, and `lift_list_item` |
| **F. `prosemirror-tables`** | Exact parity for `TableMap.get/1`, `fix_tables/1`, `add_row_{before,after}`, `delete_row`, `add_column_{before,after}`, `delete_column`, `merge_cells`, `split_cell`, `toggle_header_{row,column,cell}`, and `set_cell_attr` |

Run locally:

```bash
npm --prefix test/conformance ci
npm --prefix test/conformance test
PROSEMIRROR_CONFORMANCE=1 mix test --only conformance
```

---

## Performance Benchmarks

Measured via `BENCH_MARKDOWN=1 BENCH_WARMUP=0.2 BENCH_TIME=0.5 mix run bench/prosemirror_bench.exs` on Linux (AMD RYZEN AI MAX, Elixir 1.20.4 / Erlang/OTP 29.1.1 with BEAM JIT enabled).

### Suite 1: Linear Scaling Verification (100 ops vs. 1,000 ops)

A 10x workload increase yields an ~10x runtime ratio across core accumulation, position mapping, and collaborative authority paths — proving zero quadratic regressions:

| Operation | 100 ops (avg) | 1,000 ops (avg) | Ratio (10x = linear) |
|---|---:|---:|---:|
| `Authority.receive_steps` | 269.68 us | 2.63 ms | **9.75x** |
| `Transform.add_step` | 10.96 us | 111.97 us | **10.22x** |
| `Transform.step (apply + accumulate)` | 266.78 us | 2.78 ms | **10.42x** |
| `Mapping.map` | 1.96 us | 22.65 us | **11.55x** |
| `Mapping.append_map` | 5.41 us | 65.95 us | **12.19x** |

### Suite 2: Large-Document Pipelines (100 Top-Level Blocks)

Representative rich document containing 100 blocks (headings, formatted paragraphs, bullet lists, blockquotes, code blocks; UTF-16 size `8,955`, `12,415` bytes HTML, `9,813` bytes Markdown):

| Benchmark | Throughput (ips) | Average | Median | p99 |
|---|---:|---:|---:|---:|
| JSON round-trip (`to_json` + `from_json`) | 4.15 K | 240.76 us | 239.50 us | 273.70 us |
| `Markdown.to_markdown/2` | 1.88 K | 530.62 us | 528.53 us | 608.06 us |
| `HTML.to_html/2` | 1.32 K | 755.14 us | 769.32 us | 829.47 us |
| `HTML.to_heex/2` | 1.21 K | 825.32 us | 774.45 us | 1.28 ms |
| `Markdown.parse/3` | 791.8 | 1.26 ms | 1.23 ms | 1.58 ms |
| `Transform.diff/2` | 550.5 | 1.82 ms | 1.74 ms | 3.35 ms |
| `HTML.parse/3` | 419.1 | 2.39 ms | 2.30 ms | 3.06 ms |

### Suite 3: Full v1.0 Ecosystem & Server Throughput

| Benchmark | Throughput (ips) | Average | Median | p99 |
|---|---:|---:|---:|---:|
| `Schema.fetch!/1` (`:persistent_term` cache) | **18.30 M** | 54.6 ns | 40.0 ns | 80.0 ns |
| `Authority.Server.receive_steps/4` (live JSON GenServer) | **180.32 K** | 5.55 us | 5.22 us | 9.09 us |
| `Tables` (`TableMap` + `add_row` + `fix_tables`, 10×6 grid) | 10.50 K | 95.26 us | 94.14 us | 121.42 us |
| `Search.find!/3` (regex, 100 blocks) | 8.74 K | 114.43 us | 113.48 us | 128.12 us |
| `Search.find!/3` (literal, 100 blocks) | 8.47 K | 118.06 us | 116.34 us | 127.58 us |
| `Tiptap.full_schema/0` + `Schema.fingerprint/1` | 4.13 K | 242.27 us | 237.17 us | 321.34 us |
| `Search.replace_all/4` (100 blocks) | 2.86 K | 349.48 us | 346.81 us | 521.42 us |
| `Migration.migrate!/3` (3-stage upcaster, 100 blocks) | 2.23 K | 448.18 us | 436.28 us | 675.66 us |
| `StreamCursor` (100 tokens + concurrent human edits) | 571.7 | 1.75 ms | 1.70 ms | 2.61 ms |
| `Extract` (`toc` + `sections` + `Text.stats`, 100 blocks) | 524.5 | 1.91 ms | 1.90 ms | 2.01 ms |

### Compact Schema ETF Sizes & Fingerprints

| Schema Preset | Nodes / Marks | ETF Size (`term_to_binary`) | SHA-256 Prefix (`Schema.fingerprint/1`) |
|---|---:|---:|---|
| `ProsemirrorEx.Schema.Basic.schema/0` | 9 / 4 | 76,145 B | `84e8fea3d15f8ea0...` |
| `ProsemirrorEx.Schema.Tiptap.schema/0` | 11 / 6 | 131,973 B | `344d2e542216f63e...` |
| `ProsemirrorEx.Schema.Tiptap.full_schema/0` | 19 / 7 | 340,605 B | `dc99b9684272716b...` |

Reproduce on your own hardware:

```bash
BENCH_MARKDOWN=1 mix run bench/prosemirror_bench.exs
```
