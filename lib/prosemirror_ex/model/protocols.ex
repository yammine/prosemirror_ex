defimpl Inspect, for: ProsemirrorEx.Model.Node do
  import Inspect.Algebra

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
        children = (node.content && node.content.content) || []

        if children == [] do
          string(type.name)
        else
          container_doc(type.name <> "(", children, ")", opts, &to_doc/2, separator: ",")
        end
      end

    wrap_marks(node.marks || [], base)
  end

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
    name = mark.type.name

    if mark.attrs == nil or mark.attrs == %{} do
      string(name)
    else
      attrs = Map.to_list(mark.attrs)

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
        Enum.map_join(mark.attrs, ", ", fn {k, v} -> "#{k}=#{Kernel.inspect(v)}" end)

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

if Code.ensure_loaded?(Jason.Encoder) do
  defimpl Jason.Encoder, for: ProsemirrorEx.Model.Node do
    def encode(node, opts) do
      node
      |> ProsemirrorEx.Model.Node.to_json()
      |> Jason.Encode.map(opts)
    end
  end

  defimpl Jason.Encoder, for: ProsemirrorEx.Model.Fragment do
    def encode(fragment, opts) do
      case ProsemirrorEx.Model.Fragment.to_json(fragment) do
        nil -> Jason.Encode.atom(nil, opts)
        json -> Jason.Encode.list(json, opts)
      end
    end
  end

  defimpl Jason.Encoder, for: ProsemirrorEx.Model.Mark do
    def encode(mark, opts) do
      mark
      |> ProsemirrorEx.Model.Mark.to_json()
      |> Jason.Encode.map(opts)
    end
  end

  defimpl Jason.Encoder, for: ProsemirrorEx.Model.Slice do
    def encode(slice, opts) do
      case ProsemirrorEx.Model.Slice.to_json(slice) do
        nil -> Jason.Encode.atom(nil, opts)
        json -> Jason.Encode.map(json, opts)
      end
    end
  end
end

if Code.ensure_loaded?(JSON.Encoder) do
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
end
