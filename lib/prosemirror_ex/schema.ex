defmodule ProsemirrorEx.Schema do
  @moduledoc """
  Built-in schema presets, positional composition helpers, and server-side list
  transforms matching the JavaScript ProseMirror and Tiptap ecosystems.

  These modules expose node and mark specifications (with separate `toDOM` and
  `parseDOM` rule tables automatically resolved by `ProsemirrorEx.HTML`, or
  opt-in `dom: true`) that can be passed to `ProsemirrorEx.Model.Schema.new/1`
  or composed into custom schemas.

  - `ProsemirrorEx.Schema.Basic` — `prosemirror-schema-basic` preset (`doc`,
    `paragraph`, `blockquote`, `horizontal_rule`, `heading`, `code_block`,
    `text`, `image`, `hard_break`, and `link`/`em`/`strong`/`code` marks).
  - `ProsemirrorEx.Schema.List` — `prosemirror-schema-list` node specs
    (`ordered_list`, `bullet_list`, `list_item`), `add_list_nodes/2-4`, and
    pure server-side list transforms (`wrap_in_list`, `split_list_item`,
    `lift_list_item`, `sink_list_item`).
  - `ProsemirrorEx.Schema.Tiptap` — Tiptap StarterKit v2 preset with camelCase
    wire names (`bulletList`, `orderedList`, `listItem`, `codeBlock`,
    `hardBreak`, `horizontalRule`, `bold`, `italic`, `strike`, `code`) and
    per-extension options.
  - `ProsemirrorEx.Schema.OrderedMap` — persistent ordered key-value map
    implementing `Access` and `Enumerable` for deterministic schema composition.
  """
end
