if Code.ensure_loaded?(Jason.Encoder) do
  defimpl Jason.Encoder, for: ProsemirrorEx.Transform.ReplaceStep do
    def encode(step, opts) do
      step
      |> ProsemirrorEx.Transform.ReplaceStep.to_json()
      |> Jason.Encode.map(opts)
    end
  end

  defimpl Jason.Encoder, for: ProsemirrorEx.Transform.ReplaceAroundStep do
    def encode(step, opts) do
      step
      |> ProsemirrorEx.Transform.ReplaceAroundStep.to_json()
      |> Jason.Encode.map(opts)
    end
  end

  defimpl Jason.Encoder, for: ProsemirrorEx.Transform.AddMarkStep do
    def encode(step, opts) do
      step
      |> ProsemirrorEx.Transform.AddMarkStep.to_json()
      |> Jason.Encode.map(opts)
    end
  end

  defimpl Jason.Encoder, for: ProsemirrorEx.Transform.RemoveMarkStep do
    def encode(step, opts) do
      step
      |> ProsemirrorEx.Transform.RemoveMarkStep.to_json()
      |> Jason.Encode.map(opts)
    end
  end

  defimpl Jason.Encoder, for: ProsemirrorEx.Transform.AddNodeMarkStep do
    def encode(step, opts) do
      step
      |> ProsemirrorEx.Transform.AddNodeMarkStep.to_json()
      |> Jason.Encode.map(opts)
    end
  end

  defimpl Jason.Encoder, for: ProsemirrorEx.Transform.RemoveNodeMarkStep do
    def encode(step, opts) do
      step
      |> ProsemirrorEx.Transform.RemoveNodeMarkStep.to_json()
      |> Jason.Encode.map(opts)
    end
  end

  defimpl Jason.Encoder, for: ProsemirrorEx.Transform.AttrStep do
    def encode(step, opts) do
      step
      |> ProsemirrorEx.Transform.AttrStep.to_json()
      |> Jason.Encode.map(opts)
    end
  end

  defimpl Jason.Encoder, for: ProsemirrorEx.Transform.DocAttrStep do
    def encode(step, opts) do
      step
      |> ProsemirrorEx.Transform.DocAttrStep.to_json()
      |> Jason.Encode.map(opts)
    end
  end
end

if Code.ensure_loaded?(JSON.Encoder) do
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
end
