defmodule ProsemirrorEx.Authority do
  @moduledoc """
  Functional core for a collaborative editing authority server.

  Holds the canonical document, receives steps from clients, validates versions,
  applies steps, and provides step history for client catch-up.

  Implements the three responsibilities from the ProseMirror collaborative
  editing guide:

  1. Track a current document version
  2. Accept changes from editors when they apply, adding them to the change list
  3. Provide a way for editors to receive changes since a given version

  Optionally bounds retained step history (as in the official collab demo's
  `MAX_STEP_HISTORY`) so memory does not grow without bound. When a requested
  version has been trimmed away, `steps_since/2` returns
  `{:error, :history_unavailable}` and the client should fetch a full document
  snapshot via `doc/1` instead.

  This is a pure data structure with no process — use `ProsemirrorEx.Authority.Server`
  for a GenServer wrapper.

  ## Examples

      iex> alias ProsemirrorEx.{Authority, Builder, Transform}
      iex> alias ProsemirrorEx.Model.Schema
      iex> alias ProsemirrorEx.Schema.Tiptap
      iex> schema = Tiptap.schema()
      iex> {doc, _} = Builder.node(schema, "doc", [Builder.node(schema, "paragraph", ["Hello"])])
      iex> auth = Authority.new(schema, doc)
      iex> tr = Transform.new(doc) |> Transform.insert(6, Schema.text(schema, "!"))
      iex> {:ok, auth} = Authority.receive_steps(auth, "alice", 0, Transform.steps(tr))
      iex> Authority.version(auth)
      1
  """

  alias ProsemirrorEx.Model.{Node, NodeType, Schema}
  alias ProsemirrorEx.Telemetry
  alias ProsemirrorEx.Transform.{Mapping, Step, StepMap}

  @empty_queue {[], 0, [], 0}
  @default_max_idempotency_keys 1_000
  @fingerprint_inline_bytes 512

  @enforce_keys [:schema, :doc]
  defstruct [
    :schema,
    :doc,
    version: 0,
    steps_queue: @empty_queue,
    client_ids_queue: @empty_queue,
    steps_count: 0,
    max_history: nil,
    idempotency_keys: %{},
    idempotency_order: @empty_queue,
    max_idempotency_keys: @default_max_idempotency_keys
  ]

  @typep queue(a) :: {[a], non_neg_integer(), [a], non_neg_integer()}

  @typep payload_fingerprint ::
           binary() | {:digest, non_neg_integer(), binary(), non_neg_integer()}

  @typep idempotency_entry ::
           {non_neg_integer(), term(), non_neg_integer() | :transform,
            payload_fingerprint() | :transform}

  @opaque t :: %__MODULE__{
            schema: Schema.t(),
            doc: Node.t(),
            version: non_neg_integer(),
            steps_queue: queue(struct()),
            client_ids_queue: queue(term()),
            steps_count: non_neg_integer(),
            max_history: pos_integer() | nil,
            idempotency_keys: %{optional(term()) => idempotency_entry()},
            idempotency_order: queue(term()),
            max_idempotency_keys: pos_integer() | nil
          }

  @type receive_error ::
          {:error, :invalid_version}
          | {:error, :version_mismatch}
          | {:error, :batch_too_large}
          | {:error, :idempotency_conflict}
          | {:error, {:step_failed, String.t()}}

  @doc """
  Create a new Authority with the given schema and optional initial document.

  If `doc` is nil, creates a minimal valid document using the schema's top node type.

  ## Options

  - `:version` — initial non-negative integer version (default `0`), useful when
    restoring an authority from a persisted document snapshot.
  - `:max_history` — maximum number of steps to retain (default `nil`, unlimited).
    Matches the official ProseMirror collab demo's history window. When exceeded,
    older steps are discarded; clients that are too far behind must reload the
    full document. A single `receive_steps` batch may not exceed this limit
    (`{:error, :batch_too_large}`); accepted batches are always retained in full
    so `steps_since/2` from the pre-batch version remains valid.
  - `:max_idempotency_keys` — maximum number of idempotency keys retained in the
    FIFO deduplication cache (default `1_000`, or `nil` for unlimited). Must be a
    positive integer or `nil`.
  - `:steps` — optional list of retained `Step` structs for warm hydration
    (default `[]`).
  - `:step_client_ids` — optional list of client IDs matching `:steps` in length
    (default `[]` when `:steps` is empty).
  """
  @spec new(Schema.t(), Node.t() | nil, keyword()) :: t()
  def new(schema, doc \\ nil, opts \\ [])

  def new(%Schema{} = schema, doc, opts) when is_list(opts) do
    doc = resolve_initial_doc!(schema, doc)

    {version, max_history, max_idempotency_keys, steps, step_client_ids} =
      validate_authority_opts!(opts)

    steps_count = length(steps)

    %__MODULE__{
      schema: schema,
      doc: doc,
      version: version,
      steps_queue: queue_append(@empty_queue, steps, steps_count),
      client_ids_queue: queue_append(@empty_queue, step_client_ids, steps_count),
      steps_count: steps_count,
      max_history: max_history,
      max_idempotency_keys: max_idempotency_keys
    }
  end

  defp resolve_initial_doc!(schema, nil) do
    case NodeType.create_and_fill(schema.top_node_type) do
      nil ->
        raise ArgumentError,
              "Could not create a valid empty document from schema top node type"

      created ->
        created
    end
  end

  defp resolve_initial_doc!(_schema, %Node{} = node), do: node

  defp resolve_initial_doc!(_schema, other) do
    raise ArgumentError,
          "doc must be a ProsemirrorEx.Model.Node struct or nil, got: #{inspect(other)}"
  end

  defp validate_authority_opts!(opts) do
    opts =
      Keyword.validate!(opts,
        version: 0,
        max_history: nil,
        max_idempotency_keys: @default_max_idempotency_keys,
        steps: [],
        step_client_ids: nil
      )

    version = Keyword.fetch!(opts, :version)

    if not is_integer(version) or version < 0 do
      raise ArgumentError, "version must be a non-negative integer"
    end

    max_history = Keyword.fetch!(opts, :max_history)

    if max_history != nil and (not is_integer(max_history) or max_history < 1) do
      raise ArgumentError, "max_history must be a positive integer or nil"
    end

    max_idempotency_keys = Keyword.fetch!(opts, :max_idempotency_keys)

    if max_idempotency_keys != nil and
         (not is_integer(max_idempotency_keys) or max_idempotency_keys < 1) do
      raise ArgumentError, "max_idempotency_keys must be a positive integer or nil"
    end

    steps = Keyword.fetch!(opts, :steps)
    raw_ids = Keyword.fetch!(opts, :step_client_ids)
    step_client_ids = if steps == [] and raw_ids == nil, do: [], else: raw_ids

    validate_history_opts!(steps, step_client_ids, version, max_history)

    {version, max_history, max_idempotency_keys, steps, step_client_ids}
  end

  defp validate_history_opts!(steps, step_client_ids, version, max_history) do
    unless proper_list?(steps) do
      raise ArgumentError, "steps must be a list"
    end

    unless proper_list?(step_client_ids) do
      raise ArgumentError, "step_client_ids must be a list"
    end

    steps_count = length(steps)

    unless length(step_client_ids) == steps_count do
      raise ArgumentError, "steps and step_client_ids must have the same length"
    end

    unless Enum.all?(steps, &valid_step_struct?/1) do
      raise ArgumentError, "all steps must be valid Step structs"
    end

    if steps_count > version do
      raise ArgumentError, "steps length cannot exceed version"
    end

    if max_history != nil and steps_count > max_history do
      raise ArgumentError, "steps length cannot exceed max_history"
    end
  end

  defp valid_step_struct?(s) do
    is_struct(s) and Code.ensure_loaded?(s.__struct__) and
      function_exported?(s.__struct__, :apply, 2) and
      function_exported?(s.__struct__, :step_map, 1)
  end

  defp proper_list?([]), do: true
  defp proper_list?([_ | rest]), do: proper_list?(rest)
  defp proper_list?(_), do: false

  @doc """
  Receive steps from a client.

  Steps must be pre-deserialized Step structs. The client's version must match
  the authority's current version, otherwise `{:error, :version_mismatch}` is returned.

  ## Options

  - `:idempotency_key` — optional deduplication key for safe client retries.
    When an accepted request is retried with the same `client_id`, `client_version`,
    step payload, and `:idempotency_key` (even after the authority has advanced to
    a newer version), `{:ok, authority}` is returned unchanged without duplicating
    steps or advancing the version. Reusing a recorded key with a different
    `client_id`, `client_version`, or step payload returns
    `{:error, :idempotency_conflict}`.

  Returns:
  - `{:ok, updated_authority}` on success (or idempotent replay)
  - `{:error, :invalid_version}` if `client_version` is not an integer
  - `{:error, :version_mismatch}` if `client_version != authority.version`
  - `{:error, :batch_too_large}` if `max_history` is set and the batch is larger
    (a batch must fit in the history window so `steps_since(client_version)`
    still works after accept — needed for broadcast/catch-up)
  - `{:error, :idempotency_conflict}` if `:idempotency_key` was already recorded
    for a different `client_id`, `client_version`, or step payload
  - `{:error, {:step_failed, message}}` if `steps` is not a list or a step fails to apply
  """
  @spec receive_steps(t(), term(), integer(), [struct()], keyword()) ::
          {:ok, t()} | receive_error()
  def receive_steps(%__MODULE__{} = auth, client_id, client_version, steps, opts \\ [])
      when is_list(opts) do
    opts = Keyword.validate!(opts, idempotency_key: nil)
    idempotency_key = Keyword.fetch!(opts, :idempotency_key)

    case Telemetry.enabled_module() do
      {:ok, telemetry_mod} ->
        start_time = System.monotonic_time()

        {result, replayed?} =
          do_receive_steps(auth, client_id, client_version, steps, idempotency_key)

        duration = System.monotonic_time() - start_time
        emit_receive_telemetry(telemetry_mod, auth, client_id, steps, result, replayed?, duration)
        result

      :disabled ->
        {result, _replayed?} =
          do_receive_steps(auth, client_id, client_version, steps, idempotency_key)

        result
    end
  end

  defp do_receive_steps(%__MODULE__{}, _client_id, client_version, _steps, _key)
       when not is_integer(client_version) do
    {{:error, :invalid_version}, false}
  end

  defp do_receive_steps(%__MODULE__{} = auth, client_id, client_version, steps, idempotency_key) do
    case check_idempotency_key(auth, idempotency_key, client_id, client_version, steps) do
      {:replay, _accepted_version} ->
        {{:ok, auth}, true}

      :conflict ->
        {{:error, :idempotency_conflict}, false}

      :miss ->
        {apply_fresh_steps(auth, client_id, client_version, steps, idempotency_key), false}
    end
  end

  defp apply_fresh_steps(%__MODULE__{version: version}, _client_id, client_version, _steps, _key)
       when client_version != version do
    {:error, :version_mismatch}
  end

  defp apply_fresh_steps(%__MODULE__{} = auth, client_id, client_version, steps, idempotency_key) do
    if proper_list?(steps) do
      apply_validated_steps(auth, client_id, client_version, steps, idempotency_key)
    else
      {:error, {:step_failed, "steps must be a list"}}
    end
  end

  defp apply_validated_steps(%__MODULE__{} = auth, client_id, client_version, [], idempotency_key) do
    {:ok,
     record_idempotency_key(auth, idempotency_key, client_id, client_version, [], auth.version)}
  end

  defp apply_validated_steps(
         %__MODULE__{max_history: max_history} = auth,
         client_id,
         client_version,
         steps,
         idempotency_key
       ) do
    batch_len = length(steps)

    if is_integer(max_history) and batch_len > max_history do
      {:error, :batch_too_large}
    else
      apply_and_append(auth, client_id, client_version, steps, batch_len, idempotency_key)
    end
  end

  defp emit_receive_telemetry(telemetry_mod, auth, client_id, steps, result, replayed?, duration) do
    step_count =
      cond do
        replayed? -> 0
        proper_list?(steps) -> length(steps)
        true -> 0
      end

    meta =
      case result do
        {:ok, new_auth} when replayed? ->
          %{client_id: client_id, version: new_auth.version, status: :ok, idempotent_replay: true}

        {:ok, new_auth} ->
          %{client_id: client_id, version: new_auth.version, status: :ok}

        {:error, {reason, _msg}} ->
          %{client_id: client_id, version: auth.version, status: :error, reason: reason}

        {:error, reason} ->
          %{client_id: client_id, version: auth.version, status: :error, reason: reason}
      end

    telemetry_mod.execute(
      [:prosemirror_ex, :authority, :receive_steps],
      %{duration: duration, step_count: step_count},
      meta
    )
  end

  defp apply_and_append(auth, client_id, client_version, steps, batch_len, idempotency_key) do
    case apply_steps(auth.doc, steps) do
      {:ok, new_doc} ->
        {trimmed_steps_q, trimmed_ids_q, final_count} =
          trim_and_append(
            auth.steps_queue,
            auth.client_ids_queue,
            auth.steps_count,
            steps,
            client_id,
            batch_len,
            auth.max_history
          )

        new_version = auth.version + batch_len

        updated_auth = %{
          auth
          | doc: new_doc,
            version: new_version,
            steps_queue: trimmed_steps_q,
            client_ids_queue: trimmed_ids_q,
            steps_count: final_count
        }

        {:ok,
         record_idempotency_key(
           updated_auth,
           idempotency_key,
           client_id,
           client_version,
           steps,
           new_version
         )}

      {:error, message} ->
        {:error, {:step_failed, message}}
    end
  end

  @doc """
  Return steps and their client IDs from `since` to the current version.

  Uses the same indexing as the official ProseMirror collab demo: retained steps
  may not start at version 0 when `max_history` has trimmed older entries.

  Returns:
  - `{:ok, steps, client_ids}` on success
  - `{:error, :invalid_version}` if `since` is not an integer, is negative, or is beyond current version
  - `{:error, :history_unavailable}` if `since` is older than the retained window
  """
  @spec steps_since(t(), integer()) ::
          {:ok, [struct()], [term()]} | {:error, :invalid_version | :history_unavailable}
  def steps_since(%__MODULE__{} = auth, since) do
    case Telemetry.enabled_module() do
      {:ok, telemetry_mod} ->
        start_time = System.monotonic_time()
        result = do_steps_since(auth, since)
        duration = System.monotonic_time() - start_time
        emit_steps_since_telemetry(telemetry_mod, since, result, duration)
        result

      :disabled ->
        do_steps_since(auth, since)
    end
  end

  defp do_steps_since(%__MODULE__{version: version}, since)
       when not is_integer(since) or since < 0 or since > version do
    {:error, :invalid_version}
  end

  defp do_steps_since(%__MODULE__{version: version}, version) do
    {:ok, [], []}
  end

  defp do_steps_since(%__MODULE__{} = auth, since) do
    first_available = auth.version - auth.steps_count

    if since < first_available do
      {:error, :history_unavailable}
    else
      take_count = auth.version - since

      {
        :ok,
        queue_take_last(auth.steps_queue, take_count),
        queue_take_last(auth.client_ids_queue, take_count)
      }
    end
  end

  defp emit_steps_since_telemetry(telemetry_mod, since, result, duration) do
    {step_count, meta} =
      case result do
        {:ok, steps, _client_ids} ->
          {length(steps), %{since: since, status: :ok}}

        {:error, reason} ->
          {0, %{since: since, status: :error, reason: reason}}
      end

    telemetry_mod.execute(
      [:prosemirror_ex, :authority, :steps_since],
      %{duration: duration, step_count: step_count},
      meta
    )
  end

  @doc """
  Build a `Mapping` composing all step maps from `since` to the current version.

  Returns `{:ok, mapping}` or `{:error, :invalid_version | :history_unavailable}`.
  """
  @spec mapping_since(t(), integer()) ::
          {:ok, Mapping.t()} | {:error, :invalid_version | :history_unavailable}
  def mapping_since(%__MODULE__{} = auth, since) do
    case steps_since(auth, since) do
      {:ok, steps, _client_ids} ->
        mapping =
          Enum.reduce(steps, Mapping.new(), fn step, acc ->
            Mapping.append_map(acc, Step.step_map(step))
          end)

        {:ok, mapping}

      {:error, _reason} = err ->
        err
    end
  end

  @doc """
  Rebase a list of unconfirmed client steps created at `since` onto the
  authority's current version using operational transformation mirror mapping.

  Steps whose effect was completely deleted by intervening changes are omitted
  from the returned list, while surviving steps keep their positions aligned.

  Returns `{:ok, rebased_steps}` or `{:error, :invalid_version | :history_unavailable}`.
  """
  @spec rebase_steps(t(), integer(), [Step.step()]) ::
          {:ok, [Step.step()]} | {:error, :invalid_version | :history_unavailable}
  def rebase_steps(%__MODULE__{} = auth, since, steps) when is_list(steps) do
    case steps_since(auth, since) do
      {:ok, _server_steps, _client_ids} when steps == [] ->
        {:ok, []}

      {:ok, server_steps, _client_ids} ->
        {:ok, do_rebase_steps(steps, server_steps)}

      {:error, _reason} = err ->
        err
    end
  end

  defp do_rebase_steps(steps, server_steps) do
    s_count = length(steps)

    # Pre-populate [inv(c_{S-1}), ..., inv(c_0), a_0, ..., a_{M-1}] once so each
    # step i maps through O(1)-sliced mapping[S - i ..] and appends its rebased
    # step map with mirror index (S - 1 - i) in O(1) without copying the mapping.
    inv_client_maps =
      Enum.reduce(steps, [], fn step, acc ->
        [StepMap.invert(Step.step_map(step)) | acc]
      end)

    server_maps = Enum.map(server_steps, &Step.step_map/1)
    init_mapping = Mapping.new(inv_client_maps ++ server_maps)

    {rebased_rev, _final_mapping, _idx} =
      Enum.reduce(steps, {[], init_mapping, 0}, fn step, {acc, cur_mapping, i} ->
        mapped = Step.map(step, Mapping.slice(cur_mapping, s_count - i))

        if mapped != nil do
          next_mapping =
            Mapping.append_map(cur_mapping, Step.step_map(mapped), s_count - 1 - i)

          {[mapped | acc], next_mapping, i + 1}
        else
          {acc, cur_mapping, i + 1}
        end
      end)

    Enum.reverse(rebased_rev)
  end

  @doc "Return all retained steps in chronological order."
  @spec steps(t()) :: [struct()]
  def steps(%__MODULE__{} = auth) do
    {:ok, retained_steps, _client_ids} = steps_since(auth, first_version(auth))
    retained_steps
  end

  @doc "Return all retained client IDs in chronological order."
  @spec step_client_ids(t()) :: [term()]
  def step_client_ids(%__MODULE__{} = auth) do
    {:ok, _steps, retained_ids} = steps_since(auth, first_version(auth))
    retained_ids
  end

  @doc "Return the schema for this authority."
  @spec schema(t()) :: Schema.t()
  def schema(%__MODULE__{schema: schema}), do: schema

  @doc "Return the current document."
  @spec doc(t()) :: Node.t()
  def doc(%__MODULE__{doc: doc}), do: doc

  @doc "Return the current version."
  @spec version(t()) :: non_neg_integer()
  def version(%__MODULE__{version: version}), do: version

  @doc """
  Return the oldest version still available in step history.

  Equals `version - steps_count`. When history is empty this equals the
  current version (a fresh authority, one loaded from a snapshot at `version > 0`,
  or one whose history was trimmed).
  """
  @spec first_version(t()) :: non_neg_integer()
  def first_version(%__MODULE__{version: version, steps_count: steps_count}) do
    version - steps_count
  end

  @doc false
  @spec authority?(term()) :: boolean()
  def authority?(%__MODULE__{}), do: true
  def authority?(_), do: false

  @doc false
  @spec steps_count(t()) :: non_neg_integer()
  def steps_count(%__MODULE__{steps_count: count}), do: count

  @doc false
  @spec max_history(t()) :: pos_integer() | nil
  def max_history(%__MODULE__{max_history: max_history}), do: max_history

  @doc false
  @spec default_max_idempotency_keys() :: pos_integer()
  def default_max_idempotency_keys, do: @default_max_idempotency_keys

  @doc false
  @spec fetch_idempotency_entry(t(), term()) ::
          {:ok, {non_neg_integer(), term(), non_neg_integer() | :transform, term()}} | :error
  def fetch_idempotency_entry(%__MODULE__{idempotency_keys: keys}, key) do
    Map.fetch(keys, key)
  end

  @doc false
  @spec record_transform_idempotency_key(t(), term(), term(), non_neg_integer()) :: t()
  def record_transform_idempotency_key(%__MODULE__{} = auth, nil, _client_id, _accepted_version) do
    auth
  end

  def record_transform_idempotency_key(%__MODULE__{} = auth, key, client_id, accepted_version) do
    entry = {accepted_version, client_id, :transform, :transform}
    keys = Map.put(auth.idempotency_keys, key, entry)
    order = queue_append(auth.idempotency_order, [key], 1)

    {keys, order} = evict_idempotency_keys(keys, order, auth.max_idempotency_keys)
    %{auth | idempotency_keys: keys, idempotency_order: order}
  end

  @doc false
  @spec fingerprint_steps(term()) :: {:ok, term()} | :error
  def fingerprint_steps(steps) do
    if proper_list?(steps) do
      case canonicalize_steps(steps, []) do
        {:ok, canonical} -> {:ok, hash_canonical_payload(canonical)}
        :error -> :error
      end
    else
      :error
    end
  end

  # ── Private ──────────────────────────────────────────────────────────

  defp check_idempotency_key(_auth, nil, _client_id, _client_version, _steps), do: :miss

  defp check_idempotency_key(auth, key, client_id, client_version, steps) do
    case Map.fetch(auth.idempotency_keys, key) do
      :error ->
        :miss

      {:ok, {accepted_version, ^client_id, ^client_version, recorded_fp}} ->
        if fingerprint_steps(steps) == {:ok, recorded_fp} do
          {:replay, accepted_version}
        else
          :conflict
        end

      {:ok, _different_entry} ->
        :conflict
    end
  end

  defp record_idempotency_key(auth, nil, _client_id, _base_version, _steps, _accepted_version) do
    auth
  end

  defp record_idempotency_key(auth, key, client_id, base_version, steps, accepted_version) do
    fingerprint =
      case fingerprint_steps(steps) do
        {:ok, fp} -> fp
        :error -> hash_canonical_payload(steps)
      end

    entry = {accepted_version, client_id, base_version, fingerprint}
    keys = Map.put(auth.idempotency_keys, key, entry)
    order = queue_append(auth.idempotency_order, [key], 1)

    {keys, order} = evict_idempotency_keys(keys, order, auth.max_idempotency_keys)
    %{auth | idempotency_keys: keys, idempotency_order: order}
  end

  defp evict_idempotency_keys(keys, order, nil), do: {keys, order}

  defp evict_idempotency_keys(keys, order, max_keys) when map_size(keys) <= max_keys do
    {keys, order}
  end

  defp evict_idempotency_keys(keys, order, max_keys) do
    {oldest_key, next_order} = queue_pop(order)
    evict_idempotency_keys(Map.delete(keys, oldest_key), next_order, max_keys)
  end

  defp canonicalize_steps([], acc), do: {:ok, Enum.reverse(acc)}

  defp canonicalize_steps([step | rest], acc) do
    case canonical_step(step) do
      {:ok, canonical} -> canonicalize_steps(rest, [canonical | acc])
      :error -> :error
    end
  end

  defp canonical_step(%{__struct__: mod} = step) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :to_json, 1) do
      {:ok, mod.to_json(step)}
    else
      {:ok, step}
    end
  rescue
    _ -> :error
  end

  defp canonical_step(step) when is_map(step), do: {:ok, step}
  defp canonical_step(_other), do: :error

  defp hash_canonical_payload(canonical) do
    bin = :erlang.term_to_binary(canonical, [:deterministic])

    if byte_size(bin) <= @fingerprint_inline_bytes do
      bin
    else
      {:digest, byte_size(bin), :erlang.md5(bin), :erlang.phash2(bin, 4_294_967_296)}
    end
  end

  defp queue_pop({[head | rest], flen, rear, rlen}) do
    {head, {rest, flen - 1, rear, rlen}}
  end

  defp queue_pop({[], 0, rear, rlen}) when rlen > 0 do
    [head | rest] = Enum.reverse(rear)
    {head, {rest, rlen - 1, [], 0}}
  end

  defp trim_and_append(old_steps_q, old_ids_q, old_count, new_steps, client_id, batch_len, nil) do
    {
      queue_append(old_steps_q, new_steps, batch_len),
      queue_append_repeated(old_ids_q, client_id, batch_len),
      old_count + batch_len
    }
  end

  defp trim_and_append(
         old_steps_q,
         old_ids_q,
         old_count,
         new_steps,
         client_id,
         batch_len,
         max_history
       ) do
    total_count = old_count + batch_len
    keep = max(max_history, batch_len)

    if total_count <= keep do
      {
        queue_append(old_steps_q, new_steps, batch_len),
        queue_append_repeated(old_ids_q, client_id, batch_len),
        total_count
      }
    else
      drop = total_count - keep

      if drop == old_count do
        {
          queue_append(@empty_queue, new_steps, batch_len),
          queue_append_repeated(@empty_queue, client_id, batch_len),
          keep
        }
      else
        {
          old_steps_q |> queue_drop(drop) |> queue_append(new_steps, batch_len),
          old_ids_q |> queue_drop(drop) |> queue_append_repeated(client_id, batch_len),
          keep
        }
      end
    end
  end

  defp queue_append({front, flen, rear, rlen}, items, count) do
    {front, flen, Enum.reverse(items, rear), rlen + count}
  end

  defp queue_append_repeated({front, flen, rear, rlen}, val, count) do
    {front, flen, prepend_repeated(rear, val, count), rlen + count}
  end

  defp prepend_repeated(rear, _val, 0), do: rear
  defp prepend_repeated(rear, val, n), do: prepend_repeated([val | rear], val, n - 1)

  defp queue_drop(queue, 0), do: queue

  defp queue_drop({_front, flen, _rear, rlen}, drop) when drop >= flen + rlen do
    @empty_queue
  end

  defp queue_drop({front, flen, rear, rlen}, drop) when drop < flen do
    {Enum.drop(front, drop), flen - drop, rear, rlen}
  end

  defp queue_drop({_front, flen, rear, rlen}, flen) do
    {[], 0, rear, rlen}
  end

  defp queue_drop({_front, flen, rear, rlen}, drop) do
    rem_drop = drop - flen
    {rear |> Enum.reverse() |> Enum.drop(rem_drop), rlen - rem_drop, [], 0}
  end

  defp queue_take_last(_queue, 0), do: []

  defp queue_take_last({_front, _flen, rear, rlen}, take_count) when take_count <= rlen do
    rear |> Enum.take(take_count) |> Enum.reverse()
  end

  defp queue_take_last({front, flen, rear, rlen}, take_count) do
    from_front = take_count - rlen
    drop = max(0, flen - from_front)
    Enum.drop(front, drop) ++ Enum.reverse(rear)
  end

  defp apply_steps(doc, []), do: {:ok, doc}

  defp apply_steps(doc, [step | rest]) do
    result = Step.apply(step, doc)

    if result.doc do
      apply_steps(result.doc, rest)
    else
      {:error, result.failed}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end
end

defimpl Inspect, for: ProsemirrorEx.Authority do
  import Inspect.Algebra

  alias ProsemirrorEx.Authority

  def inspect(auth, opts) do
    concat([
      "#ProsemirrorEx.Authority<version: ",
      to_doc(Authority.version(auth), opts),
      ", steps: ",
      to_doc(Authority.steps_count(auth), opts),
      ", max_history: ",
      to_doc(Authority.max_history(auth), opts),
      ">"
    ])
  end
end
