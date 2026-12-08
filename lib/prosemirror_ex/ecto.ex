defmodule ProsemirrorEx.Ecto do
  @moduledoc """
  Optional Ecto integration for storing, casting, migrating, and validating
  ProseMirror documents (`%ProsemirrorEx.Model.Node{}`) in `:map` / `jsonb`
  columns.

  Compiled only when the optional `:ecto` dependency is available in the host
  application.

  - `ProsemirrorEx.Ecto.Type` — `Ecto.ParameterizedType` for `Ecto.Schema`
    fields with schema-aware casting/dumping, size/depth/node/mark guardrails,
    lazy `ProsemirrorEx.Migration` upcasters on `load/3`, and LiveView
    `form_value/1` formatting.
  - `ProsemirrorEx.Ecto.Validators` — `Ecto.Changeset` validators
    (`validate_document/3`, `validate_not_empty/3`, `validate_max_bytes/4`,
    `validate_max_depth/4`, `validate_allowed_nodes/4`,
    `validate_allowed_marks/4`) supporting both `ProsemirrorEx.Ecto.Type`
    fields and raw `:map` JSON fields.
  """
end
