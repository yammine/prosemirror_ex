import { Schema } from "prosemirror-model";
import { schema as basicSchema } from "prosemirror-schema-basic";
import { addListNodes } from "prosemirror-schema-list";

const basicNodesWithLbr = basicSchema.spec.nodes.update("hard_break", {
  ...basicSchema.spec.nodes.get("hard_break"),
  linebreakReplacement: true,
});

const basicListNodes = addListNodes(basicNodesWithLbr, "paragraph block*", "block");

export const basicListSchema = new Schema({
  nodes: basicListNodes,
  marks: basicSchema.spec.marks,
});

const extendedNodes = basicListNodes
  .update("doc", {
    content: "block+",
    attrs: {
      title: { default: "", validate: "string" },
      rev: { default: 0, validate: "number" },
    },
  })
  .addToEnd("atom_inline", {
    inline: true,
    group: "inline",
    atom: true,
    attrs: {
      id: { default: "0", validate: "string" },
    },
  });

const extendedMarks = basicSchema.spec.marks.addToEnd("excl_code", {
  code: true,
  excludes: "_",
});

export const extendedSchema = new Schema({
  nodes: extendedNodes,
  marks: extendedMarks,
});

export const schemas = {
  basic_list: basicListSchema,
  extended: extendedSchema,
};

export function getSchema(name = "basic_list") {
  const schema = schemas[name];
  if (!schema) {
    throw new Error(`Unknown conformance schema: ${name}`);
  }
  return schema;
}
