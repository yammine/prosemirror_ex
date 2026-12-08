if Code.ensure_loaded?(Ecto.Changeset) do
  defmodule ProsemirrorEx.Ecto.Validators do
    @moduledoc """
    Optional `Ecto.Changeset` validators for ProseMirror documents.

    Compiled only when the optional `:ecto` dependency is available.

    Works seamlessly with both `ProsemirrorEx.Ecto.Type` fields (automatically
    discovering the configured ProseMirror schema from the changeset field type)
    and raw `:map` fields (when `:schema` is passed in `opts`).
    """

    alias Ecto.Changeset
    alias ProsemirrorEx.Ecto.Validation
    alias ProsemirrorEx.Model.{Node, NodeType, Schema}

    @validate_document_opts [
      :schema,
      :pm_schema,
      :non_empty,
      :require_top_node,
      :max_bytes,
      :max_depth,
      :allowed_nodes,
      :allowed_marks,
      :message
    ]

    @validate_not_empty_opts [:message, :schema, :pm_schema]
    @message_only_opts [:message]

    @doc """
    Validate that `field` contains a valid ProseMirror document conforming to
    the configured schema and optional structural/content constraints.

    ## Options

    - `:schema` / `:pm_schema` — `%ProsemirrorEx.Model.Schema{}`,
      `{mod, fun, args}`, or 0-arity function. Inferred automatically when the
      field uses `ProsemirrorEx.Ecto.Type` or holds a `%ProsemirrorEx.Model.Node{}`
      with an attached schema.
    - `:non_empty` — boolean (default `false`); rejects whitespace-only documents.
    - `:require_top_node` — boolean (default `true`).
    - `:max_bytes` — positive integer maximum encoded JSON byte length.
    - `:max_depth` — positive integer maximum tree depth.
    - `:allowed_nodes` — list or `MapSet` of allowed node type names.
    - `:allowed_marks` — list or `MapSet` of allowed mark type names.
    - `:message` — custom error message string on failure.
    """
    @spec validate_document(Changeset.t(), atom(), keyword()) :: Changeset.t()
    def validate_document(changeset, field, opts \\ []) when is_atom(field) and is_list(opts) do
      Keyword.validate!(opts, @validate_document_opts)

      Changeset.validate_change(changeset, field, fn ^field, value ->
        case do_validate_document(changeset, field, value, opts) do
          :ok ->
            []

          {:error, code, default_msg, meta} ->
            msg = Keyword.get(opts, :message, default_msg)
            [{field, {msg, [validation: :prosemirror_document, reason: code] ++ meta}}]
        end
      end)
    end

    @doc """
    Validate that the ProseMirror document in `field` is not empty.

    A document is considered empty when it contains only whitespace text and
    no non-linebreak leaf/atom nodes (such as `image` or `horizontal_rule`).

    ## Options

    - `:schema` / `:pm_schema` — optional `%ProsemirrorEx.Model.Schema{}`,
      `{mod, fun, args}`, or 0-arity function used to distinguish custom leaf
      nodes from empty container nodes when validating raw `:map` JSON fields.
      Inferred automatically when the field uses `ProsemirrorEx.Ecto.Type`.
    - `:message` — custom error message string on failure.
    """
    @spec validate_not_empty(Changeset.t(), atom(), keyword()) :: Changeset.t()
    def validate_not_empty(changeset, field, opts \\ []) when is_atom(field) and is_list(opts) do
      Keyword.validate!(opts, @validate_not_empty_opts)

      Changeset.validate_change(changeset, field, fn ^field, value ->
        case resolve_optional_schema(changeset, field, value, opts) do
          {:ok, schema} ->
            case Validation.validate_not_empty(value, schema) do
              :ok ->
                []

              {:error, _code, default_msg, meta} ->
                msg = Keyword.get(opts, :message, default_msg)
                [{field, {msg, [validation: :prosemirror_not_empty] ++ meta}}]
            end

          {:error, reason} ->
            msg = Keyword.get(opts, :message, reason)
            [{field, {msg, [validation: :prosemirror_not_empty, reason: :invalid_schema]}}]
        end
      end)
    end

    @doc """
    Validate that the JSON-encoded size of the ProseMirror document in `field`
    does not exceed `max_bytes`.
    """
    @spec validate_max_bytes(Changeset.t(), atom(), pos_integer(), keyword()) :: Changeset.t()
    def validate_max_bytes(changeset, field, max_bytes, opts \\ [])
        when is_atom(field) and is_integer(max_bytes) and max_bytes > 0 and is_list(opts) do
      Keyword.validate!(opts, @message_only_opts)

      Changeset.validate_change(changeset, field, fn ^field, value ->
        case Validation.validate_max_bytes(value, max_bytes) do
          :ok ->
            []

          {:error, _code, default_msg, meta} ->
            msg = Keyword.get(opts, :message, default_msg)

            error_meta =
              Keyword.merge([validation: :prosemirror_max_bytes, max_bytes: max_bytes], meta)

            [{field, {msg, error_meta}}]
        end
      end)
    end

    @doc """
    Validate that the tree depth of the ProseMirror document in `field`
    does not exceed `max_depth`.
    """
    @spec validate_max_depth(Changeset.t(), atom(), pos_integer(), keyword()) :: Changeset.t()
    def validate_max_depth(changeset, field, max_depth, opts \\ [])
        when is_atom(field) and is_integer(max_depth) and max_depth > 0 and is_list(opts) do
      Keyword.validate!(opts, @message_only_opts)

      Changeset.validate_change(changeset, field, fn ^field, value ->
        case Validation.validate_max_depth(value, max_depth) do
          :ok ->
            []

          {:error, _code, default_msg, meta} ->
            msg = Keyword.get(opts, :message, default_msg)

            error_meta =
              Keyword.merge([validation: :prosemirror_max_depth, max_depth: max_depth], meta)

            [{field, {msg, error_meta}}]
        end
      end)
    end

    @doc """
    Validate that every node in the ProseMirror document in `field` has a type
    name present in `allowed_nodes`.
    """
    @spec validate_allowed_nodes(
            Changeset.t(),
            atom(),
            [String.t() | atom()] | MapSet.t(String.t() | atom()),
            keyword()
          ) :: Changeset.t()
    def validate_allowed_nodes(changeset, field, allowed_nodes, opts \\ [])
        when is_atom(field) and is_list(opts) do
      Keyword.validate!(opts, @message_only_opts)

      Changeset.validate_change(changeset, field, fn ^field, value ->
        case Validation.validate_allowed_nodes(value, allowed_nodes) do
          :ok ->
            []

          {:error, _code, default_msg, meta} ->
            msg = Keyword.get(opts, :message, default_msg)
            [{field, {msg, [validation: :prosemirror_allowed_nodes] ++ meta}}]
        end
      end)
    end

    @doc """
    Validate that every mark in the ProseMirror document in `field` has a type
    name present in `allowed_marks`.
    """
    @spec validate_allowed_marks(
            Changeset.t(),
            atom(),
            [String.t() | atom()] | MapSet.t(String.t() | atom()),
            keyword()
          ) :: Changeset.t()
    def validate_allowed_marks(changeset, field, allowed_marks, opts \\ [])
        when is_atom(field) and is_list(opts) do
      Keyword.validate!(opts, @message_only_opts)

      Changeset.validate_change(changeset, field, fn ^field, value ->
        case Validation.validate_allowed_marks(value, allowed_marks) do
          :ok ->
            []

          {:error, _code, default_msg, meta} ->
            msg = Keyword.get(opts, :message, default_msg)
            [{field, {msg, [validation: :prosemirror_allowed_marks] ++ meta}}]
        end
      end)
    end

    # ── Private helpers ──────────────────────────────────────────────────

    defp do_validate_document(changeset, field, %Node{} = node, opts) do
      case resolve_schema(changeset, field, node, opts) do
        {:ok, %Schema{} = schema} ->
          case Validation.validate_node(node, schema, opts) do
            {:ok, _} -> :ok
            {:error, code, msg, meta} -> {:error, code, msg, meta}
          end

        {:error, reason} ->
          {:error, :missing_schema, reason, []}
      end
    end

    defp do_validate_document(changeset, field, json, opts)
         when is_map(json) and not is_struct(json) do
      case resolve_schema(changeset, field, json, opts) do
        {:ok, %Schema{} = schema} ->
          case Validation.decode_and_validate(json, schema, opts) do
            {:ok, _} -> :ok
            {:error, code, msg, meta} -> {:error, code, msg, meta}
          end

        {:error, reason} ->
          {:error, :missing_schema, reason, []}
      end
    end

    defp do_validate_document(_changeset, _field, _other, _opts) do
      {:error, :invalid_document, "is not a valid ProseMirror document", []}
    end

    defp resolve_optional_schema(changeset, field, value, opts) do
      ref =
        Keyword.get(opts, :schema) ||
          Keyword.get(opts, :pm_schema) ||
          schema_from_changeset_type(changeset, field) ||
          schema_from_node(value)

      if ref do
        {:ok, Validation.resolve_schema(ref)}
      else
        {:ok, nil}
      end
    rescue
      e in ArgumentError -> {:error, Exception.message(e)}
    end

    defp resolve_schema(changeset, field, value, opts) do
      ref =
        Keyword.get(opts, :schema) ||
          Keyword.get(opts, :pm_schema) ||
          schema_from_changeset_type(changeset, field) ||
          schema_from_node(value)

      if ref do
        {:ok, Validation.resolve_schema(ref)}
      else
        {:error, "a ProseMirror :schema option is required"}
      end
    rescue
      e in ArgumentError -> {:error, Exception.message(e)}
    end

    defp schema_from_changeset_type(%{types: types}, field) when is_map(types) do
      case Map.get(types, field) do
        {:parameterized, {ProsemirrorEx.Ecto.Type, %{schema: schema_ref}}} ->
          schema_ref

        {:parameterized, ProsemirrorEx.Ecto.Type, %{schema: schema_ref}} ->
          schema_ref

        _ ->
          nil
      end
    end

    defp schema_from_changeset_type(_, _), do: nil

    defp schema_from_node(%Node{type: %{schema: %Schema{top_node_type: %NodeType{}} = schema}}),
      do: schema

    defp schema_from_node(_), do: nil
  end
end
