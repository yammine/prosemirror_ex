defimpl Inspect, for: ProsemirrorEx.Transform do
  import Inspect.Algebra

  def inspect(%ProsemirrorEx.Transform{} = tr, opts) do
    step_count = if is_list(tr.steps), do: length(tr.steps), else: 0

    concat([
      "#ProsemirrorEx.Transform<steps: ",
      Integer.to_string(step_count),
      ", doc: ",
      to_doc(tr.doc, opts),
      ">"
    ])
  end
end

defimpl Inspect, for: ProsemirrorEx.Transform.Mapping do
  import Inspect.Algebra

  def inspect(%ProsemirrorEx.Transform.Mapping{} = mapping, opts) do
    total =
      cond do
        is_integer(mapping.map_count) -> mapping.map_count
        is_list(mapping.maps) -> length(mapping.maps)
        true -> 0
      end

    mirror_pairs =
      if is_list(mapping.mirror), do: div(length(mapping.mirror), 2), else: 0

    concat([
      "#ProsemirrorEx.Transform.Mapping<maps: ",
      Integer.to_string(total),
      ", range: ",
      to_doc(mapping.from, opts),
      "..",
      to_doc(mapping.to, opts),
      ", mirrors: ",
      Integer.to_string(mirror_pairs),
      ">"
    ])
  end
end

defimpl JSON.Encoder, for: ProsemirrorEx.Transform.ReplaceStep do
  def encode(step, encoder) do
    step
    |> ProsemirrorEx.Transform.ReplaceStep.to_json()
    |> encoder.(encoder)
  end
end

defimpl JSON.Encoder, for: ProsemirrorEx.Transform.ReplaceAroundStep do
  def encode(step, encoder) do
    step
    |> ProsemirrorEx.Transform.ReplaceAroundStep.to_json()
    |> encoder.(encoder)
  end
end

defimpl JSON.Encoder, for: ProsemirrorEx.Transform.AddMarkStep do
  def encode(step, encoder) do
    step
    |> ProsemirrorEx.Transform.AddMarkStep.to_json()
    |> encoder.(encoder)
  end
end

defimpl JSON.Encoder, for: ProsemirrorEx.Transform.RemoveMarkStep do
  def encode(step, encoder) do
    step
    |> ProsemirrorEx.Transform.RemoveMarkStep.to_json()
    |> encoder.(encoder)
  end
end

defimpl JSON.Encoder, for: ProsemirrorEx.Transform.AddNodeMarkStep do
  def encode(step, encoder) do
    step
    |> ProsemirrorEx.Transform.AddNodeMarkStep.to_json()
    |> encoder.(encoder)
  end
end

defimpl JSON.Encoder, for: ProsemirrorEx.Transform.RemoveNodeMarkStep do
  def encode(step, encoder) do
    step
    |> ProsemirrorEx.Transform.RemoveNodeMarkStep.to_json()
    |> encoder.(encoder)
  end
end

defimpl JSON.Encoder, for: ProsemirrorEx.Transform.AttrStep do
  def encode(step, encoder) do
    step
    |> ProsemirrorEx.Transform.AttrStep.to_json()
    |> encoder.(encoder)
  end
end

defimpl JSON.Encoder, for: ProsemirrorEx.Transform.DocAttrStep do
  def encode(step, encoder) do
    step
    |> ProsemirrorEx.Transform.DocAttrStep.to_json()
    |> encoder.(encoder)
  end
end
