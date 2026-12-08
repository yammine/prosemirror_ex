defmodule ProsemirrorEx.Search.Result do
  @moduledoc """
  Represents a single search match inside a ProseMirror document.

  Positions `from` and `to` are document-level UTF-16 code-unit offsets
  compatible with `ProsemirrorEx.Model.Node.resolve/2` and
  `ProsemirrorEx.Transform.Mapping`.

  When the search query is a regular expression, `match` contains
  `[full_match | capture_groups]` (with unmatched optional middle groups as
  `""`). For literal string queries, `match` is `nil`.
  """

  @enforce_keys [:from, :to, :text]
  defstruct [:from, :to, :text, :match]

  @type t :: %__MODULE__{
          from: non_neg_integer(),
          to: non_neg_integer(),
          text: String.t(),
          match: [String.t()] | nil
        }
end
