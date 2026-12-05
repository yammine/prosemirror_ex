defmodule ProsemirrorEx.Transform do
  @moduledoc """
  Document transformation via invertible, mappable, serializable steps.

  Ports [`prosemirror-transform`](https://github.com/ProseMirror/prosemirror-transform).

  ## Core Types

  * `ProsemirrorEx.Transform.Transform` — accumulates steps, pre-step docs, and position mappings
  * `ProsemirrorEx.Transform.Step` — step behaviour, dispatch helpers, and custom JSON registry
  * `ProsemirrorEx.Transform.StepResult` — result of applying a step to a document
  * `ProsemirrorEx.Transform.StepMap` — position mapping triples for a single change
  * `ProsemirrorEx.Transform.Mapping` — chained `StepMap` pipeline with mirror recovery
  * `ProsemirrorEx.Transform.Mappable` — protocol for mappable position transformers

  ## Built-in Step Types

  * `ProsemirrorEx.Transform.ReplaceStep`
  * `ProsemirrorEx.Transform.ReplaceAroundStep`
  * `ProsemirrorEx.Transform.AddMarkStep`
  * `ProsemirrorEx.Transform.RemoveMarkStep`
  * `ProsemirrorEx.Transform.AddNodeMarkStep`
  * `ProsemirrorEx.Transform.RemoveNodeMarkStep`
  * `ProsemirrorEx.Transform.AttrStep`
  * `ProsemirrorEx.Transform.DocAttrStep`

  ## Algorithms

  * `ProsemirrorEx.Transform.Replace` — WYSIWYG-aware range replacement (`replace_step`, `replace_range`, `delete_range`)
  * `ProsemirrorEx.Transform.Structure` — structural operations (`lift`, `wrap`, `split`, `join`, `set_block_type`, `set_node_markup`)
  * `ProsemirrorEx.Transform.Mark` — inline mark helpers (`add_mark`, `remove_mark`, `clear_incompatible`)
  * `ProsemirrorEx.Transform.Diff` — document diffing (`diff/2-3`)
  """

  alias ProsemirrorEx.Model.Node
  alias ProsemirrorEx.Transform.{Diff, Transform}

  @doc """
  Compute a `ProsemirrorEx.Transform.Transform` that transforms `doc_a` into `doc_b`
  within the same schema.
  """
  @spec diff(Node.t(), Node.t(), keyword()) :: Transform.t()
  def diff(doc_a, doc_b, opts \\ []) do
    Diff.diff(doc_a, doc_b, opts)
  end
end
