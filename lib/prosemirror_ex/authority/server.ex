defmodule ProsemirrorEx.Authority.Server do
  @moduledoc """
  GenServer wrapper around `ProsemirrorEx.Authority`.

  Handles JSON serialization/deserialization at the boundary so callers
  work with plain maps. Suitable for integration with Phoenix channels,
  LiveView, or any Elixir web framework.

  Supports process subscriptions for new-step notifications, pluggable
  broadcasters (`ProsemirrorEx.Authority.Broadcaster`), persistence stores
  (`ProsemirrorEx.Authority.Store`), atomic catch-up on version mismatch,
  authorization and DoS guardrails, server-initiated atomic transforms,
  optional `:telemetry` instrumentation, and idle-timeout / hibernation
  lifecycle management.

  ## Supervision

  `child_spec/1` uses `restart: :transient` by default and derives the child
  `:id` from `:id`, then `:name`, falling back to `ProsemirrorEx.Authority.Server`,
  so multiple named document servers can be supervised under the same supervisor.
  """

  use GenServer

  require Logger

  alias ProsemirrorEx.{Authority, Telemetry}
  alias ProsemirrorEx.Model.{Node, Schema}
  alias ProsemirrorEx.Transform
  alias ProsemirrorEx.Transform.{Mapping, Step}

  @type transform_context :: %{
          version: non_neg_integer(),
          schema: Schema.t(),
          mapping_since: (integer() ->
                            {:ok, Mapping.t()} | {:error, :invalid_version | :history_unavailable})
        }

  @type transform_result ::
          Transform.transform_like()
          | {:ok, Transform.transform_like()}
          | {:ok, Transform.transform_like(), term()}
          | {:error, term()}

  @type transform_fun ::
          (Node.t() -> transform_result())
          | (Node.t(), transform_context() -> transform_result())

  @default_max_id_bytes 256

  @gen_server_opts [:name, :timeout, :debug, :spawn_opt, :hibernate_after]

  @server_opts [
    :schema,
    :doc,
    :doc_json,
    :version,
    :max_history,
    :max_idempotency_keys,
    :steps,
    :step_client_ids,
    :broadcaster,
    :store,
    :hydrate,
    :snapshot_every,
    :crash_on_store_error,
    :catch_up_on_mismatch,
    :before_receive,
    :max_steps_per_batch,
    :max_step_bytes,
    :max_id_bytes,
    :max_depth,
    :idle_timeout,
    :idle_with_subscribers,
    :id,
    :restart
  ]

  @start_opts @server_opts ++ @gen_server_opts

  @doc """
  Build a child specification for supervising an `Authority.Server`.

  Uses `:id`, then `:name`, then `__MODULE__` as the child `:id`, and defaults
  `:restart` to `:transient`.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    id = Keyword.get(opts, :id) || Keyword.get(opts, :name) || __MODULE__
    restart = Keyword.get(opts, :restart, :transient)

    %{
      id: id,
      start: {__MODULE__, :start_link, [opts]},
      restart: restart
    }
  end

  @doc """
  Start a linked `Authority.Server` process.

  ## Options

  - `:schema` (required) - the ProseMirror `%Schema{}`
  - `:doc` (optional) - initial document `%Node{}` or JSON map
  - `:doc_json` (optional) - initial document as a JSON map (mutually exclusive with `:doc`)
  - `:version` (optional) - initial non-negative integer version (default `0`)
  - `:max_history` (optional) - max retained steps (see `Authority.new/3`)
  - `:max_idempotency_keys` (optional) - max retained idempotency keys in the bounded FIFO
    deduplication cache (default `1_000`, or `nil` for unlimited; see `Authority.new/3`)
  - `:steps` (optional) - retained `Step` structs or step JSON maps for warm hydration
  - `:step_client_ids` (optional) - client IDs matching `:steps` for warm hydration
  - `:broadcaster` (optional) - `module` or `{module, opts}` implementing `Authority.Broadcaster`
  - `:store` (optional) - `module` or `{module, opts}` implementing `Authority.Store`
  - `:hydrate` (optional) - `:sync` (default) or `:async`. When `:async`, `init/1`
    returns `{:ok, state, {:continue, :hydrate}}` so supervisors (e.g. `DynamicSupervisor`)
    do not block on `Store.load/1` or document decoding during cold start. If async
    hydration fails, the server stops gracefully with `{:shutdown, {:hydration_failed, reason}}`
    so `restart: :transient` does not tight-loop its supervisor.
  - `:snapshot_every` (optional) - positive integer or `nil` (default `nil`). When set to `n`,
    calls `Store.save_snapshot/3` every `n` accepted steps and on graceful idle, normal, or
    supervisor shutdown when unsnapshotted steps exist (enables `:trap_exit` so `terminate/2`
    runs on supervisor `:shutdown`).
  - `:crash_on_store_error` (optional) - boolean (default `false`). When `true`, unexpected
    exceptions, exits, or invalid returns from `Store.append_steps/4` or `Store.append_steps/5`
    stop the server with `{:store_error, detail}` so the supervisor can rehydrate from durable
    truth rather than risking memory/DB split-brain. Explicit `{:error, :stale_authority}` always
    stops the server gracefully with `{:shutdown, {:stale_authority, version}}`.
  - `:catch_up_on_mismatch` (optional) - boolean (default `false`); when `true`, stale in-window
    versions return `{:error, {:version_mismatch, %{version, steps, client_ids}}}`
  - `:before_receive` (optional) - `fun/1`, `fun/2`, or `{mod, fun, args}` hook run after
    guardrails and before idempotency checks / decoding
  - `:max_steps_per_batch` (optional) - non-negative integer batch limit
  - `:max_step_bytes` (optional) - positive integer per-step JSON byte limit
  - `:max_id_bytes` (optional) - positive integer or `nil` (default `256`) byte limit for
    `client_id` and `:idempotency_key` values (checks `byte_size/1` for binaries,
    `Atom.to_string/1` byte size for atoms, and ETF byte size for non-binary terms; integers
    are allowed)
  - `:max_depth` (optional) - positive integer, `:infinity`, or `nil` (default `128`) maximum
    JSON nesting depth enforced when decoding initial documents, store snapshots, and steps
  - `:idle_timeout` (optional) - positive integer milliseconds before exiting `:normal` on inactivity
  - `:idle_with_subscribers` (optional) - boolean (default `false`). When `false`, the idle timer
    is paused while live process subscribers remain attached (allowing `:hibernate_after` to
    hibernate without periodic wakeups) and re-armed once all subscribers disconnect.
  - `:hibernate_after` (optional) - non-negative integer milliseconds forwarded to `GenServer.start_link/3`
  - `:name`, `:timeout`, `:debug`, `:spawn_opt` (optional) - standard `GenServer` start options
  - `:id` (optional) - child spec ID when supervised
  - `:restart` (optional) - child spec restart strategy (default `:transient`)
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    with {:ok, init_opts, gen_opts} <- prepare_start_opts(opts) do
      GenServer.start_link(__MODULE__, init_opts, gen_opts)
    end
  end

  @doc """
  Start an unlinked `Authority.Server` process.

  Accepts the same options as `start_link/1`.
  """
  @spec start(keyword()) :: GenServer.on_start()
  def start(opts) do
    with {:ok, init_opts, gen_opts} <- prepare_start_opts(opts) do
      GenServer.start(__MODULE__, init_opts, gen_opts)
    end
  end

  defp prepare_start_opts(opts) do
    with {:ok, validated} <- validate_keyword_opts(opts, @start_opts),
         {gen_opts, init_opts} = Keyword.split(validated, @gen_server_opts),
         :ok <-
           validate_non_neg_int_or_nil(Keyword.get(gen_opts, :hibernate_after), :hibernate_after),
         {:ok, _schema} <- fetch_schema(init_opts),
         {:ok, _cfg} <- parse_server_opts(init_opts),
         :ok <- validate_doc_option_exclusivity(init_opts) do
      clean_gen_opts = Enum.reject(gen_opts, fn {_k, v} -> is_nil(v) end)
      {:ok, init_opts, clean_gen_opts}
    end
  end

  defp validate_keyword_opts(opts, allowed) do
    if Keyword.keyword?(opts) do
      case Keyword.validate(opts, allowed) do
        {:ok, validated} -> {:ok, validated}
        {:error, unknown} -> {:error, {:unknown_options, unknown}}
      end
    else
      {:error, {:invalid_option, :opts}}
    end
  end

  defp validate_doc_option_exclusivity(opts) do
    if Keyword.get(opts, :doc) != nil and Keyword.get(opts, :doc_json) != nil do
      {:error, {:invalid_option, "Pass either :doc or :doc_json, not both"}}
    else
      :ok
    end
  end

  @doc """
  Submit steps from a client.

  `steps_json` is a list of step JSON maps (as would arrive from a client).
  Batch/byte/ID guardrails run first, followed by `:before_receive` hooks,
  idempotency deduplication, and version checks before deserializing new steps;
  valid steps are then deserialized, applied, persisted (if `:store` is
  configured), and broadcast.

  ## Options

  - `:idempotency_key` — optional deduplication key for safe retries. Retrying
    an already-accepted batch with the same `client_id`, `version`, and step
    payload returns `{:ok, original_accepted_version}` without duplicating steps,
    advancing the version, re-persisting to `:store`, or broadcasting. Reusing a
    recorded key with a different `client_id`, `version`, or step payload returns
    `{:error, :idempotency_conflict}`.
  - `:timeout` — optional `GenServer.call/3` timeout in milliseconds or `:infinity`
    (default `5_000`).
  """
  @spec receive_steps(GenServer.server(), term(), integer(), [map()], keyword()) ::
          {:ok, non_neg_integer()}
          | {:error,
             :invalid_version
             | :invalid_client_id
             | :invalid_idempotency_key
             | :version_mismatch
             | :history_unavailable
             | :batch_too_large
             | :step_too_large
             | :idempotency_conflict
             | :stale_authority
             | {:version_mismatch, map()}
             | {:store_failed, term()}
             | {:invalid_step, term()}
             | {:step_failed, term()}
             | {:unknown_options, [atom()]}
             | term()}
  def receive_steps(server, client_id, version, steps_json, opts \\ []) when is_list(opts) do
    case validate_keyword_opts(opts, [:idempotency_key, :timeout]) do
      {:ok, validated} ->
        {timeout, call_opts} = Keyword.pop(validated, :timeout, 5_000)

        GenServer.call(
          server,
          {:receive_steps, client_id, version, steps_json, call_opts},
          timeout
        )

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Atomically apply a server-side transform against the current canonical document.

  `fun` may be:
  - A 1-arity function `fun.(current_doc)` receiving the current `%Node{}`
  - A 2-arity function `fun.(current_doc, ctx)` receiving the current `%Node{}` and
    an atomic context map:

        %{
          version: non_neg_integer(),
          schema: Schema.t(),
          mapping_since: (integer() -> {:ok, Mapping.t()} | {:error, :invalid_version | :history_unavailable})
        }

  `fun` may return:
  - A `%Transform{}` (or transform-like map) -> returns `{:ok, new_version}`
  - `{:ok, tr}` -> returns `{:ok, new_version}`
  - `{:ok, tr, result_meta}` -> returns `{:ok, new_version, result_meta}`
  - `{:error, reason}` -> returns `{:error, reason}` without modifying state

  Empty transforms succeed without bumping the version or broadcasting.

  ## Options

  - `:idempotency_key` — optional deduplication key for safe retries. Retrying
    an already-accepted transform with the same `client_id` and key returns
    `{:ok, original_accepted_version}` (or `{:ok, original_accepted_version, result_meta}`
    when metadata was returned) without re-invoking `fun`, persisting, or
    broadcasting. Reusing a recorded key with a different `client_id` (or a key
    recorded by `receive_steps/5`) returns `{:error, :idempotency_conflict}`.
  - `:timeout` — optional `GenServer.call/3` timeout in milliseconds or `:infinity`
    (default `5_000`).
  """
  @spec transform(GenServer.server(), term(), transform_fun(), keyword()) ::
          {:ok, non_neg_integer()} | {:ok, non_neg_integer(), term()} | {:error, term()}
  def transform(server, client_id, fun, opts \\ []) when is_list(opts) do
    case validate_keyword_opts(opts, [:idempotency_key, :timeout]) do
      {:ok, validated} ->
        {timeout, call_opts} = Keyword.pop(validated, :timeout, 5_000)
        GenServer.call(server, {:transform, client_id, fun, call_opts}, timeout)

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Get the current document as JSON and the current version.

  Returns `{doc_json, version}`.

  ## Options

  - `:timeout` — optional `GenServer.call/3` timeout in milliseconds or `:infinity`
    (default `5_000`).
  """
  @spec get_doc(GenServer.server(), keyword()) ::
          {map(), non_neg_integer()}
          | {:error, {:unknown_options, [atom()]} | {:invalid_option, atom()}}
  def get_doc(server, opts \\ []) when is_list(opts) do
    case validate_keyword_opts(opts, [:timeout]) do
      {:ok, validated} ->
        timeout = Keyword.get(validated, :timeout, 5_000)
        GenServer.call(server, :get_doc, timeout)

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Get the current canonical document as a `%ProsemirrorEx.Model.Node{}` and the
  current version directly without JSON serialization overhead.

  Returns `{doc, version}`.

  ## Options

  - `:timeout` — optional `GenServer.call/3` timeout in milliseconds or `:infinity`
    (default `5_000`).
  """
  @spec get_doc_node(GenServer.server(), keyword()) ::
          {Node.t(), non_neg_integer()}
          | {:error, {:unknown_options, [atom()]} | {:invalid_option, atom()}}
  def get_doc_node(server, opts \\ []) when is_list(opts) do
    case validate_keyword_opts(opts, [:timeout]) do
      {:ok, validated} ->
        timeout = Keyword.get(validated, :timeout, 5_000)
        GenServer.call(server, :get_doc_node, timeout)

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Get the current authority version.

  ## Options

  - `:timeout` — optional `GenServer.call/3` timeout in milliseconds or `:infinity`
    (default `5_000`).
  """
  @spec get_version(GenServer.server(), keyword()) ::
          non_neg_integer()
          | {:error, {:unknown_options, [atom()]} | {:invalid_option, atom()}}
  def get_version(server, opts \\ []) when is_list(opts) do
    case validate_keyword_opts(opts, [:timeout]) do
      {:ok, validated} ->
        timeout = Keyword.get(validated, :timeout, 5_000)
        GenServer.call(server, :get_version, timeout)

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Get the oldest version still available in step history.

  ## Options

  - `:timeout` — optional `GenServer.call/3` timeout in milliseconds or `:infinity`
    (default `5_000`).
  """
  @spec first_version(GenServer.server(), keyword()) ::
          non_neg_integer()
          | {:error, {:unknown_options, [atom()]} | {:invalid_option, atom()}}
  def first_version(server, opts \\ []) when is_list(opts) do
    case validate_keyword_opts(opts, [:timeout]) do
      {:ok, validated} ->
        timeout = Keyword.get(validated, :timeout, 5_000)
        GenServer.call(server, :first_version, timeout)

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Get all steps since the given version as JSON maps.

  Returns `{:ok, steps_json, client_ids}` or `{:error, reason}`
  (`:invalid_version`, `:history_unavailable`, or `{:unknown_options, unknown}`).

  ## Options

  - `:timeout` — optional `GenServer.call/3` timeout in milliseconds or `:infinity`
    (default `5_000`).
  """
  @spec steps_since(GenServer.server(), integer(), keyword()) ::
          {:ok, [map()], [term()]}
          | {:error,
             :invalid_version
             | :history_unavailable
             | {:unknown_options, [atom()]}
             | {:invalid_option, atom()}}
  def steps_since(server, version, opts \\ []) when is_list(opts) do
    case validate_keyword_opts(opts, [:timeout]) do
      {:ok, validated} ->
        timeout = Keyword.get(validated, :timeout, 5_000)
        GenServer.call(server, {:steps_since, version}, timeout)

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Build a `ProsemirrorEx.Transform.Mapping` composing all step maps from `since`
  to the current version.

  Returns `{:ok, mapping}` or `{:error, reason}` (`:invalid_version`,
  `:history_unavailable`, or `{:unknown_options, unknown}`).

  ## Options

  - `:timeout` — optional `GenServer.call/3` timeout in milliseconds or `:infinity`
    (default `5_000`).
  """
  @spec mapping_since(GenServer.server(), integer(), keyword()) ::
          {:ok, Mapping.t()}
          | {:error,
             :invalid_version
             | :history_unavailable
             | {:unknown_options, [atom()]}
             | {:invalid_option, atom()}}
  def mapping_since(server, since, opts \\ []) when is_list(opts) do
    case validate_keyword_opts(opts, [:timeout]) do
      {:ok, validated} ->
        timeout = Keyword.get(validated, :timeout, 5_000)
        GenServer.call(server, {:mapping_since, since}, timeout)

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Rebase unconfirmed client steps created at `since` onto the authority's current
  version using operational transformation mirror mapping.

  `steps_or_json` may contain `Step` structs, JSON step maps (decoded with the
  authority's schema and `:max_depth`), or a mix of both.

  Returns `{:ok, rebased_steps}` or `{:error, reason}` (`:invalid_version`,
  `:history_unavailable`, `{:invalid_step, msg}`, or `{:unknown_options, unknown}`).

  ## Options

  - `:timeout` — optional `GenServer.call/3` timeout in milliseconds or `:infinity`
    (default `5_000`).
  """
  @spec rebase_steps(GenServer.server(), integer(), [Step.step() | map()], keyword()) ::
          {:ok, [Step.step()]} | {:error, term()}
  def rebase_steps(server, since, steps_or_json, opts \\ []) when is_list(opts) do
    case validate_keyword_opts(opts, [:timeout]) do
      {:ok, validated} ->
        timeout = Keyword.get(validated, :timeout, 5_000)
        GenServer.call(server, {:rebase_steps, since, steps_or_json}, timeout)

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Return a deterministic fingerprint string identifying the authority's schema.

  Delegates to `ProsemirrorEx.Model.Schema.fingerprint/1`.

  ## Options

  - `:timeout` — optional `GenServer.call/3` timeout in milliseconds or `:infinity`
    (default `5_000`).
  """
  @spec schema_fingerprint(GenServer.server(), keyword()) ::
          String.t()
          | {:error, {:unknown_options, [atom()]} | {:invalid_option, atom()}}
  def schema_fingerprint(server, opts \\ []) when is_list(opts) do
    case validate_keyword_opts(opts, [:timeout]) do
      {:ok, validated} ->
        timeout = Keyword.get(validated, :timeout, 5_000)
        GenServer.call(server, :schema_fingerprint, timeout)

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Subscribe the calling (or given) process to authority updates.

  The subscriber receives `{:authority_update, payload}` messages whenever
  new steps are accepted. The subscription is removed automatically when the
  subscriber exits. Returns `{:error, :invalid_subscriber}` if `subscriber`
  is not a PID.
  """
  @spec subscribe(GenServer.server(), pid() | term()) :: :ok | {:error, :invalid_subscriber}
  def subscribe(server, subscriber \\ self()) do
    GenServer.call(server, {:subscribe, subscriber})
  end

  @doc """
  Unsubscribe a process from authority updates.
  """
  @spec unsubscribe(GenServer.server(), pid() | term()) :: :ok
  def unsubscribe(server, subscriber \\ self()) do
    GenServer.call(server, {:unsubscribe, subscriber})
  end

  # ── Callbacks ──────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    case init_server(opts) do
      {:ok, state} ->
        maybe_trap_exit(state)
        {:ok, state}

      {:ok, state, {:continue, :hydrate}} ->
        maybe_trap_exit(state)
        {:ok, state, {:continue, :hydrate}}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  defp maybe_trap_exit(%{store: store, snapshot_every: snapshot_every})
       when not is_nil(store) and not is_nil(snapshot_every) do
    Process.flag(:trap_exit, true)
    :ok
  end

  defp maybe_trap_exit(_state), do: :ok

  @impl true
  def handle_continue(:hydrate, %{pending_hydration: {schema, opts, cfg}} = state) do
    case init_authority(schema, state.store, opts, cfg) do
      {:ok, auth} ->
        hydrated_state = %{state | auth: auth, pending_hydration: nil}
        {:noreply, schedule_idle_timeout(hydrated_state)}

      {:error, reason} ->
        {:stop, {:shutdown, {:hydration_failed, reason}}, state}
    end
  end

  @impl true
  def handle_call({:receive_steps, client_id, version, steps_json}, from, state) do
    handle_call({:receive_steps, client_id, version, steps_json, []}, from, state)
  end

  def handle_call({:receive_steps, client_id, version, steps_json, opts}, _from, state) do
    state = schedule_idle_timeout(state)

    Telemetry.span(
      [:prosemirror_ex, :authority_server, :receive_steps],
      %{client_id: client_id, version: version},
      fn -> handle_receive_steps(state, client_id, version, steps_json, opts) end
    )
  end

  def handle_call({:transform, client_id, fun, opts}, _from, state) do
    state = schedule_idle_timeout(state)

    Telemetry.span(
      [:prosemirror_ex, :authority_server, :transform],
      %{client_id: client_id},
      fn -> handle_transform(state, client_id, fun, opts) end
    )
  end

  def handle_call(:get_doc, _from, state) do
    state = schedule_idle_timeout(state)
    current_version = Authority.version(state.auth)

    Telemetry.span(
      [:prosemirror_ex, :authority_server, :get_doc],
      %{version: current_version},
      fn ->
        {doc_json, next_state} = get_or_compute_doc_json(state)
        next_version = Authority.version(next_state.auth)

        {{:reply, {doc_json, next_version}, next_state}, %{status: :ok, version: next_version}}
      end
    )
  end

  def handle_call(:get_doc_node, _from, state) do
    state = schedule_idle_timeout(state)
    {:reply, {Authority.doc(state.auth), Authority.version(state.auth)}, state}
  end

  def handle_call(:get_version, _from, state) do
    state = schedule_idle_timeout(state)
    {:reply, Authority.version(state.auth), state}
  end

  def handle_call(:first_version, _from, state) do
    state = schedule_idle_timeout(state)
    {:reply, Authority.first_version(state.auth), state}
  end

  def handle_call({:steps_since, version}, _from, state) do
    state = schedule_idle_timeout(state)

    Telemetry.span(
      [:prosemirror_ex, :authority_server, :steps_since],
      %{since: version},
      fn -> handle_steps_since(state, version) end
    )
  end

  def handle_call({:mapping_since, since}, _from, state) do
    state = schedule_idle_timeout(state)
    {:reply, Authority.mapping_since(state.auth, since), state}
  end

  def handle_call({:rebase_steps, since, steps_or_json}, _from, state) do
    state = schedule_idle_timeout(state)
    {:reply, handle_rebase_steps(state, since, steps_or_json), state}
  end

  def handle_call(:schema_fingerprint, _from, state) do
    state = schedule_idle_timeout(state)
    {:reply, Schema.fingerprint(Authority.schema(state.auth)), state}
  end

  def handle_call({:subscribe, pid}, _from, state) when is_pid(pid) do
    state =
      case Map.fetch(state.subscribers, pid) do
        {:ok, _ref} ->
          state

        :error ->
          ref = Process.monitor(pid)
          %{state | subscribers: Map.put(state.subscribers, pid, ref)}
      end

    {:reply, :ok, schedule_idle_timeout(state)}
  end

  def handle_call({:subscribe, _non_pid}, _from, state) do
    state = schedule_idle_timeout(state)
    {:reply, {:error, :invalid_subscriber}, state}
  end

  def handle_call({:unsubscribe, pid}, _from, state) do
    state =
      case Map.pop(state.subscribers, pid) do
        {nil, _} ->
          state

        {ref, subscribers} ->
          Process.demonitor(ref, [:flush])
          %{state | subscribers: subscribers}
      end

    {:reply, :ok, schedule_idle_timeout(state)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case Map.fetch(state.subscribers, pid) do
      {:ok, ^ref} ->
        next_state = %{state | subscribers: Map.delete(state.subscribers, pid)}
        {:noreply, schedule_idle_timeout(next_state)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:idle_timeout, token}, %{idle_token: token} = state) when not is_nil(token) do
    has_queued? = Process.info(self(), :message_queue_len) != {:message_queue_len, 0}
    has_live_subscribers? = not state.idle_with_subscribers and map_size(state.subscribers) > 0

    if has_queued? or has_live_subscribers? do
      {:noreply, schedule_idle_timeout(state)}
    else
      {:stop, :normal, state}
    end
  end

  def handle_info({:EXIT, _pid, :normal}, state) do
    {:noreply, state}
  end

  def handle_info({:EXIT, _pid, reason}, state) do
    {:stop, reason, state}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @impl true
  def format_status(%{state: state} = status) when is_map(state) do
    %{status | state: summarize_state(state)}
  end

  def format_status(status), do: status

  defp summarize_state(state) do
    auth = Map.get(state, :auth)

    {version, first_version, steps_count, max_history} =
      if Authority.authority?(auth) do
        {
          Authority.version(auth),
          Authority.first_version(auth),
          Authority.steps_count(auth),
          Authority.max_history(auth)
        }
      else
        {nil, nil, 0, nil}
      end

    %{
      version: version,
      first_version: first_version,
      steps_count: steps_count,
      max_history: max_history,
      subscriber_count: state |> Map.get(:subscribers, %{}) |> map_size(),
      store: extract_module_name(Map.get(state, :store)),
      broadcaster: extract_module_name(Map.get(state, :broadcaster)),
      hydrating: Map.get(state, :pending_hydration) != nil,
      snapshot_every: Map.get(state, :snapshot_every),
      steps_since_snapshot: Map.get(state, :steps_since_snapshot, 0)
    }
  end

  defp extract_module_name({mod, _state}), do: mod
  defp extract_module_name({mod, _state, _flag}), do: mod
  defp extract_module_name({mod, _state, _flag, _arity}), do: mod
  defp extract_module_name(_), do: nil

  @impl true
  def terminate(reason, state) do
    if graceful_shutdown_reason?(reason) and
         state.snapshot_every != nil and
         state.store != nil and
         state.auth != nil and
         state.steps_since_snapshot > 0 do
      {doc_json, _next_state} = get_or_compute_doc_json(state)
      safe_save_snapshot(state.store, Authority.version(state.auth), doc_json)
    end

    :ok
  end

  defp graceful_shutdown_reason?(:normal), do: true
  defp graceful_shutdown_reason?(:shutdown), do: true
  defp graceful_shutdown_reason?({:shutdown, {:stale_authority, _}}), do: false
  defp graceful_shutdown_reason?({:shutdown, {:hydration_failed, _}}), do: false
  defp graceful_shutdown_reason?({:shutdown, _}), do: true
  defp graceful_shutdown_reason?(_), do: false

  # ── Init & Hydration ──────────────────────────────────────────────────

  defp init_server(opts) do
    with {:ok, opts} <- validate_keyword_opts(opts, @start_opts),
         {:ok, schema} <- fetch_schema(opts),
         {:ok, cfg} <- parse_server_opts(opts),
         {:ok, broadcaster} <- init_broadcaster(Keyword.get(opts, :broadcaster)),
         {:ok, store} <- init_store(Keyword.get(opts, :store)) do
      base_state = %{
        auth: nil,
        pending_hydration: nil,
        doc_json_cache: nil,
        transform_meta_cache: %{},
        subscribers: %{},
        broadcaster: broadcaster,
        store: store,
        snapshot_every: cfg.snapshot_every,
        steps_since_snapshot: 0,
        crash_on_store_error: cfg.crash_on_store_error,
        catch_up_on_mismatch: cfg.catch_up_on_mismatch,
        idle_timeout: cfg.idle_timeout,
        idle_with_subscribers: cfg.idle_with_subscribers,
        idle_timer: nil,
        idle_token: nil,
        before_receive: cfg.before_receive,
        max_steps_per_batch: cfg.max_steps_per_batch,
        max_step_bytes: cfg.max_step_bytes,
        max_id_bytes: cfg.max_id_bytes,
        max_depth: cfg.max_depth,
        max_idempotency_keys: cfg.max_idempotency_keys
      }

      case cfg.hydrate do
        :sync ->
          with {:ok, auth} <- init_authority(schema, store, opts, cfg) do
            {:ok, schedule_idle_timeout(%{base_state | auth: auth})}
          end

        :async ->
          {:ok, %{base_state | pending_hydration: {schema, opts, cfg}}, {:continue, :hydrate}}
      end
    end
  end

  defp fetch_schema(opts) do
    case Keyword.fetch(opts, :schema) do
      {:ok, %Schema{} = schema} -> {:ok, schema}
      {:ok, other} -> {:error, {:invalid_schema, other}}
      :error -> {:error, {:missing_option, :schema}}
    end
  end

  defp parse_server_opts(opts) do
    cfg = %{
      catch_up_on_mismatch: Keyword.get(opts, :catch_up_on_mismatch, false),
      idle_timeout: Keyword.get(opts, :idle_timeout),
      idle_with_subscribers: Keyword.get(opts, :idle_with_subscribers, false),
      hydrate: Keyword.get(opts, :hydrate, :sync),
      snapshot_every: Keyword.get(opts, :snapshot_every),
      crash_on_store_error: Keyword.get(opts, :crash_on_store_error, false),
      before_receive: Keyword.get(opts, :before_receive),
      max_steps_per_batch: Keyword.get(opts, :max_steps_per_batch),
      max_step_bytes: Keyword.get(opts, :max_step_bytes),
      max_id_bytes: Keyword.get(opts, :max_id_bytes, @default_max_id_bytes),
      max_depth: Keyword.get(opts, :max_depth, Node.default_max_depth()),
      max_history: Keyword.get(opts, :max_history),
      max_idempotency_keys:
        Keyword.get(opts, :max_idempotency_keys, Authority.default_max_idempotency_keys()),
      version: Keyword.get(opts, :version, 0)
    }

    validate_server_cfg(cfg)
  end

  defp validate_server_cfg(cfg) do
    with :ok <- validate_bool(cfg.catch_up_on_mismatch, :catch_up_on_mismatch),
         :ok <- validate_pos_int_or_nil(cfg.idle_timeout, :idle_timeout),
         :ok <- validate_bool(cfg.idle_with_subscribers, :idle_with_subscribers),
         :ok <- validate_hydrate(cfg.hydrate),
         :ok <- validate_pos_int_or_nil(cfg.snapshot_every, :snapshot_every),
         :ok <- validate_bool(cfg.crash_on_store_error, :crash_on_store_error),
         :ok <- validate_before_receive(cfg.before_receive),
         :ok <- validate_non_neg_int_or_nil(cfg.max_steps_per_batch, :max_steps_per_batch),
         :ok <- validate_pos_int_or_nil(cfg.max_step_bytes, :max_step_bytes),
         :ok <- validate_pos_int_or_nil(cfg.max_id_bytes, :max_id_bytes),
         :ok <- validate_max_depth(cfg.max_depth),
         :ok <- validate_pos_int_or_nil(cfg.max_history, :max_history),
         :ok <- validate_pos_int_or_nil(cfg.max_idempotency_keys, :max_idempotency_keys),
         :ok <- validate_non_neg_int(cfg.version, :version) do
      {:ok, cfg}
    end
  end

  defp validate_max_depth(nil), do: :ok
  defp validate_max_depth(:infinity), do: :ok
  defp validate_max_depth(val) when is_integer(val) and val > 0, do: :ok
  defp validate_max_depth(_val), do: {:error, {:invalid_option, :max_depth}}

  defp validate_hydrate(val) when val in [:sync, :async], do: :ok
  defp validate_hydrate(_val), do: {:error, {:invalid_option, :hydrate}}

  defp validate_bool(val, _key) when is_boolean(val), do: :ok
  defp validate_bool(_val, key), do: {:error, {:invalid_option, key}}

  defp validate_pos_int_or_nil(nil, _key), do: :ok
  defp validate_pos_int_or_nil(val, _key) when is_integer(val) and val > 0, do: :ok
  defp validate_pos_int_or_nil(_val, key), do: {:error, {:invalid_option, key}}

  defp validate_non_neg_int_or_nil(nil, _key), do: :ok
  defp validate_non_neg_int_or_nil(val, _key) when is_integer(val) and val >= 0, do: :ok
  defp validate_non_neg_int_or_nil(_val, key), do: {:error, {:invalid_option, key}}

  defp validate_non_neg_int(val, _key) when is_integer(val) and val >= 0, do: :ok
  defp validate_non_neg_int(_val, key), do: {:error, {:invalid_option, key}}

  defp validate_before_receive(nil), do: :ok
  defp validate_before_receive(f) when is_function(f, 1) or is_function(f, 2), do: :ok

  defp validate_before_receive({m, f, a}) when is_atom(m) and is_atom(f) and is_list(a), do: :ok
  defp validate_before_receive(_), do: {:error, {:invalid_option, :before_receive}}

  defp init_broadcaster(nil), do: {:ok, nil}
  defp init_broadcaster(mod) when is_atom(mod), do: init_broadcaster({mod, []})

  defp init_broadcaster({mod, b_opts}) when is_atom(mod) do
    case Code.ensure_loaded(mod) do
      {:module, loaded} -> call_broadcaster_init(loaded, b_opts)
      {:error, reason} -> {:error, {:invalid_broadcaster, {mod, reason}}}
    end
  end

  defp init_broadcaster(other), do: {:error, {:invalid_broadcaster, other}}

  defp call_broadcaster_init(mod, b_opts) do
    cond do
      function_exported?(mod, :init, 1) ->
        case mod.init(b_opts) do
          {:ok, b_state} -> {:ok, {mod, b_state}}
          {:error, _reason} = err -> err
          other -> {:error, {:invalid_broadcaster_init, other}}
        end

      function_exported?(mod, :broadcast, 2) ->
        {:ok, {mod, b_opts}}

      true ->
        {:error, {:invalid_broadcaster, mod}}
    end
  rescue
    e -> {:error, {:broadcaster_init_failed, Exception.message(e)}}
  catch
    kind, reason -> {:error, {:broadcaster_init_failed, {kind, reason}}}
  end

  defp init_store(nil), do: {:ok, nil}
  defp init_store(mod) when is_atom(mod), do: init_store({mod, []})

  defp init_store({mod, s_opts}) when is_atom(mod) do
    case Code.ensure_loaded(mod) do
      {:module, loaded} -> call_store_init(loaded, s_opts)
      {:error, reason} -> {:error, {:invalid_store, {mod, reason}}}
    end
  end

  defp init_store(other), do: {:error, {:invalid_store, other}}

  defp call_store_init(mod, s_opts) do
    has_snapshot? = function_exported?(mod, :save_snapshot, 3)

    case detect_store_append_arity(mod) do
      {:ok, append_arity} ->
        init_store_state(mod, s_opts, has_snapshot?, append_arity)

      :error ->
        {:error, {:invalid_store, mod}}
    end
  rescue
    e -> {:error, {:store_init_failed, Exception.message(e)}}
  catch
    kind, reason -> {:error, {:store_init_failed, {kind, reason}}}
  end

  defp detect_store_append_arity(mod) do
    cond do
      function_exported?(mod, :append_steps, 4) -> {:ok, 4}
      function_exported?(mod, :append_steps, 5) -> {:ok, 5}
      true -> :error
    end
  end

  defp init_store_state(mod, s_opts, has_snapshot?, append_arity) do
    cond do
      function_exported?(mod, :init, 1) ->
        case mod.init(s_opts) do
          {:ok, s_state} -> {:ok, {mod, s_state, has_snapshot?, append_arity}}
          {:error, _reason} = err -> err
          other -> {:error, {:invalid_store_init, other}}
        end

      function_exported?(mod, :load, 1) ->
        {:ok, {mod, s_opts, has_snapshot?, append_arity}}

      true ->
        {:error, {:invalid_store, mod}}
    end
  end

  defp init_authority(schema, nil, opts, cfg) do
    hydrate_from_opts(schema, opts, cfg)
  end

  defp init_authority(schema, {mod, s_state, _has_snapshot?, _append_arity}, opts, cfg) do
    case call_store_load(mod, s_state) do
      {:ok, nil} -> hydrate_from_opts(schema, opts, cfg)
      {:ok, saved} when is_map(saved) -> hydrate_from_store(schema, saved, opts, cfg)
      {:ok, other} -> {:error, {:invalid_store_load, other}}
      {:error, _reason} = err -> err
    end
  end

  defp call_store_load(mod, s_state) do
    case mod.load(s_state) do
      {:ok, _} = ok -> ok
      {:error, _} = err -> err
      other -> {:error, {:invalid_store_load, other}}
    end
  rescue
    e -> {:error, {:store_load_failed, Exception.message(e)}}
  catch
    kind, reason -> {:error, {:store_load_failed, {kind, reason}}}
  end

  defp hydrate_from_opts(schema, opts, cfg) do
    raw_steps = Keyword.get(opts, :steps, [])
    raw_ids = Keyword.get(opts, :step_client_ids)

    with {:ok, doc} <- resolve_initial_doc(schema, opts, cfg.max_depth),
         {:ok, steps} <- decode_history_steps(schema, raw_steps, cfg.max_depth) do
      build_authority_safe(schema, doc,
        version: cfg.version,
        max_history: cfg.max_history,
        max_idempotency_keys: cfg.max_idempotency_keys,
        steps: steps,
        step_client_ids: raw_ids
      )
    end
  end

  defp hydrate_from_store(schema, saved, opts, cfg) do
    raw_doc = fetch_any_key(saved, [:doc, "doc", :doc_json, "doc_json"])
    saved_version = fetch_any_key(saved, [:version, "version"], cfg.version)
    raw_steps = fetch_any_key(saved, [:steps, "steps"], [])

    raw_ids =
      fetch_any_key(saved, [:step_client_ids, "step_client_ids", :client_ids, "client_ids"], nil)

    raw_ids = if raw_steps == [] and raw_ids == nil, do: [], else: raw_ids

    with {:ok, doc} <- resolve_store_doc(schema, raw_doc, opts, cfg.max_depth),
         {:ok, steps} <- decode_history_steps(schema, raw_steps, cfg.max_depth) do
      {trimmed_steps, trimmed_ids} = trim_loaded_history(steps, raw_ids, cfg.max_history)

      build_authority_safe(schema, doc,
        version: saved_version,
        max_history: cfg.max_history,
        max_idempotency_keys: cfg.max_idempotency_keys,
        steps: trimmed_steps,
        step_client_ids: trimmed_ids
      )
    end
  end

  defp resolve_store_doc(schema, nil, opts, max_depth),
    do: resolve_initial_doc(schema, opts, max_depth)

  defp resolve_store_doc(_schema, %Node{} = doc, _opts, _max_depth), do: {:ok, doc}

  defp resolve_store_doc(schema, doc_json, _opts, max_depth)
       when is_map(doc_json) and not is_struct(doc_json) do
    Node.decode(schema, doc_json, max_depth: max_depth)
  end

  defp resolve_store_doc(_schema, other, _opts, _max_depth), do: {:error, {:invalid_doc, other}}

  defp trim_loaded_history(steps, ids, max_history)
       when is_integer(max_history) and is_list(steps) and is_list(ids) do
    if length(steps) == length(ids) and length(steps) > max_history do
      {Enum.take(steps, -max_history), Enum.take(ids, -max_history)}
    else
      {steps, ids}
    end
  end

  defp trim_loaded_history(steps, ids, _max_history), do: {steps, ids}

  defp decode_history_steps(schema, raw_steps, max_depth) do
    if proper_list?(raw_steps) do
      Enum.reduce_while(raw_steps, {:ok, []}, fn item, {:ok, acc} ->
        decode_history_step(schema, item, acc, max_depth)
      end)
      |> case do
        {:ok, rev} -> {:ok, Enum.reverse(rev)}
        err -> err
      end
    else
      {:error, :steps_must_be_a_list}
    end
  end

  defp decode_history_step(schema, item, acc, max_depth)
       when is_map(item) and not is_struct(item) do
    case Step.decode(schema, item, max_depth: max_depth) do
      {:ok, step} -> {:cont, {:ok, [step | acc]}}
      {:error, msg} -> {:halt, {:error, {:invalid_step, msg}}}
    end
  end

  defp decode_history_step(_schema, item, acc, _max_depth) do
    {:cont, {:ok, [item | acc]}}
  end

  defp build_authority_safe(schema, doc, auth_opts) do
    {:ok, Authority.new(schema, doc, auth_opts)}
  rescue
    e in ArgumentError -> {:error, {:invalid_authority_opts, Exception.message(e)}}
  end

  defp fetch_any_key(map, keys, default \\ nil) do
    Enum.find_value(keys, default, fn key ->
      case Map.fetch(map, key) do
        {:ok, val} -> val
        :error -> nil
      end
    end)
  end

  defp resolve_initial_doc(schema, opts, max_depth) do
    doc_opt = Keyword.get(opts, :doc)
    doc_json_opt = Keyword.get(opts, :doc_json)

    cond do
      doc_opt != nil and doc_json_opt != nil ->
        {:error, {:invalid_option, "Pass either :doc or :doc_json, not both"}}

      doc_json_opt != nil ->
        Node.decode(schema, doc_json_opt, max_depth: max_depth)

      is_map(doc_opt) and not is_struct(doc_opt) ->
        Node.decode(schema, doc_opt, max_depth: max_depth)

      true ->
        {:ok, doc_opt}
    end
  end

  # ── Handle Call Implementations ────────────────────────────────────────

  defp handle_receive_steps(state, client_id, version, steps_json, opts) do
    idempotency_key = Keyword.get(opts, :idempotency_key)

    with :ok <-
           validate_receive_guardrails(state, client_id, version, steps_json, idempotency_key),
         :ok <-
           run_before_receive(state.before_receive, client_id, version, steps_json, state.auth) do
      case check_server_idempotency(
             state.auth,
             idempotency_key,
             client_id,
             version,
             steps_json,
             state.max_depth
           ) do
        {:replay, accepted_version} ->
          stop_meta = %{
            status: :ok,
            version: accepted_version,
            step_count: 0,
            idempotent_replay: true
          }

          {{:reply, {:ok, accepted_version}, state}, stop_meta}

        :conflict ->
          reply_receive_error(state, {:error, :idempotency_conflict})

        :miss ->
          apply_fresh_receive_steps(state, client_id, version, steps_json, idempotency_key)
      end
    else
      err -> reply_receive_error(state, err)
    end
  end

  defp apply_fresh_receive_steps(state, client_id, version, steps_json, idempotency_key) do
    with :ok <- check_version(state.auth, version, state.catch_up_on_mismatch),
         {:ok, steps} <-
           deserialize_steps(Authority.schema(state.auth), steps_json, state.max_depth),
         {:ok, new_auth} <-
           Authority.receive_steps(state.auth, client_id, version, steps,
             idempotency_key: idempotency_key
           ),
         {:ok, new_state} <- commit_steps(state, new_auth, steps, client_id) do
      new_version = Authority.version(new_auth)
      stop_meta = %{status: :ok, version: new_version, step_count: length(steps)}
      {{:reply, {:ok, new_version}, new_state}, stop_meta}
    else
      {:stop, stop_reason, reply_err} ->
        stop_receive_error(state, stop_reason, reply_err)

      err ->
        reply_receive_error(state, err)
    end
  end

  defp stop_receive_error(state, stop_reason, {:error, reason} = err) do
    {{:stop, stop_reason, err, state},
     %{status: :error, reason: normalize_telemetry_reason(reason)}}
  end

  defp reply_receive_error(state, {:error, reason} = err) do
    {{:reply, err, state}, %{status: :error, reason: normalize_telemetry_reason(reason)}}
  end

  defp check_server_idempotency(_auth, nil, _client_id, _version, _steps_json, _max_depth),
    do: :miss

  defp check_server_idempotency(auth, key, client_id, version, steps_json, max_depth) do
    case Authority.fetch_idempotency_entry(auth, key) do
      :error ->
        :miss

      {:ok, {accepted_version, ^client_id, ^version, recorded_fp}} ->
        if server_payload_matches?(Authority.schema(auth), steps_json, recorded_fp, max_depth) do
          {:replay, accepted_version}
        else
          :conflict
        end

      {:ok, _different_entry} ->
        :conflict
    end
  end

  defp server_payload_matches?(schema, steps_json, recorded_fp, max_depth) do
    case Authority.fingerprint_steps(steps_json) do
      {:ok, ^recorded_fp} ->
        true

      _ ->
        case deserialize_steps(schema, steps_json, max_depth) do
          {:ok, steps} -> Authority.fingerprint_steps(steps) == {:ok, recorded_fp}
          _ -> false
        end
    end
  end

  defp handle_transform(state, client_id, fun, opts)
       when is_function(fun, 1) or is_function(fun, 2) do
    idempotency_key = Keyword.get(opts, :idempotency_key)

    with :ok <- validate_id_bytes(client_id, state.max_id_bytes, :invalid_client_id),
         :ok <- validate_id_bytes(idempotency_key, state.max_id_bytes, :invalid_idempotency_key) do
      case check_transform_idempotency(state.auth, idempotency_key, client_id) do
        {:replay, accepted_version} ->
          reply =
            case Map.fetch(state.transform_meta_cache, idempotency_key) do
              {:ok, result_meta} -> {:ok, accepted_version, result_meta}
              :error -> {:ok, accepted_version}
            end

          stop_meta = %{
            status: :ok,
            version: accepted_version,
            step_count: 0,
            idempotent_replay: true
          }

          {{:reply, reply, state}, stop_meta}

        :conflict ->
          reply_receive_error(state, {:error, :idempotency_conflict})

        :miss ->
          apply_fresh_transform(state, client_id, fun, idempotency_key)
      end
    else
      err -> reply_receive_error(state, err)
    end
  end

  defp handle_transform(state, _client_id, _fun, _opts) do
    err = {:error, :invalid_transform_fun}
    {{:reply, err, state}, %{status: :error, reason: :invalid_transform_fun}}
  end

  defp check_transform_idempotency(_auth, nil, _client_id), do: :miss

  defp check_transform_idempotency(auth, key, client_id) do
    case Authority.fetch_idempotency_entry(auth, key) do
      :error ->
        :miss

      {:ok, {accepted_version, ^client_id, :transform, :transform}} ->
        {:replay, accepted_version}

      {:ok, _different_entry} ->
        :conflict
    end
  end

  defp apply_fresh_transform(state, client_id, fun, idempotency_key) do
    with {:ok, steps, meta_tag} <- invoke_transform(fun, state.auth),
         {:ok, new_auth, new_state} <-
           apply_transform_steps(state, client_id, steps, idempotency_key) do
      new_version = Authority.version(new_auth)
      next_state = update_transform_meta_cache(new_state, new_auth, idempotency_key, meta_tag)

      reply =
        case meta_tag do
          :no_meta -> {:ok, new_version}
          {:meta, result_meta} -> {:ok, new_version, result_meta}
        end

      stop_meta = %{status: :ok, version: new_version, step_count: length(steps)}
      {{:reply, reply, next_state}, stop_meta}
    else
      {:stop, stop_reason, reply_err} ->
        stop_receive_error(state, stop_reason, reply_err)

      err ->
        reply_receive_error(state, err)
    end
  end

  defp update_transform_meta_cache(state, _new_auth, nil, _meta_tag), do: state

  defp update_transform_meta_cache(state, _new_auth, key, :no_meta) do
    if Map.has_key?(state.transform_meta_cache, key) do
      %{state | transform_meta_cache: Map.delete(state.transform_meta_cache, key)}
    else
      state
    end
  end

  defp update_transform_meta_cache(state, new_auth, key, {:meta, result_meta}) do
    cache = Map.put(state.transform_meta_cache, key, result_meta)
    max_keys = state.max_idempotency_keys

    pruned_cache =
      if is_integer(max_keys) and map_size(cache) > max_keys do
        Map.filter(cache, fn {k, _v} ->
          match?({:ok, _}, Authority.fetch_idempotency_entry(new_auth, k))
        end)
      else
        cache
      end

    %{state | transform_meta_cache: pruned_cache}
  end

  defp apply_transform_steps(state, client_id, [], idempotency_key) do
    new_auth =
      Authority.record_transform_idempotency_key(
        state.auth,
        idempotency_key,
        client_id,
        Authority.version(state.auth)
      )

    {:ok, new_auth, %{state | auth: new_auth}}
  end

  defp apply_transform_steps(state, client_id, steps, idempotency_key) do
    with {:ok, new_auth} <-
           Authority.receive_steps(state.auth, client_id, Authority.version(state.auth), steps),
         recorded_auth =
           Authority.record_transform_idempotency_key(
             new_auth,
             idempotency_key,
             client_id,
             Authority.version(new_auth)
           ),
         {:ok, new_state} <- commit_steps(state, recorded_auth, steps, client_id) do
      {:ok, recorded_auth, new_state}
    end
  end

  defp handle_steps_since(state, version) do
    case Authority.steps_since(state.auth, version) do
      {:ok, steps, client_ids} ->
        steps_json = Enum.map(steps, &Step.to_json/1)
        stop_meta = %{status: :ok, step_count: length(steps_json)}
        {{:reply, {:ok, steps_json, client_ids}, state}, stop_meta}

      {:error, reason} = err ->
        {{:reply, err, state}, %{status: :error, reason: reason}}
    end
  end

  defp handle_rebase_steps(state, since, steps_or_json) do
    auth = state.auth

    with :ok <- validate_history_since(auth, since),
         {:ok, steps} <-
           decode_rebase_steps(Authority.schema(auth), steps_or_json, state.max_depth) do
      Authority.rebase_steps(auth, since, steps)
    end
  end

  defp validate_history_since(auth, since) do
    version = Authority.version(auth)

    cond do
      not is_integer(since) or since < 0 or since > version ->
        {:error, :invalid_version}

      since < Authority.first_version(auth) ->
        {:error, :history_unavailable}

      true ->
        :ok
    end
  end

  defp normalize_telemetry_reason({:version_mismatch, _}), do: :version_mismatch
  defp normalize_telemetry_reason({reason, _}) when is_atom(reason), do: reason
  defp normalize_telemetry_reason(reason), do: reason

  # ── Guardrails & Hooks ─────────────────────────────────────────────────

  defp run_before_receive(nil, _client_id, _version, _steps_json, _auth), do: :ok

  defp run_before_receive(hook, client_id, version, steps_json, auth) do
    ctx = %{
      client_id: client_id,
      version: version,
      steps: steps_json,
      doc: Authority.doc(auth),
      authority_version: Authority.version(auth)
    }

    result = invoke_before_receive(hook, client_id, ctx)
    normalize_hook_result(result)
  rescue
    e -> {:error, {:before_receive_failed, Exception.message(e)}}
  catch
    kind, reason -> {:error, {:before_receive_failed, {kind, reason}}}
  end

  defp invoke_before_receive(hook, _client_id, ctx) when is_function(hook, 1), do: hook.(ctx)

  defp invoke_before_receive(hook, client_id, ctx) when is_function(hook, 2),
    do: hook.(client_id, ctx)

  defp invoke_before_receive({mod, fun, args}, _client_id, ctx) do
    apply(mod, fun, [ctx | args])
  end

  defp normalize_hook_result(:ok), do: :ok
  defp normalize_hook_result({:error, _reason} = err), do: err
  defp normalize_hook_result(other), do: {:error, {:invalid_before_receive_return, other}}

  defp validate_receive_guardrails(state, client_id, version, steps_json, idempotency_key) do
    with :ok <- validate_id_bytes(client_id, state.max_id_bytes, :invalid_client_id),
         :ok <- validate_id_bytes(idempotency_key, state.max_id_bytes, :invalid_idempotency_key),
         :ok <- validate_version_type(version),
         :ok <- validate_steps_list(steps_json),
         :ok <- validate_batch_limits(steps_json, state) do
      check_step_bytes(steps_json, state.max_step_bytes)
    end
  end

  defp validate_id_bytes(_val, nil, _err_reason), do: :ok
  defp validate_id_bytes(nil, _max_bytes, :invalid_idempotency_key), do: :ok

  defp validate_id_bytes(val, max_bytes, err_reason) when is_binary(val) do
    if byte_size(val) > max_bytes, do: {:error, err_reason}, else: :ok
  end

  defp validate_id_bytes(val, _max_bytes, _err_reason) when is_integer(val), do: :ok

  defp validate_id_bytes(val, max_bytes, err_reason) when is_atom(val) do
    if byte_size(Atom.to_string(val)) > max_bytes, do: {:error, err_reason}, else: :ok
  end

  defp validate_id_bytes(val, max_bytes, err_reason) do
    if byte_size(:erlang.term_to_binary(val)) > max_bytes, do: {:error, err_reason}, else: :ok
  end

  defp validate_version_type(version) when is_integer(version), do: :ok
  defp validate_version_type(_version), do: {:error, :invalid_version}

  defp validate_steps_list(steps_json) do
    if proper_list?(steps_json), do: :ok, else: {:error, {:invalid_step, "steps must be a list"}}
  end

  defp validate_batch_limits(steps_json, state) do
    batch_len = length(steps_json)
    max_history = Authority.max_history(state.auth)
    over_batch? = is_integer(state.max_steps_per_batch) and batch_len > state.max_steps_per_batch
    over_history? = is_integer(max_history) and batch_len > max_history

    if over_batch? or over_history? do
      {:error, :batch_too_large}
    else
      :ok
    end
  end

  defp check_step_bytes(_steps_json, nil), do: :ok

  defp check_step_bytes(steps_json, max_bytes) do
    Enum.reduce_while(steps_json, :ok, fn step_json, :ok ->
      case check_single_step_bytes(step_json, max_bytes) do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
  end

  defp check_single_step_bytes(step_json, max_bytes) do
    case ProsemirrorEx.JSON.encode_to_iodata(step_json) do
      {:ok, iodata} ->
        if IO.iodata_length(iodata) > max_bytes, do: {:error, :step_too_large}, else: :ok

      {:error, _} ->
        if byte_size(:erlang.term_to_binary(step_json)) > max_bytes do
          {:error, :step_too_large}
        else
          {:error, {:invalid_step, "Invalid step JSON"}}
        end
    end
  end

  defp check_version(auth, version, catch_up) do
    current_version = Authority.version(auth)

    cond do
      version == current_version ->
        :ok

      not catch_up ->
        {:error, :version_mismatch}

      version < 0 or version > current_version ->
        {:error, :invalid_version}

      true ->
        case Authority.steps_since(auth, version) do
          {:ok, missed_steps, missed_ids} ->
            missed_json = Enum.map(missed_steps, &Step.to_json/1)

            {:error,
             {:version_mismatch,
              %{version: current_version, steps: missed_json, client_ids: missed_ids}}}

          {:error, _reason} = err ->
            err
        end
    end
  end

  defp proper_list?([]), do: true
  defp proper_list?([_ | rest]), do: proper_list?(rest)
  defp proper_list?(_), do: false

  # ── Commit, Store, Broadcast & Subscribers ────────────────────────────

  defp get_or_compute_doc_json(%{doc_json_cache: cache, auth: auth} = state) do
    current_version = Authority.version(auth)

    case cache do
      {^current_version, doc_json} ->
        {doc_json, state}

      _ ->
        doc_json = Node.to_json(Authority.doc(auth))
        {doc_json, %{state | doc_json_cache: {current_version, doc_json}}}
    end
  end

  defp commit_steps(state, new_auth, [], _client_id), do: {:ok, %{state | auth: new_auth}}

  defp commit_steps(state, new_auth, steps, client_id) do
    steps_json_out = Enum.map(steps, &Step.to_json/1)
    batch_len = length(steps)
    client_ids = List.duplicate(client_id, batch_len)
    new_version = Authority.version(new_auth)

    doc_json =
      if match?({_, _, _, 5}, state.store), do: Node.to_json(Authority.doc(new_auth)), else: nil

    with :ok <- persist_steps(state, new_auth, steps_json_out, client_ids, doc_json) do
      {next_since_snapshot, final_doc_json} =
        maybe_save_periodic_snapshot(
          state.store,
          state.snapshot_every,
          state.steps_since_snapshot + batch_len,
          new_auth,
          doc_json
        )

      payload = %{
        version: new_version,
        steps: steps_json_out,
        client_ids: client_ids
      }

      if map_size(state.subscribers) > 0 do
        notify_subscribers(state.subscribers, payload)
      end

      if state.broadcaster != nil do
        safe_broadcast(state.broadcaster, payload)
      end

      next_cache = if final_doc_json != nil, do: {new_version, final_doc_json}, else: nil

      {:ok,
       %{
         state
         | auth: new_auth,
           doc_json_cache: next_cache,
           steps_since_snapshot: next_since_snapshot
       }}
    end
  end

  defp persist_steps(%{store: nil}, _new_auth, _steps_json, _client_ids, _doc_json), do: :ok

  defp persist_steps(
         %{
           store: {mod, s_state, _has_snapshot?, append_arity},
           auth: old_auth,
           crash_on_store_error: crash?
         },
         new_auth,
         steps_json,
         client_ids,
         doc_json
       ) do
    new_version = Authority.version(new_auth)
    old_version = Authority.version(old_auth)

    result =
      case append_arity do
        4 -> mod.append_steps(s_state, new_version, steps_json, client_ids)
        5 -> mod.append_steps(s_state, new_version, steps_json, client_ids, doc_json)
      end

    case result do
      :ok ->
        :ok

      {:error, :stale_authority} ->
        Logger.warning(
          "Authority store #{inspect(mod)} fenced stale authority at version #{old_version}"
        )

        {:stop, {:shutdown, {:stale_authority, old_version}}, {:error, :stale_authority}}

      {:error, reason} ->
        {:error, {:store_failed, reason}}

      other ->
        handle_ambiguous_store_error(mod, {:invalid_store_return, other}, crash?)
    end
  rescue
    e ->
      handle_ambiguous_store_error(mod, Exception.message(e), crash?)
  catch
    kind, reason ->
      handle_ambiguous_store_error(mod, {kind, reason}, crash?)
  end

  defp handle_ambiguous_store_error(mod, detail, true) do
    Logger.error(
      "Authority store #{inspect(mod)} encountered ambiguous persistence error: #{inspect(detail)}; stopping server to prevent split-brain"
    )

    {:stop, {:store_error, detail}, {:error, {:store_failed, detail}}}
  end

  defp handle_ambiguous_store_error(_mod, detail, false) do
    {:error, {:store_failed, detail}}
  end

  defp maybe_save_periodic_snapshot(nil, _snapshot_every, _count, _new_auth, doc_json),
    do: {0, doc_json}

  defp maybe_save_periodic_snapshot(_store, nil, _count, _new_auth, doc_json),
    do: {0, doc_json}

  defp maybe_save_periodic_snapshot(
         {_mod, _s_state, false, _append_arity},
         _snapshot_every,
         _count,
         _new_auth,
         doc_json
       ),
       do: {0, doc_json}

  defp maybe_save_periodic_snapshot(store, snapshot_every, count, new_auth, doc_json)
       when count >= snapshot_every do
    snapshot_doc_json = doc_json || Node.to_json(Authority.doc(new_auth))

    next_count =
      case safe_save_snapshot(store, Authority.version(new_auth), snapshot_doc_json) do
        :ok -> 0
        :error -> count
      end

    {next_count, snapshot_doc_json}
  end

  defp maybe_save_periodic_snapshot(_store, _snapshot_every, count, _new_auth, doc_json),
    do: {count, doc_json}

  defp safe_save_snapshot({_mod, _s_state, false, _append_arity}, _version, _doc_json),
    do: :skipped

  defp safe_save_snapshot({mod, s_state, true, _append_arity}, version, doc_json) do
    case mod.save_snapshot(s_state, version, doc_json) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Authority store #{inspect(mod)} save_snapshot/3 failed at version #{version}: #{inspect(reason)}"
        )

        :error

      other ->
        Logger.warning(
          "Authority store #{inspect(mod)} save_snapshot/3 returned unexpected value: #{inspect(other)}"
        )

        :error
    end
  rescue
    e ->
      Logger.warning(
        "Authority store #{inspect(mod)} save_snapshot/3 raised at version #{version}: #{Exception.message(e)}"
      )

      :error
  catch
    kind, reason ->
      Logger.warning(
        "Authority store #{inspect(mod)} save_snapshot/3 crashed (#{inspect(kind)}): #{inspect(reason)}"
      )

      :error
  end

  defp notify_subscribers(subscribers, payload) do
    Enum.each(subscribers, fn {pid, _ref} ->
      send(pid, {:authority_update, payload})
    end)
  end

  defp safe_broadcast({mod, b_state}, payload) do
    case mod.broadcast(b_state, payload) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Authority broadcaster #{inspect(mod)} failed: #{inspect(reason)}")
        :ok

      other ->
        Logger.warning(
          "Authority broadcaster #{inspect(mod)} returned unexpected value: #{inspect(other)}"
        )

        :ok
    end
  rescue
    e ->
      Logger.warning("Authority broadcaster #{inspect(mod)} raised: #{Exception.message(e)}")

      :ok
  catch
    kind, reason ->
      Logger.warning(
        "Authority broadcaster #{inspect(mod)} crashed (#{inspect(kind)}): #{inspect(reason)}"
      )

      :ok
  end

  # ── Transform Invocation & Step Decoding ──────────────────────────────

  defp invoke_transform(fun, auth) do
    doc = Authority.doc(auth)

    result =
      if is_function(fun, 2) do
        ctx = %{
          version: Authority.version(auth),
          schema: Authority.schema(auth),
          mapping_since: fn since -> Authority.mapping_since(auth, since) end
        }

        fun.(doc, ctx)
      else
        fun.(doc)
      end

    normalize_transform_result(result)
  rescue
    e -> {:error, {:transform_failed, Exception.message(e)}}
  catch
    kind, reason -> {:error, {:transform_failed, {kind, reason}}}
  end

  defp normalize_transform_result({:ok, tr, result_meta}) do
    case extract_transform_steps(tr) do
      {:ok, steps} -> {:ok, steps, {:meta, result_meta}}
      {:error, _} = err -> err
    end
  end

  defp normalize_transform_result({:ok, tr}) do
    case extract_transform_steps(tr) do
      {:ok, steps} -> {:ok, steps, :no_meta}
      {:error, _} = err -> err
    end
  end

  defp normalize_transform_result({:error, _reason} = err), do: err

  defp normalize_transform_result(tr) when is_map(tr) do
    case extract_transform_steps(tr) do
      {:ok, steps} -> {:ok, steps, :no_meta}
      {:error, _} = err -> err
    end
  end

  defp normalize_transform_result(_other), do: {:error, :invalid_transform}

  defp extract_transform_steps(tr) do
    raw_steps = if is_map(tr), do: Map.get(tr, :steps), else: nil

    if is_map(tr) and proper_list?(raw_steps) and match?(%Node{}, Map.get(tr, :doc)) do
      steps = Transform.steps(tr)

      if Enum.all?(steps, &valid_step_struct?/1) do
        {:ok, steps}
      else
        {:error, :invalid_transform}
      end
    else
      {:error, :invalid_transform}
    end
  end

  defp valid_step_struct?(%mod{}) do
    Code.ensure_loaded?(mod) and
      function_exported?(mod, :apply, 2) and
      function_exported?(mod, :step_map, 1)
  end

  defp valid_step_struct?(_), do: false

  defp deserialize_steps(schema, steps_json, max_depth) do
    steps_json
    |> Enum.reduce_while([], fn step_json, acc ->
      case Step.decode(schema, step_json, max_depth: max_depth) do
        {:ok, step} -> {:cont, [step | acc]}
        {:error, msg} -> {:halt, {:error, {:invalid_step, msg}}}
      end
    end)
    |> case do
      {:error, _} = err -> err
      rev_steps -> {:ok, Enum.reverse(rev_steps)}
    end
  end

  defp decode_rebase_steps(schema, steps_or_json, max_depth) do
    if proper_list?(steps_or_json) do
      steps_or_json
      |> Enum.reduce_while([], fn item, acc ->
        case decode_rebase_step(schema, item, max_depth) do
          {:ok, step} -> {:cont, [step | acc]}
          {:error, _} = err -> {:halt, err}
        end
      end)
      |> case do
        {:error, _} = err -> err
        rev_steps -> {:ok, Enum.reverse(rev_steps)}
      end
    else
      {:error, {:invalid_step, "steps must be a list"}}
    end
  end

  defp decode_rebase_step(schema, item, max_depth)
       when is_map(item) and not is_struct(item) do
    case Step.decode(schema, item, max_depth: max_depth) do
      {:ok, step} -> {:ok, step}
      {:error, msg} -> {:error, {:invalid_step, msg}}
    end
  end

  defp decode_rebase_step(_schema, %mod{} = step, _max_depth) do
    if valid_step_struct?(step) and function_exported?(mod, :map, 2) do
      {:ok, step}
    else
      {:error, {:invalid_step, "Invalid step struct #{inspect(mod)}"}}
    end
  end

  defp decode_rebase_step(_schema, other, _max_depth) do
    {:error, {:invalid_step, "Invalid step #{inspect(other)}"}}
  end

  # ── Idle Timeout ──────────────────────────────────────────────────────

  defp schedule_idle_timeout(%{idle_timeout: nil} = state), do: state

  defp schedule_idle_timeout(%{idle_with_subscribers: false, subscribers: subscribers} = state)
       when map_size(subscribers) > 0 do
    cancel_idle_timeout(state)
  end

  defp schedule_idle_timeout(%{idle_timeout: timeout} = state) do
    state = cancel_idle_timeout(state)
    token = make_ref()
    timer = Process.send_after(self(), {:idle_timeout, token}, timeout)
    %{state | idle_timer: timer, idle_token: token}
  end

  defp cancel_idle_timeout(%{idle_timer: nil, idle_token: nil} = state), do: state

  defp cancel_idle_timeout(%{idle_timer: old_timer} = state) do
    if old_timer != nil, do: Process.cancel_timer(old_timer)
    %{state | idle_timer: nil, idle_token: nil}
  end
end
