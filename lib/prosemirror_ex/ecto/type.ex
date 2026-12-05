if Code.ensure_loaded?(Ecto.Type) and Code.ensure_loaded?(Ecto.ParameterizedType) do
  defmodule ProsemirrorEx.Ecto.Type do
    @moduledoc """
    Optional `Ecto.ParameterizedType` for storing and validating ProseMirror
    documents (`%ProsemirrorEx.Model.Node{}`) in `:map` / `jsonb` columns.

    Compiled only when the optional `:ecto` dependency is available.

    ## Usage in `Ecto.Schema`

    `Ecto.Schema.field/3` reserves the `:schema` option for the calling Ecto
    schema module, so pass your ProseMirror schema under `:pm_schema` (or
    `:document_schema` / `:prosemirror_schema`).

    For production apps, register your compiled schema once at application boot
    with `ProsemirrorEx.Model.Schema.register/2` and resolve it via an MFA
    calling `ProsemirrorEx.Model.Schema.fetch!/1` for O(1) `:persistent_term`
    zero-copy lookups (avoiding recompiling DFAs on every row or embedding a
    schema literal in every Ecto module):

        # Once in Application.start/2:
        ProsemirrorEx.Model.Schema.register(:article, ProsemirrorEx.Schema.Basic.schema())

        defmodule MyApp.Schemas do
          def article, do: ProsemirrorEx.Model.Schema.fetch!(:article)
        end

        defmodule MyApp.Article do
          use Ecto.Schema

          schema "articles" do
            field :body, ProsemirrorEx.Ecto.Type, pm_schema: {MyApp.Schemas, :article, []}
          end
        end

    You may also pass a `%Schema{}` struct (e.g. from a module attribute) or a
    0-arity function directly under `:pm_schema`.

    When calling `ProsemirrorEx.Ecto.Type.init/1` directly outside
    `Ecto.Schema`, `:schema` is also accepted:

        params = ProsemirrorEx.Ecto.Type.init(schema: MyApp.Schemas.article())

    ## Options

    - `:pm_schema` / `:document_schema` / `:prosemirror_schema` / `:schema` —
      `%ProsemirrorEx.Model.Schema{}`, `{mod, fun, args}`, or `0-arity` function
      (required).
    - `:allow_nil` — whether `cast(nil, params)` returns `{:ok, nil}`
      (default: `true`). `load/3` and `dump/3` always return `{:ok, nil}` for
      `nil` per `Ecto.ParameterizedType` contract.
    - `:allow_empty` — whether empty documents pass `cast/2` (default: `true`).
    - `:non_empty` — shorthand for `allow_empty: false` (default: `false`).
    - `:require_top_node` — whether root node must match
      `schema.top_node_type.name` (default: `true`).
    - `:max_bytes` — optional positive integer max JSON byte size on `cast/2`.
    - `:max_depth` — optional positive integer max tree depth on `cast/2`.
    - `:allowed_nodes` — optional list/`MapSet` of allowed node names on `cast/2`.
    - `:allowed_marks` — optional list/`MapSet` of allowed mark names on `cast/2`.
    """

    use Ecto.ParameterizedType

    alias ProsemirrorEx.Ecto.Validation
    alias ProsemirrorEx.Model.{Node, Schema}

    @type schema_ref :: Schema.t() | {module(), atom(), [term()]} | (-> Schema.t())

    @type params :: %{
            schema: schema_ref(),
            allow_nil: boolean(),
            allow_empty: boolean(),
            require_top_node: boolean(),
            max_bytes: pos_integer() | nil,
            max_depth: pos_integer() | nil,
            allowed_nodes: MapSet.t(String.t()) | nil,
            allowed_marks: MapSet.t(String.t()) | nil
          }

    @doc """
    Initializes parameterized type options for `ProsemirrorEx.Ecto.Type`.
    """
    @impl true
    @spec init(keyword()) :: params()
    def init(opts) when is_list(opts) do
      schema_ref =
        opts
        |> extract_schema_ref!()
        |> Validation.validate_schema_ref!()

      allow_nil = parse_boolean_opt!(opts, :allow_nil, true)

      allow_empty =
        parse_boolean_opt!(opts, :allow_empty, true) and
          not parse_boolean_opt!(opts, :non_empty, false)

      require_top_node = parse_boolean_opt!(opts, :require_top_node, true)
      max_bytes = parse_pos_int_opt!(opts, :max_bytes)
      max_depth = parse_pos_int_opt!(opts, :max_depth)
      allowed_nodes = parse_name_set_opt!(opts, :allowed_nodes)
      allowed_marks = parse_name_set_opt!(opts, :allowed_marks)

      %{
        schema: schema_ref,
        allow_nil: allow_nil,
        allow_empty: allow_empty,
        require_top_node: require_top_node,
        max_bytes: max_bytes,
        max_depth: max_depth,
        allowed_nodes: allowed_nodes,
        allowed_marks: allowed_marks
      }
    end

    @impl true
    @spec type(params()) :: :map
    def type(_params), do: :map

    @impl true
    @spec embed_as(atom(), params()) :: :dump
    def embed_as(_format, _params), do: :dump

    @impl true
    @spec cast(term(), params()) :: {:ok, Node.t() | nil} | :error
    def cast(nil, %{allow_nil: true}), do: {:ok, nil}
    def cast(nil, %{allow_nil: false}), do: :error

    def cast(%Node{} = node, params) do
      schema = Validation.resolve_schema(params.schema)

      case Validation.validate_node(node, schema, cast_opts(params)) do
        {:ok, valid_node} -> {:ok, valid_node}
        {:error, _code, _reason} -> :error
      end
    end

    def cast(data, params) when is_map(data) and not is_struct(data) do
      schema = Validation.resolve_schema(params.schema)

      case Validation.decode_and_validate(data, schema, cast_opts(params)) do
        {:ok, valid_node} -> {:ok, valid_node}
        {:error, _code, _reason} -> :error
      end
    end

    def cast(data, params) when is_binary(data) do
      if params.max_bytes != nil and byte_size(data) > params.max_bytes do
        :error
      else
        case ProsemirrorEx.JSON.decode(data) do
          {:ok, decoded} when is_map(decoded) -> cast(decoded, %{params | max_bytes: nil})
          _ -> :error
        end
      end
    end

    def cast(_other, _params), do: :error

    @impl true
    @spec load(term(), function() | nil, params()) :: {:ok, Node.t() | nil} | :error
    def load(nil, _loader, _params), do: {:ok, nil}

    def load(data, _loader, params) when is_map(data) and not is_struct(data) do
      schema = Validation.resolve_schema(params.schema)

      case Validation.decode_and_validate(data, schema, require_top_node: params.require_top_node) do
        {:ok, node} -> {:ok, node}
        {:error, _code, _reason} -> :error
      end
    end

    def load(_other, _loader, _params), do: :error

    @impl true
    @spec dump(term(), function() | nil, params()) :: {:ok, map() | nil} | :error
    def dump(nil, _dumper, _params), do: {:ok, nil}

    def dump(%Node{} = node, _dumper, params) do
      schema = Validation.resolve_schema(params.schema)

      case Validation.validate_node(node, schema, require_top_node: params.require_top_node) do
        {:ok, valid_node} -> {:ok, Node.to_json(valid_node)}
        {:error, _code, _reason} -> :error
      end
    end

    def dump(_other, _dumper, _params), do: :error

    @impl true
    @spec equal?(term(), term(), params()) :: boolean()
    def equal?(nil, nil, _params), do: true
    def equal?(%Node{} = a, %Node{} = b, _params), do: Node.eq(a, b)
    def equal?(a, b, _params), do: a == b

    # ── Option parsing helpers ───────────────────────────────────────────

    defp extract_schema_ref!(opts) do
      cond do
        Keyword.has_key?(opts, :pm_schema) and opts[:pm_schema] != nil ->
          opts[:pm_schema]

        Keyword.has_key?(opts, :document_schema) and opts[:document_schema] != nil ->
          opts[:document_schema]

        Keyword.has_key?(opts, :prosemirror_schema) and opts[:prosemirror_schema] != nil ->
          opts[:prosemirror_schema]

        Keyword.has_key?(opts, :schema) ->
          validate_direct_schema_opt!(opts[:schema])

        true ->
          raise ArgumentError,
                "ProsemirrorEx.Ecto.Type requires :pm_schema (or :document_schema / :prosemirror_schema / :schema)"
      end
    end

    defp validate_direct_schema_opt!(val) when is_atom(val) and not is_nil(val) do
      raise ArgumentError,
            "ProsemirrorEx.Ecto.Type received :schema => #{inspect(val)} (set by Ecto.Schema). " <>
              "Use :pm_schema, :document_schema, or :prosemirror_schema in Ecto.Schema.field/3, " <>
              "e.g. field :content, ProsemirrorEx.Ecto.Type, pm_schema: @schema"
    end

    defp validate_direct_schema_opt!(nil) do
      raise ArgumentError,
            "ProsemirrorEx.Ecto.Type requires a non-nil :pm_schema (or :schema)"
    end

    defp validate_direct_schema_opt!(val), do: val

    defp parse_boolean_opt!(opts, key, default) do
      case Keyword.get(opts, key, default) do
        val when is_boolean(val) ->
          val

        other ->
          raise ArgumentError, "Expected boolean for #{inspect(key)}, got: #{inspect(other)}"
      end
    end

    defp parse_pos_int_opt!(opts, key) do
      case Keyword.get(opts, key) do
        nil ->
          nil

        val when is_integer(val) and val > 0 ->
          val

        other ->
          raise ArgumentError,
                "Expected positive integer for #{inspect(key)}, got: #{inspect(other)}"
      end
    end

    defp parse_name_set_opt!(opts, key) do
      case Keyword.get(opts, key) do
        nil ->
          nil

        %MapSet{} = set ->
          Validation.normalize_name_set(set)

        list when is_list(list) ->
          Validation.normalize_name_set(list)

        other ->
          raise ArgumentError,
                "Expected list or MapSet for #{inspect(key)}, got: #{inspect(other)}"
      end
    end

    defp cast_opts(params) do
      [
        allow_empty: params.allow_empty,
        require_top_node: params.require_top_node,
        max_bytes: params.max_bytes,
        max_depth: params.max_depth,
        allowed_nodes: params.allowed_nodes,
        allowed_marks: params.allowed_marks
      ]
    end
  end
end
