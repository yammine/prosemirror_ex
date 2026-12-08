defmodule ProsemirrorEx.Changeset.Span do
  @moduledoc """
  Represents a contiguous span of inserted or deleted content in a
  `ProsemirrorEx.Changeset.Change`, annotated with arbitrary metadata
  (such as author/client ID).

  Ports `Span` from `prosemirror-changeset`.
  """

  @enforce_keys [:length, :data]
  defstruct [:length, :data]

  @type combine_fun :: (term(), term() -> term()) | nil

  @type t :: %__MODULE__{
          length: non_neg_integer(),
          data: term()
        }

  @doc """
  Create a new `Span` with the given non-negative UTF-16 `length` and optional `data`.
  """
  @spec new(non_neg_integer(), term()) :: t()
  def new(length, data \\ nil) when is_integer(length) and length >= 0 do
    %__MODULE__{length: length, data: data}
  end

  @doc """
  Return the total length across a list of spans.
  """
  @spec len([t()]) :: non_neg_integer()
  def len(spans) when is_list(spans) do
    Enum.reduce(spans, 0, fn %__MODULE__{length: l}, acc -> acc + l end)
  end

  @doc """
  Slice a list of spans to the relative offset range `[from, to)`.
  """
  @spec slice([t()], non_neg_integer(), non_neg_integer()) :: [t()]
  def slice(spans, from, to) when is_list(spans) and is_integer(from) and is_integer(to) do
    if to <= from do
      []
    else
      do_slice(spans, from, to, 0, [])
    end
  end

  defp do_slice([], _from, _to, _pos, acc), do: Enum.reverse(acc)

  defp do_slice([%__MODULE__{length: len, data: data} | rest], from, to, pos, acc) do
    end_pos = pos + len

    cond do
      end_pos <= from ->
        do_slice(rest, from, to, end_pos, acc)

      pos >= to ->
        Enum.reverse(acc)

      true ->
        overlap_start = max(pos, from)
        overlap_end = min(end_pos, to)
        sliced = %__MODULE__{length: overlap_end - overlap_start, data: data}
        do_slice(rest, from, to, end_pos, [sliced | acc])
    end
  end

  @doc """
  Join two lists of spans, merging adjacent spans when `combine` permits.

  When `combine` is `nil`, adjacent spans with equal `data` (`==`) are merged.
  When `combine` is a 2-arity function, adjacent spans merge when `combine.(a, b)`
  returns a non-nil/non-false value (or `nil` when both `a` and `b` are `nil` and
  `combine.(nil, nil)` does not return `false`).
  """
  @spec join([t()], [t()], combine_fun()) :: [t()]
  def join(spans_a, spans_b, combine \\ nil) when is_list(spans_a) and is_list(spans_b) do
    (spans_a ++ spans_b)
    |> Enum.reject(&(&1.length <= 0))
    |> Enum.reduce([], fn span, acc ->
      case acc do
        [] ->
          [span]

        [prev | rest] ->
          case try_combine(prev.data, span.data, combine) do
            {:ok, merged_data} ->
              [%__MODULE__{length: prev.length + span.length, data: merged_data} | rest]

            :no_merge ->
              [span | acc]
          end
      end
    end)
    |> Enum.reverse()
  end

  @doc false
  @spec try_combine(term(), term(), combine_fun()) :: {:ok, term()} | :no_merge
  def try_combine(data_a, data_b, nil) do
    if data_a == data_b, do: {:ok, data_a}, else: :no_merge
  end

  def try_combine(nil, nil, combine) when is_function(combine, 2) do
    case combine.(nil, nil) do
      false -> :no_merge
      merged -> {:ok, merged}
    end
  end

  def try_combine(data_a, data_b, combine) when is_function(combine, 2) do
    case combine.(data_a, data_b) do
      nil -> :no_merge
      false -> :no_merge
      merged -> {:ok, merged}
    end
  end
end
