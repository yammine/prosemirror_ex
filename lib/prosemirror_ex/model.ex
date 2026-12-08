defmodule ProsemirrorEx.Model do
  @moduledoc """
  Immutable document model, schema compiler, content-expression DFA, and wire
  JSON serialization matching the JavaScript ProseMirror ecosystem.

  Ports [`prosemirror-model`](https://github.com/ProseMirror/prosemirror-model).
  Documents are persistent trees of `ProsemirrorEx.Model.Node` structs whose
  children are stored in `ProsemirrorEx.Model.Fragment` containers and whose
  inline annotations are represented as sorted lists of `ProsemirrorEx.Model.Mark`
  structs.

  ## Position Model

  Document positions are flat non-negative integers:

  * Position `0` sits immediately before the first child of the root document.
  * Each non-leaf node contributes an opening token (`+1`) and a closing token
    (`+1`) around its content.
  * Leaf non-text nodes (such as `image` or `hard_break`) have size `1`.
  * Text nodes are indexed in **UTF-16 code units** via `ProsemirrorEx.Model.Utf16`
    to match JavaScript `String.prototype.length` and `.slice/2` semantics (BMP
    codepoints count as `1`, supplementary-plane codepoints such as emoji count
    as `2`).

  ## Core Types

  * `ProsemirrorEx.Model.Schema` — compiled document schema, node/mark factories,
    validation, and opt-in `:persistent_term` caching (`register/2`, `fetch/1`)
  * `ProsemirrorEx.Model.Node` — block, inline, leaf, and text nodes, safe JSON
    decoding (`decode/3`), validation (`validate/1`), traversal, slicing, and
    replacement
  * `ProsemirrorEx.Model.Fragment` — ordered child sequences with automatic
    adjacent text-node merging
  * `ProsemirrorEx.Model.Mark` — inline formatting annotations and canonical
    mark-set operations
  * `ProsemirrorEx.Model.NodeType` & `ProsemirrorEx.Model.MarkType` — compiled
    node and mark definitions
  * `ProsemirrorEx.Model.ContentMatch` — pure immutable DFA compiled from
    ProseMirror content expressions (`"block+"`, `"paragraph inline*"`, etc.)

  ## Positions, Slicing & Diffing

  * `ProsemirrorEx.Model.ResolvedPos` — rich position context (ancestors, depth,
    offsets, marks at position, block ranges)
  * `ProsemirrorEx.Model.NodeRange` — flat sibling ranges used by structural
    transforms (`lift`, `wrap`)
  * `ProsemirrorEx.Model.Slice` — document fragments with `open_start` /
    `open_end` depths for cut/paste and replacement
  * `ProsemirrorEx.Model.Replace` — core open-depth fitting and splice engine
  * `ProsemirrorEx.Model.Diff` — fragment divergence helpers (`find_diff_start/3`,
    `find_diff_end/4`)

  ## Utilities & Exceptions

  * `ProsemirrorEx.Model.Utf16` — UTF-16 code-unit length, slicing, byte-offset
    conversion, and surrogate-pair boundary checks
  * `ProsemirrorEx.Model.RangeError` — raised on out-of-range positions or child
    indices
  * `ProsemirrorEx.Model.ReplaceError` — raised when a replacement or cut
    violates structural or UTF-16 surrogate invariants
  """
end
