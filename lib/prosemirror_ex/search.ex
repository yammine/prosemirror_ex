defmodule ProsemirrorEx.Search do
  @moduledoc """
  Position-mapped search and replacement for ProseMirror documents.

  Provides a server-side Elixir implementation of `prosemirror-search`:

  - Block-scoped O(N) scanning over `ProsemirrorEx.Model.Node.is_textblock/1` nodes with exact
    UTF-16 document positions (`ProsemirrorEx.Search.Result`).
  - Matches seamlessly across adjacent inline mark boundaries (`em`, `strong`,
    `link`) while treating `hard_break` as `"\\n"` and other inline leaf nodes
    (`image`, `mention`) as `"\\ufffc"`.
  - Literal string, `%Regex{}`, `case_sensitive`, `whole_word`, and
    ReDoS-bounded `:re.run` execution (`ProsemirrorEx.Search.Query`).
  - Mark-preserving `replace/4`, `replace_next/4`, and `replace_all/4`
    producing `ProsemirrorEx.Transform` steps (with `$&`/`$1`/`$$`
    capture interpolation and 1-arity replacement functions).
  - Position tracking across edits via `map_results/3` using
    `ProsemirrorEx.Transform.Mapping`.

  ## Examples

      iex> alias ProsemirrorEx.{HTML, Search, Text, Transform}
      iex> alias ProsemirrorEx.Schema.Tiptap
      iex> {:ok, doc} = HTML.parse(Tiptap.schema(), "<p>Hello <strong>Elixir</strong> world</p>")
      iex> {:ok, [match]} = Search.find(doc, "Elixir world")
      iex> {match.from, match.to, match.text}
      {7, 19, "Elixir world"}
      iex> {:ok, tr} = Search.replace_all(Transform.new(doc), "Elixir", "ProsemirrorEx")
      iex> Text.to_text(tr.doc)
      "Hello ProsemirrorEx world"
  """

  alias ProsemirrorEx.Model.{
    Fragment,
    Mark,
    Node,
    NodeType,
    ResolvedPos,
    Schema,
    Slice,
    Utf16
  }

  alias ProsemirrorEx.Search.{Query, Result}
  alias ProsemirrorEx.Transform

  alias ProsemirrorEx.Transform.{
    Mappable,
    Mapping,
    MapResult,
    Replace,
    StepMap,
    TransformError
  }

  @type replacement ::
          String.t()
          | Slice.t()
          | Node.t()
          | Fragment.t()
          | [Node.t()]
          | (Result.t() -> String.t() | Slice.t() | Node.t() | Fragment.t() | [Node.t()])

  @type range_input ::
          Result.t()
          | %{required(:from) => integer(), required(:to) => integer()}
          | {integer(), integer()}

  @default_max_time_ms 500

  @query_opts [
    :case_sensitive,
    :regexp,
    :whole_word,
    :literal,
    :match_limit,
    :match_limit_recursion
  ]

  @find_opts [:from, :to, :filter, :max_time_ms | @query_opts]

  @find_nav_opts [:wrap | @find_opts]
  @replace_opts [:marks, :literal]
  @replace_next_opts [:marks | @find_nav_opts]
  @replace_all_opts [:marks | @find_opts]
  @map_results_opts [:drop_modified]

  @doc """
  Find all matches of `query` in `doc` within the optional `[from, to]` range.

  Returns `{:ok, [%ProsemirrorEx.Search.Result{}]}` in ascending document order
  (`{:ok, []}` for empty or non-matching queries), or `{:error, reason}` if
  regex compilation, execution, timeout budget, or range validation fails.

  ## Options

  - `:case_sensitive` — boolean (default `false` for strings)
  - `:regexp` — boolean (default `false` for strings, `true` for `%Regex{}`)
  - `:whole_word` — boolean (default `false`)
  - `:from` — start UTF-16 document position (default `0`)
  - `:to` — end UTF-16 document position (default `doc.content.size`)
  - `:filter` — `(Node.t(), non_neg_integer() -> boolean())` predicate to skip nodes
  - `:match_limit` / `:match_limit_recursion` — PCRE ReDoS guard limits
  - `:max_time_ms` — document-wide cumulative time budget in milliseconds
    (positive integer or `:infinity`, default `#{@default_max_time_ms}`)
  """
  @spec find(Node.t(), Query.raw_query(), keyword()) :: {:ok, [Result.t()]} | {:error, String.t()}
  def find(%Node{} = doc, query, opts \\ []) when is_list(opts) do
    Keyword.validate!(opts, @find_opts)
    do_find(doc, query, opts)
  end

  @doc """
  Bang variant of `find/3`, returning the list of `%ProsemirrorEx.Search.Result{}`
  structs or raising `ArgumentError` on error.
  """
  @spec find!(Node.t(), Query.raw_query(), keyword()) :: [Result.t()]
  def find!(%Node{} = doc, query, opts \\ []) when is_list(opts) do
    case find(doc, query, opts) do
      {:ok, results} -> results
      {:error, reason} -> raise ArgumentError, to_string(reason)
    end
  end

  defp do_find(%Node{} = doc, query, opts) do
    with {:ok, compiled} <- compile_query(query, opts),
         {:ok, bounds} <- resolve_search_bounds(doc, opts),
         {:ok, deadline} <- resolve_deadline(opts) do
      run_find(doc, compiled, bounds, Keyword.get(opts, :filter), deadline)
    end
  end

  defp compile_query(query, opts) do
    Query.compile(query, Keyword.take(opts, @query_opts))
  end

  @doc """
  Find the first match starting at or after `from`.

  Returns `{:ok, %ProsemirrorEx.Search.Result{} | nil}` or `{:error, reason}`.

  Accepts either `find_next(doc, query, from, opts)` or
  `find_next(doc, query, opts)` when the 3rd argument is a keyword list.
  Pass `wrap: true` in `opts` to wrap around to the beginning of the range if
  no match is found after `from`.
  """
  @spec find_next(Node.t(), Query.raw_query(), non_neg_integer() | keyword(), keyword()) ::
          {:ok, Result.t() | nil} | {:error, String.t()}
  def find_next(doc, query, from_or_opts \\ 0, opts \\ [])

  def find_next(%Node{} = doc, query, opts, []) when is_list(opts) do
    Keyword.validate!(opts, @find_nav_opts)
    from = Keyword.get(opts, :from, 0)
    do_find_next(doc, query, from, Keyword.delete(opts, :from))
  end

  def find_next(%Node{} = doc, query, from, opts) when is_integer(from) and is_list(opts) do
    Keyword.validate!(opts, @find_nav_opts)
    do_find_next(doc, query, from, opts)
  end

  def find_next(%Node{}, _query, bad_from, _opts) do
    {:error, "Invalid search start position: #{inspect(bad_from)}"}
  end

  @doc """
  Bang variant of `find_next/4`, returning `%ProsemirrorEx.Search.Result{} | nil`
  or raising `ArgumentError` on error.
  """
  @spec find_next!(Node.t(), Query.raw_query(), non_neg_integer() | keyword(), keyword()) ::
          Result.t() | nil
  def find_next!(doc, query, from_or_opts \\ 0, opts \\ []) do
    case find_next(doc, query, from_or_opts, opts) do
      {:ok, result} -> result
      {:error, reason} -> raise ArgumentError, to_string(reason)
    end
  end

  defp do_find_next(_doc, _query, from, _opts) when not is_integer(from) do
    {:error, "Invalid search start position: #{inspect(from)}"}
  end

  defp do_find_next(doc, query, from, opts) do
    doc_size = doc_content_size(doc)
    range_min = Keyword.get(opts, :from, 0)
    range_max = Keyword.get(opts, :to, doc_size)
    filter_fn = Keyword.get(opts, :filter)

    with {:ok, compiled} <- compile_query(query, opts),
         :ok <- validate_bound_int(range_min, :from),
         :ok <- validate_bound_int(range_max, :to),
         {:ok, deadline} <- resolve_deadline(opts) do
      range_from = max(0, min(range_min, doc_size))
      range_to = max(0, min(range_max, doc_size))
      search_from = max(0, min(max(from, range_min), doc_size))

      case run_find_first(doc, compiled, {search_from, range_to}, filter_fn, deadline) do
        {:error, _} = err ->
          err

        {:ok, %Result{} = first} ->
          {:ok, first}

        {:ok, nil} ->
          if Keyword.get(opts, :wrap, false) and search_from > range_from do
            run_find_first(doc, compiled, {range_from, range_to}, filter_fn, deadline)
          else
            {:ok, nil}
          end
      end
    end
  end

  @doc """
  Find the last match ending at or before `to` (defaults to `doc.content.size`).

  Returns `{:ok, %ProsemirrorEx.Search.Result{} | nil}` or `{:error, reason}`.

  Accepts either `find_prev(doc, query, to, opts)` or
  `find_prev(doc, query, opts)` when the 3rd argument is a keyword list.
  Pass `wrap: true` in `opts` to wrap around to the end of the range if no
  match is found before `to`.
  """
  @spec find_prev(Node.t(), Query.raw_query(), non_neg_integer() | nil | keyword(), keyword()) ::
          {:ok, Result.t() | nil} | {:error, String.t()}
  def find_prev(doc, query, to_or_opts \\ nil, opts \\ [])

  def find_prev(%Node{} = doc, query, opts, []) when is_list(opts) do
    Keyword.validate!(opts, @find_nav_opts)
    to = Keyword.get(opts, :to, doc_content_size(doc))
    do_find_prev(doc, query, to, Keyword.delete(opts, :to))
  end

  def find_prev(%Node{} = doc, query, nil, opts) when is_list(opts) do
    Keyword.validate!(opts, @find_nav_opts)
    to = Keyword.get(opts, :to, doc_content_size(doc))
    do_find_prev(doc, query, to, Keyword.delete(opts, :to))
  end

  def find_prev(%Node{} = doc, query, to, opts) when is_integer(to) and is_list(opts) do
    Keyword.validate!(opts, @find_nav_opts)
    do_find_prev(doc, query, to, opts)
  end

  def find_prev(%Node{}, _query, bad_to, _opts) do
    {:error, "Invalid search end position: #{inspect(bad_to)}"}
  end

  @doc """
  Bang variant of `find_prev/4`, returning `%ProsemirrorEx.Search.Result{} | nil`
  or raising `ArgumentError` on error.
  """
  @spec find_prev!(Node.t(), Query.raw_query(), non_neg_integer() | nil | keyword(), keyword()) ::
          Result.t() | nil
  def find_prev!(doc, query, to_or_opts \\ nil, opts \\ []) do
    case find_prev(doc, query, to_or_opts, opts) do
      {:ok, result} -> result
      {:error, reason} -> raise ArgumentError, to_string(reason)
    end
  end

  defp do_find_prev(_doc, _query, to, _opts) when not is_integer(to) do
    {:error, "Invalid search end position: #{inspect(to)}"}
  end

  defp do_find_prev(doc, query, to, opts) do
    doc_size = doc_content_size(doc)
    range_min = Keyword.get(opts, :from, 0)
    range_max = Keyword.get(opts, :to, doc_size)
    filter_fn = Keyword.get(opts, :filter)

    with {:ok, compiled} <- compile_query(query, opts),
         :ok <- validate_bound_int(range_min, :from),
         :ok <- validate_bound_int(range_max, :to),
         {:ok, deadline} <- resolve_deadline(opts) do
      range_from = max(0, min(range_min, doc_size))
      range_to = max(0, min(range_max, doc_size))
      search_to = max(0, min(min(to, range_max), doc_size))

      case run_find_last(doc, compiled, {range_from, search_to}, filter_fn, deadline) do
        {:error, _} = err ->
          err

        {:ok, %Result{} = last} ->
          {:ok, last}

        {:ok, nil} ->
          if Keyword.get(opts, :wrap, false) and search_to < range_to do
            run_find_last(doc, compiled, {range_from, range_to}, filter_fn, deadline)
          else
            {:ok, nil}
          end
      end
    end
  end

  @doc """
  Replace a single match or `{from, to}` range on `tr_or_doc`.

  Preserves inline marks at `from` (including non-inclusive marks such as
  `link`, filtered by parent `NodeType.allowed_marks/2`), deletes when
  replacement is `""`, and expands regex backreferences (`$&`, `$0`, `$1`..`$99`,
  `$$`) unless `literal: true`.
  """
  @spec replace(Transform.t() | Node.t(), range_input(), replacement(), keyword()) ::
          {:ok, Transform.t()} | {:error, String.t()}
  def replace(tr_or_doc, match_or_range, replacement, opts \\ []) when is_list(opts) do
    Keyword.validate!(opts, @replace_opts)

    with {:ok, tr} <- normalize_transform(tr_or_doc),
         {:ok, {from, to, result}} <- normalize_range(match_or_range) do
      do_replace(tr, result, from, to, replacement, opts, nil)
    end
  end

  @doc """
  Bang variant of `replace/4`, raising `TransformError` on failure.
  """
  @spec replace!(Transform.t() | Node.t(), range_input(), replacement(), keyword()) ::
          Transform.t()
  def replace!(tr_or_doc, match_or_range, replacement, opts \\ []) do
    unwrap_or_raise!(replace(tr_or_doc, match_or_range, replacement, opts))
  end

  @doc """
  Replace the first match of `query` (starting from `opts[:from] || 0`) on
  `tr_or_doc`. Returns `{:ok, tr}` unchanged when no match is found.
  """
  @spec replace_next(Transform.t() | Node.t(), Query.raw_query(), replacement(), keyword()) ::
          {:ok, Transform.t()} | {:error, String.t()}
  def replace_next(tr_or_doc, query, replacement, opts \\ []) when is_list(opts) do
    Keyword.validate!(opts, @replace_next_opts)

    with {:ok, tr} <- normalize_transform(tr_or_doc),
         :ok <- validate_marks_opt(Keyword.get(opts, :marks)),
         {:ok, _bounds} <- resolve_search_bounds(tr.doc, opts),
         {:ok, _deadline} <- resolve_deadline(opts),
         {:ok, compiled} <- compile_query(query, opts) do
      if compiled.empty? do
        {:ok, tr}
      else
        from = Keyword.get(opts, :from, 0)

        case do_find_next(tr.doc, compiled, from, Keyword.delete(opts, :from)) do
          {:error, _} = err ->
            err

          {:ok, nil} ->
            {:ok, tr}

          {:ok, %Result{} = result} ->
            do_replace(tr, result, result.from, result.to, replacement, opts, compiled)
        end
      end
    end
  end

  @doc """
  Bang variant of `replace_next/4`, raising `TransformError` on failure.
  """
  @spec replace_next!(Transform.t() | Node.t(), Query.raw_query(), replacement(), keyword()) ::
          Transform.t()
  def replace_next!(tr_or_doc, query, replacement, opts \\ []) do
    unwrap_or_raise!(replace_next(tr_or_doc, query, replacement, opts))
  end

  @doc """
  Replace all matches of `query` in `tr_or_doc` in descending document order so
  every step and `tr.mapping` remain exact. Returns `{:ok, tr}` unchanged when
  no matches exist.
  """
  @spec replace_all(Transform.t() | Node.t(), Query.raw_query(), replacement(), keyword()) ::
          {:ok, Transform.t()} | {:error, String.t()}
  def replace_all(tr_or_doc, query, replacement, opts \\ []) when is_list(opts) do
    Keyword.validate!(opts, @replace_all_opts)

    with {:ok, tr} <- normalize_transform(tr_or_doc),
         :ok <- validate_marks_opt(Keyword.get(opts, :marks)),
         {:ok, _bounds} <- resolve_search_bounds(tr.doc, opts),
         {:ok, _deadline} <- resolve_deadline(opts),
         {:ok, compiled} <- compile_query(query, opts),
         false <- compiled.empty?,
         {:ok, [_ | _] = matches} <- do_find(tr.doc, compiled, opts) do
      apply_replace_all(tr, matches, replacement, opts, compiled)
    else
      true -> {:ok, unwrap_tr!(tr_or_doc)}
      {:ok, []} -> {:ok, unwrap_tr!(tr_or_doc)}
      {:error, _} = err -> err
    end
  end

  defp unwrap_tr!(%Node{} = doc), do: Transform.new(doc)
  defp unwrap_tr!(tr), do: tr

  defp apply_replace_all(tr, matches, replacement, opts, compiled) do
    matches
    |> Enum.reverse()
    |> Enum.reduce_while({:ok, tr}, fn res, {:ok, acc_tr} ->
      case do_replace(acc_tr, res, res.from, res.to, replacement, opts, compiled) do
        {:ok, next_tr} -> {:cont, {:ok, next_tr}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  @doc """
  Bang variant of `replace_all/4`, raising `TransformError` on failure.
  """
  @spec replace_all!(Transform.t() | Node.t(), Query.raw_query(), replacement(), keyword()) ::
          Transform.t()
  def replace_all!(tr_or_doc, query, replacement, opts \\ []) do
    unwrap_or_raise!(replace_all(tr_or_doc, query, replacement, opts))
  end

  @doc """
  Map search results through a `Mapping`, `StepMap`, `Transform`, or any
  `ProsemirrorEx.Transform.Mappable` value.

  Uses `assoc = 1` for `from` and `assoc = -1` for `to`, dropping collapsed or
  fully deleted/replaced matches. Pass `drop_modified: true` to also drop
  matches whose interior or boundaries were partially deleted.
  """
  @spec map_results([Result.t() | map()], Mappable.t() | Transform.transform_like(), keyword()) ::
          [Result.t() | map()]
  def map_results(results, mapping_or_tr, opts \\ []) when is_list(results) and is_list(opts) do
    Keyword.validate!(opts, @map_results_opts)
    mapping = extract_mapping(mapping_or_tr)
    drop_modified? = Keyword.get(opts, :drop_modified, false)

    Enum.flat_map(results, fn result ->
      r_from = Mappable.map_result(mapping, result.from, 1)
      r_to = Mappable.map_result(mapping, result.to, -1)
      orig_len = result.to - result.from

      if drop_mapped_result?(r_from, r_to, orig_len, drop_modified?) or
           (drop_modified? and modified_during_mapping?(mapping, result.from, result.to)) do
        []
      else
        [%{result | from: r_from.pos, to: r_to.pos}]
      end
    end)
  end

  # ── Block-Scoped Scanning & O(N) UTF-16 Cursor Mapping ───────────────

  defp resolve_search_bounds(doc, opts) do
    doc_size = doc_content_size(doc)
    raw_from = Keyword.get(opts, :from, 0)
    raw_to = Keyword.get(opts, :to, doc_size)

    with :ok <- validate_bound_int(raw_from, :from),
         :ok <- validate_bound_int(raw_to, :to) do
      range_from = max(0, min(raw_from, doc_size))
      range_to = max(0, min(raw_to, doc_size))
      {:ok, {range_from, range_to}}
    end
  end

  defp validate_bound_int(val, _kind) when is_integer(val), do: :ok

  defp validate_bound_int(val, :from),
    do: {:error, "Invalid search start position: #{inspect(val)}"}

  defp validate_bound_int(val, :to), do: {:error, "Invalid search end position: #{inspect(val)}"}

  defp resolve_deadline(opts) do
    case Keyword.get(opts, :max_time_ms, @default_max_time_ms) do
      :infinity ->
        {:ok, :infinity}

      ms when is_integer(ms) and ms > 0 ->
        {:ok, System.monotonic_time(:millisecond) + ms}

      other ->
        {:error, "Invalid :max_time_ms option: #{inspect(other)}"}
    end
  end

  defp deadline_exceeded?(:infinity), do: false

  defp deadline_exceeded?(deadline) when is_integer(deadline) do
    System.monotonic_time(:millisecond) > deadline
  end

  defp run_find(_doc, %Query{empty?: true}, _bounds, _filter_fn, _deadline), do: {:ok, []}
  defp run_find(_doc, _query, {from, to}, _filter_fn, _deadline) when from >= to, do: {:ok, []}

  defp run_find(doc, query, {range_from, range_to}, filter_fn, deadline) do
    ctx = %{
      query: query,
      range_from: range_from,
      range_to: range_to,
      filter_fn: filter_fn,
      deadline: deadline
    }

    if Node.is_textblock(doc) do
      scan_root_textblock(doc, ctx)
    else
      scan_descendant_textblocks(doc, ctx)
    end
  end

  defp run_find_first(_doc, %Query{empty?: true}, _bounds, _filter_fn, _deadline), do: {:ok, nil}

  defp run_find_first(_doc, _query, {from, to}, _filter_fn, _deadline) when from >= to,
    do: {:ok, nil}

  defp run_find_first(doc, query, {range_from, range_to}, filter_fn, deadline) do
    ctx = %{
      query: query,
      range_from: range_from,
      range_to: range_to,
      filter_fn: filter_fn,
      deadline: deadline
    }

    if Node.is_textblock(doc) do
      case scan_root_textblock(doc, ctx) do
        {:ok, [first | _]} -> {:ok, first}
        {:ok, []} -> {:ok, nil}
        {:error, _} = err -> err
      end
    else
      Node.fold_nodes_between(
        doc,
        range_from,
        range_to,
        {:ok, nil},
        fn node, pos, _parent, _idx, acc ->
          fold_first_step(node, pos, ctx, acc)
        end
      )
    end
  end

  defp run_find_last(_doc, %Query{empty?: true}, _bounds, _filter_fn, _deadline), do: {:ok, nil}

  defp run_find_last(_doc, _query, {from, to}, _filter_fn, _deadline) when from >= to,
    do: {:ok, nil}

  defp run_find_last(doc, query, {range_from, range_to}, filter_fn, deadline) do
    ctx = %{
      query: query,
      range_from: range_from,
      range_to: range_to,
      filter_fn: filter_fn,
      deadline: deadline
    }

    if Node.is_textblock(doc) do
      case scan_root_textblock(doc, ctx) do
        {:ok, [_ | _] = matches} -> {:ok, List.last(matches)}
        {:ok, []} -> {:ok, nil}
        {:error, _} = err -> err
      end
    else
      children = (doc.content && doc.content.content) || []
      scan_children_reverse(children, 0, ctx)
    end
  end

  defp scan_root_textblock(doc, ctx) do
    cond do
      deadline_exceeded?(ctx.deadline) ->
        {:error, "Search exceeded time limit"}

      is_function(ctx.filter_fn, 2) and not ctx.filter_fn.(doc, 0) ->
        {:ok, []}

      true ->
        case scan_textblock(doc, 0, ctx.query, ctx.range_from, ctx.range_to) do
          {:ok, results} ->
            if deadline_exceeded?(ctx.deadline),
              do: {:error, "Search exceeded time limit"},
              else: {:ok, results}

          {:error, _} = err ->
            err
        end
    end
  end

  defp scan_descendant_textblocks(doc, ctx) do
    result =
      Node.fold_nodes_between(
        doc,
        ctx.range_from,
        ctx.range_to,
        {:ok, []},
        fn node, pos, _parent, _idx, acc ->
          fold_step(node, pos, ctx, acc)
        end
      )

    case result do
      {:ok, rev_results} -> {:ok, Enum.reverse(rev_results)}
      {:error, _} = err -> err
    end
  end

  defp fold_step(_node, _pos, _ctx, {:error, _} = err), do: {:halt, err}

  defp fold_step(node, pos, ctx, {:ok, rev_acc}) do
    cond do
      deadline_exceeded?(ctx.deadline) ->
        {:halt, {:error, "Search exceeded time limit"}}

      is_function(ctx.filter_fn, 2) and not ctx.filter_fn.(node, pos) ->
        {:skip, {:ok, rev_acc}}

      Node.is_textblock(node) ->
        scan_block_for_all(node, pos + 1, ctx, rev_acc)

      true ->
        {:ok, rev_acc}
    end
  end

  defp scan_block_for_all(node, content_start, ctx, rev_acc) do
    case scan_textblock(node, content_start, ctx.query, ctx.range_from, ctx.range_to) do
      {:ok, block_results} ->
        if deadline_exceeded?(ctx.deadline) do
          {:halt, {:error, "Search exceeded time limit"}}
        else
          {:skip, {:ok, Enum.reverse(block_results, rev_acc)}}
        end

      {:error, _} = err ->
        {:halt, err}
    end
  end

  defp fold_first_step(_node, _pos, _ctx, {:error, _} = err), do: {:halt, err}

  defp fold_first_step(node, pos, ctx, {:ok, nil}) do
    cond do
      deadline_exceeded?(ctx.deadline) ->
        {:halt, {:error, "Search exceeded time limit"}}

      is_function(ctx.filter_fn, 2) and not ctx.filter_fn.(node, pos) ->
        {:skip, {:ok, nil}}

      Node.is_textblock(node) ->
        scan_block_for_first(node, pos + 1, ctx)

      true ->
        {:ok, nil}
    end
  end

  defp scan_block_for_first(node, content_start, ctx) do
    case scan_textblock(node, content_start, ctx.query, ctx.range_from, ctx.range_to) do
      {:ok, [first | _]} ->
        {:halt, {:ok, first}}

      {:ok, []} ->
        if deadline_exceeded?(ctx.deadline),
          do: {:halt, {:error, "Search exceeded time limit"}},
          else: {:skip, {:ok, nil}}

      {:error, _} = err ->
        {:halt, err}
    end
  end

  defp scan_children_reverse(children, node_start, ctx) do
    overlapping_rev =
      collect_overlapping_reverse(children, node_start, ctx.range_from, ctx.range_to, [])

    Enum.reduce_while(overlapping_rev, {:ok, nil}, fn {child, child_start}, {:ok, nil} ->
      scan_reverse_child(child, child_start, ctx)
    end)
  end

  defp collect_overlapping_reverse([], _pos, _range_from, _range_to, acc), do: acc

  defp collect_overlapping_reverse([_child | _rest], pos, _range_from, range_to, acc)
       when pos >= range_to do
    acc
  end

  defp collect_overlapping_reverse([child | rest], pos, range_from, range_to, acc) do
    child_end = pos + Node.node_size(child)
    next_acc = if child_end > range_from, do: [{child, pos} | acc], else: acc
    collect_overlapping_reverse(rest, child_end, range_from, range_to, next_acc)
  end

  defp scan_reverse_child(child, child_start, ctx) do
    cond do
      deadline_exceeded?(ctx.deadline) ->
        {:halt, {:error, "Search exceeded time limit"}}

      is_function(ctx.filter_fn, 2) and not ctx.filter_fn.(child, child_start) ->
        {:cont, {:ok, nil}}

      Node.is_textblock(child) ->
        scan_block_for_last(child, child_start + 1, ctx)

      child.content != nil and child.content.size > 0 ->
        case scan_children_reverse(child.content.content, child_start + 1, ctx) do
          {:ok, nil} -> {:cont, {:ok, nil}}
          result -> {:halt, result}
        end

      true ->
        {:cont, {:ok, nil}}
    end
  end

  defp scan_block_for_last(node, content_start, ctx) do
    case scan_textblock(node, content_start, ctx.query, ctx.range_from, ctx.range_to) do
      {:ok, [_ | _] = matches} ->
        {:halt, {:ok, List.last(matches)}}

      {:ok, []} ->
        if deadline_exceeded?(ctx.deadline),
          do: {:halt, {:error, "Search exceeded time limit"}},
          else: {:cont, {:ok, nil}}

      {:error, _} = err ->
        {:halt, err}
    end
  end

  defp scan_textblock(node, content_start, query, range_from, range_to) do
    children = (node.content && node.content.content) || []

    if children == [] do
      {:ok, []}
    else
      {block_text, segments} = flatten_inline(children, content_start)

      case Query.run(query, block_text) do
        {:ok, []} ->
          {:ok, []}

        {:ok, raw_matches} ->
          results =
            build_block_results(
              raw_matches,
              block_text,
              segments,
              query,
              range_from,
              range_to
            )

          {:ok, results}

        {:error, _} = err ->
          err
      end
    end
  end

  defp flatten_inline(children, content_start) do
    {rev_io, rev_segs, _bpos, _dpos} = do_flatten_inline(children, [], [], 0, content_start)
    {IO.iodata_to_binary(Enum.reverse(rev_io)), Enum.reverse(rev_segs)}
  end

  defp do_flatten_inline([], rev_io, rev_segs, bpos, dpos) do
    {rev_io, rev_segs, bpos, dpos}
  end

  defp do_flatten_inline([%Node{text: text} = child | rest], rev_io, rev_segs, bpos, dpos)
       when is_binary(text) do
    byte_len = byte_size(text)
    u16_len = Node.node_size(child)
    seg = {:text, bpos, bpos + byte_len, dpos, dpos + u16_len, text}

    do_flatten_inline(
      rest,
      [text | rev_io],
      [seg | rev_segs],
      bpos + byte_len,
      dpos + u16_len
    )
  end

  defp do_flatten_inline([child | rest], rev_io, rev_segs, bpos, dpos) do
    if Node.is_leaf(child) do
      placeholder = if hard_break?(child), do: "\n", else: "\ufffc"
      byte_len = byte_size(placeholder)
      seg = {:leaf, bpos, bpos + byte_len, dpos, dpos + 1}

      do_flatten_inline(
        rest,
        [placeholder | rev_io],
        [seg | rev_segs],
        bpos + byte_len,
        dpos + 1
      )
    else
      nested_children = (child.content && child.content.content) || []
      open_seg = {:leaf, bpos, bpos + 3, dpos, dpos + 1}

      {inner_io, inner_segs, inner_bpos, inner_dpos} =
        do_flatten_inline(
          nested_children,
          ["\ufffc" | rev_io],
          [open_seg | rev_segs],
          bpos + 3,
          dpos + 1
        )

      close_seg = {:leaf, inner_bpos, inner_bpos + 3, inner_dpos, inner_dpos + 1}

      do_flatten_inline(
        rest,
        ["\ufffc" | inner_io],
        [close_seg | inner_segs],
        inner_bpos + 3,
        inner_dpos + 1
      )
    end
  end

  defp hard_break?(%Node{type: type}) do
    spec = Map.get(type, :spec) || %{}

    Map.get(spec, "linebreakReplacement") == true or
      Map.get(spec, :linebreakReplacement) == true or
      Map.get(type, :name) in ["hard_break", "hardBreak"]
  end

  defp build_block_results(raw_matches, block_text, segments, query, range_from, range_to) do
    init_cursor = {segments, 0, 0}

    {rev_results, _cursor} =
      Enum.reduce(raw_matches, {[], init_cursor}, fn [{start_byte, byte_len} | _] = tuples,
                                                     {acc, cursor} ->
        end_byte = start_byte + byte_len
        {doc_from, cursor1} = cursor_to_doc_pos(cursor, start_byte)
        {doc_to, cursor2} = cursor_to_doc_pos(cursor1, end_byte)

        if doc_from >= range_from and doc_to <= range_to and doc_from < doc_to do
          matched_text = slice_detached(block_text, start_byte, byte_len)
          captures = extract_captures(query, tuples, block_text)
          res = %Result{from: doc_from, to: doc_to, text: matched_text, match: captures}
          {[res | acc], cursor2}
        else
          {acc, cursor2}
        end
      end)

    Enum.reverse(rev_results)
  end

  defp extract_captures(%Query{regexp: false}, _tuples, _block_text), do: nil

  defp extract_captures(%Query{regexp: true}, tuples, block_text) do
    Enum.map(tuples, fn
      {s, l} when s < 0 or l <= 0 -> ""
      {s, l} -> slice_detached(block_text, s, l)
    end)
  end

  defp slice_detached(bin, 0, len) when len == byte_size(bin), do: bin
  defp slice_detached(bin, start, len), do: bin |> binary_part(start, len) |> :binary.copy()

  defp cursor_to_doc_pos(
         {[{:text, b_start, b_end, d_start, _d_end, text} = seg | rest], cur_b, cur_u16},
         target_byte
       )
       when target_byte <= b_end do
    rel_b = max(0, target_byte - b_start)
    {base_b, base_u16} = if rel_b >= cur_b, do: {cur_b, cur_u16}, else: {0, 0}

    delta_u16 =
      if rel_b == base_b do
        0
      else
        Utf16.length(binary_part(text, base_b, rel_b - base_b))
      end

    next_u16 = base_u16 + delta_u16
    {d_start + next_u16, {[seg | rest], rel_b, next_u16}}
  end

  defp cursor_to_doc_pos(
         {[{:leaf, b_start, b_end, d_start, d_end} = seg | rest], _cur_b, _cur_u16},
         target_byte
       )
       when target_byte <= b_end do
    doc_pos = if target_byte < b_end, do: d_start, else: d_end
    {doc_pos, {[seg | rest], max(0, target_byte - b_start), doc_pos - d_start}}
  end

  defp cursor_to_doc_pos({[_seg | rest], _cur_b, _cur_u16}, target_byte) do
    cursor_to_doc_pos({rest, 0, 0}, target_byte)
  end

  # ── Replacement & Mark Preservation ──────────────────────────────────

  defp do_replace(tr, result, from, to, replacement, opts, compiled_query) do
    with :ok <- validate_replace_range(tr.doc, from, to),
         :ok <- validate_marks_opt(Keyword.get(opts, :marks)) do
      payload = if is_function(replacement, 1), do: replacement.(result), else: replacement
      apply_payload(tr, from, to, result, payload, opts, compiled_query)
    end
  end

  defp validate_marks_opt(nil), do: :ok

  defp validate_marks_opt(marks) when is_list(marks) do
    if Enum.all?(marks, &match?(%Mark{}, &1)) do
      :ok
    else
      {:error, "Invalid marks option: #{inspect(marks)}"}
    end
  end

  defp validate_marks_opt(other) do
    {:error, "Invalid marks option: #{inspect(other)}"}
  end

  defp validate_replace_range(doc, from, to) do
    doc_size = doc_content_size(doc)

    cond do
      not is_integer(from) or not is_integer(to) ->
        {:error, "Invalid replacement positions: #{inspect({from, to})}"}

      from < 0 or to > doc_size or from > to ->
        {:error, "Position out of range: {#{from}, #{to}} (doc size #{doc_size})"}

      mid_surrogate?(doc, from) or mid_surrogate?(doc, to) ->
        {:error, "Position splits a UTF-16 surrogate pair: {#{from}, #{to}}"}

      true ->
        :ok
    end
  end

  defp mid_surrogate?(doc, pos) do
    rpos = Node.resolve(doc, pos)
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

  defp apply_payload(tr, from, to, result, payload, opts, compiled_query)
       when is_binary(payload) do
    if String.valid?(payload) do
      text = Query.expand_replacement(compiled_query, payload, result, opts)

      if text == "" do
        apply_replace_step(tr, from, to, Slice.empty())
      else
        case build_text_slice(tr.doc, from, text, Keyword.get(opts, :marks)) do
          {:ok, slice} -> apply_replace_step(tr, from, to, slice)
          {:error, _} = err -> err
        end
      end
    else
      {:error, "Invalid UTF-8 in replacement string"}
    end
  end

  defp apply_payload(tr, from, to, _result, %Slice{} = slice, _opts, _cq) do
    apply_replace_step(tr, from, to, slice)
  end

  defp apply_payload(tr, from, to, _result, %Node{} = node, _opts, _cq) do
    apply_replace_step(tr, from, to, Slice.new(Fragment.from(node), 0, 0))
  end

  defp apply_payload(tr, from, to, _result, %Fragment{} = frag, _opts, _cq) do
    apply_replace_step(tr, from, to, Slice.new(frag, 0, 0))
  end

  defp apply_payload(tr, from, to, _result, nodes, _opts, _cq) when is_list(nodes) do
    if Enum.all?(nodes, &match?(%Node{}, &1)) do
      apply_replace_step(tr, from, to, Slice.new(Fragment.from(nodes), 0, 0))
    else
      {:error, "Invalid replacement node list: #{inspect(nodes)}"}
    end
  end

  defp apply_payload(_tr, _from, _to, _result, other, _opts, _cq) do
    {:error, "Invalid replacement value: #{inspect(other)}"}
  end

  defp build_text_slice(doc, from, text, explicit_marks) do
    rpos = Node.resolve(doc, from)
    parent = ResolvedPos.parent(rpos)
    schema = doc.type.schema || parent.type.schema

    if schema == nil do
      {:error, "Document node type does not have an attached schema"}
    else
      marks = resolve_replacement_marks(rpos, parent, explicit_marks)
      text_node = Schema.text(schema, text, marks)
      {:ok, Slice.new(Fragment.from(text_node), 0, 0)}
    end
  end

  defp resolve_replacement_marks(rpos, parent, explicit_marks) do
    raw_marks =
      case explicit_marks do
        marks when is_list(marks) ->
          marks

        nil ->
          case ResolvedPos.node_after(rpos) do
            %Node{text: t, marks: m} when is_binary(t) -> m || []
            _ -> ResolvedPos.marks(rpos)
          end
      end

    canonical = Enum.reduce(raw_marks, Mark.none(), &Mark.add_to_set/2)
    NodeType.allowed_marks(parent.type, canonical)
  end

  defp apply_replace_step(tr, from, to, slice) do
    case Replace.replace_step(tr.doc, from, to, slice) do
      nil ->
        {:ok, tr}

      step ->
        {next_tr, step_result} = Transform.maybe_step(tr, step)

        if step_result.failed do
          {:error, step_result.failed}
        else
          {:ok, next_tr}
        end
    end
  end

  # ── Mapping & Helpers ────────────────────────────────────────────────

  defp drop_mapped_result?(r_from, r_to, _orig_len, false) do
    r_from.pos >= r_to.pos or
      (MapResult.deleted?(r_from) and MapResult.deleted?(r_to))
  end

  defp drop_mapped_result?(r_from, r_to, orig_len, true) do
    r_from.pos >= r_to.pos or
      r_to.pos - r_from.pos != orig_len or
      MapResult.deleted?(r_from) or
      MapResult.deleted?(r_to) or
      MapResult.deleted_across?(r_from) or
      MapResult.deleted_across?(r_to)
  end

  defp modified_during_mapping?(%StepMap{} = step_map, from, to) do
    step_map_modifies_range?(step_map, from, to)
  end

  defp modified_during_mapping?(%Mapping{from: m_from, to: m_to}, _from, _to)
       when m_from >= m_to do
    false
  end

  defp modified_during_mapping?(%Mapping{mirror: nil} = mapping, from, to) do
    mapping
    |> Mapping.active_maps()
    |> walk_maps_for_modification(from, to)
  end

  defp modified_during_mapping?(%Mapping{from: m_from} = mapping, from, to) do
    mapping
    |> Mapping.active_maps()
    |> walk_mirrored_maps(m_from, mapping, {:active, from}, {:active, to})
  end

  defp modified_during_mapping?(_custom_mappable, _from, _to), do: false

  defp walk_mirrored_maps([], _idx, _mapping, _from_state, _to_state), do: false

  defp walk_mirrored_maps([step_map | rest], idx, mapping, from_state, to_state) do
    corr = Mapping.get_mirror(mapping, idx)
    mirrored? = corr != nil and corr >= mapping.from and corr < mapping.to
    from_recovers? = recovering_at?(from_state, idx)
    to_recovers? = recovering_at?(to_state, idx)

    if unmirrored_step_modifies?(step_map, mirrored?, from_state, to_state) do
      true
    else
      next_from = advance_endpoint(from_state, step_map, idx, 1, corr, mapping.to, to_recovers?)
      next_to = advance_endpoint(to_state, step_map, idx, -1, corr, mapping.to, from_recovers?)
      walk_mirrored_maps(rest, idx + 1, mapping, next_from, next_to)
    end
  end

  defp unmirrored_step_modifies?(_step_map, true, _from_state, _to_state), do: false

  defp unmirrored_step_modifies?(
         _step_map,
         false,
         {:recovering, _, _, _},
         {:recovering, _, _, _}
       ) do
    false
  end

  defp unmirrored_step_modifies?(step_map, false, from_state, to_state) do
    cur_from = endpoint_pos(from_state)
    cur_to = endpoint_pos(to_state)
    cur_from < cur_to and step_map_modifies_range?(step_map, cur_from, cur_to)
  end

  defp recovering_at?({:recovering, target, _rec, _shadow}, idx), do: target == idx
  defp recovering_at?(_state, _idx), do: false

  defp endpoint_pos({:active, pos}), do: pos
  defp endpoint_pos({:recovering, _corr, _rec, shadow}), do: shadow

  defp advance_endpoint(
         {:recovering, idx, rec_val, _shadow},
         step_map,
         idx,
         _assoc,
         _corr,
         _to,
         _
       ) do
    {:active, StepMap.recover(step_map, rec_val)}
  end

  defp advance_endpoint(
         {:recovering, target, rec_val, shadow},
         step_map,
         _idx,
         assoc,
         _corr,
         _to,
         other_recovers?
       ) do
    shadow_assoc = if other_recovers?, do: -assoc, else: assoc
    {:recovering, target, rec_val, StepMap.do_map(step_map, shadow, shadow_assoc, true)}
  end

  defp advance_endpoint({:active, pos}, step_map, idx, assoc, corr, m_to, _other_recovers?) do
    res = StepMap.do_map(step_map, pos, assoc, false)

    if res.recover != nil and corr != nil and corr > idx and corr < m_to do
      {:recovering, corr, res.recover, res.pos}
    else
      {:active, res.pos}
    end
  end

  defp walk_maps_for_modification([], _cur_from, _cur_to), do: false
  defp walk_maps_for_modification(_maps, cur_from, cur_to) when cur_from >= cur_to, do: true

  defp walk_maps_for_modification([%StepMap{} = step_map | rest], cur_from, cur_to) do
    if step_map_modifies_range?(step_map, cur_from, cur_to) do
      true
    else
      next_from = StepMap.do_map(step_map, cur_from, 1, true)
      next_to = StepMap.do_map(step_map, cur_to, -1, true)
      walk_maps_for_modification(rest, next_from, next_to)
    end
  end

  defp step_map_modifies_range?(%StepMap{} = step_map, cur_from, cur_to) do
    step_map
    |> StepMap.for_each(fn old_start, old_end, new_start, new_end ->
      changed? = old_end > old_start or new_end > new_start
      overlaps? = old_start < cur_to and old_end > cur_from
      changed? and overlaps?
    end)
    |> Enum.any?()
  end

  defp extract_mapping(%{mapping: mapping}) when mapping != nil, do: mapping
  defp extract_mapping(mapping), do: mapping

  defp normalize_transform(%Node{} = doc), do: {:ok, Transform.new(doc)}

  defp normalize_transform(%{doc: %Node{}, steps: _, docs: _, mapping: _} = tr), do: {:ok, tr}

  defp normalize_transform(other),
    do: {:error, "Expected Transform or Node, got: #{inspect(other)}"}

  defp normalize_range(%Result{from: from, to: to} = res), do: {:ok, {from, to, res}}

  defp normalize_range(%{from: from, to: to}),
    do: {:ok, {from, to, %Result{from: from, to: to, text: "", match: nil}}}

  defp normalize_range({from, to}),
    do: {:ok, {from, to, %Result{from: from, to: to, text: "", match: nil}}}

  defp normalize_range(other),
    do: {:error, "Invalid search result or range: #{inspect(other)}"}

  defp doc_content_size(%Node{content: %Fragment{size: size}}), do: size
  defp doc_content_size(%Node{content: nil}), do: 0

  defp unwrap_or_raise!({:ok, tr}), do: tr

  defp unwrap_or_raise!({:error, reason}) do
    raise TransformError, message: reason
  end
end
