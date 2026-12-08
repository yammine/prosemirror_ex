defmodule ProsemirrorEx.Transform do
  @moduledoc """
  Document transformation via invertible, mappable, JSON-serializable steps.

  Ports [`prosemirror-transform`](https://github.com/ProseMirror/prosemirror-transform).
  A `%ProsemirrorEx.Transform{}` accumulates applied `Step` structs, pre-step
  documents, and a chained `ProsemirrorEx.Transform.Mapping`.

  Functions pattern-match on map keys (`%{doc: _, steps: _, docs: _, mapping: _}`)
  rather than strictly `%ProsemirrorEx.Transform{}` so custom transaction structs
  can extend it cleanly.

  > #### Internal Storage Order {: .info}
  >
  > For O(1) accumulation, the struct's `:steps` and `:docs` lists are stored
  > in reverse order internally. Always read them via `steps/1`, `docs/1`, and
  > `before/1` rather than accessing the raw list fields directly.

  ## Core Types

  * `ProsemirrorEx.Transform` — accumulates steps, pre-step docs, and position mappings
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
  * `ProsemirrorEx.Transform.Diff` — minimal invertible document diffing (`diff/2-3`, `diff!/2-3`)

  ## Examples

      iex> alias ProsemirrorEx.{Builder, Transform}
      iex> alias ProsemirrorEx.Model.{Node, Schema}
      iex> alias ProsemirrorEx.Schema.Tiptap
      iex> schema = Tiptap.schema()
      iex> {doc, tags} = Builder.node(schema, "doc", [Builder.node(schema, "paragraph", ["Hello <a>world<b>"])])
      iex> tr = Transform.new(doc) |> Transform.insert(tags["b"], Schema.text(schema, "!"))
      iex> Node.text_content(tr.doc)
      "Hello world!"
      iex> Node.eq(Transform.invert(tr).doc, doc)
      true
  """

  alias ProsemirrorEx.Model.{
    ContentMatch,
    Fragment,
    Mark,
    MarkType,
    Node,
    NodeRange,
    NodeType,
    Slice
  }

  alias ProsemirrorEx.Telemetry
  alias ProsemirrorEx.Transform.Diff
  alias ProsemirrorEx.Transform.Mark, as: TransformMark

  alias ProsemirrorEx.Transform.{
    AddNodeMarkStep,
    AttrStep,
    DocAttrStep,
    Mapping,
    RemoveNodeMarkStep,
    Replace,
    Step,
    StepMap,
    StepResult,
    Structure,
    TransformError
  }

  @enforce_keys [:doc]
  defstruct [:doc, steps: [], docs: [], mapping: nil]

  @type transform_like :: %{
          required(:doc) => Node.t(),
          required(:steps) => [Step.step()],
          required(:docs) => [Node.t()],
          required(:mapping) => Mapping.t(),
          optional(atom()) => term()
        }

  @type t :: %__MODULE__{
          doc: Node.t(),
          steps: [Step.step()],
          docs: [Node.t()],
          mapping: Mapping.t()
        }

  @doc "Create a new Transform starting with the given document."
  @spec new(Node.t()) :: t()
  def new(doc) do
    %__MODULE__{doc: doc, steps: [], docs: [], mapping: Mapping.new()}
  end

  @doc "The starting document (before any steps were applied)."
  @spec before(transform_like()) :: Node.t()
  def before(%{docs: [], doc: doc}), do: doc
  def before(%{docs: [_ | _] = docs}), do: List.last(docs)
  def before(%{doc: doc}), do: doc

  @doc "True when the document has been changed (when there are any steps)."
  @spec doc_changed?(transform_like()) :: boolean()
  def doc_changed?(%{steps: [_ | _]}), do: true
  def doc_changed?(%{steps: []}), do: false

  @doc "Return the applied steps in chronological order."
  @spec steps(transform_like()) :: [Step.step()]
  def steps(%{steps: steps}) when is_list(steps), do: Enum.reverse(steps)

  @doc "Return the pre-step documents in chronological order."
  @spec docs(transform_like()) :: [Node.t()]
  def docs(%{docs: docs}) when is_list(docs), do: Enum.reverse(docs)

  @doc """
  Invert all accumulated steps in `tr`, producing a new `Transform` starting
  from `tr.doc` whose resulting document equals `before(tr)`.
  """
  @spec invert(transform_like()) :: t()
  def invert(%{doc: doc, steps: rev_steps, docs: rev_docs}) do
    rev_steps
    |> Enum.zip(rev_docs)
    |> Enum.reduce(new(doc), fn {step_struct, pre_doc}, acc ->
      step(acc, Step.invert(step_struct, pre_doc))
    end)
  end

  @doc """
  Apply a new step in this transform, saving the result. Raises a
  `TransformError` when the step fails.
  """
  @spec step(tr, Step.step()) :: tr when tr: transform_like()
  def step(%{doc: _doc, steps: _steps, docs: _docs, mapping: _mapping} = tr, step_struct) do
    {tr, result} = maybe_step(tr, step_struct)

    if result.failed do
      raise TransformError, message: result.failed
    end

    tr
  end

  @doc """
  Try to apply a step in this transformation, ignoring it if it fails.
  Returns `{updated_tr, step_result}`.
  """
  @spec maybe_step(tr, Step.step()) :: {tr, StepResult.t()} when tr: transform_like()
  def maybe_step(%{doc: _doc, steps: _steps, docs: _docs, mapping: _mapping} = tr, step_struct) do
    case Telemetry.enabled_module() do
      {:ok, telemetry_mod} ->
        start_time = System.monotonic_time()
        {next_tr, result} = do_maybe_step(tr, step_struct)
        duration = System.monotonic_time() - start_time

        meta =
          if result.failed do
            %{step_type: step_struct.__struct__, status: :error, reason: result.failed}
          else
            %{step_type: step_struct.__struct__, status: :ok}
          end

        telemetry_mod.execute([:prosemirror_ex, :transform, :step], %{duration: duration}, meta)
        {next_tr, result}

      :disabled ->
        do_maybe_step(tr, step_struct)
    end
  end

  defp do_maybe_step(tr, step_struct) do
    result = Step.apply(step_struct, tr.doc)

    if result.failed do
      {tr, result}
    else
      {add_step(tr, step_struct, result.doc), result}
    end
  end

  @doc "Append an already-applied step and its resulting document to the transform in O(1) time."
  @spec add_step(tr, Step.step(), Node.t()) :: tr when tr: transform_like()
  def add_step(
        %{doc: doc, steps: steps, docs: docs, mapping: mapping} = tr,
        step_struct,
        new_doc
      ) do
    step_map = Step.step_map(step_struct)

    %{
      tr
      | doc: new_doc,
        steps: [step_struct | steps],
        docs: [doc | docs],
        mapping: Mapping.append_map(mapping, step_map)
    }
  end

  @doc """
  Return a single range, in post-transform document positions, that covers
  all content changed by this transform. Returns `nil` if no replacements
  are made. Note that this will ignore changes that add/remove marks without
  replacing the underlying content.
  """
  @spec changed_range(transform_like()) :: %{from: non_neg_integer(), to: non_neg_integer()} | nil
  def changed_range(%{steps: [], mapping: _mapping}), do: nil

  def changed_range(%{mapping: %Mapping{} = mapping}) do
    do_changed_range(Mapping.active_maps(mapping))
  end

  def changed_range(%{mapping: %{maps: maps, from: from_idx, to: to_idx}}) do
    active_maps = maps |> Enum.drop(from_idx) |> Enum.take(max(0, to_idx - from_idx))
    do_changed_range(active_maps)
  end

  defp do_changed_range(active_maps) do
    range =
      Enum.reduce(active_maps, nil, fn step_map, acc ->
        mapped_acc =
          case acc do
            nil ->
              nil

            {from_acc, to_acc} ->
              {
                StepMap.map(step_map, from_acc, 1),
                StepMap.map(step_map, to_acc, -1)
              }
          end

        StepMap.fold(step_map, mapped_acc, fn _old_start, _old_end, new_start, new_end, cur ->
          case cur do
            nil -> {new_start, new_end}
            {f, t} -> {min(f, new_start), max(t, new_end)}
          end
        end)
      end)

    case range do
      nil -> nil
      {from, to} -> %{from: from, to: to}
    end
  end

  # ── Mark helper delegates ────────────────────────────────────────────

  @doc "Add a mark to inline content between `from` and `to`."
  @spec add_mark(tr, non_neg_integer(), non_neg_integer(), Mark.t()) :: tr
        when tr: transform_like()
  def add_mark(tr, from, to, mark) do
    TransformMark.add_mark(tr, from, to, mark)
  end

  @doc """
  Remove marks from inline nodes between `from` and `to`. When `mark` is a
  single mark, remove precisely that mark. When it is a mark type, remove all
  marks of that type. When it is `nil`, remove all marks of any type.
  """
  @spec remove_mark(tr, non_neg_integer(), non_neg_integer(), Mark.t() | MarkType.t() | nil) :: tr
        when tr: transform_like()
  def remove_mark(tr, from, to, mark \\ nil) do
    TransformMark.remove_mark(tr, from, to, mark)
  end

  @doc """
  Removes all marks and nodes from the content of the node at `pos` that
  don't match the given new parent node type.
  """
  @spec clear_incompatible(tr, non_neg_integer(), NodeType.t(), ContentMatch.t() | nil, boolean()) ::
          tr
        when tr: transform_like()
  def clear_incompatible(tr, pos, parent_type, match \\ nil, clear_newlines \\ true) do
    TransformMark.clear_incompatible(tr, pos, parent_type, match, clear_newlines)
  end

  # ── Replace helper delegates ──────────────────────────────────────

  @doc "Replace a range of the document with a slice."
  @spec replace(tr, non_neg_integer(), non_neg_integer() | nil, Slice.t() | nil) :: tr
        when tr: transform_like()
  def replace(tr, from, to \\ nil, slice \\ nil) do
    to = to || from
    slice = slice || Slice.empty()
    step_val = Replace.replace_step(tr.doc, from, to, slice)
    if step_val, do: step(tr, step_val), else: tr
  end

  @doc "Replace a range of the document with a node or list of nodes."
  @spec replace_with(
          tr,
          non_neg_integer(),
          non_neg_integer(),
          Fragment.t() | Node.t() | [Node.t()]
        ) :: tr
        when tr: transform_like()
  def replace_with(tr, from, to, content) do
    replace(tr, from, to, Slice.new(Fragment.from(content), 0, 0))
  end

  @doc "Delete content between `from` and `to`."
  @spec delete(tr, non_neg_integer(), non_neg_integer()) :: tr when tr: transform_like()
  def delete(tr, from, to), do: replace(tr, from, to)

  @doc "Insert content at `pos`."
  @spec insert(tr, non_neg_integer(), Fragment.t() | Node.t() | [Node.t()]) :: tr
        when tr: transform_like()
  def insert(tr, pos, content) do
    replace(tr, pos, pos, Slice.new(Fragment.from(content), 0, 0))
  end

  @doc "WYSIWYG-aware replace across a range."
  @spec replace_range(tr, non_neg_integer(), non_neg_integer(), Slice.t()) :: tr
        when tr: transform_like()
  def replace_range(tr, from, to, slice) do
    Replace.replace_range(tr, from, to, slice)
  end

  @doc "WYSIWYG-aware replace with a single node."
  @spec replace_range_with(tr, non_neg_integer(), non_neg_integer(), Node.t()) :: tr
        when tr: transform_like()
  def replace_range_with(tr, from, to, node) do
    Replace.replace_range_with(tr, from, to, node)
  end

  @doc "Smart delete that expands to cover parent nodes when appropriate."
  @spec delete_range(tr, non_neg_integer(), non_neg_integer()) :: tr when tr: transform_like()
  def delete_range(tr, from, to) do
    Replace.delete_range(tr, from, to)
  end

  # ── Structure helper delegates ─────────────────────────────────────

  @doc "Lift the content in the given range to the given target depth."
  @spec lift(tr, NodeRange.t(), non_neg_integer()) :: tr when tr: transform_like()
  def lift(tr, range, target) do
    Structure.lift(tr, range, target)
  end

  @doc "Wrap the content in the given range in the given wrapper nodes."
  @spec wrap(tr, NodeRange.t(), [Structure.node_spec()]) :: tr when tr: transform_like()
  def wrap(tr, range, wrappers) do
    Structure.wrap(tr, range, wrappers)
  end

  @doc """
  Set the type of all textblocks (partly) between `from` and `to`.

  Supports 3-, 4-, and 5-argument calls:
  - `set_block_type(tr, from, type)` — converts the block at `from` (`to` defaults to `from`, `attrs` to `nil`)
  - `set_block_type(tr, from, to, type)` — converts blocks in `from..to` (`attrs` defaults to `nil`)
  - `set_block_type(tr, from, to, type, attrs)` — passes explicit `attrs` map or function
  """
  @spec set_block_type(tr, non_neg_integer(), NodeType.t()) :: tr when tr: transform_like()
  def set_block_type(tr, from, %NodeType{} = type) do
    Structure.set_block_type(tr, from, from, type, nil)
  end

  @spec set_block_type(tr, non_neg_integer(), non_neg_integer() | nil, NodeType.t()) :: tr
        when tr: transform_like()
  def set_block_type(tr, from, to, %NodeType{} = type) do
    Structure.set_block_type(tr, from, to || from, type, nil)
  end

  @spec set_block_type(
          tr,
          non_neg_integer(),
          non_neg_integer() | nil,
          NodeType.t(),
          map() | (Node.t() -> map() | nil) | nil
        ) :: tr
        when tr: transform_like()
  def set_block_type(tr, from, to, %NodeType{} = type, attrs) do
    Structure.set_block_type(tr, from, to || from, type, attrs)
  end

  @doc "Change the type, attributes, and/or marks of the node at `pos`."
  @spec set_node_markup(
          tr,
          non_neg_integer(),
          NodeType.t() | nil,
          map() | nil,
          [Mark.t()] | nil
        ) :: tr
        when tr: transform_like()
  def set_node_markup(tr, pos, type \\ nil, attrs \\ nil, marks \\ nil) do
    Structure.set_node_markup(tr, pos, type, attrs, marks)
  end

  @doc "Split the node at the given position."
  @spec split(tr, non_neg_integer(), non_neg_integer(), [map() | nil] | nil) :: tr
        when tr: transform_like()
  def split(tr, pos, depth \\ 1, types_after \\ nil) do
    Structure.split(tr, pos, depth, types_after)
  end

  @doc "Join the blocks around the given position."
  @spec join(tr, non_neg_integer(), non_neg_integer()) :: tr when tr: transform_like()
  def join(tr, pos, depth \\ 1) do
    Structure.join(tr, pos, depth)
  end

  # ── Node mark & attribute steps ─────────────────────────────────────

  @doc "Add a mark to the node at `pos`."
  @spec add_node_mark(tr, non_neg_integer(), Mark.t()) :: tr when tr: transform_like()
  def add_node_mark(%{doc: _doc, steps: _steps, docs: _docs, mapping: _mapping} = tr, pos, mark) do
    step(tr, AddNodeMarkStep.new(pos, mark))
  end

  @doc """
  Remove a mark from the node at `pos`. `mark` may be a `Mark` struct
  or a `MarkType` (in which case all marks of that type on the node are removed).
  """
  @spec remove_node_mark(tr, non_neg_integer(), Mark.t() | MarkType.t()) :: tr
        when tr: transform_like()
  def remove_node_mark(
        %{doc: doc, steps: _steps, docs: _docs, mapping: _mapping} = tr,
        pos,
        %MarkType{} = mark_type
      ) do
    node = Node.node_at(doc, pos)

    if !node do
      raise TransformError, message: "No node at position #{pos}"
    end

    Enum.reduce(node.marks || [], tr, fn m, acc ->
      if m.type.name == mark_type.name do
        step(acc, RemoveNodeMarkStep.new(pos, m))
      else
        acc
      end
    end)
  end

  def remove_node_mark(
        %{doc: _doc, steps: _steps, docs: _docs, mapping: _mapping} = tr,
        pos,
        %Mark{} = mark
      ) do
    step(tr, RemoveNodeMarkStep.new(pos, mark))
  end

  @doc "Set a single attribute on the node at `pos`."
  @spec set_node_attribute(tr, non_neg_integer(), String.t(), any()) :: tr
        when tr: transform_like()
  def set_node_attribute(tr, pos, attr, value) do
    step(tr, AttrStep.new(pos, attr, value))
  end

  @doc "Set a document-level attribute."
  @spec set_doc_attribute(tr, String.t(), any()) :: tr when tr: transform_like()
  def set_doc_attribute(tr, attr, value) do
    step(tr, DocAttrStep.new(attr, value))
  end

  @doc """
  Compute a minimal, valid, invertible `ProsemirrorEx.Transform` from `doc_a`
  to `doc_b` within the same schema.

  Returns `{:ok, tr}` or `{:error, reason}`.
  """
  @spec diff(term(), term(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def diff(doc_a, doc_b, opts \\ []) do
    Diff.diff(doc_a, doc_b, opts)
  end

  @doc """
  Compute a minimal, valid, invertible `ProsemirrorEx.Transform` from `doc_a`
  to `doc_b` within the same schema, raising `ArgumentError` or `TransformError`
  on invalid inputs.
  """
  @spec diff!(Node.t(), Node.t(), keyword()) :: t()
  def diff!(doc_a, doc_b, opts \\ []) do
    Diff.diff!(doc_a, doc_b, opts)
  end
end
