import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { handleRequest } from "./oracle.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const fixturesDir = path.resolve(__dirname, "../fixtures");

// 1. Roundtrip all repository fixtures through upstream prosemirror-model
const fixtureFiles = fs
  .readdirSync(fixturesDir)
  .filter((f) => f.endsWith(".json"))
  .sort();

assert.ok(fixtureFiles.length >= 8, "Expected at least 8 JSON fixtures");

function normalizeJson(val) {
  return JSON.parse(JSON.stringify(val));
}

for (const file of fixtureFiles) {
  const doc = JSON.parse(fs.readFileSync(path.join(fixturesDir, file), "utf8"));
  const out = handleRequest({ op: "roundtrip_doc", schema: "basic_list", doc });
  assert.deepEqual(normalizeJson(out), doc, `Fixture roundtrip failed: ${file}`);
}

// 2. Empty Slice -> null
assert.equal(
  handleRequest({ op: "roundtrip_slice", schema: "basic_list", slice: null }),
  null
);

// 3. Transform + Mapping + Inversion smoke test
const baseDoc = {
  type: "doc",
  content: [{ type: "paragraph", content: [{ type: "text", text: "hello world" }] }],
};
const tx = handleRequest({
  op: "run_transform",
  schema: "basic_list",
  doc: baseDoc,
  ops: [
    { op: "addMark", from: 1, to: 6, mark: { type: "em" } },
    { op: "setBlockType", from: 1, to: 6, nodeType: "heading", attrs: { level: 2 } },
  ],
});
assert.equal(tx.doc.content[0].type, "heading");
assert.equal(tx.doc.content[0].attrs.level, 2);

const inv = handleRequest({
  op: "invert_steps",
  schema: "basic_list",
  doc: baseDoc,
  steps: tx.steps,
});
assert.deepEqual(normalizeJson(inv.doc), normalizeJson(tx.doc));

const back = handleRequest({
  op: "apply_steps",
  schema: "basic_list",
  doc: tx.doc,
  steps: inv.inverted,
});
assert.deepEqual(normalizeJson(back.doc), baseDoc);

// 4. Extended schema: DocAttrStep + excl_code + atom_inline
const extDoc = {
  type: "doc",
  attrs: { title: "v1", rev: 1 },
  content: [
    {
      type: "paragraph",
      content: [
        { type: "text", text: "hi " },
        { type: "atom_inline", attrs: { id: "a1" } },
      ],
    },
  ],
};
const extTx = handleRequest({
  op: "run_transform",
  schema: "extended",
  doc: extDoc,
  ops: [
    { op: "setDocAttribute", attr: "rev", value: 2 },
    { op: "addNodeMark", pos: 4, mark: { type: "em" } },
  ],
});
assert.equal(extTx.doc.attrs.rev, 2);
assert.deepEqual(extTx.doc.content[0].content[1].marks, [{ type: "em" }]);

// 5. map_step + merge_step smoke tests (verifies exact JS StepMap/AttrStep semantics)
const mappedAttrBefore = handleRequest({
  op: "map_step",
  schema: "basic_list",
  step: { stepType: "attr", pos: 5, attr: "level", value: 3 },
  maps: [{ ranges: [3, 0, 2], inverted: false }],
});
assert.deepEqual(mappedAttrBefore, { stepType: "attr", pos: 7, attr: "level", value: 3 });

const mappedAttrAtPos = handleRequest({
  op: "map_step",
  schema: "basic_list",
  step: { stepType: "attr", pos: 5, attr: "level", value: 3 },
  maps: [{ ranges: [5, 0, 2], inverted: false }],
});
assert.equal(mappedAttrAtPos, null);

const mergedReplace = handleRequest({
  op: "merge_step",
  schema: "basic_list",
  stepA: { stepType: "replace", from: 1, to: 1, slice: { content: [{ type: "text", text: "a" }] } },
  stepB: { stepType: "replace", from: 2, to: 2, slice: { content: [{ type: "text", text: "b" }] } },
});
assert.equal(mergedReplace.slice.content[0].text, "ab");

// 6. Tables schema + TableMap + table_op smoke test
const tableDoc = {
  type: "doc",
  content: [
    {
      type: "table",
      content: [
        {
          type: "table_row",
          content: [
            {
              type: "table_cell",
              attrs: { colspan: 1, rowspan: 1, colwidth: null },
              content: [{ type: "paragraph", content: [{ type: "text", text: "A" }] }],
            },
            {
              type: "table_cell",
              attrs: { colspan: 1, rowspan: 1, colwidth: null },
              content: [{ type: "paragraph", content: [{ type: "text", text: "B" }] }],
            },
          ],
        },
      ],
    },
  ],
};
const tmap = handleRequest({
  op: "table_op",
  schema: "tables",
  command: "tableMap",
  doc: tableDoc,
  tablePos: 0,
});
assert.equal(tmap.width, 2);
assert.equal(tmap.height, 1);

const addedRow = handleRequest({
  op: "table_op",
  schema: "tables",
  command: "addRowAfter",
  doc: tableDoc,
  from: 4,
});
assert.equal(addedRow.applied, true);
assert.equal(addedRow.doc.content[0].content.length, 2);

// 7. Tiptap full schema round-trip smoke test
const tiptapDoc = {
  type: "doc",
  content: [
    {
      type: "taskList",
      content: [
        {
          type: "taskItem",
          attrs: { checked: true },
          content: [{ type: "paragraph", content: [{ type: "text", text: "Ship v1.0" }] }],
        },
      ],
    },
  ],
};
assert.deepEqual(
  normalizeJson(handleRequest({ op: "roundtrip_doc", schema: "tiptap", doc: tiptapDoc })),
  tiptapDoc
);

console.log(
  `Conformance oracle JS self-test passed (${fixtureFiles.length} fixtures, 4 schemas, step/list/table oracles).`
);
