defmodule ProsemirrorEx.TestingTest do
  use ExUnit.Case, async: true

  alias ProsemirrorEx.Builder
  alias ProsemirrorEx.Model.{Fragment, Node, Schema}
  alias ProsemirrorEx.Schema.{Basic, Tiptap}
  alias ProsemirrorEx.Testing
  alias ProsemirrorEx.Transform.Transform

  describe "node/1, tag/2, tags/1, and find_tags/1" do
    test "unwraps nodes and fetches string/atom tags or raises KeyError when missing" do
      schema = Basic.schema()
      built = Builder.node(schema, "doc", [Builder.node(schema, "paragraph", ["<a>hi<b>"])])
      plain = Testing.node(built)

      assert %Node{} = plain
      assert Testing.node(plain) == plain
      assert Testing.tag(built, "a") == 1
      assert Testing.tag(built, :b) == 3
      assert Testing.tags(built) == %{"a" => 1, "b" => 3}
      assert Testing.find_tags(built) == %{"a" => 1, "b" => 3}
      assert Testing.tags(plain) == %{}

      marked = Builder.mark(schema, "em", ["<m>x"])
      assert Testing.tag(marked, "m") == 0
      assert Testing.tag(marked, :m) == 0
      assert Testing.tags(marked) == %{"m" => 0}

      assert_raise KeyError, fn -> Testing.tag(built, "missing") end
      assert_raise ArgumentError, fn -> Testing.node(:not_a_node) end
      assert_raise ArgumentError, fn -> Testing.tag(plain, "a") end
    end
  end

  describe "eq/2, assert_eq/2, assert_valid/1, assert_doc_valid/1" do
    test "eq/2 and assert_eq/2 compare both %Node{} and {node, tags}" do
      schema = Basic.schema()
      a = Builder.node(schema, "doc", [Builder.node(schema, "paragraph", ["<a>hello"])])
      b = Builder.node(schema, "doc", [Builder.node(schema, "paragraph", ["hello"])])

      c =
        Builder.node(schema, "doc", [Builder.node(schema, "heading", %{"level" => 2}, ["hello"])])

      assert Testing.eq(a, b)
      assert Testing.eq(a, Testing.node(b))
      refute Testing.eq(a, c)

      assert Testing.assert_eq(a, b) == :ok

      err =
        assert_raise ExUnit.AssertionError, fn ->
          Testing.assert_eq(a, c)
        end

      assert err.message =~ "Expected nodes to be structurally equal"
    end

    test "assert_valid/1 and assert_doc_valid/1 return valid node and raise on invalid node" do
      schema = Tiptap.schema()
      built = Builder.node(schema, "doc", [Builder.node(schema, "paragraph", ["ok"])])

      valid = Testing.assert_valid(built)
      assert %Node{} = valid
      assert Testing.assert_doc_valid(valid) == valid

      invalid_doc = %Node{type: schema.nodes["doc"], attrs: %{}, content: Fragment.empty()}

      assert_raise ExUnit.AssertionError, ~r/Invalid document node/, fn ->
        Testing.assert_valid(invalid_doc)
      end

      assert_raise ExUnit.AssertionError, ~r/Invalid document node/, fn ->
        Testing.assert_doc_valid(invalid_doc)
      end
    end
  end

  describe "assert_transform/2-3 and ist/2-3" do
    test "verifies doc equality, step inversion, JSON round-trip, and mapped tags" do
      schema = Basic.schema()

      {before_doc, before_tags} =
        Builder.node(schema, "doc", [
          Builder.node(schema, "paragraph", ["hello <a>world<b>"])
        ])

      expected =
        Builder.node(schema, "doc", [
          Builder.node(schema, "paragraph", [
            "hello ",
            Builder.mark(schema, "strong", ["<a>earth<b>"])
          ])
        ])

      tr =
        before_doc
        |> Transform.new()
        |> Transform.replace_with(
          before_tags["a"],
          before_tags["b"],
          Schema.text(schema, "earth", [Schema.mark(schema, "strong")])
        )

      assert Testing.assert_transform(tr, expected, before_tags) == :ok
      assert Testing.ist(tr, expected, before_tags) == :ok
      assert Testing.assert_transform(tr, Testing.node(expected)) == :ok
    end

    test "fails with ExUnit.AssertionError on mismatched doc or mismatched mapped tag" do
      schema = Basic.schema()

      {before_doc, before_tags} =
        Builder.node(schema, "doc", [Builder.node(schema, "paragraph", ["<a>hello"])])

      tr =
        before_doc
        |> Transform.new()
        |> Transform.insert(before_tags["a"], Schema.text(schema, "hi "))

      wrong_doc = Builder.node(schema, "doc", [Builder.node(schema, "paragraph", ["other"])])

      assert_raise ExUnit.AssertionError, fn ->
        Testing.assert_transform(tr, wrong_doc, before_tags)
      end

      wrong_tag_expected =
        Builder.node(schema, "doc", [Builder.node(schema, "paragraph", ["<a>hi hello"])])

      assert_raise ExUnit.AssertionError, ~r/Mapping for tag 'a'/, fn ->
        Testing.assert_transform(tr, wrong_tag_expected, before_tags)
      end
    end
  end
end
