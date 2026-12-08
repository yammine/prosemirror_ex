defmodule ProsemirrorEx.Model.NodeRange do
  @moduledoc """
  Represents a flat range of content, i.e. one that starts and ends in the
  same node.

  Ported from ProseMirror's resolvedpos.ts (NodeRange class).
  """

  alias ProsemirrorEx.Model.{Node, ResolvedPos}

  @enforce_keys [:from, :to, :depth]
  defstruct [:from, :to, :depth]

  @type t :: %__MODULE__{
          from: ResolvedPos.t(),
          to: ResolvedPos.t(),
          depth: non_neg_integer()
        }

  @doc "Create a new NodeRange."
  @spec new(ResolvedPos.t(), ResolvedPos.t(), non_neg_integer()) :: t()
  def new(%ResolvedPos{} = from, %ResolvedPos{} = to, depth)
      when is_integer(depth) and depth >= 0 do
    %__MODULE__{from: from, to: to, depth: depth}
  end

  @doc "The position at the start of the range."
  @spec start(t()) :: non_neg_integer()
  def start(%__MODULE__{from: from, depth: depth}) do
    ResolvedPos.before(from, depth + 1)
  end

  @doc "The position at the end of the range."
  @spec end_pos(t()) :: non_neg_integer()
  def end_pos(%__MODULE__{to: to, depth: depth}) do
    ResolvedPos.after_pos(to, depth + 1)
  end

  @doc "The parent node that the range points into."
  @spec parent(t()) :: Node.t()
  def parent(%__MODULE__{from: from, depth: depth}) do
    ResolvedPos.node(from, depth)
  end

  @doc "The start index of the range in the parent node."
  @spec start_index(t()) :: non_neg_integer()
  def start_index(%__MODULE__{from: from, depth: depth}) do
    ResolvedPos.index(from, depth)
  end

  @doc "The end index of the range in the parent node."
  @spec end_index(t()) :: non_neg_integer()
  def end_index(%__MODULE__{to: to, depth: depth}) do
    ResolvedPos.index_after(to, depth)
  end
end
