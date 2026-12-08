defmodule ProsemirrorEx.DoctestTest do
  use ExUnit.Case, async: true

  doctest ProsemirrorEx.Authority
  doctest ProsemirrorEx.Builder
  doctest ProsemirrorEx.Extract
  doctest ProsemirrorEx.HTML
  doctest ProsemirrorEx.Markdown
  doctest ProsemirrorEx.Migration
  doctest ProsemirrorEx.Schema.OrderedMap
  doctest ProsemirrorEx.Schema.Tiptap
  doctest ProsemirrorEx.Search
  doctest ProsemirrorEx.Tables
  doctest ProsemirrorEx.Testing
  doctest ProsemirrorEx.Text
  doctest ProsemirrorEx.Transform
end
