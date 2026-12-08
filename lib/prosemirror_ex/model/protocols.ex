defimpl Inspect, for: ProsemirrorEx.Model.Node do
  import Inspect.Algebra

  def inspect(%ProsemirrorEx.Model.Node{type: type}, opts) when not is_map(type) do
    concat(["#ProsemirrorEx.Model.Node<type: ", to_doc(type, opts), ">"])
  end

  def inspect(%ProsemirrorEx.Model.Node{type: type, text: text} = node, opts)
      when is_binary(text) do
    spec = Map.get(type, :spec) || %{}
    to_debug = spec["toDebugString"] || spec[:toDebugString]

    base =
      if is_function(to_debug, 1) do
        truncate_debug(to_debug.(node), opts)
      else
        to_doc(text, opts)
      end

    wrap_marks(node.marks || [], base)
  end

  def inspect(%ProsemirrorEx.Model.Node{type: type} = node, opts) do
    spec = Map.get(type, :spec) || %{}
    to_debug = spec["toDebugString"] || spec[:toDebugString]

    base =
      if is_function(to_debug, 1) do
        truncate_debug(to_debug.(node), opts)
      else
        name = Map.get(type, :name) || "unknown"
        children = (node.content && node.content.content) || []
        attrs_doc = format_attrs(node.attrs, opts)

        if children == [] do
          concat([string(name), attrs_doc])
        else
          concat([
            string(name),
            attrs_doc,
            container_doc("(", children, ")", opts, &to_doc/2, separator: ",")
          ])
        end
      end

    wrap_marks(node.marks || [], base)
  end

  defp format_attrs(attrs, opts)
       when is_map(attrs) and not is_struct(attrs) and map_size(attrs) > 0 do
    sorted =
      attrs
      |> Map.to_list()
      |> Enum.sort_by(fn {k, _v} -> Kernel.to_string(k) end)

    container_doc(
      "[",
      sorted,
      "]",
      opts,
      fn {k, v}, item_opts ->
        concat([Kernel.to_string(k), "=", to_doc(v, item_opts)])
      end,
      separator: ","
    )
  end

  defp format_attrs(_attrs, _opts), do: empty()

  defp wrap_marks([], doc), do: doc

  defp wrap_marks(marks, doc) do
    marks
    |> Enum.reverse()
    |> Enum.reduce(doc, fn mark, acc ->
      concat([mark.type.name, "(", acc, ")"])
    end)
  end

  defp truncate_debug(str, %Inspect.Opts{printable_limit: :infinity}), do: string(str)

  defp truncate_debug(str, %Inspect.Opts{printable_limit: limit})
       when is_binary(str) and is_integer(limit) and limit >= 0 do
    if String.length(str) > limit do
      string(String.slice(str, 0, limit) <> "...")
    else
      string(str)
    end
  end

  defp truncate_debug(str, _opts), do: string(str)
end

defimpl Inspect, for: ProsemirrorEx.Model.Fragment do
  import Inspect.Algebra

  def inspect(%ProsemirrorEx.Model.Fragment{content: [], size: 0}, _opts) do
    string("<fragment>")
  end

  def inspect(%ProsemirrorEx.Model.Fragment{content: content}, opts) do
    container_doc("<", content, ">", opts, &to_doc/2, separator: ",")
  end
end

defimpl Inspect, for: ProsemirrorEx.Model.Mark do
  import Inspect.Algebra

  def inspect(mark, opts) do
    name =
      if is_map(mark.type) do
        Map.get(mark.type, :name) || "unknown"
      else
        Kernel.inspect(mark.type)
      end

    if mark.attrs == nil or mark.attrs == %{} do
      string(name)
    else
      attrs =
        mark.attrs
        |> Map.to_list()
        |> Enum.sort_by(fn {k, _v} -> Kernel.to_string(k) end)

      container_doc(
        name <> "(",
        attrs,
        ")",
        opts,
        fn {k, v}, item_opts ->
          concat([Kernel.to_string(k), "=", to_doc(v, item_opts)])
        end,
        separator: ","
      )
    end
  end
end

defimpl Inspect, for: ProsemirrorEx.Model.Slice do
  import Inspect.Algebra

  def inspect(slice, opts) do
    children = (slice.content && slice.content.content) || []

    concat([
      container_doc("<", children, ">", opts, &to_doc/2, separator: ","),
      "(#{slice.open_start},#{slice.open_end})"
    ])
  end
end

defimpl Inspect, for: ProsemirrorEx.Model.ResolvedPos do
  import Inspect.Algebra

  def inspect(%ProsemirrorEx.Model.ResolvedPos{depth: 0, parent_offset: offset}, _opts) do
    string(":#{offset}")
  end

  def inspect(rpos, opts) do
    segments =
      for i <- 1..rpos.depth do
        node_at_i = ProsemirrorEx.Model.ResolvedPos.node(rpos, i)
        idx = ProsemirrorEx.Model.ResolvedPos.index(rpos, i - 1)
        "#{node_at_i.type.name}_#{idx}"
      end

    limited =
      case opts.limit do
        :infinity ->
          segments

        limit when is_integer(limit) and limit >= 0 ->
          if length(segments) > limit do
            Enum.take(segments, limit) ++ ["..."]
          else
            segments
          end
      end

    concat([Enum.join(limited, "/"), ":#{rpos.parent_offset}"])
  end
end

defimpl Inspect, for: ProsemirrorEx.Model.NodeRange do
  import Inspect.Algebra

  def inspect(range, opts) do
    concat([
      "<NodeRange ",
      to_doc(range.from, opts),
      "..",
      to_doc(range.to, opts),
      " depth=#{range.depth}>"
    ])
  end
end

defimpl Inspect, for: ProsemirrorEx.Model.Schema do
  import Inspect.Algebra

  def inspect(%ProsemirrorEx.Model.Schema{} = schema, opts) do
    top =
      case schema.top_node_type do
        %ProsemirrorEx.Model.NodeType{name: name} -> name
        _ -> nil
      end

    node_count =
      if is_map(schema.nodes) and not is_struct(schema.nodes), do: map_size(schema.nodes), else: 0

    mark_count =
      if is_map(schema.marks) and not is_struct(schema.marks), do: map_size(schema.marks), else: 0

    concat([
      "#ProsemirrorEx.Model.Schema<top: ",
      to_doc(top, opts),
      ", nodes: ",
      Integer.to_string(node_count),
      ", marks: ",
      Integer.to_string(mark_count),
      ">"
    ])
  end
end

defimpl Inspect, for: ProsemirrorEx.Model.NodeType do
  import Inspect.Algebra

  def inspect(%ProsemirrorEx.Model.NodeType{} = nt, opts) do
    kind =
      cond do
        nt.is_text -> :text
        nt.is_leaf and nt.is_inline -> :inline_leaf
        nt.is_leaf -> :leaf
        nt.is_textblock -> :textblock
        nt.is_block -> :block
        nt.is_inline -> :inline
        true -> :node
      end

    concat([
      "#ProsemirrorEx.Model.NodeType<",
      to_doc(nt.name, opts),
      ", kind: ",
      Atom.to_string(kind),
      ">"
    ])
  end
end

defimpl Inspect, for: ProsemirrorEx.Model.MarkType do
  import Inspect.Algebra

  def inspect(%ProsemirrorEx.Model.MarkType{} = mt, opts) do
    concat([
      "#ProsemirrorEx.Model.MarkType<",
      to_doc(mt.name, opts),
      ", rank: ",
      to_doc(mt.rank, opts),
      ">"
    ])
  end
end

defimpl Inspect, for: ProsemirrorEx.Model.ContentMatch do
  import Inspect.Algebra

  def inspect(%ProsemirrorEx.Model.ContentMatch{} = cm, opts) do
    edge_names =
      case cm.states do
        states when is_map(states) ->
          case Map.get(states, cm.state_id) do
            %{edges: edges} when is_list(edges) ->
              Enum.map(edges, fn
                {%{name: name}, _} -> name
                {name, _} -> name
              end)

            _ ->
              []
          end

        _ ->
          Enum.map(cm.next || [], fn
            {%{name: name}, _} -> name
            {name, _} -> name
          end)
      end

    concat([
      "#ProsemirrorEx.Model.ContentMatch<valid_end: ",
      to_doc(cm.valid_end, opts),
      ", edges: ",
      to_doc(edge_names, opts),
      ">"
    ])
  end
end

defimpl String.Chars, for: ProsemirrorEx.Model.Node do
  def to_string(node) do
    ProsemirrorEx.Model.Node.debug_string(node)
  end
end

defimpl String.Chars, for: ProsemirrorEx.Model.Fragment do
  def to_string(%ProsemirrorEx.Model.Fragment{content: [], size: 0}) do
    "<fragment>"
  end

  def to_string(fragment) do
    inner = ProsemirrorEx.Model.Fragment.to_string_inner(fragment)
    "<#{inner}>"
  end
end

defimpl String.Chars, for: ProsemirrorEx.Model.Mark do
  def to_string(mark) do
    name = mark.type.name

    if mark.attrs == nil or mark.attrs == %{} do
      "#{name}"
    else
      attrs_str =
        mark.attrs
        |> Map.to_list()
        |> Enum.sort_by(fn {k, _v} -> Kernel.to_string(k) end)
        |> Enum.map_join(", ", fn {k, v} -> "#{k}=#{Kernel.inspect(v)}" end)

      "#{name}(#{attrs_str})"
    end
  end
end

defimpl String.Chars, for: ProsemirrorEx.Model.Slice do
  def to_string(slice) do
    ProsemirrorEx.Model.Slice.to_string(slice)
  end
end

defimpl String.Chars, for: ProsemirrorEx.Model.ResolvedPos do
  def to_string(rpos) do
    ProsemirrorEx.Model.ResolvedPos.to_string(rpos)
  end
end

defimpl String.Chars, for: ProsemirrorEx.Model.NodeRange do
  def to_string(range) do
    from_s = ProsemirrorEx.Model.ResolvedPos.to_string(range.from)
    to_s = ProsemirrorEx.Model.ResolvedPos.to_string(range.to)
    "<NodeRange #{from_s}..#{to_s} depth=#{range.depth}>"
  end
end

defimpl JSON.Encoder, for: ProsemirrorEx.Model.Node do
  def encode(node, encoder) do
    node
    |> ProsemirrorEx.Model.Node.to_json()
    |> encoder.(encoder)
  end
end

defimpl JSON.Encoder, for: ProsemirrorEx.Model.Fragment do
  def encode(fragment, encoder) do
    fragment
    |> ProsemirrorEx.Model.Fragment.to_json()
    |> encoder.(encoder)
  end
end

defimpl JSON.Encoder, for: ProsemirrorEx.Model.Mark do
  def encode(mark, encoder) do
    mark
    |> ProsemirrorEx.Model.Mark.to_json()
    |> encoder.(encoder)
  end
end

defimpl JSON.Encoder, for: ProsemirrorEx.Model.Slice do
  def encode(slice, encoder) do
    slice
    |> ProsemirrorEx.Model.Slice.to_json()
    |> encoder.(encoder)
  end
end
