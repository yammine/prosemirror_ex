import { Schema } from "prosemirror-model";
import { schema as basicSchema } from "prosemirror-schema-basic";
import { addListNodes } from "prosemirror-schema-list";
import { tableNodes } from "prosemirror-tables";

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

export const tablesSchema = new Schema({
  nodes: basicListNodes.append(
    tableNodes({
      tableGroup: "block",
      cellContent: "block+",
      cellAttributes: {},
    })
  ),
  marks: basicSchema.spec.marks,
});

const tiptapCellAttrs = {
  colspan: { default: 1 },
  rowspan: { default: 1 },
  colwidth: { default: null },
};

export const tiptapSchema = new Schema({
  nodes: {
    doc: { content: "block+" },
    paragraph: { content: "inline*", group: "block" },
    blockquote: { content: "block+", group: "block", defining: true },
    horizontalRule: { group: "block" },
    heading: {
      attrs: { level: { default: 1, validate: "number" } },
      content: "inline*",
      group: "block",
      defining: true,
    },
    codeBlock: {
      attrs: { language: { default: null, validate: "string|null" } },
      content: "text*",
      marks: "",
      group: "block",
      code: true,
      defining: true,
    },
    text: { group: "inline" },
    hardBreak: {
      inline: true,
      group: "inline",
      selectable: false,
      linebreakReplacement: true,
    },
    bulletList: { content: "listItem+", group: "block list" },
    orderedList: {
      attrs: { start: { default: 1, validate: "number" } },
      content: "listItem+",
      group: "block list",
    },
    listItem: { content: "paragraph block*", defining: true },
    image: {
      inline: true,
      group: "inline",
      atom: true,
      draggable: true,
      attrs: {
        src: { default: null, validate: "string|null" },
        alt: { default: null, validate: "string|null" },
        title: { default: null, validate: "string|null" },
      },
    },
    taskList: { group: "block", content: "taskItem+" },
    taskItem: {
      content: "paragraph block*",
      defining: true,
      attrs: { checked: { default: false, validate: "boolean" } },
    },
    mention: {
      inline: true,
      group: "inline",
      atom: true,
      attrs: {
        id: { default: null, validate: "string|null" },
        label: { default: null, validate: "string|null" },
      },
    },
    table: {
      content: "tableRow+",
      group: "block",
      tableRole: "table",
      isolating: true,
    },
    tableRow: {
      content: "(tableCell | tableHeader)*",
      tableRole: "row",
    },
    tableCell: {
      content: "block+",
      attrs: tiptapCellAttrs,
      tableRole: "cell",
      isolating: true,
    },
    tableHeader: {
      content: "block+",
      attrs: tiptapCellAttrs,
      tableRole: "header_cell",
      isolating: true,
    },
  },
  marks: {
    link: {
      attrs: {
        href: { default: null, validate: "string|null" },
        target: { default: "_blank", validate: "string|null" },
        rel: { default: "noopener noreferrer nofollow", validate: "string|null" },
        class: { default: null, validate: "string|null" },
      },
      inclusive: false,
    },
    bold: {},
    italic: {},
    strike: {},
    underline: {},
    code: { code: true, excludes: "_" },
    highlight: {
      attrs: { color: { default: null, validate: "string|null" } },
    },
  },
});

export const schemas = {
  basic_list: basicListSchema,
  extended: extendedSchema,
  tables: tablesSchema,
  tiptap: tiptapSchema,
};

export function getSchema(name = "basic_list") {
  const schema = schemas[name];
  if (!schema) {
    throw new Error(`Unknown conformance schema: ${name}`);
  }
  return schema;
}
