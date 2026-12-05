defmodule ProsemirrorEx.E2EHelper do
  @moduledoc """
  Shared opaque-box helpers for `prosemirror_ex` E2E tests.

  Uses strictly public APIs only (never `test/support/test_helpers.ex`
  internals or process dictionary state) and supports zero-warning dynamic
  module/function invocation for not-yet-implemented v0.5.0 targets.
  """

  import ExUnit.Assertions

  alias ProsemirrorEx.Model.{Node, Schema}
  alias ProsemirrorEx.Schema.{Basic, List}

  @doc """
  Assert that `mod` is compiled and loadable, returning `mod`.

  Fails the test at runtime with a clear message if the module does not exist yet,
  without emitting compile-time warnings in test files.
  """
  @spec require_module!(module()) :: module()
  def require_module!(mod) when is_atom(mod) do
    unless Code.ensure_loaded?(mod) do
      flunk("Expected module #{inspect(mod)} to be implemented and loaded")
    end

    mod
  end

  @doc """
  Assert that `mod` is loaded and exports `fun/arity`, then invoke `apply(mod, fun, args)`.
  """
  @spec call_or_fail!(module(), atom(), [term()]) :: term()
  def call_or_fail!(mod, fun, args) when is_atom(mod) and is_atom(fun) and is_list(args) do
    require_module!(mod)
    arity = length(args)

    unless function_exported?(mod, fun, arity) do
      flunk("Expected #{inspect(mod)}.#{fun}/#{arity} to be exported")
    end

    apply(mod, fun, args)
  end

  @doc """
  Return the standard `ProsemirrorEx.Schema.Basic.schema/0`.
  """
  @spec basic_schema() :: Schema.t()
  def basic_schema do
    Basic.schema()
  end

  @doc """
  Return a schema combining `ProsemirrorEx.Schema.Basic` with `ProsemirrorEx.Schema.List`.
  """
  @spec list_schema() :: Schema.t()
  def list_schema do
    Schema.new(%{
      "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
      "marks" => Basic.marks()
    })
  end

  @doc """
  Deserialize a document from a JSON map using `Node.from_json/2`.
  """
  @spec doc_from_json!(Schema.t(), map()) :: Node.t()
  def doc_from_json!(%Schema{} = schema, json) when is_map(json) do
    Node.from_json(schema, json)
  end

  @doc """
  Assert that `doc` passes `Node.check/1 == :ok` and return `doc`.
  """
  @spec assert_valid_doc!(Node.t()) :: Node.t()
  def assert_valid_doc!(%Node{} = doc) do
    assert Node.check(doc) == :ok
    doc
  end

  @doc """
  Assert that `doc` round-trips cleanly through `Node.to_json/1` -> `Jason` -> `Node.from_json/2`,
  preserving structural equality (`Node.eq/2`) and passing `Node.check/1`.
  """
  @spec assert_json_roundtrip!(Schema.t(), Node.t()) :: Node.t()
  def assert_json_roundtrip!(%Schema{} = schema, %Node{} = doc) do
    json = Node.to_json(doc)
    decoded = json |> Jason.encode!() |> Jason.decode!()
    assert decoded == json
    roundtripped = Node.from_json(schema, decoded)
    assert Node.eq(doc, roundtripped)
    assert_valid_doc!(roundtripped)
  end
end
