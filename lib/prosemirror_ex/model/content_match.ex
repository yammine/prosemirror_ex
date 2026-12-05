defmodule ProsemirrorEx.Model.ContentMatch do
  @moduledoc """
  Instances of this struct represent a match state of a node type's
  content expression, and can be used to find out whether further
  content matches here, and whether a given position is a valid end
  of the node.

  Ported from ProseMirror's content.ts.

  DFA states (including cycles such as `image*`) are represented as an
  immutable, garbage-collected state graph stored in `states` keyed by
  integer `state_id`, with zero ETS tables or mutable process state.
  """

  alias ProsemirrorEx.Model.Fragment
  alias ProsemirrorEx.Model.NodeType
  alias ProsemirrorEx.Model.Schema

  @type state_id :: non_neg_integer()
  @type edge :: {NodeType.t() | String.t(), state_id()}
  @type dfa_state :: %{
          valid_end: boolean(),
          edges: [edge()],
          edge_map: %{String.t() => state_id()} | nil,
          wrap_cache: %{String.t() => [NodeType.t() | String.t()]} | nil
        }

  @type t :: %__MODULE__{
          valid_end: boolean(),
          next: [{NodeType.t(), t()}],
          wrap_cache: %{String.t() => [NodeType.t() | String.t()]} | nil,
          states: %{state_id() => dfa_state()} | nil,
          state_id: state_id(),
          node_types: %{String.t() => NodeType.t()} | nil,
          schema_meta: map() | {:packed, binary()} | nil
        }

  defstruct valid_end: true,
            next: [],
            wrap_cache: %{},
            states: nil,
            state_id: 0,
            node_types: nil,
            schema_meta: nil

  # ── Public API ──────────────────────────────────────────────────────

  @doc """
  Parse a content expression string into a ContentMatch DFA.

  `node_types` is a map of name => `%NodeType{}`.
  Optional `node_order` specifies the ordered list of node names for group
  resolution (matching JS `OrderedMap` definition order).
  """
  @spec parse(String.t(), %{String.t() => NodeType.t()}, [String.t()] | nil) :: t()
  def parse(string, node_types, node_order \\ nil)

  def parse("", _node_types, _node_order), do: empty()

  def parse(string, node_types, node_order)
      when is_binary(string) and is_map(node_types) do
    stream = tokenize(string, node_types, node_order)

    case stream.tokens do
      [] ->
        empty()

      _ ->
        {expr, stream} = parse_expr(stream)

        if current_token(stream) != nil do
          parse_err(stream, "Unexpected trailing text")
        end

        nfa_states = build_nfa(expr)
        match = build_dfa(nfa_states)
        check_for_dead_ends(match, stream)
        match
    end
  end

  @doc "Match a node type, returning a match after that node if successful."
  @spec match_type(t() | nil, NodeType.t()) :: t() | nil
  def match_type(nil, _type), do: nil

  def match_type(%__MODULE__{states: nil, next: next}, %NodeType{name: name}) do
    Enum.find_value(next, fn {edge_type, next_cm} ->
      if edge_type.name == name, do: next_cm
    end)
  end

  def match_type(
        %__MODULE__{
          states: states,
          state_id: id,
          node_types: node_types,
          schema_meta: schema_meta
        },
        %NodeType{name: name}
      ) do
    state = Map.fetch!(states, id)

    case lookup_edge_target(state, name) do
      nil -> nil
      next_id -> build_state(states, next_id, node_types, schema_meta)
    end
  end

  @doc "Try to match a fragment. Returns the resulting match when successful."
  @spec match_fragment(t() | nil, Fragment.t(), non_neg_integer(), non_neg_integer() | nil) ::
          t() | nil
  def match_fragment(match, frag, start \\ 0, end_val \\ nil)

  def match_fragment(nil, _frag, _start, _end_val), do: nil

  def match_fragment(%__MODULE__{} = match, %Fragment{content: content}, start, nil) do
    sliced = if start == 0, do: content, else: Enum.drop(content, start)
    match_node_list(match, sliced)
  end

  def match_fragment(%__MODULE__{} = match, %Fragment{content: content}, start, end_val) do
    if start >= end_val do
      match
    else
      sliced = if start == 0, do: content, else: Enum.drop(content, start)
      match_node_list_take(match, sliced, end_val - start)
    end
  end

  @doc false
  @spec match_from_any_state?(t() | nil, Fragment.t(), boolean(), non_neg_integer()) :: boolean()
  def match_from_any_state?(cm, frag, require_valid_end? \\ false, start_index \\ 0)

  def match_from_any_state?(nil, _frag, _require_valid_end?, _start_index), do: false

  def match_from_any_state?(
        %__MODULE__{} = cm,
        %Fragment{} = frag,
        require_valid_end?,
        start_index
      ) do
    cm
    |> reachable_states()
    |> Enum.any?(fn state_cm ->
      case match_fragment(state_cm, frag, start_index) do
        nil -> false
        res -> not require_valid_end? or res.valid_end
      end
    end)
  end

  @doc false
  @spec reachable_states(t()) :: [t()]
  def reachable_states(%__MODULE__{states: nil} = cm) do
    do_reachable_manual(:queue.from_list([cm]), [cm], [])
  end

  def reachable_states(%__MODULE__{
        states: states,
        state_id: id,
        node_types: nt,
        schema_meta: meta
      }) do
    seen = MapSet.new([id])
    queue = :queue.from_list([id])
    ids = do_reachable_ids(queue, seen, states, [id])
    Enum.map(ids, &build_state(states, &1, nt, meta))
  end

  defp do_reachable_ids(queue, seen, states, acc) do
    case :queue.out(queue) do
      {:empty, _} ->
        Enum.reverse(acc)

      {{:value, id}, rest_q} ->
        edges = Map.fetch!(states, id).edges

        {new_q, new_seen, new_acc} =
          Enum.reduce(edges, {rest_q, seen, acc}, fn {_edge, tid}, {q, s, a} ->
            if MapSet.member?(s, tid) do
              {q, s, a}
            else
              {:queue.in(tid, q), MapSet.put(s, tid), [tid | a]}
            end
          end)

        do_reachable_ids(new_q, new_seen, states, new_acc)
    end
  end

  defp do_reachable_manual(queue, visited, acc) do
    case :queue.out(queue) do
      {:empty, _} ->
        Enum.reverse(acc)

      {{:value, cm}, rest_q} ->
        {new_q, new_visited} =
          Enum.reduce(cm.next, {rest_q, visited}, fn {_type, next_cm}, {q, vis} ->
            if Enum.any?(vis, &(&1 === next_cm)) do
              {q, vis}
            else
              {:queue.in(next_cm, q), [next_cm | vis]}
            end
          end)

        do_reachable_manual(new_q, new_visited, [cm | acc])
    end
  end

  defp match_node_list(match, []), do: match

  defp match_node_list(%__MODULE__{states: nil} = match, [child | rest]) do
    case match_type(match, child.type) do
      nil -> nil
      next -> match_node_list(next, rest)
    end
  end

  defp match_node_list(
         %__MODULE__{states: states, state_id: id, node_types: nt, schema_meta: meta} = match,
         list
       ) do
    case step_states(list, states, id) do
      nil -> nil
      ^id -> match
      final_id -> build_state(states, final_id, nt, meta)
    end
  end

  defp step_states([], _states, id), do: id

  defp step_states([child | rest], states, id) do
    state = Map.fetch!(states, id)

    case lookup_edge_target(state, child.type.name) do
      nil -> nil
      next_id -> step_states(rest, states, next_id)
    end
  end

  defp match_node_list_take(match, _list, 0), do: match
  defp match_node_list_take(match, [], _remaining), do: match

  defp match_node_list_take(%__MODULE__{states: nil} = match, [child | rest], remaining) do
    case match_type(match, child.type) do
      nil -> nil
      next -> match_node_list_take(next, rest, remaining - 1)
    end
  end

  defp match_node_list_take(
         %__MODULE__{states: states, state_id: id, node_types: nt, schema_meta: meta} = match,
         list,
         remaining
       ) do
    case step_states_take(list, remaining, states, id) do
      nil -> nil
      ^id -> match
      final_id -> build_state(states, final_id, nt, meta)
    end
  end

  defp step_states_take(_list, 0, _states, id), do: id
  defp step_states_take([], _remaining, _states, id), do: id

  defp step_states_take([child | rest], remaining, states, id) do
    state = Map.fetch!(states, id)

    case lookup_edge_target(state, child.type.name) do
      nil -> nil
      next_id -> step_states_take(rest, remaining - 1, states, next_id)
    end
  end

  @doc """
  Try to match the given fragment, and if that fails, see if it can
  be made to match by inserting nodes in front of it. When successful,
  return a fragment of inserted nodes (which may be empty if nothing
  had to be inserted). When `to_end` is true, only return a fragment
  if the resulting match goes to the end of the content expression.
  """
  @spec fill_before(t(), Fragment.t(), boolean(), non_neg_integer()) :: Fragment.t() | nil
  def fill_before(
        %__MODULE__{} = match,
        %Fragment{} = after_frag,
        to_end \\ false,
        start_index \\ 0
      ) do
    match = ensure_resolved(match)
    seen = MapSet.new([match.state_id])
    {result, _seen} = do_fill_before(match, [], after_frag, to_end, start_index, seen)
    result
  end

  defp do_fill_before(%__MODULE__{} = match, rev_types, after_frag, to_end, start_index, seen) do
    finished = match_fragment(match, after_frag, start_index)

    if finished != nil and (not to_end or finished.valid_end) do
      nodes = rev_types |> Enum.reverse() |> Enum.map(&NodeType.create_and_fill/1)
      {Fragment.from(nodes), seen}
    else
      edges = get_edges(match)
      find_fill(edges, match, rev_types, after_frag, to_end, start_index, seen)
    end
  end

  defp find_fill([], _match, _rev_types, _after_frag, _to_end, _start_index, seen),
    do: {nil, seen}

  defp find_fill(
         [{type_ref, target} | rest],
         match,
         rev_types,
         after_frag,
         to_end,
         start_index,
         seen
       ) do
    target_id = edge_target_id(target)
    type = resolve_edge_type(match, type_ref)

    if not type.is_text and not (type.has_required_attrs == true) and
         not MapSet.member?(seen, target_id) do
      seen = MapSet.put(seen, target_id)
      next = resolve_edge_target(match, target)

      case do_fill_before(next, [type | rev_types], after_frag, to_end, start_index, seen) do
        {nil, seen} ->
          find_fill(rest, match, rev_types, after_frag, to_end, start_index, seen)

        {found, seen} ->
          {found, seen}
      end
    else
      find_fill(rest, match, rev_types, after_frag, to_end, start_index, seen)
    end
  end

  @doc """
  Find a set of wrapping node types that would allow a node of the
  given type to appear at this position.
  """
  @spec find_wrapping(t(), NodeType.t()) :: [NodeType.t()] | nil
  def find_wrapping(%__MODULE__{wrap_cache: wrap_cache} = match, %NodeType{} = target)
      when is_map(wrap_cache) do
    case Map.get(wrap_cache, target.name) do
      nil ->
        nil

      [name | _] = names when is_binary(name) ->
        resolved = ensure_resolved(match)
        Enum.map(names, &hydrate_node_type(resolved, &1))

      list ->
        list
    end
  end

  def find_wrapping(%__MODULE__{} = match, %NodeType{} = target) do
    compute_wrapping(match, target)
  end

  @doc "Compute wrapping using BFS."
  @spec compute_wrapping(t(), NodeType.t()) :: [NodeType.t()] | nil
  def compute_wrapping(%__MODULE__{} = match, %NodeType{} = target) do
    match = ensure_resolved(match)
    seen = MapSet.new()
    active = :queue.from_list([{match, []}])
    do_compute_wrapping(active, seen, target)
  end

  defp do_compute_wrapping(active, seen, target) do
    case :queue.out(active) do
      {:empty, _} ->
        nil

      {{:value, {match, rev_path}}, rest_queue} ->
        if match_type(match, target) != nil do
          Enum.reverse(rev_path)
        else
          edges = get_edges(match)

          {new_queue, new_seen} =
            Enum.reduce(edges, {rest_queue, seen}, fn {edge_ref, target_ref}, {q, s} ->
              edge_type = resolve_edge_type(match, edge_ref)
              next = resolve_edge_target(match, target_ref)

              if not edge_type.is_leaf and
                   not (edge_type.has_required_attrs == true) and
                   not MapSet.member?(s, edge_type.name) and
                   (rev_path == [] or next.valid_end) do
                content_match =
                  maybe_share_nodes(edge_type.content_match || empty(), match)

                {
                  :queue.in({content_match, [edge_type | rev_path]}, q),
                  MapSet.put(s, edge_type.name)
                }
              else
                {q, s}
              end
            end)

          do_compute_wrapping(new_queue, new_seen, target)
        end
    end
  end

  @doc """
  Precompute wrapping lookup tables (`wrap_cache`) for every state in this
  ContentMatch DFA using a single BFS per state.
  """
  @spec precompute_wrappings(t()) :: t()
  def precompute_wrappings(%__MODULE__{states: nil} = cm), do: cm

  def precompute_wrappings(
        %__MODULE__{
          states: states,
          state_id: state_id,
          node_types: nt,
          schema_meta: meta
        } = cm
      ) do
    resolved = ensure_resolved(cm)

    updated_states =
      Map.new(states, fn {id, state} ->
        state_cm = build_state(states, id, resolved.node_types, resolved.schema_meta)
        wc = compute_all_wrappings(state_cm)
        {id, Map.put(state, :wrap_cache, wc)}
      end)

    build_state(updated_states, state_id, nt, meta)
  end

  defp compute_all_wrappings(start_match) do
    use_binary_names? = is_map(start_match.node_types) or start_match.schema_meta != nil
    active = :queue.from_list([{start_match, []}])
    do_compute_all_wrappings(active, MapSet.new(), %{}, use_binary_names?)
  end

  defp do_compute_all_wrappings(active, seen, wrappings, use_binary_names?) do
    case :queue.out(active) do
      {:empty, _} ->
        wrappings

      {{:value, {match, rev_path}}, rest_queue} ->
        path = Enum.reverse(rev_path)
        edges = get_edges(match)

        {new_wrappings, new_queue, new_seen} =
          Enum.reduce(edges, {wrappings, rest_queue, seen}, fn {edge_ref, target_ref},
                                                               {w, q, s} ->
            edge_type = resolve_edge_type(match, edge_ref)
            cached_path = if use_binary_names?, do: Enum.map(path, & &1.name), else: path
            w = Map.put_new(w, edge_type.name, cached_path)

            if not edge_type.is_leaf and
                 not (edge_type.has_required_attrs == true) and
                 not MapSet.member?(s, edge_type.name) do
              next = resolve_edge_target(match, target_ref)

              if rev_path == [] or next.valid_end do
                content_match =
                  maybe_share_nodes(edge_type.content_match || empty(), match)

                {
                  w,
                  :queue.in({content_match, [edge_type | rev_path]}, q),
                  MapSet.put(s, edge_type.name)
                }
              else
                {w, q, s}
              end
            else
              {w, q, s}
            end
          end)

        do_compute_all_wrappings(new_queue, new_seen, new_wrappings, use_binary_names?)
    end
  end

  @doc "Get the first matching node type that can be generated."
  @spec default_type(t()) :: NodeType.t() | nil
  def default_type(%__MODULE__{} = cm) do
    cm = ensure_resolved(cm)
    edges = get_edges(cm)

    Enum.find_value(edges, fn {type_ref, _target} ->
      type = resolve_edge_type(cm, type_ref)
      if not type.is_text and not (type.has_required_attrs == true), do: type
    end)
  end

  @doc "Whether the match state has inline content."
  @spec inline_content(t()) :: boolean()
  def inline_content(%__MODULE__{} = cm) do
    case get_edges(cm) do
      [] ->
        false

      [{type_ref, _} | _] ->
        cm = ensure_resolved(cm)
        type = resolve_edge_type(cm, type_ref)
        type.is_inline == true
    end
  end

  @doc "The number of outgoing edges."
  @spec edge_count(t()) :: non_neg_integer()
  def edge_count(%__MODULE__{} = cm) do
    length(get_edges(cm))
  end

  @doc "Get the nth outgoing edge as {type, next_match}."
  @spec edge(t(), non_neg_integer()) :: {NodeType.t(), t()}
  def edge(%__MODULE__{} = cm, n) do
    edges = get_edges(cm)

    case Enum.fetch(edges, n) do
      {:ok, {type_ref, target}} ->
        resolved = ensure_resolved(cm)
        {resolve_edge_type(resolved, type_ref), resolve_edge_target(cm, target)}

      :error ->
        raise "There's no #{n}th edge in this content match"
    end
  end

  @doc "Whether this match state is compatible with another."
  @spec compatible(t(), t()) :: boolean()
  def compatible(%__MODULE__{} = cm_a, %__MODULE__{} = cm_b) do
    edges_a = get_edges(cm_a)
    edges_b = get_edges(cm_b)

    Enum.any?(edges_a, fn {type_a, _} ->
      name_a = edge_name(type_a)
      Enum.any?(edges_b, fn {type_b, _} -> name_a == edge_name(type_b) end)
    end)
  end

  @doc "The empty content match (matches only empty content)."
  @spec empty() :: t()
  def empty do
    %__MODULE__{
      valid_end: true,
      next: [],
      wrap_cache: %{},
      states: nil,
      state_id: 0,
      node_types: nil,
      schema_meta: nil
    }
  end

  @doc """
  Update the node types stored in this content match's DFA edges.
  Takes a map of `name => updated_node_type` and returns the updated
  ContentMatch struct.
  """
  @spec update_node_types(t(), %{String.t() => NodeType.t()}) :: t()
  def update_node_types(%__MODULE__{states: nil} = cm, _node_types), do: cm

  def update_node_types(%__MODULE__{} = cm, node_types)
      when is_map(node_types) do
    %__MODULE__{
      states: states,
      state_id: state_id,
      node_types: current_nt,
      schema_meta: meta
    } = ensure_resolved(cm)

    updated_states =
      Map.new(states, fn {id, state} ->
        updated_edges =
          Enum.map(state.edges, fn
            {%NodeType{} = type, target_id} ->
              {Map.get(node_types, type.name, type), target_id}

            {name, target_id} when is_binary(name) ->
              {name, target_id}
          end)

        updated_wrap_cache =
          case Map.get(state, :wrap_cache) do
            nil ->
              nil

            wc ->
              Map.new(wc, fn {target_name, wrappers} ->
                updated_wrappers =
                  Enum.map(wrappers, fn
                    %NodeType{} = w -> Map.get(node_types, w.name, w)
                    w_name when is_binary(w_name) -> w_name
                  end)

                {target_name, updated_wrappers}
              end)
          end

        updated_state = %{state | edges: updated_edges}

        updated_state =
          if updated_wrap_cache != nil,
            do: Map.put(updated_state, :wrap_cache, updated_wrap_cache),
            else: updated_state

        {id, updated_state}
      end)

    updated_nt = if is_map(current_nt), do: Map.merge(current_nt, node_types), else: nil
    build_state(updated_states, state_id, updated_nt, meta)
  end

  @doc false
  @spec to_schema_match(
          t(),
          %{String.t() => NodeType.t()} | nil,
          map() | {:packed, binary()} | nil
        ) :: t()
  def to_schema_match(%__MODULE__{states: nil} = cm, _node_types, _schema_meta), do: cm

  def to_schema_match(%__MODULE__{states: states, state_id: state_id}, node_types, schema_meta) do
    updated_states =
      Map.new(states, fn {id, state} ->
        edges =
          Enum.map(state.edges, fn {type_or_name, tid} -> {edge_name(type_or_name), tid} end)

        base = %{
          valid_end: state.valid_end,
          edges: edges
        }

        entry = if length(edges) > 16, do: Map.put(base, :edge_map, Map.new(edges)), else: base
        {id, entry}
      end)

    build_state(updated_states, state_id, node_types, schema_meta)
  end

  @doc false
  @spec pack_schema_bundle(list(), list(), String.t(), map()) :: binary()
  def pack_schema_bundle(nodes_list, marks_list, top_node_name, content_expr_by_node) do
    node_idx_map =
      nodes_list
      |> Enum.with_index()
      |> Map.new(fn {{name, _spec}, idx} -> {name, idx} end)

    {rev_cms, expr_to_idx, _next_idx} =
      Enum.reduce(content_expr_by_node, {[], %{}, 0}, fn {expr, cm}, {cms_acc, map_acc, idx} ->
        if cm.states == nil do
          {cms_acc, Map.put(map_acc, expr, nil), idx}
        else
          compact_states =
            Enum.map(cm.states, fn {sid, state} ->
              compact_edges =
                Enum.map(state.edges, fn {type_or_name, tid} ->
                  {Map.fetch!(node_idx_map, edge_name(type_or_name)), tid}
                end)

              {sid, state.valid_end, compact_edges}
            end)

          {[{cm.state_id, compact_states} | cms_acc], Map.put(map_acc, expr, idx), idx + 1}
        end
      end)

    cms_tuple = rev_cms |> Enum.reverse() |> List.to_tuple()

    node_cm_idx =
      Enum.map(nodes_list, fn {_name, node_spec} ->
        expr = Map.get(node_spec, "content") || ""
        Map.fetch!(expr_to_idx, expr)
      end)

    spec_base = %{"nodes" => nodes_list, "marks" => marks_list}

    deduped_spec =
      if top_node_name == "doc" do
        spec_base
      else
        Map.put(spec_base, "topNode", top_node_name)
      end

    :erlang.term_to_binary({cms_tuple, node_cm_idx, deduped_spec}, [{:compressed, 9}])
  end

  @doc false
  @spec with_schema(t() | nil, Schema.t() | nil) :: t() | nil
  def with_schema(
        %__MODULE__{states: states, node_types: nil, schema_meta: nil} = cm,
        %Schema{} = schema
      )
      when is_map(states) do
    lbr_name = schema.linebreak_replacement && schema.linebreak_replacement.name
    top_name = schema.top_node_type && schema.top_node_type.name

    meta = %{
      marks: schema.marks,
      top_node_name: top_name,
      lbr_name: lbr_name
    }

    %{cm | node_types: schema.nodes, schema_meta: meta}
  end

  def with_schema(cm, _schema), do: cm

  @doc false
  @spec hydrate_self(t() | nil, NodeType.t()) :: NodeType.t()
  def hydrate_self(
        %__MODULE__{schema_meta: {:packed, bin}},
        %NodeType{schema: nil, name: name} = type
      ) do
    {hydrated_nodes, _hydrated_schema} = unpack_schema_bundle(bin)
    Map.get(hydrated_nodes, name, type)
  end

  def hydrate_self(
        %__MODULE__{node_types: node_types, schema_meta: meta} = cm,
        %NodeType{schema: nil, name: name} = type
      )
      when is_map(node_types) and is_map(meta) do
    if Map.has_key?(node_types, name) do
      hydrate_node_type(cm, name)
    else
      type
    end
  end

  def hydrate_self(_cm, %NodeType{} = type), do: type

  @doc false
  @spec all_resolvable?([term()]) :: boolean()
  def all_resolvable?(cms) when is_list(cms) do
    acc = %{cms: MapSet.new(), packed: %{}}

    Enum.reduce_while(cms, acc, fn cm, cur_acc ->
      case do_resolvable?(cm, cur_acc) do
        {true, next_acc} -> {:cont, next_acc}
        {false, _next_acc} -> {:halt, false}
      end
    end) != false
  end

  @doc false
  @spec resolvable?(term()) :: boolean()
  def resolvable?(cm) do
    elem(do_resolvable?(cm, %{cms: MapSet.new(), packed: %{}}), 0)
  end

  defp do_resolvable?(
         %__MODULE__{
           valid_end: valid_end,
           wrap_cache: wrap_cache,
           states: nil,
           next: next,
           node_types: node_types,
           schema_meta: schema_meta
         } = cm,
         acc
       )
       when is_boolean(valid_end) do
    if MapSet.member?(acc.cms, cm) do
      {true, acc}
    else
      acc = %{acc | cms: MapSet.put(acc.cms, cm)}

      with true <- node_types == nil and schema_meta == nil and proper_list?(next),
           {true, acc} <- valid_wrap_cache?(wrap_cache, acc),
           true <- MapSet.size(collect_wrap_cache_binary_names(wrap_cache, MapSet.new())) == 0 do
        Enum.reduce_while(next, {true, acc}, fn
          {%NodeType{} = nt, %__MODULE__{} = next_cm}, {true, cur_acc} ->
            case valid_embedded_node_type?(nt, cur_acc) do
              {true, next_acc} ->
                case do_resolvable?(next_cm, next_acc) do
                  {true, final_acc} -> {:cont, {true, final_acc}}
                  {false, final_acc} -> {:halt, {false, final_acc}}
                end

              {false, next_acc} ->
                {:halt, {false, next_acc}}
            end

          _, {_, cur_acc} ->
            {:halt, {false, cur_acc}}
        end)
      else
        {false, next_acc} -> {false, next_acc}
        false -> {false, acc}
      end
    end
  end

  defp do_resolvable?(
         %__MODULE__{
           valid_end: valid_end,
           wrap_cache: wrap_cache,
           states: states,
           state_id: id,
           node_types: node_types,
           schema_meta: schema_meta
         } = cm,
         acc
       )
       when is_boolean(valid_end) and is_map(states) and not is_struct(states) and is_integer(id) do
    if MapSet.member?(acc.cms, cm) do
      {true, acc}
    else
      acc = %{acc | cms: MapSet.put(acc.cms, cm)}

      with true <- Map.has_key?(states, id),
           {true, acc} <- valid_wrap_cache?(wrap_cache, acc),
           {true, acc} <- valid_states_map?(states, acc) do
        binary_names =
          states
          |> collect_binary_names()
          |> then(&collect_wrap_cache_binary_names(wrap_cache, &1))

        names_resolvable?(binary_names, node_types, schema_meta, acc)
      else
        {false, next_acc} -> {false, next_acc}
        false -> {false, acc}
      end
    end
  end

  defp do_resolvable?(_other, acc), do: {false, acc}

  # ── State helpers ──────────────────────────────────────────────────

  defp ensure_resolved(%__MODULE__{node_types: nil, schema_meta: {:packed, bin}} = cm) do
    {hydrated_nodes, _hydrated_schema} = unpack_schema_bundle(bin)
    %{cm | node_types: hydrated_nodes, schema_meta: nil}
  end

  defp ensure_resolved(cm), do: cm

  defp maybe_share_nodes(
         %__MODULE__{node_types: nil, schema_meta: {:packed, _}} = inner,
         %__MODULE__{node_types: node_types, schema_meta: nil}
       )
       when is_map(node_types) do
    %{inner | node_types: node_types, schema_meta: nil}
  end

  defp maybe_share_nodes(inner, _match), do: ensure_resolved(inner)

  defp unpack_schema_bundle(bin) when is_binary(bin) do
    {cms_tuple, node_cm_idx, deduped_spec} = :erlang.binary_to_term(bin)
    nodes_list = Map.fetch!(deduped_spec, "nodes")
    marks_list = Map.get(deduped_spec, "marks", [])
    top_node_name = Map.get(deduped_spec, "topNode", "doc")

    node_names_tuple = nodes_list |> Enum.map(&elem(&1, 0)) |> List.to_tuple()
    packed_meta = {:packed, bin}

    cm_tuple =
      cms_tuple
      |> Tuple.to_list()
      |> Enum.map(fn {start_id, compact_states} ->
        states =
          Map.new(compact_states, fn {sid, valid_end, compact_edges} ->
            edges =
              Enum.map(compact_edges, fn {n_idx, tid} ->
                {elem(node_names_tuple, n_idx), tid}
              end)

            base = %{valid_end: valid_end, edges: edges}

            entry =
              if length(edges) > 16, do: Map.put(base, :edge_map, Map.new(edges)), else: base

            {sid, entry}
          end)

        build_state(states, start_id, nil, packed_meta)
      end)
      |> List.to_tuple()

    cm_by_node =
      Enum.zip(nodes_list, node_cm_idx)
      |> Map.new(fn {{name, _spec}, idx} ->
        cm = if idx == nil, do: empty(), else: elem(cm_tuple, idx)
        {name, cm}
      end)

    Schema.hydrate_packed_bundle(nodes_list, marks_list, top_node_name, cm_by_node)
  end

  defp proper_list?([]), do: true
  defp proper_list?([_ | rest]), do: proper_list?(rest)
  defp proper_list?(_), do: false

  defp valid_edge_map?(nil, _states), do: true

  defp valid_edge_map?(edge_map, states) when is_map(edge_map) and not is_struct(edge_map) do
    Enum.all?(edge_map, fn
      {k, tid} when is_binary(k) and is_integer(tid) -> Map.has_key?(states, tid)
      _ -> false
    end)
  end

  defp valid_edge_map?(_edge_map, _states), do: false

  defp valid_states_map?(states, acc) do
    Enum.reduce_while(states, {true, acc}, fn
      {sid, state}, {true, cur_acc}
      when is_integer(sid) and is_map(state) and not is_struct(state) ->
        valid_end = Map.get(state, :valid_end)
        edges = Map.get(state, :edges)
        wc = Map.get(state, :wrap_cache)
        edge_map = Map.get(state, :edge_map)

        with true <- is_boolean(valid_end) and proper_list?(edges),
             {true, next_acc} <- valid_wrap_cache?(wc, cur_acc),
             true <- valid_edge_map?(edge_map, states),
             {true, final_acc} <- valid_state_edges?(edges, states, next_acc) do
          {:cont, {true, final_acc}}
        else
          {false, next_acc} -> {:halt, {false, next_acc}}
          false -> {:halt, {false, cur_acc}}
        end

      _, {_, cur_acc} ->
        {:halt, {false, cur_acc}}
    end)
  end

  defp valid_state_edges?(edges, states, acc) do
    Enum.reduce_while(edges, {true, acc}, fn
      {edge_ref, tid}, {true, cur_acc}
      when is_integer(tid) and is_binary(edge_ref) ->
        if Map.has_key?(states, tid) do
          {:cont, {true, cur_acc}}
        else
          {:halt, {false, cur_acc}}
        end

      {%NodeType{} = nt, tid}, {true, cur_acc} when is_integer(tid) ->
        if Map.has_key?(states, tid) do
          case valid_embedded_node_type?(nt, cur_acc) do
            {true, next_acc} -> {:cont, {true, next_acc}}
            {false, next_acc} -> {:halt, {false, next_acc}}
          end
        else
          {:halt, {false, cur_acc}}
        end

      _, {_, cur_acc} ->
        {:halt, {false, cur_acc}}
    end)
  end

  defp valid_embedded_node_type?(%NodeType{name: name} = nt, acc) when is_binary(name) do
    if Schema.valid_node_type_fields?(name, nt) and nt.content_match != nil do
      do_resolvable?(nt.content_match, acc)
    else
      {false, acc}
    end
  end

  defp valid_embedded_node_type?(_nt, acc), do: {false, acc}

  defp valid_wrap_cache?(nil, acc), do: {true, acc}

  defp valid_wrap_cache?(wc, acc) when is_map(wc) and not is_struct(wc) do
    Enum.reduce_while(wc, {true, acc}, fn
      {k, v}, {true, cur_acc} when is_binary(k) ->
        if proper_list?(v) do
          case v do
            [] ->
              {:cont, {true, cur_acc}}

            [first | _] when is_binary(first) ->
              if Enum.all?(v, &is_binary/1) do
                {:cont, {true, cur_acc}}
              else
                {:halt, {false, cur_acc}}
              end

            [%NodeType{} | _] ->
              Enum.reduce_while(v, {true, cur_acc}, fn
                %NodeType{} = nt, {true, inner_acc} ->
                  case valid_embedded_node_type?(nt, inner_acc) do
                    {true, next_acc} -> {:cont, {true, next_acc}}
                    {false, next_acc} -> {:halt, {false, next_acc}}
                  end

                _, {_, inner_acc} ->
                  {:halt, {false, inner_acc}}
              end)
              |> case do
                {true, next_acc} -> {:cont, {true, next_acc}}
                {false, next_acc} -> {:halt, {false, next_acc}}
              end

            _ ->
              {:halt, {false, cur_acc}}
          end
        else
          {:halt, {false, cur_acc}}
        end

      _, {_, cur_acc} ->
        {:halt, {false, cur_acc}}
    end)
  end

  defp valid_wrap_cache?(_wc, acc), do: {false, acc}

  defp collect_wrap_cache_binary_names(wc, acc) when is_map(wc) do
    Enum.reduce(wc, acc, fn {_target, list}, s ->
      Enum.reduce(list, s, fn
        name, inner_s when is_binary(name) -> MapSet.put(inner_s, name)
        _, inner_s -> inner_s
      end)
    end)
  end

  defp collect_wrap_cache_binary_names(_wc, acc), do: acc

  defp collect_binary_names(states) do
    Enum.reduce(states, MapSet.new(), fn {_sid, state}, acc ->
      acc =
        Enum.reduce(state.edges, acc, fn
          {name, _tid}, s when is_binary(name) -> MapSet.put(s, name)
          _, s -> s
        end)

      collect_wrap_cache_binary_names(Map.get(state, :wrap_cache), acc)
    end)
  end

  defp names_resolvable?(binary_names, nil, nil, acc) do
    {MapSet.size(binary_names) == 0, acc}
  end

  defp names_resolvable?(binary_names, nil, {:packed, bin}, acc) when is_binary(bin) do
    valid_packed_bundle?(binary_names, bin, acc)
  end

  defp names_resolvable?(binary_names, node_types, schema_meta, acc)
       when is_map(node_types) and not is_struct(node_types) do
    with {true, next_acc} <- valid_node_types_map?(node_types, acc),
         true <- Enum.all?(binary_names, &Map.has_key?(node_types, &1)) do
      case schema_meta do
        nil ->
          {true, next_acc}

        {:packed, bin} when is_binary(bin) ->
          valid_packed_bundle?(binary_names, bin, next_acc)

        meta when is_map(meta) and not is_struct(meta) ->
          {valid_schema_meta_map?(meta, node_types), next_acc}

        _ ->
          {false, next_acc}
      end
    else
      {false, next_acc} -> {false, next_acc}
      false -> {false, acc}
    end
  end

  defp names_resolvable?(_binary_names, _node_types, _schema_meta, acc), do: {false, acc}

  defp valid_node_types_map?(node_types, acc)
       when is_map(node_types) and not is_struct(node_types) do
    Enum.reduce_while(node_types, {true, acc}, fn
      {name, %NodeType{name: name} = nt}, {true, cur_acc} when is_binary(name) ->
        case valid_embedded_node_type?(nt, cur_acc) do
          {true, next_acc} -> {:cont, {true, next_acc}}
          {false, next_acc} -> {:halt, {false, next_acc}}
        end

      _, {_, cur_acc} ->
        {:halt, {false, cur_acc}}
    end)
  end

  defp valid_schema_meta_map?(meta, node_types) do
    with {:ok, marks} <- Map.fetch(meta, :marks),
         {:ok, top_node_name} <- Map.fetch(meta, :top_node_name),
         {:ok, lbr_name} <- Map.fetch(meta, :lbr_name) do
      valid_marks_map?(marks) and
        (top_node_name == nil or
           (is_binary(top_node_name) and Map.has_key?(node_types, top_node_name))) and
        (lbr_name == nil or
           (is_binary(lbr_name) and Map.has_key?(node_types, lbr_name)))
    else
      :error -> false
    end
  end

  defp valid_marks_map?(marks) when is_map(marks) and not is_struct(marks) do
    Enum.all?(marks, fn
      {name, mt} -> Schema.valid_mark_type_struct?(name, mt)
    end)
  end

  defp valid_marks_map?(_), do: false

  defp valid_attrs_spec?(nil), do: true

  defp valid_attrs_spec?(attrs_spec) when is_map(attrs_spec) and not is_struct(attrs_spec) do
    Enum.all?(attrs_spec, fn
      {attr_name, attr_spec}
      when is_binary(attr_name) and is_map(attr_spec) and not is_struct(attr_spec) ->
        validate = Map.get(attr_spec, "validate")
        validate == nil or is_binary(validate) or is_function(validate, 1)

      _ ->
        false
    end)
  end

  defp valid_attrs_spec?(_), do: false

  defp valid_packed_bundle?(binary_names, bin, acc) when is_binary(bin) do
    case Map.get(acc.packed, bin) do
      :invalid ->
        {false, acc}

      {:ok, available_names} ->
        {MapSet.subset?(binary_names, available_names), acc}

      nil ->
        case validate_packed_bundle_uncached(bin) do
          {:ok, available_names} ->
            next_acc = %{acc | packed: Map.put(acc.packed, bin, {:ok, available_names})}
            {MapSet.subset?(binary_names, available_names), next_acc}

          :error ->
            next_acc = %{acc | packed: Map.put(acc.packed, bin, :invalid)}
            {false, next_acc}
        end
    end
  end

  defp validate_packed_bundle_uncached(bin) when is_binary(bin) do
    case :erlang.binary_to_term(bin) do
      {cms_tuple, node_cm_idx, %{"nodes" => nodes_list} = spec}
      when is_tuple(cms_tuple) and is_map(spec) and not is_struct(spec) ->
        validate_decoded_packed_bundle(bin, cms_tuple, node_cm_idx, nodes_list, spec)

      _ ->
        :error
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp validate_decoded_packed_bundle(bin, cms_tuple, node_cm_idx, nodes_list, spec) do
    marks_list = Map.get(spec, "marks", [])
    top_name = Map.get(spec, "topNode", "doc")
    cm_count = tuple_size(cms_tuple)

    if proper_list?(node_cm_idx) and proper_list?(nodes_list) and
         proper_list?(marks_list) and is_binary(top_name) do
      node_count = length(nodes_list)

      if valid_packed_indices?(node_cm_idx, node_count, cm_count) and
           valid_packed_nodes?(nodes_list) and
           valid_packed_marks?(marks_list) and
           valid_packed_cms?(cms_tuple, node_count) do
        validate_packed_lbr_and_hydrate(bin, nodes_list, node_cm_idx, top_name)
      else
        :error
      end
    else
      :error
    end
  end

  defp valid_packed_indices?(node_cm_idx, node_count, cm_count) do
    length(node_cm_idx) == node_count and
      Enum.all?(node_cm_idx, fn idx ->
        idx == nil or (is_integer(idx) and idx >= 0 and idx < cm_count)
      end)
  end

  defp valid_packed_nodes?(nodes_list) do
    Enum.all?(nodes_list, fn
      {n, s} when is_binary(n) and is_map(s) and not is_struct(s) ->
        marks_expr = Map.get(s, "marks")
        attrs_spec = Map.get(s, "attrs")

        (marks_expr == nil or is_binary(marks_expr)) and
          valid_attrs_spec?(attrs_spec) and
          (n != "text" or attrs_spec in [nil, %{}])

      _ ->
        false
    end)
  end

  defp valid_packed_marks?(marks_list) do
    Enum.all?(marks_list, fn
      {m, s} when is_binary(m) and is_map(s) and not is_struct(s) ->
        excl_expr = Map.get(s, "excludes")
        attrs_spec = Map.get(s, "attrs")

        (excl_expr == nil or is_binary(excl_expr)) and
          valid_attrs_spec?(attrs_spec)

      _ ->
        false
    end)
  end

  defp validate_packed_lbr_and_hydrate(bin, nodes_list, node_cm_idx, top_name) do
    available_names = MapSet.new(nodes_list, &elem(&1, 0))

    lbr_entries =
      nodes_list
      |> Enum.zip(node_cm_idx)
      |> Enum.filter(fn {{_n, s}, _idx} ->
        Map.get(s, "linebreakReplacement", false)
      end)

    valid_lbr? =
      case lbr_entries do
        [] ->
          true

        [{{n, s}, idx}] ->
          Map.get(s, "inline") == true and n != "text" and idx == nil

        _ ->
          false
      end

    if valid_lbr? and
         MapSet.member?(available_names, "text") and
         top_name != "text" and
         MapSet.member?(available_names, top_name) do
      {_hydrated_nodes, _hydrated_schema} = unpack_schema_bundle(bin)
      {:ok, available_names}
    else
      :error
    end
  end

  defp valid_packed_cms?(cms_tuple, node_count) do
    cms_tuple
    |> Tuple.to_list()
    |> Enum.all?(fn
      {start_id, compact_states}
      when is_integer(start_id) and is_list(compact_states) ->
        proper_list?(compact_states) and compact_states != [] and
          valid_compact_states?(start_id, compact_states, node_count)

      _ ->
        false
    end)
  end

  defp valid_compact_states?(start_id, compact_states, node_count) do
    all_shapes_ok? =
      Enum.all?(compact_states, fn
        {sid, valid_end, edges}
        when is_integer(sid) and is_boolean(valid_end) and is_list(edges) ->
          proper_list?(edges) and
            Enum.all?(edges, fn
              {n_idx, tid}
              when is_integer(n_idx) and n_idx >= 0 and n_idx < node_count and is_integer(tid) ->
                true

              _ ->
                false
            end)

        _ ->
          false
      end)

    if all_shapes_ok? do
      sid_set = MapSet.new(compact_states, &elem(&1, 0))

      MapSet.member?(sid_set, start_id) and
        Enum.all?(compact_states, fn {_sid, _valid_end, edges} ->
          Enum.all?(edges, fn {_n_idx, tid} -> MapSet.member?(sid_set, tid) end)
        end)
    else
      false
    end
  end

  defp get_edges(%__MODULE__{states: nil, next: next}), do: next
  defp get_edges(%__MODULE__{states: states, state_id: id}), do: Map.fetch!(states, id).edges

  defp lookup_edge_target(%{edge_map: edge_map}, name) when is_map(edge_map) do
    Map.get(edge_map, name)
  end

  defp lookup_edge_target(%{edges: edges}, name) do
    Enum.find_value(edges, fn
      {%NodeType{name: ^name}, target_id} -> target_id
      {^name, target_id} -> target_id
      _ -> nil
    end)
  end

  defp edge_name(%NodeType{name: name}), do: name
  defp edge_name(name) when is_binary(name), do: name

  defp build_state(states, id, node_types \\ nil, schema_meta \\ nil) do
    state = Map.fetch!(states, id)

    %__MODULE__{
      valid_end: state.valid_end,
      next: [],
      wrap_cache: Map.get(state, :wrap_cache),
      states: states,
      state_id: id,
      node_types: node_types,
      schema_meta: schema_meta
    }
  end

  defp resolve_edge_target(%__MODULE__{states: nil}, %__MODULE__{} = next_cm), do: next_cm

  defp resolve_edge_target(
         %__MODULE__{states: states, node_types: nt, schema_meta: meta},
         next_id
       ) do
    build_state(states, next_id, nt, meta)
  end

  defp resolve_edge_type(_cm, %NodeType{} = type), do: type

  defp resolve_edge_type(%__MODULE__{node_types: node_types} = cm, name)
       when is_binary(name) and is_map(node_types) do
    hydrate_node_type(cm, name)
  end

  defp resolve_edge_type(%__MODULE__{node_types: nil, schema_meta: {:packed, _}} = cm, name)
       when is_binary(name) do
    cm
    |> ensure_resolved()
    |> hydrate_node_type(name)
  end

  defp hydrate_node_type(%__MODULE__{node_types: node_types, schema_meta: nil}, name) do
    Map.fetch!(node_types, name)
  end

  defp hydrate_node_type(%__MODULE__{node_types: node_types, schema_meta: {:packed, _}}, name) do
    Map.fetch!(node_types, name)
  end

  defp hydrate_node_type(%__MODULE__{node_types: node_types, schema_meta: meta}, name)
       when is_map(meta) do
    raw_nt = Map.fetch!(node_types, name)

    lbr_node =
      case meta.lbr_name && Map.get(node_types, meta.lbr_name) do
        nil ->
          nil

        lbr ->
          min_lbr_schema = %Schema{
            spec: %{},
            nodes: %{"text" => Map.get(node_types, "text")},
            marks: %{},
            top_node_type: nil,
            linebreak_replacement: lbr,
            cached: %{}
          }

          %{lbr | schema: min_lbr_schema}
      end

    hydrated_schema = %Schema{
      spec: %{},
      nodes: node_types,
      marks: meta.marks,
      top_node_type: meta.top_node_name && Map.get(node_types, meta.top_node_name),
      linebreak_replacement: lbr_node,
      cached: %{}
    }

    hydrated_cm =
      case raw_nt.content_match do
        %__MODULE__{states: states} = inner_cm when is_map(states) ->
          %{inner_cm | node_types: node_types, schema_meta: meta}

        other ->
          other
      end

    %{raw_nt | schema: hydrated_schema, content_match: hydrated_cm}
  end

  defp edge_target_id(%__MODULE__{state_id: id}), do: id
  defp edge_target_id(id), do: id

  # ── Tokenizer ─────────────────────────────────────────────────────

  defmodule TokenStream do
    @moduledoc false
    defstruct [:string, :node_types, :node_names_ordered, :tokens, :inline]
  end

  defp tokenize(string, node_types, node_order) do
    tokens = Enum.reject(Regex.split(~r/\s*(?=\b|\W|$)/, string), &(&1 == ""))

    ordered_names =
      case node_order do
        nil -> Enum.sort(Map.keys(node_types))
        names when is_list(names) -> names
      end

    %TokenStream{
      string: string,
      node_types: node_types,
      node_names_ordered: ordered_names,
      tokens: tokens,
      inline: nil
    }
  end

  defp current_token(%TokenStream{tokens: []}), do: nil
  defp current_token(%TokenStream{tokens: [tok | _]}), do: tok

  defp eat(%TokenStream{tokens: [tok | rest]} = stream, tok),
    do: {true, %{stream | tokens: rest}}

  defp eat(%TokenStream{} = stream, _tok), do: {false, stream}

  defp advance(%TokenStream{tokens: [_ | rest]} = stream), do: %{stream | tokens: rest}
  defp advance(%TokenStream{} = stream), do: stream

  defp parse_err(%TokenStream{string: string}, msg) do
    raise "#{msg} (in content expression '#{string}')"
  end

  # ── Parser ────────────────────────────────────────────────────────

  defp parse_expr(stream) do
    {first, stream} = parse_expr_seq(stream)
    do_parse_choice([first], stream)
  end

  defp do_parse_choice(rev_exprs, stream) do
    {ate, stream} = eat(stream, "|")

    if ate do
      {next, stream} = parse_expr_seq(stream)
      do_parse_choice([next | rev_exprs], stream)
    else
      expr =
        case rev_exprs do
          [single] -> single
          _ -> {:choice, Enum.reverse(rev_exprs)}
        end

      {expr, stream}
    end
  end

  defp parse_expr_seq(stream) do
    {first, stream} = parse_expr_subscript(stream)
    do_parse_seq([first], stream)
  end

  defp do_parse_seq(rev_exprs, stream) do
    tok = current_token(stream)

    if tok != nil and tok != ")" and tok != "|" do
      {next, stream} = parse_expr_subscript(stream)
      do_parse_seq([next | rev_exprs], stream)
    else
      expr =
        case rev_exprs do
          [single] -> single
          _ -> {:seq, Enum.reverse(rev_exprs)}
        end

      {expr, stream}
    end
  end

  defp parse_expr_subscript(stream) do
    {expr, stream} = parse_expr_atom(stream)
    do_parse_subscript(expr, stream)
  end

  defp do_parse_subscript(expr, stream) do
    case current_token(stream) do
      "+" ->
        do_parse_subscript({:plus, expr}, advance(stream))

      "*" ->
        do_parse_subscript({:star, expr}, advance(stream))

      "?" ->
        do_parse_subscript({:opt, expr}, advance(stream))

      "{" ->
        stream = advance(stream)
        {range_expr, stream} = parse_expr_range(stream, expr)
        do_parse_subscript(range_expr, stream)

      _ ->
        {expr, stream}
    end
  end

  defp parse_num(stream) do
    tok = current_token(stream)

    if tok == nil or Regex.match?(~r/\D/, tok) do
      parse_err(stream, "Expected number, got '#{tok}'")
    end

    {result, ""} = Integer.parse(tok)
    {result, advance(stream)}
  end

  defp parse_expr_range(stream, expr) do
    {min, stream} = parse_num(stream)
    {ate_comma, stream} = eat(stream, ",")

    {max, stream} =
      if ate_comma do
        if current_token(stream) != "}" do
          parse_num(stream)
        else
          {-1, stream}
        end
      else
        {min, stream}
      end

    {ate_close, stream} = eat(stream, "}")

    if not ate_close do
      parse_err(stream, "Unclosed braced range")
    end

    if max != -1 and max < min do
      parse_err(stream, "Invalid range {#{min}, #{max}}")
    end

    {{:range, min, max, expr}, stream}
  end

  defp parse_expr_atom(stream) do
    {ate_paren, stream} = eat(stream, "(")

    if ate_paren do
      {expr, stream} = parse_expr(stream)
      {ate_close, stream} = eat(stream, ")")

      if not ate_close do
        parse_err(stream, "Missing closing paren")
      end

      {expr, stream}
    else
      tok = current_token(stream)

      if tok == nil or Regex.match?(~r/\W/, tok) do
        parse_err(stream, "Unexpected token '#{tok}'")
      end

      {types, stream} = resolve_name(stream, tok)

      {rev_exprs, stream} =
        Enum.reduce(types, {[], stream}, fn type, {acc, s} ->
          s =
            if s.inline == nil do
              %{s | inline: type.is_inline}
            else
              if s.inline != type.is_inline do
                parse_err(s, "Mixing inline and block content")
              end

              s
            end

          {[{:name, type} | acc], s}
        end)

      stream = advance(stream)

      expr =
        case rev_exprs do
          [single] -> single
          _ -> {:choice, Enum.reverse(rev_exprs)}
        end

      {expr, stream}
    end
  end

  defp resolve_name(stream, name) do
    types = stream.node_types

    case Map.get(types, name) do
      nil ->
        result =
          stream.node_names_ordered
          |> Enum.map(&Map.get(types, &1))
          |> Enum.filter(fn
            nil -> false
            type -> NodeType.is_in_group(type, name)
          end)

        if result == [] do
          parse_err(stream, "No node type or group '#{name}' found")
        end

        {result, stream}

      type ->
        {[type], stream}
    end
  end

  # ── NFA Builder ───────────────────────────────────────────────────

  defp build_nfa(expr) do
    state = %{nodes: %{0 => []}, next_id: 1, edge_seq: 0}
    {edge_ids, state} = compile_nfa(expr, 0, state)
    {final_id, state} = nfa_new_node(state)
    state = nfa_connect(state, edge_ids, final_id)

    nfa_map = state.nodes
    max_id = state.next_id - 1

    for i <- 0..max_id do
      nfa_map
      |> Map.get(i, [])
      |> Enum.reverse()
      |> Enum.map(fn {_eid, term, to} -> {term, to} end)
    end
  end

  defp nfa_new_node(%{nodes: nodes, next_id: id} = state) do
    {id, %{state | nodes: Map.put(nodes, id, []), next_id: id + 1}}
  end

  defp nfa_add_edge(%{nodes: nodes, edge_seq: seq} = state, from, to, term) do
    edge_id = {from, seq}
    edges = Map.get(nodes, from, [])
    updated_nodes = Map.put(nodes, from, [{edge_id, term, to} | edges])
    {edge_id, %{state | nodes: updated_nodes, edge_seq: seq + 1}}
  end

  defp nfa_connect(state, [], _to), do: state

  defp nfa_connect(%{nodes: nodes} = state, edge_ids, to) do
    by_from =
      Enum.reduce(edge_ids, %{}, fn {from, _seq} = eid, acc ->
        Map.update(acc, from, MapSet.new([eid]), &MapSet.put(&1, eid))
      end)

    updated_nodes =
      Enum.reduce(by_from, nodes, fn {from, eid_set}, acc ->
        updated_edges =
          acc
          |> Map.get(from, [])
          |> Enum.map(fn {eid, term, edge_to} = edge ->
            if edge_to == nil and MapSet.member?(eid_set, eid) do
              {eid, term, to}
            else
              edge
            end
          end)

        Map.put(acc, from, updated_edges)
      end)

    %{state | nodes: updated_nodes}
  end

  defp compile_nfa(expr, from, state) do
    case expr do
      {:choice, exprs} ->
        {rev_edges, state} =
          Enum.reduce(exprs, {[], state}, fn e, {acc, s} ->
            {edges, s} = compile_nfa(e, from, s)
            {Enum.reverse(edges, acc), s}
          end)

        {Enum.reverse(rev_edges), state}

      {:seq, exprs} ->
        compile_nfa_seq(exprs, from, state)

      {:star, inner} ->
        {loop, state} = nfa_new_node(state)
        {_e, state} = nfa_add_edge(state, from, loop, nil)
        {inner_edges, state} = compile_nfa(inner, loop, state)
        state = nfa_connect(state, inner_edges, loop)
        {out_edge, state} = nfa_add_edge(state, loop, nil, nil)
        {[out_edge], state}

      {:plus, inner} ->
        {loop, state} = nfa_new_node(state)
        {inner_edges, state} = compile_nfa(inner, from, state)
        state = nfa_connect(state, inner_edges, loop)
        {inner_edges2, state} = compile_nfa(inner, loop, state)
        state = nfa_connect(state, inner_edges2, loop)
        {out_edge, state} = nfa_add_edge(state, loop, nil, nil)
        {[out_edge], state}

      {:opt, inner} ->
        {skip_edge, state} = nfa_add_edge(state, from, nil, nil)
        {inner_edges, state} = compile_nfa(inner, from, state)
        {[skip_edge | inner_edges], state}

      {:range, min, max, inner} ->
        {cur, state} = compile_nfa_required(min, from, inner, state)

        if max == -1 do
          {inner_edges, state} = compile_nfa(inner, cur, state)
          state = nfa_connect(state, inner_edges, cur)
          {out_edge, state} = nfa_add_edge(state, cur, nil, nil)
          {[out_edge], state}
        else
          {cur, state} = compile_nfa_optional(max - min, cur, inner, state)
          {out_edge, state} = nfa_add_edge(state, cur, nil, nil)
          {[out_edge], state}
        end

      {:name, type} ->
        {edge, state} = nfa_add_edge(state, from, nil, type)
        {[edge], state}
    end
  end

  defp compile_nfa_seq([last], from, state), do: compile_nfa(last, from, state)

  defp compile_nfa_seq([first | rest], from, state) do
    {edges, state} = compile_nfa(first, from, state)
    {next, state} = nfa_new_node(state)
    state = nfa_connect(state, edges, next)
    compile_nfa_seq(rest, next, state)
  end

  defp compile_nfa_required(0, cur, _inner, state), do: {cur, state}

  defp compile_nfa_required(n, cur, inner, state) when n > 0 do
    {next, state} = nfa_new_node(state)
    {inner_edges, state} = compile_nfa(inner, cur, state)
    state = nfa_connect(state, inner_edges, next)
    compile_nfa_required(n - 1, next, inner, state)
  end

  defp compile_nfa_optional(n, cur, _inner, state) when n <= 0, do: {cur, state}

  defp compile_nfa_optional(n, cur, inner, state) do
    {next, state} = nfa_new_node(state)
    {_skip, state} = nfa_add_edge(state, cur, next, nil)
    {inner_edges, state} = compile_nfa(inner, cur, state)
    state = nfa_connect(state, inner_edges, next)
    compile_nfa_optional(n - 1, next, inner, state)
  end

  # ── NFA to DFA conversion ─────────────────────────────────────────

  defp build_dfa(nfa) do
    nfa_len = length(nfa)
    nfa_arr = :array.from_list(nfa)

    initial_states = null_from(nfa_arr, 0)

    {initial_id, {states_graph, _key_to_id, _next_id}} =
      dfa_explore(initial_states, nfa_arr, nfa_len, {%{}, %{}, 0})

    build_state(states_graph, initial_id)
  end

  defp dfa_explore(states, nfa_arr, nfa_len, {graph, key_to_id, next_id} = acc) do
    case Map.get(key_to_id, states) do
      id when is_integer(id) ->
        {id, acc}

      nil ->
        id = next_id
        acc = {graph, Map.put(key_to_id, states, id), next_id + 1}

        valid_end = Enum.member?(states, nfa_len - 1)
        out = collect_dfa_transitions(states, nfa_arr)

        {rev_edges, edge_map, {graph, key_to_id, next_id}} =
          Enum.reduce(out, {[], %{}, acc}, fn {type, target_states}, {es, em, a} ->
            {target_id, a} = dfa_explore(target_states, nfa_arr, nfa_len, a)
            {[{type, target_id} | es], Map.put(em, type.name, target_id), a}
          end)

        state_entry = %{
          valid_end: valid_end,
          edges: Enum.reverse(rev_edges),
          edge_map: edge_map,
          wrap_cache: nil
        }

        {id, {Map.put(graph, id, state_entry), key_to_id, next_id}}
    end
  end

  defp collect_dfa_transitions(states, nfa_arr) do
    {rev_order, by_name} =
      Enum.reduce(states, {[], %{}}, fn node_id, {order, map} ->
        edges = :array.get(node_id, nfa_arr)

        Enum.reduce(edges, {order, map}, fn {term, to}, {ord, m} ->
          if term == nil do
            {ord, m}
          else
            target_set = MapSet.new(null_from(nfa_arr, to))

            case Map.get(m, term.name) do
              nil ->
                {[term.name | ord], Map.put(m, term.name, {term, target_set})}

              {existing_term, existing_set} ->
                {ord,
                 Map.put(m, term.name, {existing_term, MapSet.union(existing_set, target_set)})}
            end
          end
        end)
      end)

    rev_order
    |> Enum.reverse()
    |> Enum.map(fn name ->
      {term, set} = Map.fetch!(by_name, name)
      {term, set |> MapSet.to_list() |> Enum.sort(:desc)}
    end)
  end

  defp null_from(nfa_arr, node_id) do
    {result, _seen} = null_scan(nfa_arr, node_id, [], %{})
    Enum.sort(result, :desc)
  end

  defp null_scan(nfa_arr, node_id, result, seen) do
    case :array.get(node_id, nfa_arr) do
      [{nil, to}] when to != nil ->
        if Map.has_key?(seen, node_id) do
          {result, seen}
        else
          null_scan(nfa_arr, to, result, Map.put(seen, node_id, true))
        end

      edges ->
        if Map.has_key?(seen, node_id) do
          {result, seen}
        else
          result = [node_id | result]
          seen = Map.put(seen, node_id, true)

          Enum.reduce(edges, {result, seen}, fn
            {nil, to}, {res, s} when to != nil ->
              if Map.has_key?(s, to), do: {res, s}, else: null_scan(nfa_arr, to, res, s)

            _, acc ->
              acc
          end)
        end
    end
  end

  # ── Dead-end checker ──────────────────────────────────────────────

  defp check_for_dead_ends(%__MODULE__{} = match, stream) do
    queue = :queue.from_list([match])
    seen = MapSet.new([match.state_id])
    do_check_dead_ends(queue, seen, stream)
  end

  defp do_check_dead_ends(queue, seen, stream) do
    case :queue.out(queue) do
      {:empty, _} ->
        :ok

      {{:value, state}, rest_queue} ->
        edges = get_edges(state)
        dead = not state.valid_end
        nodes = Enum.map(edges, fn {type, _} -> type.name end)

        {dead, new_queue, new_seen} =
          Enum.reduce(edges, {dead, rest_queue, seen}, fn {type, next_id}, {d, q, s} ->
            d =
              if d and not type.is_text and not (type.has_required_attrs == true),
                do: false,
                else: d

            if MapSet.member?(s, next_id) do
              {d, q, s}
            else
              next = resolve_edge_target(state, next_id)
              {d, :queue.in(next, q), MapSet.put(s, next_id)}
            end
          end)

        if dead and nodes != [] do
          parse_err(
            stream,
            "Only non-generatable nodes (#{Enum.join(nodes, ", ")}) in a required position"
          )
        end

        do_check_dead_ends(new_queue, new_seen, stream)
    end
  end
end
