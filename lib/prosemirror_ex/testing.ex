defmodule ProsemirrorEx.Testing do
  @moduledoc """
  Public testing helpers and structural assertions for ProseMirror documents
  and transforms.

  Designed to work both inside `ExUnit` test suites (raising
  `ExUnit.AssertionError` when `ExUnit` is loaded) and in standalone runtime
  environments without a compile-time dependency on `ExUnit`.
  """

  import Kernel, except: [node: 1]

  alias ProsemirrorEx.Builder
  alias ProsemirrorEx.Model.Node
  alias ProsemirrorEx.Transform.{Mapping, Step, Transform}

  @type built :: Node.t() | Builder.built_node()
  @type tagged :: Builder.built_node() | Builder.built_mark()

  @doc """
  Unwraps a `%ProsemirrorEx.Model.Node{}` from a `{node, tags}` builder result
  or passes a `%Node{}` through unchanged.
  """
  @spec node(built()) :: Node.t()
  def node({%Node{} = node, tags}) when is_map(tags), do: node
  def node(%Node{} = node), do: node

  def node(other) do
    raise ArgumentError, "Expected a Node or {Node, tags} tuple, got: #{inspect(other)}"
  end

  @doc """
  Fetches the integer position of `name` from a `{node, tags}` or
  `{:flat, nodes, tags}` builder result.

  Raises `KeyError` when the tag is missing.
  """
  @spec tag(tagged(), String.t() | atom()) :: non_neg_integer()
  def tag({_node, tags}, name) when is_map(tags) and is_binary(name) do
    Map.fetch!(tags, name)
  end

  def tag({_node, tags}, name) when is_map(tags) and is_atom(name) do
    Map.fetch!(tags, Atom.to_string(name))
  end

  def tag({:flat, _nodes, tags}, name) when is_map(tags) and is_binary(name) do
    Map.fetch!(tags, name)
  end

  def tag({:flat, _nodes, tags}, name) when is_map(tags) and is_atom(name) do
    Map.fetch!(tags, Atom.to_string(name))
  end

  def tag(built, _name) do
    raise ArgumentError, "Expected a tagged builder result, got: #{inspect(built)}"
  end

  @doc """
  Returns the tag map from a builder result, or `%{}` for a plain `%Node{}`.
  """
  @spec tags(built() | Builder.built_mark()) :: Builder.tags()
  def tags({_node, tags}) when is_map(tags), do: tags
  def tags({:flat, _nodes, tags}) when is_map(tags), do: tags
  def tags(%Node{}), do: %{}

  def tags(other) do
    raise ArgumentError, "Expected a Node or tagged builder result, got: #{inspect(other)}"
  end

  @doc """
  Alias for `tags/1`.
  """
  @spec find_tags(built() | Builder.built_mark()) :: Builder.tags()
  def find_tags(built), do: tags(built)

  @doc """
  Checks structural equality (`ProsemirrorEx.Model.Node.eq/2`) of two nodes or `{node, tags}` pairs.
  """
  @spec eq(built(), built()) :: boolean()
  def eq(a, b), do: Node.eq(node(a), node(b))

  @doc """
  Asserts structural equality between `a` and `b` (nodes or `{node, tags}` pairs).

  Returns `:ok` on success or raises `ExUnit.AssertionError` (or `RuntimeError`
  when `ExUnit` is not loaded) with debug node representations.
  """
  @spec assert_eq(built(), built()) :: :ok
  def assert_eq(a, b) do
    na = node(a)
    nb = node(b)

    if Node.eq(na, nb) do
      :ok
    else
      message =
        "Expected nodes to be structurally equal.\n\n" <>
          "Got:\n#{Node.debug_string(na)}\n\n" <>
          "Expected:\n#{Node.debug_string(nb)}"

      raise_assertion!(message, left: na, right: nb)
    end
  end

  @doc """
  Asserts that `doc_or_built` passes `ProsemirrorEx.Model.Node.validate/1`, returning the valid
  `%ProsemirrorEx.Model.Node{}` on success.
  """
  @spec assert_valid(built()) :: Node.t()
  def assert_valid(doc_or_built) do
    n = node(doc_or_built)

    case Node.validate(n) do
      {:ok, valid} -> valid
      {:error, reason} -> raise_assertion!("Invalid document node: #{reason}")
    end
  end

  @doc """
  Alias for `assert_valid/1`.
  """
  @spec assert_doc_valid(built()) :: Node.t()
  def assert_doc_valid(doc_or_built), do: assert_valid(doc_or_built)

  @doc """
  Verifies a `ProsemirrorEx.Transform.Transform` against `expected` (a `%Node{}`
  or `{node, tags}` pair) and optional `before_tags` map:

  1. Asserts `tr.doc` structurally equals `expected`.
  2. Inverts all steps in reverse chronological order and asserts the result
     structurally equals `Transform.before(tr)`.
  3. Round-trips every step through `Step.to_json/1` and `Step.from_json/2`
     from `Transform.before(tr)` and asserts the result equals `tr.doc`.
  4. For every tag present in both `expected` and `before_tags`, verifies that
     `Mapping.map(tr.mapping, before_pos, 1)` equals the expected tag position.
  """
  @spec assert_transform(Transform.transform_like(), built(), Builder.tags()) :: :ok
  def assert_transform(
        %{doc: _doc, steps: _steps, docs: _docs, mapping: _mapping} = tr,
        expected,
        before_tags \\ %{}
      )
      when is_map(before_tags) do
    {expect_node, expect_tags} = unwrap_expected(expected)
    initial_doc = Transform.before(tr)

    assert_eq(tr.doc, expect_node)
    assert_inverted_roundtrip(tr, initial_doc)
    assert_json_roundtrip(tr, initial_doc)
    assert_mapped_tags(tr.mapping, expect_tags, before_tags)
    :ok
  end

  @doc """
  ProseMirror `ist` alias for `assert_transform/3`.
  """
  @spec ist(Transform.transform_like(), built(), Builder.tags()) :: :ok
  def ist(tr, expected, before_tags \\ %{}) do
    assert_transform(tr, expected, before_tags)
  end

  defp unwrap_expected({%Node{} = n, tags}) when is_map(tags), do: {n, tags}
  defp unwrap_expected(%Node{} = n), do: {n, %{}}

  defp unwrap_expected(other) do
    raise ArgumentError, "Expected a Node or {Node, tags} tuple, got: #{inspect(other)}"
  end

  defp assert_inverted_roundtrip(tr, initial_doc) do
    inverted =
      tr
      |> Transform.steps()
      |> Enum.zip(Transform.docs(tr))
      |> Enum.reverse()
      |> Enum.reduce(Transform.new(tr.doc), fn {step_struct, doc_before}, acc ->
        Transform.step(acc, Step.invert(step_struct, doc_before))
      end)

    unless Node.eq(inverted.doc, initial_doc) do
      message =
        "Inverted transform does not produce original doc.\n\n" <>
          "Got:\n#{Node.debug_string(inverted.doc)}\n\n" <>
          "Expected:\n#{Node.debug_string(initial_doc)}"

      raise_assertion!(message, left: inverted.doc, right: initial_doc)
    end
  end

  defp assert_json_roundtrip(tr, initial_doc) do
    schema = tr.doc.type.schema

    json_tr =
      tr
      |> Transform.steps()
      |> Enum.reduce(Transform.new(initial_doc), fn step_struct, acc ->
        restored = Step.from_json(schema, Step.to_json(step_struct))
        Transform.step(acc, restored)
      end)

    unless Node.eq(tr.doc, json_tr.doc) do
      message =
        "Step JSON round-trip does not produce expected doc.\n\n" <>
          "Got:\n#{Node.debug_string(json_tr.doc)}\n\n" <>
          "Expected:\n#{Node.debug_string(tr.doc)}"

      raise_assertion!(message, left: json_tr.doc, right: tr.doc)
    end
  end

  defp assert_mapped_tags(mapping, expect_tags, before_tags) do
    Enum.each(expect_tags, fn {tag_name, expect_pos} ->
      case Map.get(before_tags, tag_name) do
        nil ->
          :ok

        before_pos ->
          mapped = Mapping.map(mapping, before_pos, 1)

          if mapped != expect_pos do
            raise_assertion!(
              "Mapping for tag '#{tag_name}': expected #{expect_pos}, got #{mapped}",
              left: mapped,
              right: expect_pos
            )
          end
      end
    end)
  end

  @spec raise_assertion!(String.t()) :: no_return()
  defp raise_assertion!(message), do: raise_assertion!(message, [])

  @spec raise_assertion!(String.t(), keyword()) :: no_return()
  defp raise_assertion!(message, extra) do
    assertion_error = Module.concat([ExUnit, AssertionError])

    if Code.ensure_loaded?(assertion_error) do
      raise assertion_error.exception(Keyword.put(extra, :message, message))
    else
      raise RuntimeError, message
    end
  end
end
