defmodule ProsemirrorEx.Transform.Step do
  @moduledoc """
  A step object represents an atomic change. It generally applies only to the
  document it was created for, since the positions stored in it will only make
  sense for that document.

  This module defines the behaviour that all step types must implement,
  provides dispatch helpers for step operations, and manages the registry
  for custom JSON step types.

  Ports `Step` from prosemirror-transform/src/step.ts.
  """

  alias ProsemirrorEx.Model.{Mark, Node, ResolvedPos, Schema, Slice, Utf16}

  alias ProsemirrorEx.Transform.{
    AddMarkStep,
    AddNodeMarkStep,
    AttrStep,
    DocAttrStep,
    Mappable,
    RemoveMarkStep,
    RemoveNodeMarkStep,
    ReplaceAroundStep,
    ReplaceStep,
    StepMap,
    StepResult
  }

  @registry_table :prosemirror_ex_step_registry
  @registry_owner :prosemirror_ex_step_registry_owner

  @builtin_step_types ~w(
    replace
    replaceAround
    addMark
    removeMark
    addNodeMark
    removeNodeMark
    attr
    docAttr
  )

  @type step :: struct()
  @type from_json_opt ::
          {:custom_steps, %{optional(String.t()) => module()}}
          | {:max_depth, pos_integer() | :infinity | nil}

  @doc "Applies this step to the given document, returning a StepResult."
  @callback apply(step :: step(), doc :: Node.t()) :: StepResult.t()

  @doc "Create an inverted version of this step. Needs the document as it was before the step."
  @callback invert(step :: step(), doc :: Node.t()) :: step()

  @doc "Get the step map that represents the changes made by this step."
  @callback step_map(step :: step()) :: StepMap.t()

  @doc "Create a JSON-serializable representation of this step."
  @callback to_json(step :: step()) :: map()

  @doc "Try to merge this step with another one. Returns the merged step or nil."
  @callback merge(step :: step(), other :: step()) :: step() | nil

  @doc "Map this step through a mappable thing, returning a mapped step or nil."
  @callback map(step :: step(), mappable :: Mappable.t()) :: step() | nil

  @doc "Deserialize a step from its JSON representation."
  @callback from_json(schema :: Schema.t() | nil, json :: map()) :: step()

  @doc """
  Injects `@behaviour ProsemirrorEx.Transform.Step` and default overridable
  implementations for `step_map/1` (returning `StepMap.empty()`) and
  `merge/2` (returning `nil`).
  """
  defmacro __using__(_opts) do
    quote do
      @behaviour ProsemirrorEx.Transform.Step

      def step_map(_step), do: unquote(StepMap).empty()
      def merge(_step, _other), do: nil

      defoverridable step_map: 1, merge: 2
    end
  end

  # ── Behaviour dispatch helpers ───────────────────────────────────────

  @doc "Apply `step` to `doc`, returning a `StepResult`."
  @spec apply(step(), Node.t()) :: StepResult.t()
  def apply(%{__struct__: mod} = step, doc), do: mod.apply(step, doc)

  @doc "Create an inverted version of `step` relative to pre-step `doc`."
  @spec invert(step(), Node.t()) :: step()
  def invert(%{__struct__: mod} = step, doc), do: mod.invert(step, doc)

  @doc "Get the `StepMap` describing the position changes of `step`."
  @spec step_map(step()) :: StepMap.t()
  def step_map(%{__struct__: mod} = step), do: mod.step_map(step)

  @doc "Serialize `step` to a JSON-compatible map."
  @spec to_json(step()) :: map()
  def to_json(%{__struct__: mod} = step), do: mod.to_json(step)

  @doc "Try to merge `step` with `other`. Returns the merged step or nil."
  @spec merge(step(), step()) :: step() | nil
  def merge(%{__struct__: mod} = step, other), do: mod.merge(step, other)

  @doc "Map `step` through `mappable`. Returns the mapped step or nil."
  @spec map(step(), Mappable.t()) :: step() | nil
  def map(%{__struct__: mod} = step, mappable), do: mod.map(step, mappable)

  # ── Registry & JSON deserialization ──────────────────────────────────

  @doc """
  Register a custom step module under a string ID for JSON serialization.

  Stores registrations in a node-local ETS table using atomic `:ets.insert_new/2`,
  avoiding cluster-wide locks and `:persistent_term` global GC sweeps. Prefer passing
  `custom_steps: %{"myStep" => MyStep}` to `from_json/3` or `decode/3` when you want
  to avoid global mutable registration altogether.

  Raises `ArgumentError` if the ID is a built-in step type or already registered.
  """
  @spec json_id(String.t(), module()) :: module()
  def json_id(id, module)
      when is_binary(id) and is_atom(module) and not is_nil(module) and not is_boolean(module) do
    if id in @builtin_step_types do
      raise ArgumentError, "Duplicate use of step JSON ID #{id}"
    end

    table = ensure_registry_table()

    if :ets.insert_new(table, {id, module}) do
      module
    else
      raise ArgumentError, "Duplicate use of step JSON ID #{id}"
    end
  end

  def json_id(id, module) when is_binary(id) do
    raise ArgumentError,
          "Invalid step module #{inspect(module)} for step JSON ID #{inspect(id)}"
  end

  def json_id(id, _module) do
    raise ArgumentError, "Invalid step JSON ID #{inspect(id)}"
  end

  @doc """
  Unregister a previously registered custom step JSON ID from the node-local ETS
  registry. Returns `:ok` even if the ID was not registered.
  """
  @spec unregister_json_id(String.t()) :: :ok
  def unregister_json_id(id) when is_binary(id) do
    case :ets.whereis(@registry_table) do
      :undefined ->
        :ok

      table ->
        :ets.delete(table, id)
        :ok
    end
  end

  @doc """
  Deserialize a step from its JSON representation.

  Dispatches built-in step types directly and resolves custom step types first from
  the optional `:custom_steps` map in `opts`, then from the node-local
  `json_id/2` registry.

  ## Options

  - `:custom_steps` — optional map of `%{"stepType" => StepModule}` for
    stateless custom step deserialization without global registration.
  - `:max_depth` — maximum allowed node nesting depth inside step slices
    (default `128`, or `:infinity` / `nil` for unlimited).
  """
  @spec from_json(Schema.t() | nil, term(), [from_json_opt()]) :: step()
  def from_json(schema, json, opts \\ [])

  def from_json(schema, json, opts) when is_map(json) and not is_struct(json) and is_list(opts) do
    {custom_steps, slice_opts} = extract_from_json_opts!(opts)

    case Map.fetch(json, "stepType") do
      :error ->
        raise ArgumentError, "Invalid input for Step.from_json"

      {:ok, step_type} when not is_binary(step_type) ->
        raise ArgumentError,
              "Invalid input for Step.from_json: invalid stepType #{inspect(step_type)}"

      {:ok, "replace"} ->
        ReplaceStep.from_json(schema, json, slice_opts)

      {:ok, "replaceAround"} ->
        ReplaceAroundStep.from_json(schema, json, slice_opts)

      {:ok, "addMark"} ->
        AddMarkStep.from_json(schema, json)

      {:ok, "removeMark"} ->
        RemoveMarkStep.from_json(schema, json)

      {:ok, "addNodeMark"} ->
        AddNodeMarkStep.from_json(schema, json)

      {:ok, "removeNodeMark"} ->
        RemoveNodeMarkStep.from_json(schema, json)

      {:ok, "attr"} ->
        AttrStep.from_json(schema, json)

      {:ok, "docAttr"} ->
        DocAttrStep.from_json(schema, json)

      {:ok, step_type} ->
        case resolve_custom_step(step_type, custom_steps) do
          nil -> raise ArgumentError, "No step type #{inspect(step_type)} defined"
          module -> module.from_json(schema, json)
        end
    end
  end

  def from_json(_schema, _json, _opts) do
    raise ArgumentError, "Invalid input for Step.from_json"
  end

  @doc """
  Safely deserialize a step from its JSON representation.

  Accepts the same options as `from_json/3` (e.g., `custom_steps: %{"myStep" => MyStep}`).
  Returns `{:ok, step}` on success or `{:error, reason}` on invalid input.
  """
  @spec decode(Schema.t(), term(), [from_json_opt()]) :: {:ok, step()} | {:error, String.t()}
  def decode(schema, json, opts \\ [])

  def decode(%Schema{} = schema, json, opts) when is_list(opts) do
    {:ok, from_json(schema, json, opts)}
  rescue
    e -> {:error, Exception.message(e)}
  end

  def decode(%Schema{}, _json, _opts), do: {:error, "Invalid options for Step.decode"}

  def decode(_schema, _json, _opts), do: {:error, "Invalid schema"}

  @doc """
  Bang variant of `decode/3` (alias for `from_json/3`). Raises `ArgumentError` on
  invalid input.
  """
  @spec decode!(Schema.t() | nil, term(), [from_json_opt()]) :: step()
  def decode!(schema, json, opts \\ []), do: from_json(schema, json, opts)

  # ── Shared JSON validation helpers for step implementations ────────────

  @doc false
  @spec validate_json_map!(term(), String.t()) :: :ok
  def validate_json_map!(json, _step_name) when is_map(json) and not is_struct(json), do: :ok

  def validate_json_map!(_json, step_name) do
    raise ArgumentError, "Invalid input for #{step_name}.fromJSON"
  end

  @doc false
  @spec parse_non_neg_int!(map(), String.t(), String.t()) :: non_neg_integer()
  def parse_non_neg_int!(json, key, step_name) do
    case Map.get(json, key) do
      val when is_integer(val) and val >= 0 -> val
      _ -> raise ArgumentError, "Invalid input for #{step_name}.fromJSON"
    end
  end

  @doc false
  @spec parse_boolean!(map(), String.t(), boolean(), String.t()) :: boolean()
  def parse_boolean!(json, key, default, step_name) do
    case Map.get(json, key) do
      nil -> default
      val when is_boolean(val) -> val
      _ -> raise ArgumentError, "Invalid input for #{step_name}.fromJSON"
    end
  end

  @doc false
  @spec splits_surrogate?(Node.t(), non_neg_integer()) :: boolean()
  def splits_surrogate?(%Node{} = doc, pos) when is_integer(pos) and pos >= 0 do
    rpos = Node.resolve(doc, pos)
    d_off = ResolvedPos.text_offset(rpos)

    if d_off > 0 do
      parent = ResolvedPos.parent(rpos)
      child = Node.child(parent, ResolvedPos.index(rpos))
      is_binary(child.text) and Utf16.splits_surrogate?(child.text, d_off)
    else
      false
    end
  end

  @doc false
  @spec any_splits_surrogate?(Node.t(), [non_neg_integer()]) :: boolean()
  def any_splits_surrogate?(%Node{} = doc, positions) when is_list(positions) do
    positions
    |> Enum.uniq()
    |> Enum.any?(&splits_surrogate?(doc, &1))
  end

  @doc false
  @spec parse_slice!(Schema.t() | nil, term(), String.t(), keyword()) :: Slice.t()
  def parse_slice!(schema, slice_json, step_name, opts \\ [])

  def parse_slice!(%Schema{} = schema, slice_json, step_name, opts) do
    unless is_nil(slice_json) or (is_map(slice_json) and not is_struct(slice_json)) do
      raise ArgumentError, "Invalid input for #{step_name}.fromJSON"
    end

    Slice.from_json(schema, slice_json, opts)
  rescue
    e in [ArgumentError] ->
      reraise e, __STACKTRACE__

    e in [RuntimeError] ->
      reraise ArgumentError, Exception.message(e), __STACKTRACE__
  end

  def parse_slice!(_schema, _slice_json, step_name, _opts) do
    raise ArgumentError, "Invalid schema for #{step_name}.fromJSON"
  end

  @doc false
  @spec parse_mark!(Schema.t() | nil, term(), String.t()) :: Mark.t()
  def parse_mark!(%Schema{} = schema, mark_json, step_name) do
    unless is_map(mark_json) and not is_struct(mark_json) do
      raise ArgumentError, "Invalid input for #{step_name}.fromJSON"
    end

    Schema.mark_from_json(schema, mark_json)
  rescue
    e in [ArgumentError] ->
      reraise e, __STACKTRACE__

    e in [RuntimeError] ->
      reraise ArgumentError, Exception.message(e), __STACKTRACE__
  end

  def parse_mark!(_schema, _mark_json, step_name) do
    raise ArgumentError, "Invalid schema for #{step_name}.fromJSON"
  end

  defp extract_from_json_opts!(opts) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError, "Invalid options for Step.from_json"
    end

    validated = Keyword.validate!(opts, [:custom_steps, :max_depth])
    custom = Keyword.get(validated, :custom_steps)

    custom_steps =
      cond do
        is_nil(custom) ->
          %{}

        is_map(custom) and not is_struct(custom) ->
          custom

        true ->
          raise ArgumentError, "Invalid :custom_steps option for Step.from_json"
      end

    slice_opts =
      case Keyword.fetch(validated, :max_depth) do
        :error ->
          []

        {:ok, val} ->
          [max_depth: Node.validate_max_depth!(val)]
      end

    {custom_steps, slice_opts}
  end

  defp resolve_custom_step(step_type, custom_steps) do
    case Map.fetch(custom_steps, step_type) do
      {:ok, module} when is_atom(module) and not is_nil(module) and not is_boolean(module) ->
        module

      {:ok, invalid} ->
        raise ArgumentError,
              "Invalid custom step module #{inspect(invalid)} for step type #{inspect(step_type)}"

      :error ->
        lookup_registered_step(step_type)
    end
  end

  defp lookup_registered_step(step_type) do
    case :ets.whereis(@registry_table) do
      :undefined ->
        nil

      table ->
        case :ets.lookup(table, step_type) do
          [{^step_type, module}] -> module
          [] -> nil
        end
    end
  end

  defp ensure_registry_table do
    case :ets.whereis(@registry_table) do
      :undefined -> start_registry_owner()
      table -> table
    end
  end

  defp start_registry_owner do
    # Park the table owner strictly inside OTP stdlib (:timer.sleep/1) with no
    # closure or call frame referencing ProsemirrorEx.Transform.Step so hot code
    # reloads/purges of Step never terminate the owner or wipe registered steps.
    owner = :erlang.spawn_opt(:timer, :sleep, [:infinity], [])

    case create_registry_table(owner) do
      {:ok, table} ->
        register_owner(owner)
        :ets.give_away(table, owner, :ok)
        table

      :already_exists ->
        Process.exit(owner, :kill)

        case :ets.whereis(@registry_table) do
          :undefined -> start_registry_owner()
          table -> table
        end
    end
  end

  defp register_owner(owner) do
    Process.register(owner, @registry_owner)
  rescue
    ArgumentError -> :ok
  end

  defp create_registry_table(owner) do
    table =
      :ets.new(@registry_table, [
        :named_table,
        :set,
        :public,
        {:read_concurrency, true},
        {:heir, owner, :ok}
      ])

    {:ok, table}
  rescue
    e in ArgumentError ->
      case :ets.whereis(@registry_table) do
        :undefined ->
          Process.exit(owner, :kill)
          reraise e, __STACKTRACE__

        _table ->
          :already_exists
      end

    e ->
      Process.exit(owner, :kill)
      reraise e, __STACKTRACE__
  catch
    kind, reason ->
      Process.exit(owner, :kill)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end
end
