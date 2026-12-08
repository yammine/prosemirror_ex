defmodule ProsemirrorEx.TestHelpers do
  @moduledoc """
  Test helpers for ProseMirror document building, ported from prosemirror-test-builder.

  Provides the standard test schema (`test_schema/0`) and convenience builder
  functions delegating to `ProsemirrorEx.Builder` and `ProsemirrorEx.Testing`.
  Tags track UTF-16 positions within documents, corresponding to `<a>`, `<b>`,
  etc. markers in string children.

  ## Usage

      import ProsemirrorEx.TestHelpers

      schema = test_schema()
      {node, tags} = doc([p(["hello<a>world"])])
      # tags["a"] => 6 (position of <a> marker in the document)
  """

  alias ProsemirrorEx.{Builder, Testing}
  alias ProsemirrorEx.Model.Schema

  @doc "Returns the standard test schema matching JS prosemirror-test-builder."
  def test_schema do
    Schema.new(%{
      "nodes" => [
        {"doc", %{"content" => "block+"}},
        {"paragraph", %{"content" => "inline*", "group" => "block"}},
        {"blockquote", %{"content" => "block+", "group" => "block", "defining" => true}},
        {"horizontal_rule", %{"group" => "block"}},
        {"heading",
         %{
           "content" => "inline*",
           "group" => "block",
           "attrs" => %{"level" => %{"default" => 1}},
           "defining" => true
         }},
        {"code_block",
         %{
           "content" => "text*",
           "group" => "block",
           "code" => true,
           "marks" => "",
           "defining" => true
         }},
        {"text", %{"group" => "inline"}},
        {"image",
         %{
           "group" => "inline",
           "inline" => true,
           "attrs" => %{
             "src" => %{"default" => "img.png"},
             "alt" => %{"default" => nil},
             "title" => %{"default" => nil}
           }
         }},
        {"hard_break", %{"group" => "inline", "inline" => true}},
        {"ordered_list",
         %{
           "content" => "list_item+",
           "group" => "block",
           "attrs" => %{"order" => %{"default" => 1}}
         }},
        {"bullet_list", %{"content" => "list_item+", "group" => "block"}},
        {"list_item", %{"content" => "paragraph block*", "defining" => true}}
      ],
      "marks" => [
        {"link",
         %{
           "attrs" => %{"href" => %{"default" => "foo"}, "title" => %{"default" => nil}},
           "inclusive" => false
         }},
        {"em", %{}},
        {"strong", %{}},
        {"code", %{}}
      ]
    })
  end

  # ── Node builders ─────────────────────────────────────────────────────

  @doc "Build a doc node. Returns `{node, tags}`."
  def doc(children), do: Builder.node(get_schema(), "doc", nil, children)

  @doc "Build a paragraph node. Returns `{node, tags}`."
  def p(children \\ []), do: Builder.node(get_schema(), "paragraph", nil, children)

  @doc "Build a blockquote node. Returns `{node, tags}`."
  def blockquote(children), do: Builder.node(get_schema(), "blockquote", nil, children)

  @doc "Build a heading node with level 1. Returns `{node, tags}`."
  def h1(children), do: Builder.node(get_schema(), "heading", %{"level" => 1}, children)

  @doc "Build a heading node with level 2. Returns `{node, tags}`."
  def h2(children), do: Builder.node(get_schema(), "heading", %{"level" => 2}, children)

  @doc "Build a heading node with level 3. Returns `{node, tags}`."
  def h3(children), do: Builder.node(get_schema(), "heading", %{"level" => 3}, children)

  @doc "Build a code_block node. Returns `{node, tags}`."
  def pre(children \\ []), do: Builder.node(get_schema(), "code_block", nil, children)

  @doc "Build a bullet_list node. Returns `{node, tags}`."
  def ul(children), do: Builder.node(get_schema(), "bullet_list", nil, children)

  @doc "Build an ordered_list node. Returns `{node, tags}`."
  def ol(children), do: Builder.node(get_schema(), "ordered_list", nil, children)

  @doc "Build a list_item node. Returns `{node, tags}`."
  def li(children), do: Builder.node(get_schema(), "list_item", nil, children)

  # ── Leaf node builders ────────────────────────────────────────────────

  @doc "Build a horizontal_rule node. Returns `{node, tags}`."
  def hr, do: Builder.leaf(get_schema(), "horizontal_rule")

  @doc "Build a hard_break node. Returns `{node, tags}`."
  def br, do: Builder.leaf(get_schema(), "hard_break")

  @doc "Build an image node with default attrs. Returns `{node, tags}`."
  def img, do: Builder.leaf(get_schema(), "image", %{"src" => "img.png"})

  @doc "Build an image node with custom attrs. Returns `{node, tags}`."
  def img(attrs) when is_map(attrs) do
    Builder.leaf(get_schema(), "image", Map.merge(%{"src" => "img.png"}, attrs))
  end

  # ── Mark builders ─────────────────────────────────────────────────────

  @doc "Wrap children with an `em` mark. Returns `{flat_nodes, tags}`."
  def em(children), do: Builder.mark(get_schema(), "em", nil, children)

  @doc "Wrap children with a `strong` mark. Returns `{flat_nodes, tags}`."
  def strong(children), do: Builder.mark(get_schema(), "strong", nil, children)

  @doc "Wrap children with a `code` mark. Returns `{flat_nodes, tags}`."
  def code_mark(children), do: Builder.mark(get_schema(), "code", nil, children)

  @doc "Wrap children with a `link` mark using default attrs. Returns `{flat_nodes, tags}`."
  def a(children), do: Builder.mark(get_schema(), "link", %{"href" => "foo"}, children)

  @doc "Wrap children with a `link` mark with custom attrs. Returns `{flat_nodes, tags}`."
  def a(attrs, children) when is_map(attrs) do
    Builder.mark(get_schema(), "link", Map.merge(%{"href" => "foo"}, attrs), children)
  end

  # ── Equality & tag helpers ────────────────────────────────────────────

  @doc "Test structural equality of two nodes."
  def eq(a, b), do: Testing.eq(a, b)

  @doc "Get a tag position from a `{node, tags}` result."
  def tag(built, name), do: Testing.tag(built, name)

  @doc "Get the node from a `{node, tags}` result."
  def node(built), do: Testing.unwrap(built)

  defp get_schema do
    case Process.get(:_pm_test_schema) do
      nil ->
        schema = test_schema()
        Process.put(:_pm_test_schema, schema)
        schema

      schema ->
        schema
    end
  end
end
