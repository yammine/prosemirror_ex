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

console.log(`Conformance oracle JS self-test passed (${fixtureFiles.length} fixtures).`);
