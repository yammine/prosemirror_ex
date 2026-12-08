defmodule ProsemirrorEx.Migration do
  @moduledoc """
  Schema migration and JSON upcaster pipeline for ProseMirror documents.

  When an application's ProseMirror schema evolves over time (renaming nodes or
  marks, adding required attributes, converting attribute types, or retiring
  legacy extensions), previously persisted document JSON can be upcasted to the
  current schema before decoding into `%ProsemirrorEx.Model.Node{}`.

  ## Entry Point

  `migrate/3` accepts raw document JSON, an ordered list of upcasters (or a
  single upcaster function), and the target `%ProsemirrorEx.Model.Schema{}`:

      upcasters = [
        ProsemirrorEx.Migration.rename_node("legacy_para", "paragraph"),
        ProsemirrorEx.Migration.rename_mark("bold", "strong"),
        ProsemirrorEx.Migration.transform_attr("heading", "level", fn
          level when is_binary(level) -> String.to_integer(level)
          level -> level
        end)
      ]

      {:ok, doc} = ProsemirrorEx.Migration.migrate(legacy_json, upcasters, schema)

  Upcasters may be:

  - 1-arity functions `fn json -> updated_json end` (returning a JSON map,
    `{:ok, updated_json}`, or `{:error, reason}`),
  - declarative step tuples such as `{:rename_node, "old", "new"}` or
    `{:remove_mark, "highlight"}`,
  - versioned migration steps resolved via `pipeline/2`.

  After all upcasters run, the migrated JSON is safely decoded with
  `ProsemirrorEx.Model.Node.decode/2` and validated recursively via
  `ProsemirrorEx.Model.Node.validate/1` (checking content expressions, node
  attributes, mark attributes, and mark sets). Malformed inputs, schema
  violations, and raising upcasters always return `{:error, reason}` without
  crashing.

  ## Combinators

  Each recursive JSON combinator is provided in two forms:

  - **Data-first** (pipeable inside custom upcasters): `rename_node(json, old, new)`
  - **Curried** (directly usable inside an upcaster list): `rename_node(old, new)`

  Available combinators: `walk_nodes/1-2`, `walk_marks/1-2`,
  `rename_node/2-3`, `rename_mark/2-3`, `remove_node/1-2`, `remove_mark/1-2`,
  `set_default_attr/3-4`, `transform_attr/3-4`, and `pipeline/1-2`.

  ## Examples

      iex> alias ProsemirrorEx.Migration
      iex> alias ProsemirrorEx.Schema.Tiptap
      iex> legacy = %{
      ...>   "type" => "doc",
      ...>   "content" => [%{"type" => "callout", "content" => [%{"type" => "paragraph", "content" => [%{"type" => "text", "text" => "Note"}]}]}]
      ...> }
      iex> {:ok, doc} = Migration.migrate(legacy, [Migration.rename_node("callout", "blockquote")], Tiptap.schema())
      iex> ProsemirrorEx.Model.Node.child(doc, 0).type.name
      "blockquote"
  """

  alias ProsemirrorEx.Model.Node, as: PmNode
  alias ProsemirrorEx.Model.Schema

  @default_max_depth 128

  @type json_node :: %{optional(String.t()) => term()}
  @type json_mark :: %{optional(String.t()) => term()}

  @type node_transform :: (json_node() -> json_node() | [json_node()] | nil)
  @type mark_transform :: (json_mark() -> json_mark() | [json_mark()] | nil)
  @type attr_transform :: (term() -> term()) | (term(), json_node() -> term())

  @type upcaster_fun ::
          (json_node() -> json_node() | {:ok, json_node()} | {:error, term()})

  @type declarative_step ::
          {:rename_node, String.t(), String.t()}
          | {:rename_mark, String.t(), String.t()}
          | {:remove_node, String.t()}
          | {:remove_mark, String.t()}
          | {:set_default_attr, String.t(), String.t(), term()}
          | {:transform_attr, String.t(), String.t(), attr_transform()}
          | {:walk_nodes, node_transform()}
          | {:walk_marks, mark_transform()}

  @type version :: term()

  @type versioned_step ::
          {version(), version(), step() | [step()]}
          | %{
              required(:from) => version(),
              required(:to) => version(),
              required(:up) => step() | [step()]
            }

  @type step :: upcaster_fun() | declarative_step() | versioned_step() | [step()]
  @type upcasters :: [step()] | upcaster_fun()

  @type versioned_steps ::
          [versioned_step()]
          | %{{version(), version()} => step() | [step()]}
          | %{integer() => step() | [step()]}

  # ── Core Migration Entry Point ───────────────────────────────────────

  @doc """
  Migrates raw ProseMirror document `json` through `upcasters` and validates
  the resulting document against `schema`.

  Applies each upcaster sequentially, then decodes the migrated JSON via
  `ProsemirrorEx.Model.Node.decode/2` and runs full recursive validation via
  `ProsemirrorEx.Model.Node.validate/1` (including content expressions,
  attribute type validation, and mark validation).

  Returns `{:ok, %ProsemirrorEx.Model.Node{}}` on success, or `{:error, reason}`
  on any invalid input, upcaster error/exception, or schema validation failure.
  """
  @spec migrate(term(), upcasters(), Schema.t()) :: {:ok, PmNode.t()} | {:error, term()}
  def migrate(json, upcasters, %Schema{} = schema) do
    with :ok <- validate_json_map(json),
         {:ok, normalized_steps} <- normalize_upcasters(upcasters),
         {:ok, migrated_json} <- run_steps(json, normalized_steps),
         {:ok, doc} <- PmNode.decode(schema, migrated_json) do
      PmNode.validate(doc)
    end
  end

  def migrate(_json, _upcasters, _schema), do: {:error, "Invalid schema"}

  @doc """
  Raising variant of `migrate/3`. Raises `ArgumentError` if migration or
  schema validation fails.
  """
  @spec migrate!(term(), upcasters(), Schema.t()) :: PmNode.t()
  def migrate!(json, upcasters, schema) do
    case migrate(json, upcasters, schema) do
      {:ok, doc} -> doc
      {:error, reason} -> raise ArgumentError, to_string(reason)
    end
  end

  # ── Recursive Tree Combinators ───────────────────────────────────────

  @doc """
  Returns a 1-arity upcaster function that recursively walks all nodes in a
  ProseMirror JSON tree using `fun`. See `walk_nodes/2-3`.
  """
  @spec walk_nodes(node_transform()) :: upcaster_fun()
  def walk_nodes(fun) when is_function(fun, 1) do
    fn json -> walk_nodes(json, fun) end
  end

  @doc """
  Recursively transforms every node map in a ProseMirror JSON tree in
  post-order (children are transformed before their parent), or returns a
  1-arity upcaster function when called as `walk_nodes(fun, opts)`.

  `fun` receives a node map and may return:

  - a node map to replace the node,
  - `nil` to remove the node from its parent's `"content"` list,
  - a list of node maps to splice into the parent's `"content"` list (useful
    for unwrapping deprecated container nodes).

  Enforces a bounded nesting depth (default `:max_depth` of `#{@default_max_depth}`),
  raising `ArgumentError` if exceeded (which `migrate/3` converts to `{:error, reason}`).
  Non-map inputs are returned unchanged.

  ## Options

  - `:max_depth` — positive integer maximum nesting depth (default `#{@default_max_depth}`).
  """
  @spec walk_nodes(node_transform(), keyword()) :: upcaster_fun()
  @spec walk_nodes(term(), node_transform()) :: term()
  def walk_nodes(fun, opts) when is_function(fun, 1) and is_list(opts) do
    max_depth = parse_walk_max_depth!(opts)
    fn json -> walk_nodes(json, fun, max_depth: max_depth) end
  end

  def walk_nodes(json, fun) when is_function(fun, 1) do
    walk_nodes(json, fun, [])
  end

  @doc """
  Recursively transforms every node map in `json` using `fun` with options
  (see `walk_nodes/2`).
  """
  @spec walk_nodes(term(), node_transform(), keyword()) :: term()
  def walk_nodes(json, fun, opts)
      when is_map(json) and not is_struct(json) and is_function(fun, 1) and is_list(opts) do
    max_depth = parse_walk_max_depth!(opts)
    do_walk_nodes(json, fun, 1, max_depth)
  end

  def walk_nodes(other, fun, opts) when is_function(fun, 1) and is_list(opts) do
    _ = parse_walk_max_depth!(opts)
    other
  end

  @doc """
  Returns a 1-arity upcaster function that recursively transforms all mark maps
  in a ProseMirror JSON tree using `fun`. See `walk_marks/2`.
  """
  @spec walk_marks(mark_transform()) :: upcaster_fun()
  def walk_marks(fun) when is_function(fun, 1) do
    fn json -> walk_marks(json, fun) end
  end

  @doc """
  Recursively transforms every mark map in every node's `"marks"` list across a
  ProseMirror JSON tree.

  `fun` receives a mark map and may return:

  - a mark map to replace the mark,
  - `nil` to remove the mark,
  - a list of mark maps to splice into the node's `"marks"` list.

  If all marks on a node are removed, the `"marks"` key is deleted from that
  node. Non-map inputs are returned unchanged.
  """
  @spec walk_marks(term(), mark_transform()) :: term()
  def walk_marks(json, fun) when is_map(json) and not is_struct(json) and is_function(fun, 1) do
    walk_nodes(json, fn node ->
      case Map.fetch(node, "marks") do
        {:ok, marks} when is_list(marks) ->
          update_node_marks(node, transform_mark_list(marks, fun))

        _ ->
          node
      end
    end)
  end

  def walk_marks(other, fun) when is_function(fun, 1), do: other

  # ── Node & Mark Combinators ──────────────────────────────────────────

  @doc """
  Returns a 1-arity upcaster function that renames every node of type
  `old_type` to `new_type`. See `rename_node/3`.
  """
  @spec rename_node(String.t(), String.t()) :: upcaster_fun()
  def rename_node(old_type, new_type) when is_binary(old_type) and is_binary(new_type) do
    fn json -> rename_node(json, old_type, new_type) end
  end

  @doc """
  Recursively renames every node whose `"type"` is `old_type` to `new_type`.

  All other node fields (`"attrs"`, `"content"`, `"marks"`, `"text"`) are
  preserved. Idempotent once no `old_type` nodes remain.
  """
  @spec rename_node(term(), String.t(), String.t()) :: term()
  def rename_node(json, old_type, new_type)
      when is_binary(old_type) and is_binary(new_type) do
    walk_nodes(json, fn
      %{"type" => ^old_type} = node -> %{node | "type" => new_type}
      node -> node
    end)
  end

  @doc """
  Returns a 1-arity upcaster function that renames every mark of type
  `old_type` to `new_type`. See `rename_mark/3`.
  """
  @spec rename_mark(String.t(), String.t()) :: upcaster_fun()
  def rename_mark(old_type, new_type) when is_binary(old_type) and is_binary(new_type) do
    fn json -> rename_mark(json, old_type, new_type) end
  end

  @doc """
  Recursively renames every mark whose `"type"` is `old_type` to `new_type`.

  Mark attributes are preserved. If renaming causes an identical mark to appear
  twice on the same node, the duplicate introduced by the rename is collapsed.
  Idempotent once no `old_type` marks remain.
  """
  @spec rename_mark(term(), String.t(), String.t()) :: term()
  def rename_mark(json, old_type, new_type)
      when is_binary(old_type) and is_binary(new_type) do
    walk_nodes(json, fn node ->
      case Map.fetch(node, "marks") do
        {:ok, marks} when is_list(marks) ->
          {updated_marks, changed?} = rename_mark_list(marks, old_type, new_type)

          final_marks =
            if changed?,
              do: Enum.uniq_by(updated_marks, &canonical_mark_key/1),
              else: updated_marks

          Map.put(node, "marks", final_marks)

        _ ->
          node
      end
    end)
  end

  @doc """
  Returns a 1-arity upcaster function that removes all nodes of type
  `node_type`. See `remove_node/2`.
  """
  @spec remove_node(String.t()) :: upcaster_fun()
  def remove_node(node_type) when is_binary(node_type) do
    fn json -> remove_node(json, node_type) end
  end

  @doc """
  Recursively removes every node whose `"type"` is `node_type` from parent
  `"content"` lists.
  """
  @spec remove_node(term(), String.t()) :: term()
  def remove_node(json, node_type) when is_binary(node_type) do
    walk_nodes(json, fn
      %{"type" => ^node_type} -> nil
      node -> node
    end)
  end

  @doc """
  Returns a 1-arity upcaster function that removes all marks of type
  `mark_type`. See `remove_mark/2`.
  """
  @spec remove_mark(String.t()) :: upcaster_fun()
  def remove_mark(mark_type) when is_binary(mark_type) do
    fn json -> remove_mark(json, mark_type) end
  end

  @doc """
  Recursively removes every mark whose `"type"` is `mark_type` from all nodes.

  When removing a mark leaves a node with an empty `"marks"` list, the
  `"marks"` key is removed.
  """
  @spec remove_mark(term(), String.t()) :: term()
  def remove_mark(json, mark_type) when is_binary(mark_type) do
    walk_marks(json, fn
      %{"type" => ^mark_type} -> nil
      mark -> mark
    end)
  end

  # ── Attribute Combinators ────────────────────────────────────────────

  @doc """
  Returns a 1-arity upcaster function that sets `attr_name` to `default_value`
  on nodes of type `node_type` when the attribute is missing. See
  `set_default_attr/4`.
  """
  @spec set_default_attr(String.t(), String.t(), term()) :: upcaster_fun()
  def set_default_attr(node_type, attr_name, default_value)
      when is_binary(node_type) and is_binary(attr_name) do
    fn json -> set_default_attr(json, node_type, attr_name, default_value) end
  end

  @doc """
  Recursively ensures every node whose `"type"` is `node_type` has `attr_name`
  set inside `"attrs"`, defaulting to `default_value` when `"attrs"` is absent,
  `nil`, or lacks `attr_name`.

  Existing attribute values (including `nil` or `false`) are preserved, making
  this combinator idempotent.
  """
  @spec set_default_attr(term(), String.t(), String.t(), term()) :: term()
  def set_default_attr(json, node_type, attr_name, default_value)
      when is_binary(node_type) and is_binary(attr_name) do
    walk_nodes(json, fn
      %{"type" => ^node_type} = node ->
        apply_default_attr(node, attr_name, default_value)

      node ->
        node
    end)
  end

  @doc """
  Returns a 1-arity upcaster function that transforms `attr_name` on nodes of
  type `node_type` using `fun`. See `transform_attr/4`.
  """
  @spec transform_attr(String.t(), String.t(), attr_transform()) :: upcaster_fun()
  def transform_attr(node_type, attr_name, fun)
      when is_binary(node_type) and is_binary(attr_name) and
             (is_function(fun, 1) or is_function(fun, 2)) do
    fn json -> transform_attr(json, node_type, attr_name, fun) end
  end

  @doc """
  Recursively transforms the attribute `attr_name` on every node whose `"type"`
  is `node_type` when `"attrs"` is a map containing `attr_name`.

  `fun` may be either a 1-arity function `fn value -> new_value end` or a
  2-arity function `fn value, node -> new_value end`. Nodes lacking `attr_name`
  are left unchanged.
  """
  @spec transform_attr(term(), String.t(), String.t(), attr_transform()) :: term()
  def transform_attr(json, node_type, attr_name, fun)
      when is_binary(node_type) and is_binary(attr_name) and
             (is_function(fun, 1) or is_function(fun, 2)) do
    walk_nodes(json, fn
      %{"type" => ^node_type, "attrs" => attrs} = node
      when is_map(attrs) and not is_struct(attrs) ->
        if Map.has_key?(attrs, attr_name) do
          current = Map.fetch!(attrs, attr_name)
          updated_val = invoke_attr_transform(fun, current, node)
          Map.put(node, "attrs", Map.put(attrs, attr_name, updated_val))
        else
          node
        end

      node ->
        node
    end)
  end

  # ── Versioned Pipeline Builder ───────────────────────────────────────

  @doc """
  Resolves a versioned migration chain from `from_version` to `to_version` into
  an ordered list of 1-arity upcaster functions ready for `migrate/3`.

  ## Versioned Steps Formats

  `versioned_steps` may be:

  - a list of `{from_version, to_version, step_or_steps}` tuples,
  - a list of `%{from: from_version, to: to_version, up: step_or_steps}` maps,
  - a map `%{{from_version, to_version} => step_or_steps}`,
  - a map `%{integer_version => step_or_steps}` (shorthand for `v -> v + 1`).

  Each step payload may be a 1-arity upcaster function, a declarative step
  tuple, or a list of steps.

  ## Options

  `opts` may be a keyword list or a `{from_version, to_version}` tuple:

  - `:from` — starting schema version (defaults to the unique root version of
    the chain when omitted).
  - `:to` — target schema version (defaults to the unique terminal version of
    the chain when omitted).

  When `from_version == to_version`, returns `[]` (no-op). Raises
  `ArgumentError` if no migration path exists between `from_version` and
  `to_version`.

  ## Example

      migrations = [
        {1, 2, [ProsemirrorEx.Migration.rename_node("p_v1", "p_v2")]},
        {2, 3, [ProsemirrorEx.Migration.rename_node("p_v2", "paragraph")]}
      ]

      upcasters = ProsemirrorEx.Migration.pipeline(migrations, from: 1, to: 3)
      {:ok, doc} = ProsemirrorEx.Migration.migrate(v1_json, upcasters, schema)
  """
  @spec pipeline(versioned_steps(), keyword() | {version(), version()}) :: [upcaster_fun()]
  def pipeline(versioned_steps, opts \\ []) do
    edges = normalize_versioned_steps!(versioned_steps)
    {from_v, to_v} = resolve_version_bounds!(edges, opts)

    if from_v == to_v do
      []
    else
      edges
      |> find_shortest_path!(from_v, to_v)
      |> Enum.flat_map(&compile_step_list!/1)
    end
  end

  # ── Internal Helpers: Migration Execution ────────────────────────────

  defp validate_json_map(json) when is_map(json) and not is_struct(json), do: :ok
  defp validate_json_map(_other), do: {:error, "Expected document JSON to be a map"}

  defp normalize_upcasters(fun) when is_function(fun, 1), do: {:ok, [fun]}

  defp normalize_upcasters(steps) when is_list(steps) do
    do_normalize_upcasters(steps, [])
  end

  defp normalize_upcasters(other) do
    {:error, "Expected upcasters to be a list or 1-arity function, got: #{inspect(other)}"}
  end

  defp do_normalize_upcasters([], acc), do: {:ok, Enum.reverse(acc)}

  defp do_normalize_upcasters([step | rest], acc) do
    case compile_step(step) do
      {:ok, compiled_list} ->
        do_normalize_upcasters(rest, Enum.reverse(compiled_list, acc))

      {:error, _} = err ->
        err
    end
  end

  defp compile_step(fun) when is_function(fun, 1), do: {:ok, [fun]}

  defp compile_step(steps) when is_list(steps) do
    do_normalize_upcasters(steps, [])
  end

  defp compile_step({:rename_node, old_type, new_type})
       when is_binary(old_type) and is_binary(new_type) do
    {:ok, [rename_node(old_type, new_type)]}
  end

  defp compile_step({:rename_mark, old_type, new_type})
       when is_binary(old_type) and is_binary(new_type) do
    {:ok, [rename_mark(old_type, new_type)]}
  end

  defp compile_step({:remove_node, node_type}) when is_binary(node_type) do
    {:ok, [remove_node(node_type)]}
  end

  defp compile_step({:remove_mark, mark_type}) when is_binary(mark_type) do
    {:ok, [remove_mark(mark_type)]}
  end

  defp compile_step({:set_default_attr, node_type, attr_name, default_value})
       when is_binary(node_type) and is_binary(attr_name) do
    {:ok, [set_default_attr(node_type, attr_name, default_value)]}
  end

  defp compile_step({:transform_attr, node_type, attr_name, fun})
       when is_binary(node_type) and is_binary(attr_name) and
              (is_function(fun, 1) or is_function(fun, 2)) do
    {:ok, [transform_attr(node_type, attr_name, fun)]}
  end

  defp compile_step({:walk_nodes, fun}) when is_function(fun, 1) do
    {:ok, [walk_nodes(fun)]}
  end

  defp compile_step({:walk_marks, fun}) when is_function(fun, 1) do
    {:ok, [walk_marks(fun)]}
  end

  defp compile_step({_from, _to, step_or_steps}) do
    compile_step(step_or_steps)
  end

  defp compile_step(%{from: _from, to: _to, up: step_or_steps}) do
    compile_step(step_or_steps)
  end

  defp compile_step(other) do
    {:error, "Invalid upcaster step: #{inspect(other)}"}
  end

  defp compile_step_list!(step_or_steps) do
    case compile_step(step_or_steps) do
      {:ok, fns} -> fns
      {:error, msg} -> raise ArgumentError, msg
    end
  end

  defp run_steps(json, []), do: {:ok, json}

  defp run_steps(json, [step | rest]) do
    case invoke_upcaster(step, json) do
      {:ok, updated} -> run_steps(updated, rest)
      {:error, _} = err -> err
    end
  end

  defp invoke_upcaster(step, json) do
    case step.(json) do
      {:ok, updated} when is_map(updated) and not is_struct(updated) ->
        {:ok, updated}

      {:error, reason} ->
        {:error, reason}

      updated when is_map(updated) and not is_struct(updated) ->
        {:ok, updated}

      other ->
        {:error, "Upcaster must return a JSON map, got: #{inspect(other)}"}
    end
  rescue
    e -> {:error, "Upcaster failed: #{Exception.message(e)}"}
  catch
    :throw, value -> {:error, "Upcaster threw: #{inspect(value)}"}
    :exit, reason -> {:error, "Upcaster exited: #{inspect(reason)}"}
  end

  # ── Internal Helpers: Tree & Mark Walking ────────────────────────────

  defp parse_walk_max_depth!(opts) do
    validated = Keyword.validate!(opts, max_depth: @default_max_depth)
    max_depth = Keyword.fetch!(validated, :max_depth)

    unless is_integer(max_depth) and max_depth > 0 do
      raise ArgumentError,
            "Expected positive integer for :max_depth, got: #{inspect(max_depth)}"
    end

    max_depth
  end

  defp do_walk_nodes(_json, _fun, depth, max_depth) when depth > max_depth do
    raise ArgumentError, "Document nesting depth exceeds maximum of #{max_depth}"
  end

  defp do_walk_nodes(json, fun, depth, max_depth) do
    node_with_children =
      case Map.fetch(json, "content") do
        {:ok, children} when is_list(children) ->
          Map.put(json, "content", walk_children(children, fun, depth + 1, max_depth))

        _ ->
          json
      end

    fun.(node_with_children)
  end

  defp walk_children(children, fun, depth, max_depth) do
    Enum.flat_map(children, fn
      child when is_map(child) and not is_struct(child) ->
        case do_walk_nodes(child, fun, depth, max_depth) do
          nil -> []
          list when is_list(list) -> list
          updated -> [updated]
        end

      other ->
        [other]
    end)
  end

  defp canonical_mark_key(%{"type" => type} = mark) when not is_struct(mark) do
    {:mark, type, Map.get(mark, "attrs") || %{}}
  end

  defp canonical_mark_key(other), do: {:other, other}

  defp transform_mark_list(marks, fun) do
    Enum.flat_map(marks, fn
      mark when is_map(mark) and not is_struct(mark) ->
        case fun.(mark) do
          nil -> []
          list when is_list(list) -> list
          updated -> [updated]
        end

      other ->
        [other]
    end)
  end

  defp update_node_marks(node, []), do: Map.delete(node, "marks")
  defp update_node_marks(node, marks), do: Map.put(node, "marks", marks)

  defp rename_mark_list(marks, old_type, new_type) do
    Enum.map_reduce(marks, false, fn
      %{"type" => ^old_type} = mark, _changed? when not is_struct(mark) ->
        {%{mark | "type" => new_type}, true}

      other, changed? ->
        {other, changed?}
    end)
  end

  defp apply_default_attr(node, attr_name, default_value) do
    case Map.get(node, "attrs") do
      nil ->
        Map.put(node, "attrs", %{attr_name => default_value})

      attrs when is_map(attrs) and not is_struct(attrs) ->
        if Map.has_key?(attrs, attr_name) do
          node
        else
          Map.put(node, "attrs", Map.put(attrs, attr_name, default_value))
        end

      _other ->
        node
    end
  end

  defp invoke_attr_transform(fun, value, _node) when is_function(fun, 1), do: fun.(value)
  defp invoke_attr_transform(fun, value, node) when is_function(fun, 2), do: fun.(value, node)

  # ── Internal Helpers: Versioned Pipeline Resolution ──────────────────

  defp normalize_versioned_steps!(steps) when is_list(steps) do
    Enum.map(steps, fn
      {from_v, to_v, payload} ->
        {from_v, to_v, payload}

      %{from: from_v, to: to_v, up: payload} ->
        {from_v, to_v, payload}

      other ->
        raise ArgumentError,
              "Invalid versioned migration step: #{inspect(other)}. " <>
                "Expected {from_version, to_version, upcaster} or %{from: ..., to: ..., up: ...}"
    end)
  end

  defp normalize_versioned_steps!(steps) when is_map(steps) and not is_struct(steps) do
    steps
    |> Enum.map(fn
      {{from_v, to_v}, payload} ->
        {from_v, to_v, payload}

      {from_v, payload} when is_integer(from_v) ->
        {from_v, from_v + 1, payload}

      other ->
        raise ArgumentError,
              "Invalid versioned migration map entry: #{inspect(other)}. " <>
                "Expected {{from_version, to_version}, upcaster} or {integer_version, upcaster}"
    end)
    |> Enum.sort_by(fn {from_v, to_v, _} -> {from_v, to_v} end)
  end

  defp normalize_versioned_steps!(other) do
    raise ArgumentError,
          "Expected versioned_steps to be a list or map, got: #{inspect(other)}"
  end

  defp resolve_version_bounds!(_edges, {from_v, to_v}), do: {from_v, to_v}

  defp resolve_version_bounds!(edges, opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      Keyword.validate!(opts, [:from, :to])
      from_opt = Keyword.fetch(opts, :from)
      to_opt = Keyword.fetch(opts, :to)
      resolve_missing_bounds!(edges, from_opt, to_opt)
    else
      raise ArgumentError, "Expected pipeline options to be a keyword list or {from, to} tuple"
    end
  end

  defp resolve_version_bounds!(_edges, other) do
    raise ArgumentError,
          "Expected pipeline options to be a keyword list or {from, to} tuple, got: #{inspect(other)}"
  end

  defp resolve_missing_bounds!(_edges, {:ok, from_v}, {:ok, to_v}), do: {from_v, to_v}

  defp resolve_missing_bounds!([], _from_opt, _to_opt) do
    raise ArgumentError, "Cannot infer :from/:to versions from an empty migration list"
  end

  defp resolve_missing_bounds!(edges, from_opt, to_opt) do
    from_v =
      case from_opt do
        {:ok, v} -> v
        :error -> infer_boundary_version!(edges, :source)
      end

    to_v =
      case to_opt do
        {:ok, v} -> v
        :error -> infer_boundary_version!(edges, :terminal)
      end

    {from_v, to_v}
  end

  defp infer_boundary_version!(edges, kind) do
    froms = MapSet.new(edges, fn {f, _t, _} -> f end)
    tos = MapSet.new(edges, fn {_f, t, _} -> t end)

    candidates =
      case kind do
        :source -> MapSet.difference(froms, tos) |> MapSet.to_list()
        :terminal -> MapSet.difference(tos, froms) |> MapSet.to_list()
      end

    case candidates do
      [single] ->
        single

      _ ->
        opt_name = if kind == :source, do: ":from", else: ":to"

        raise ArgumentError,
              "Could not infer unique #{opt_name} version from migration graph; specify #{opt_name} explicitly"
    end
  end

  defp find_shortest_path!(edges, from_v, to_v) do
    adjacency =
      Enum.reduce(edges, %{}, fn {f, t, payload}, acc ->
        Map.update(acc, f, [{t, payload}], &(&1 ++ [{t, payload}]))
      end)

    queue = :queue.from_list([{from_v, []}])
    visited = MapSet.new([from_v])

    case bfs_path(queue, visited, adjacency, to_v) do
      {:ok, payloads} ->
        payloads

      :not_found ->
        raise ArgumentError,
              "No migration path from version #{inspect(from_v)} to #{inspect(to_v)}"
    end
  end

  defp bfs_path(queue, visited, adjacency, target) do
    case :queue.out(queue) do
      {:empty, _} ->
        :not_found

      {{:value, {current, path}}, rest_queue} ->
        neighbors = Map.get(adjacency, current, [])

        case Enum.find(neighbors, fn {next_v, _} -> next_v == target end) do
          {_target, payload} ->
            {:ok, Enum.reverse([payload | path])}

          nil ->
            {next_queue, next_visited} =
              Enum.reduce(neighbors, {rest_queue, visited}, fn {next_v, payload}, {q, vis} ->
                if MapSet.member?(vis, next_v) do
                  {q, vis}
                else
                  {:queue.in({next_v, [payload | path]}, q), MapSet.put(vis, next_v)}
                end
              end)

            bfs_path(next_queue, next_visited, adjacency, target)
        end
    end
  end
end
