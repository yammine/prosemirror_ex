defmodule ProsemirrorEx.Changeset.StreamCursor do
  @moduledoc """
  Tracks a streaming AI insertion cursor in a ProseMirror document, mapping
  its position across concurrent edits and emitting invertible `Transform`
  steps for each incoming UTF-8 text chunk.
  """

  alias ProsemirrorEx.Model.{Fragment, Mark, Node, NodeType, ResolvedPos, Schema, Slice, Utf16}
  alias ProsemirrorEx.Transform
  alias ProsemirrorEx.Transform.{Mappable, Mapping, MapResult, ReplaceStep, Step, TransformError}

  defstruct [:pos, :anchor, marks: nil, assoc: 1, deleted: false, status: :active]

  @type status :: :active | :deleted | :finalized | :cancelled

  @type t :: %__MODULE__{
          pos: non_neg_integer(),
          anchor: non_neg_integer(),
          marks: [Mark.t()] | nil,
          assoc: integer(),
          deleted: boolean(),
          status: status()
        }

  @doc """
  Initialize a `StreamCursor` at UTF-16 position `pos` in `doc`.

  Options:
  - `:marks` — explicit list of `Mark.t()` to apply to inserted chunks (defaults to `ResolvedPos.marks/1` at `pos`)
  - `:assoc` — mapping bias (`-1` or `1`, defaults to `1`)
  - `:anchor` — initial anchor offset (defaults to `pos`)
  """
  @spec new(Node.t(), non_neg_integer(), keyword()) :: t()
  def new(%Node{} = doc, pos, opts \\ []) when is_integer(pos) and is_list(opts) do
    Keyword.validate!(opts, [:marks, :assoc, :anchor])
    doc_size = (doc.content || Fragment.empty()).size

    if pos < 0 or pos > doc_size do
      raise ArgumentError, "StreamCursor position #{pos} out of range 0..#{doc_size}"
    end

    rpos = Node.resolve(doc, pos)

    if mid_surrogate_rpos?(rpos) do
      raise ArgumentError, "StreamCursor position #{pos} splits a UTF-16 surrogate pair"
    end

    parent = ResolvedPos.parent(rpos)

    unless Node.inline_content(parent) do
      raise ArgumentError,
            "StreamCursor position #{pos} is not inside an inline-content node (#{parent.type.name})"
    end

    marks =
      if Keyword.has_key?(opts, :marks) do
        Keyword.get(opts, :marks)
      else
        ResolvedPos.marks(rpos)
      end

    assoc = Keyword.get(opts, :assoc, 1)
    anchor = Keyword.get(opts, :anchor, pos)

    %__MODULE__{
      pos: pos,
      anchor: anchor,
      marks: marks,
      assoc: assoc,
      deleted: false,
      status: :active
    }
  end

  @doc """
  Insert a UTF-8 `chunk` at the cursor's current position in `doc`.

  Returns `{:ok, %Transform{} = tr, next_cursor}` on success (a zero-step
  `Transform` when `chunk == ""`), or `{:error, reason}` when the cursor is
  deleted, finalized, cancelled, or the input/position is invalid.
  """
  @spec insert(t(), Node.t(), String.t()) :: {:ok, Transform.t(), t()} | {:error, term()}
  def insert(%__MODULE__{deleted: true}, _doc, _chunk), do: {:error, :cursor_deleted}
  def insert(%__MODULE__{status: :deleted}, _doc, _chunk), do: {:error, :cursor_deleted}
  def insert(%__MODULE__{status: :finalized}, _doc, _chunk), do: {:error, :cursor_finalized}
  def insert(%__MODULE__{status: :cancelled}, _doc, _chunk), do: {:error, :cursor_cancelled}

  def insert(%__MODULE__{}, _doc, chunk) when not is_binary(chunk), do: {:error, :invalid_utf8}

  def insert(%__MODULE__{} = cursor, %Node{} = doc, chunk) do
    cond do
      not String.valid?(chunk) ->
        {:error, :invalid_utf8}

      chunk == "" ->
        {:ok, Transform.new(doc), cursor}

      true ->
        apply_chunk_insert(cursor, doc, chunk)
    end
  end

  def insert(%__MODULE__{}, _doc, _chunk), do: {:error, :invalid_doc}

  defp apply_chunk_insert(cursor, doc, chunk) do
    doc_size = (doc.content || Fragment.empty()).size
    schema = doc.type && Map.get(doc.type, :schema)

    cond do
      is_nil(schema) ->
        {:error, :missing_schema}

      cursor.pos < 0 or cursor.pos > doc_size ->
        {:error, :invalid_position}

      true ->
        insert_at_resolved(cursor, doc, schema, chunk)
    end
  end

  defp insert_at_resolved(cursor, doc, schema, chunk) do
    rpos = Node.resolve(doc, cursor.pos)
    parent = ResolvedPos.parent(rpos)

    if mid_surrogate_rpos?(rpos) or not Node.inline_content(parent) do
      {:error, :invalid_position}
    else
      allowed_marks = NodeType.allowed_marks(parent.type, cursor.marks || [])
      text_node = Schema.text(schema, chunk, allowed_marks)
      slice = Slice.new(Fragment.from(text_node), 0, 0)
      step = ReplaceStep.new(cursor.pos, cursor.pos, slice)

      case apply_step(doc, step) do
        {:ok, tr} ->
          chunk_len = Utf16.length(chunk)
          {:ok, tr, %{cursor | pos: cursor.pos + chunk_len}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Map the cursor through a `Mapping`, `StepMap`, `Transform`, or any `Mappable`.

  Sets `deleted: true` and `status: :deleted` when a deletion spans strictly
  across the cursor position (`MapResult.deleted_across?/1`). Cursors already in
  a terminal state (`:deleted`, `:finalized`, or `:cancelled`) are returned
  unchanged.
  """
  @spec map(t(), Mapping.t() | Transform.t() | Mappable.t()) :: t()
  def map(%__MODULE__{deleted: true} = cursor, _mappable), do: cursor

  def map(%__MODULE__{status: status} = cursor, _mappable)
      when status in [:deleted, :finalized, :cancelled],
      do: cursor

  def map(%__MODULE__{} = cursor, %{mapping: %Mapping{} = mapping}) do
    map(cursor, mapping)
  end

  def map(%__MODULE__{} = cursor, mappable) do
    res = Mappable.map_result(mappable, cursor.pos, cursor.assoc)

    new_anchor =
      if cursor.anchor == cursor.pos do
        res.pos
      else
        min(Mappable.map(mappable, cursor.anchor, 1), res.pos)
      end

    is_deleted = MapResult.deleted_across?(res)

    %{
      cursor
      | pos: res.pos,
        anchor: new_anchor,
        deleted: is_deleted,
        status: if(is_deleted, do: :deleted, else: cursor.status)
    }
  end

  @doc """
  Return the ordered `{from, to}` UTF-16 range streamed by this cursor so far.
  """
  @spec range(t()) :: {non_neg_integer(), non_neg_integer()}
  def range(%__MODULE__{anchor: anchor, pos: pos}) do
    {min(anchor, pos), max(anchor, pos)}
  end

  @doc """
  Replace the entire streamed range (`anchor..pos`) in `doc` with `content`
  (a string, `%Node{}` including a full parsed root `"doc"` node, list of nodes,
  `%Fragment{}`, or `%Slice{}`) using `ProsemirrorEx.Transform.replace_range/4`.

  Handles both inline replacements and multi-block rich structures (headings,
  lists, tables, paragraphs) as well as streamed ranges whose endpoints sit at
  divergent tree depths after concurrent edits.

  Returns `{:ok, %Transform{} = tr, next_cursor}` or `{:error, reason}`.
  """
  @spec replace(t(), Node.t(), String.t() | Node.t() | [Node.t()] | Fragment.t() | Slice.t()) ::
          {:ok, Transform.t(), t()} | {:error, term()}
  def replace(%__MODULE__{deleted: true}, _doc, _content), do: {:error, :cursor_deleted}
  def replace(%__MODULE__{status: :deleted}, _doc, _content), do: {:error, :cursor_deleted}
  def replace(%__MODULE__{status: :finalized}, _doc, _content), do: {:error, :cursor_finalized}
  def replace(%__MODULE__{status: :cancelled}, _doc, _content), do: {:error, :cursor_cancelled}

  def replace(%__MODULE__{} = cursor, %Node{} = doc, content) do
    {from, to} = range(cursor)
    doc_size = (doc.content || Fragment.empty()).size
    schema = doc.type && Map.get(doc.type, :schema)

    cond do
      from < 0 or to > doc_size ->
        {:error, :invalid_position}

      mid_surrogate?(doc, from) or mid_surrogate?(doc, to) ->
        {:error, :invalid_position}

      not valid_replace_content?(content) ->
        {:error, :invalid_content}

      is_binary(content) and not String.valid?(content) ->
        {:error, :invalid_utf8}

      is_binary(content) and is_nil(schema) ->
        {:error, :missing_schema}

      true ->
        slice = build_replace_slice(doc, from, content, schema, cursor.marks || [])

        case safe_transform(fn ->
               Transform.replace_range(Transform.new(doc), from, to, slice)
             end) do
          {:ok, tr} ->
            new_anchor = Mapping.map(tr.mapping, from, -1)
            new_pos = Mapping.map(tr.mapping, to, 1)
            {:ok, tr, %{cursor | anchor: min(new_anchor, new_pos), pos: new_pos}}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  def replace(%__MODULE__{}, _doc, _content), do: {:error, :invalid_doc}

  defp valid_replace_content?(content) when is_binary(content), do: true
  defp valid_replace_content?(%Slice{}), do: true
  defp valid_replace_content?(%Fragment{}), do: true
  defp valid_replace_content?(%Node{}), do: true
  defp valid_replace_content?(nodes) when is_list(nodes), do: proper_node_list?(nodes)
  defp valid_replace_content?(_), do: false

  defp proper_node_list?([]), do: true
  defp proper_node_list?([%Node{} | rest]), do: proper_node_list?(rest)
  defp proper_node_list?(_), do: false

  defp build_replace_slice(_doc, _from, "", _schema, _marks), do: Slice.empty()

  defp build_replace_slice(doc, from, text, schema, marks) when is_binary(text) do
    parent = doc |> Node.resolve(from) |> ResolvedPos.parent()
    allowed_marks = NodeType.allowed_marks(parent.type, marks)
    Slice.new(Fragment.from(Schema.text(schema, text, allowed_marks)), 0, 0)
  end

  defp build_replace_slice(_doc, _from, %Slice{} = slice, _schema, _marks), do: slice

  defp build_replace_slice(_doc, _from, %Fragment{} = frag, _schema, _marks),
    do: Slice.new(frag, 0, 0)

  defp build_replace_slice(doc, _from, %Node{} = node, schema, _marks) do
    if root_doc_node?(node, doc, schema) do
      Slice.new(node.content || Fragment.empty(), 0, 0)
    else
      Slice.new(Fragment.from(node), 0, 0)
    end
  end

  defp build_replace_slice(_doc, _from, nodes, _schema, _marks),
    do: Slice.new(Fragment.from(nodes), 0, 0)

  defp root_doc_node?(%Node{type: %{name: name}}, doc, schema) when is_binary(name) do
    top_name =
      if schema != nil and schema.top_node_type != nil do
        schema.top_node_type.name
      else
        doc.type.name
      end

    name == top_name
  end

  defp root_doc_node?(_node, _doc, _schema), do: false

  @doc """
  Cancel the stream and delete any content streamed between `anchor` and `pos`.

  Uses `ProsemirrorEx.Transform.delete_range/3` so cancellation succeeds cleanly
  even when concurrent edits split or wrapped content across divergent tree depths.

  Returns `{:ok, %Transform{} = tr, cancelled_cursor}` or `{:error, reason}`.
  """
  @spec cancel(t(), Node.t()) :: {:ok, Transform.t(), t()} | {:error, term()}
  def cancel(%__MODULE__{deleted: true}, _doc), do: {:error, :cursor_deleted}
  def cancel(%__MODULE__{status: :deleted}, _doc), do: {:error, :cursor_deleted}
  def cancel(%__MODULE__{status: :finalized}, _doc), do: {:error, :cursor_finalized}
  def cancel(%__MODULE__{status: :cancelled}, _doc), do: {:error, :cursor_cancelled}

  def cancel(%__MODULE__{} = cursor, %Node{} = doc) do
    {from, to} = range(cursor)
    doc_size = (doc.content || Fragment.empty()).size

    cond do
      from < 0 or to > doc_size ->
        {:error, :invalid_position}

      mid_surrogate?(doc, from) or mid_surrogate?(doc, to) ->
        {:error, :invalid_position}

      from == to ->
        {:ok, Transform.new(doc), %{cursor | pos: from, anchor: from, status: :cancelled}}

      true ->
        case safe_transform(fn -> Transform.delete_range(Transform.new(doc), from, to) end) do
          {:ok, tr} ->
            new_pos = Mapping.map(tr.mapping, from, -1)
            {:ok, tr, %{cursor | pos: new_pos, anchor: new_pos, status: :cancelled}}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  def cancel(%__MODULE__{}, _doc), do: {:error, :invalid_doc}

  @doc """
  Mark the cursor as finalized. Subsequent `insert/3` calls return `{:error, :cursor_finalized}`.
  """
  @spec finalize(t()) :: t()
  def finalize(%__MODULE__{deleted: true} = cursor), do: cursor

  def finalize(%__MODULE__{status: status} = cursor) when status in [:deleted, :cancelled],
    do: cursor

  def finalize(%__MODULE__{} = cursor), do: %{cursor | status: :finalized}

  defp apply_step(doc, step) do
    case Step.apply(step, doc) do
      %{doc: %Node{} = new_doc, failed: nil} ->
        tr = %Transform{
          doc: new_doc,
          steps: [step],
          docs: [doc],
          mapping: Mapping.new([Step.step_map(step)])
        }

        {:ok, tr}

      %{failed: reason} ->
        {:error, reason}
    end
  end

  defp safe_transform(fun) when is_function(fun, 0) do
    {:ok, fun.()}
  rescue
    e in [TransformError, ArgumentError] -> {:error, Exception.message(e)}
  end

  # ── UTF-16 surrogate guard ──────────────────────────────────────────

  defp mid_surrogate?(doc, pos) do
    doc |> Node.resolve(pos) |> mid_surrogate_rpos?()
  end

  defp mid_surrogate_rpos?(rpos) do
    d_off = ResolvedPos.text_offset(rpos)

    if d_off > 0 do
      parent = ResolvedPos.parent(rpos)
      idx = ResolvedPos.index(rpos, rpos.depth)
      child = Node.child(parent, idx)
      Utf16.splits_surrogate?(child.text, d_off)
    else
      false
    end
  end
end
