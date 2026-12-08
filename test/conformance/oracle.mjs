import readline from "node:readline";
import { fileURLToPath } from "node:url";
import { Node, Slice } from "prosemirror-model";
import { EditorState, TextSelection } from "prosemirror-state";
import {
  liftListItem,
  sinkListItem,
  splitListItem,
  wrapInList,
} from "prosemirror-schema-list";
import {
  CellSelection,
  TableMap,
  addColumnAfter,
  addColumnBefore,
  addRowAfter,
  addRowBefore,
  deleteColumn,
  deleteRow,
  fixTables,
  mergeCells,
  setCellAttr,
  splitCell,
  toggleHeader,
  toggleHeaderCell,
} from "prosemirror-tables";
import {
  Mapping,
  Step,
  StepMap,
  Transform,
  canJoin,
  canSplit,
  dropPoint,
  findWrapping,
  insertPoint,
  joinPoint,
  liftTarget,
} from "prosemirror-transform";
import { getSchema } from "./schemas.mjs";

function serializeMaps(mapping) {
  return mapping.maps.map((m) => ({
    ranges: Array.from(m.ranges),
    inverted: Boolean(m.inverted),
  }));
}

function buildMapping(maps, mirror) {
  const stepMaps = maps.map((m) => new StepMap(m.ranges, Boolean(m.inverted)));
  return new Mapping(stepMaps, mirror ?? undefined);
}

function runCommand(state, command) {
  let resultTr = null;
  const applied = command(state, (tr) => {
    resultTr = tr;
  });
  if (!applied || !resultTr) {
    return { applied: false, doc: state.doc.toJSON(), steps: [] };
  }
  resultTr.doc.check();
  return {
    applied: true,
    doc: resultTr.doc.toJSON(),
    steps: resultTr.steps.map((s) => s.toJSON()),
  };
}

function applyTransformOp(tr, schema, op) {
  switch (op.op) {
    case "wrap": {
      const range = tr.doc.resolve(op.from).blockRange(tr.doc.resolve(op.to));
      if (!range) throw new Error("No blockRange for wrap");
      const wrappers = findWrapping(
        range,
        schema.nodes[op.nodeType],
        op.attrs ?? null
      );
      if (!wrappers) throw new Error("No valid wrapping found");
      return tr.wrap(range, wrappers);
    }
    case "lift": {
      const range = tr.doc.resolve(op.from).blockRange(tr.doc.resolve(op.to));
      if (!range) throw new Error("No blockRange for lift");
      const target = liftTarget(range);
      if (target === null || target === undefined) {
        throw new Error("No valid lift target");
      }
      return tr.lift(range, target);
    }
    case "split": {
      const typesAfter = op.typesAfter
        ? op.typesAfter.map((t) =>
            t === null
              ? null
              : { type: schema.nodes[t.type], attrs: t.attrs ?? null }
          )
        : undefined;
      return tr.split(op.pos, op.depth ?? 1, typesAfter);
    }
    case "join":
      return tr.join(op.pos, op.depth ?? 1);
    case "setBlockType":
      return tr.setBlockType(
        op.from,
        op.to,
        schema.nodes[op.nodeType],
        op.attrs ?? null
      );
    case "setNodeMarkup":
      return tr.setNodeMarkup(
        op.pos,
        op.nodeType ? schema.nodes[op.nodeType] : null,
        op.attrs ?? null,
        op.marks ? op.marks.map((m) => schema.markFromJSON(m)) : undefined
      );
    case "addMark":
      return tr.addMark(op.from, op.to, schema.markFromJSON(op.mark));
    case "removeMark": {
      let markArg = null;
      if (op.mark) {
        markArg = op.byType
          ? schema.marks[op.mark]
          : schema.markFromJSON(op.mark);
      }
      return tr.removeMark(op.from, op.to, markArg);
    }
    case "replaceRange":
      return tr.replaceRange(
        op.from,
        op.to,
        Slice.fromJSON(schema, op.slice)
      );
    case "deleteRange":
      return tr.deleteRange(op.from, op.to);
    case "addNodeMark":
      return tr.addNodeMark(op.pos, schema.markFromJSON(op.mark));
    case "removeNodeMark":
      return tr.removeNodeMark(
        op.pos,
        op.byType ? schema.marks[op.mark] : schema.markFromJSON(op.mark)
      );
    case "setNodeAttribute":
      return tr.setNodeAttribute(op.pos, op.attr, op.value);
    case "setDocAttribute":
      return tr.setDocAttribute(op.attr, op.value);
    default:
      throw new Error(`Unknown transform op: ${op.op}`);
  }
}

function runStructureQuery(doc, schema, q) {
  switch (q.query) {
    case "canSplit": {
      const typesAfter = q.typesAfter
        ? q.typesAfter.map((t) =>
            t === null
              ? null
              : { type: schema.nodes[t.type], attrs: t.attrs ?? null }
          )
        : undefined;
      return canSplit(doc, q.pos, q.depth ?? 1, typesAfter);
    }
    case "canJoin":
      return canJoin(doc, q.pos);
    case "liftTarget": {
      const range = doc.resolve(q.from).blockRange(doc.resolve(q.to));
      if (!range) return null;
      const target = liftTarget(range);
      return target ?? null;
    }
    case "findWrapping": {
      const range = doc.resolve(q.from).blockRange(doc.resolve(q.to));
      if (!range) return null;
      const wrappers = findWrapping(
        range,
        schema.nodes[q.nodeType],
        q.attrs ?? null
      );
      if (!wrappers) return null;
      return wrappers.map((w) => ({
        type: w.type.name,
        attrs: w.attrs ?? null,
      }));
    }
    case "joinPoint": {
      const res = joinPoint(doc, q.pos, q.dir ?? -1);
      return res ?? null;
    }
    case "insertPoint": {
      const res = insertPoint(doc, q.pos, schema.nodes[q.nodeType]);
      return res ?? null;
    }
    case "dropPoint": {
      const res = dropPoint(doc, q.pos, Slice.fromJSON(schema, q.slice));
      return res ?? null;
    }
    default:
      throw new Error(`Unknown structure query: ${q.query}`);
  }
}

function runListOp(doc, schema, req) {
  const from = req.from;
  const to = req.to ?? req.from;
  const state = EditorState.create({
    doc,
    selection: TextSelection.create(doc, from, to),
  });

  switch (req.command) {
    case "wrapInList":
      return runCommand(
        state,
        wrapInList(schema.nodes[req.listType], req.attrs ?? null)
      );
    case "splitListItem":
      return runCommand(
        state,
        splitListItem(schema.nodes[req.itemType ?? "list_item"], req.attrs)
      );
    case "liftListItem":
      return runCommand(
        state,
        liftListItem(schema.nodes[req.itemType ?? "list_item"])
      );
    case "sinkListItem":
      return runCommand(
        state,
        sinkListItem(schema.nodes[req.itemType ?? "list_item"])
      );
    default:
      throw new Error(`Unknown list_op command: ${req.command}`);
  }
}

function runTableOp(doc, schema, req) {
  if (req.command === "tableMap") {
    const tableNode = doc.nodeAt(req.tablePos ?? 0);
    if (!tableNode) throw new Error(`No table at pos ${req.tablePos ?? 0}`);
    const map = TableMap.get(tableNode);
    return {
      width: map.width,
      height: map.height,
      map: Array.from(map.map),
      problems: map.problems ?? null,
    };
  }

  if (req.command === "fixTables") {
    const state = EditorState.create({ doc });
    const tr = fixTables(state);
    if (!tr) {
      return { fixed: false, doc: doc.toJSON(), steps: [] };
    }
    tr.doc.check();
    return {
      fixed: true,
      doc: tr.doc.toJSON(),
      steps: tr.steps.map((s) => s.toJSON()),
    };
  }

  let selection;
  if (req.anchorCell !== undefined && req.headCell !== undefined) {
    selection = CellSelection.create(doc, req.anchorCell, req.headCell);
  } else {
    const from = req.from ?? req.pos;
    const to = req.to ?? from;
    selection = TextSelection.create(doc, from, to);
  }

  const state = EditorState.create({ doc, selection });

  switch (req.command) {
    case "addRowBefore":
      return runCommand(state, addRowBefore);
    case "addRowAfter":
      return runCommand(state, addRowAfter);
    case "deleteRow":
      return runCommand(state, deleteRow);
    case "addColumnBefore":
      return runCommand(state, addColumnBefore);
    case "addColumnAfter":
      return runCommand(state, addColumnAfter);
    case "deleteColumn":
      return runCommand(state, deleteColumn);
    case "mergeCells":
      return runCommand(state, mergeCells);
    case "splitCell":
      return runCommand(state, splitCell);
    case "toggleHeaderRow":
      return runCommand(state, toggleHeader("row"));
    case "toggleHeaderColumn":
      return runCommand(state, toggleHeader("column"));
    case "toggleHeaderCell":
      return runCommand(state, toggleHeaderCell);
    case "setCellAttr":
      return runCommand(state, setCellAttr(req.attr, req.value));
    default:
      throw new Error(`Unknown table_op command: ${req.command}`);
  }
}

export function handleRequest(req) {
  const schema = getSchema(req.schema ?? "basic_list");

  switch (req.op) {
    case "roundtrip_doc": {
      const node = Node.fromJSON(schema, req.doc);
      node.check();
      return node.toJSON();
    }
    case "roundtrip_slice": {
      const slice = Slice.fromJSON(schema, req.slice);
      return slice.toJSON();
    }
    case "slice_doc": {
      const node = Node.fromJSON(schema, req.doc);
      const slice = node.slice(req.from, req.to, Boolean(req.includeParents));
      return { slice: slice.toJSON(), size: slice.size };
    }
    case "apply_steps": {
      const tr = new Transform(Node.fromJSON(schema, req.doc));
      for (const stepJson of req.steps) {
        const step = Step.fromJSON(schema, stepJson);
        tr.step(step);
      }
      if (req.check !== false) tr.doc.check();
      return {
        doc: tr.doc.toJSON(),
        steps: tr.steps.map((s) => s.toJSON()),
        maps: serializeMaps(tr.mapping),
      };
    }
    case "invert_steps": {
      let cur = Node.fromJSON(schema, req.doc);
      const inverted = [];
      for (const stepJson of req.steps) {
        const step = Step.fromJSON(schema, stepJson);
        const res = step.apply(cur);
        if (res.failed) throw new Error(res.failed);
        inverted.unshift(step.invert(cur).toJSON());
        cur = res.doc;
      }
      return { doc: cur.toJSON(), inverted };
    }
    case "map_positions": {
      const mapping = buildMapping(req.maps, req.mirror);
      return req.positions.map(({ pos, assoc = 1 }) => {
        const r = mapping.mapResult(pos, assoc);
        return {
          pos: r.pos,
          mapped: mapping.map(pos, assoc),
          deleted: r.deleted,
          deletedBefore: r.deletedBefore,
          deletedAfter: r.deletedAfter,
          deletedAcross: r.deletedAcross,
        };
      });
    }
    case "map_step": {
      const step = Step.fromJSON(schema, req.step);
      const mapping = buildMapping(req.maps, req.mirror);
      const mapped = step.map(mapping);
      return mapped ? mapped.toJSON() : null;
    }
    case "merge_step": {
      const stepA = Step.fromJSON(schema, req.stepA);
      const stepB = Step.fromJSON(schema, req.stepB);
      const merged = stepA.merge(stepB);
      return merged ? merged.toJSON() : null;
    }
    case "structure_query": {
      const doc = Node.fromJSON(schema, req.doc);
      return req.queries.map((q) => runStructureQuery(doc, schema, q));
    }
    case "list_op": {
      const doc = Node.fromJSON(schema, req.doc);
      return runListOp(doc, schema, req);
    }
    case "table_op": {
      const doc = Node.fromJSON(schema, req.doc);
      return runTableOp(doc, schema, req);
    }
    case "run_transform": {
      let tr = new Transform(Node.fromJSON(schema, req.doc));
      for (const op of req.ops) {
        tr = applyTransformOp(tr, schema, op);
      }
      tr.doc.check();
      return {
        doc: tr.doc.toJSON(),
        steps: tr.steps.map((s) => s.toJSON()),
        maps: serializeMaps(tr.mapping),
      };
    }
    case "decode_validate": {
      switch (req.kind) {
        case "node": {
          const n = Node.fromJSON(schema, req.payload);
          n.check();
          return n.toJSON();
        }
        case "slice":
          return Slice.fromJSON(schema, req.payload).toJSON();
        case "mark":
          return schema.markFromJSON(req.payload).toJSON();
        case "step":
          return Step.fromJSON(schema, req.payload).toJSON();
        case "step_apply": {
          const doc = Node.fromJSON(schema, req.payload.doc);
          const step = Step.fromJSON(schema, req.payload.step);
          const res = step.apply(doc);
          if (res.failed) throw new Error(res.failed);
          res.doc.check();
          return res.doc.toJSON();
        }
        default:
          throw new Error(`Unknown decode_validate kind: ${req.kind}`);
      }
    }
    default:
      throw new Error(`Unknown op: ${req.op}`);
  }
}

function startServer() {
  const rl = readline.createInterface({
    input: process.stdin,
    crlfDelay: Infinity,
  });

  rl.on("line", (line) => {
    if (!line.trim()) return;
    let id = null;
    try {
      const req = JSON.parse(line);
      id = req.id ?? null;
      const result = handleRequest(req);
      process.stdout.write(JSON.stringify({ id, ok: true, result }) + "\n");
    } catch (err) {
      process.stdout.write(
        JSON.stringify({
          id,
          ok: false,
          error: err?.message ?? String(err),
        }) + "\n"
      );
    }
  });
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  startServer();
}
