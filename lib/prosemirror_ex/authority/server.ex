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
  alias ProsemirrorEx.Transform.{Step, Transform}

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
  - `:catch_up_on_mismatch` (optional) - boolean (default `false`); when `true`, stale in-window
    versions return `{:error, {:version_mismatch, %{version, steps, client_ids}}}`
  - `:before_receive` (optional) - `fun/1`, `fun/2`, or `{mod, fun, args}` hook run before decoding
  - `:max_steps_per_batch` (optional) - non-negative integer batch limit
  - `:max_step_bytes` (optional) - positive integer per-step JSON byte limit
  - `:idle_timeout` (optional) - positive integer milliseconds before exiting `:normal` on inactivity
  - `:hibernate_after` (optional) - non-negative integer milliseconds forwarded to `GenServer.start_link/3`
  - `:name` (optional) - process name for registration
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
    {name, opts} = Keyword.pop(opts, :name)
    {hibernate_after, opts} = Keyword.pop(opts, :hibernate_after)

    with :ok <- validate_non_neg_int_or_nil(hibernate_after, :hibernate_after),
         {:ok, _schema} <- fetch_schema(opts),
         {:ok, _cfg} <- parse_server_opts(opts),
         :ok <- validate_doc_option_exclusivity(opts) do
      gen_opts =
        []
        |> maybe_put_opt(:name, name)
        |> maybe_put_opt(:hibernate_after, hibernate_after)

      {:ok, opts, gen_opts}
    end
  end

  defp validate_doc_option_exclusivity(opts) do
    if Keyword.get(opts, :doc) != nil and Keyword.get(opts, :doc_json) != nil do
      {:error, {:invalid_option, "Pass either :doc or :doc_json, not both"}}
    else
      :ok
    end
  end

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, val), do: Keyword.put(opts, key, val)

  @doc """
  Submit steps from a client.

  `steps_json` is a list of step JSON maps (as would arrive from a client).
  Hooks, batch/byte guardrails, idempotency deduplication, and version checks
  run before deserializing new steps; valid steps are then deserialized,
  applied, persisted (if `:store` is configured), and broadcast.

  ## Options

  - `:idempotency_key` — optional deduplication key for safe retries. Retrying
    an already-accepted batch with the same `client_id`, `version`, and step
    payload returns `{:ok, original_accepted_version}` without duplicating steps,
    advancing the version, re-persisting to `:store`, or broadcasting. Reusing a
    recorded key with a different `client_id`, `version`, or step payload returns
    `{:error, :idempotency_conflict}`.
  """
  @spec receive_steps(GenServer.server(), term(), integer(), [map()], keyword()) ::
          {:ok, non_neg_integer()}
          | {:error,
             :invalid_version
             | :version_mismatch
             | :history_unavailable
             | :batch_too_large
             | :step_too_large
             | :idempotency_conflict
             | {:version_mismatch, map()}
             | {:store_failed, term()}
             | term()}
          | {:error, :invalid_step | :step_failed | atom(), term()}
  def receive_steps(server, client_id, version, steps_json, opts \\ []) when is_list(opts) do
    GenServer.call(server, {:receive_steps, client_id, version, steps_json, opts})
  end

  @doc """
  Atomically apply a server-side transform against the current canonical document.

  `fun` receives the current `%Node{}` and may return a `%Transform{}` (or
  transform-like map), `{:ok, tr}`, or `{:error, reason}`. Empty transforms
  succeed without bumping the version or broadcasting.
  """
  @spec transform(
          GenServer.server(),
          term(),
          (Node.t() ->
             Transform.transform_like()
             | {:ok, Transform.transform_like()}
             | {:error, term()}),
          keyword()
        ) :: {:ok, non_neg_integer()} | {:error, term()}
  def transform(server, client_id, fun, opts \\ []) do
    GenServer.call(server, {:transform, client_id, fun, opts})
  end

  @doc """
  Get the current document as JSON and the current version.

  Returns `{doc_json, version}`.
  """
  @spec get_doc(GenServer.server()) :: {map(), non_neg_integer()}
  def get_doc(server) do
    GenServer.call(server, :get_doc)
  end

  @doc """
  Get the current authority version.
  """
  @spec get_version(GenServer.server()) :: non_neg_integer()
  def get_version(server) do
    GenServer.call(server, :get_version)
  end

  @doc """
  Get the oldest version still available in step history.
  """
  @spec first_version(GenServer.server()) :: non_neg_integer()
  def first_version(server) do
    GenServer.call(server, :first_version)
  end

  @doc """
  Get all steps since the given version as JSON maps.

  Returns `{:ok, steps_json, client_ids}` or `{:error, reason}`
  (`:invalid_version` or `:history_unavailable`).
  """
  @spec steps_since(GenServer.server(), integer()) ::
          {:ok, [map()], [term()]} | {:error, :invalid_version | :history_unavailable}
  def steps_since(server, version) do
    GenServer.call(server, {:steps_since, version})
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
      {:ok, state} -> {:ok, state}
      {:error, reason} -> {:stop, reason}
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

  def handle_call({:transform, client_id, fun, _opts}, _from, state) do
    state = schedule_idle_timeout(state)

    Telemetry.span(
      [:prosemirror_ex, :authority_server, :transform],
      %{client_id: client_id},
      fn -> handle_transform(state, client_id, fun) end
    )
  end

  def handle_call(:get_doc, _from, state) do
    state = schedule_idle_timeout(state)

    Telemetry.span(
      [:prosemirror_ex, :authority_server, :get_doc],
      %{version: state.auth.version},
      fn ->
        doc_json = Node.to_json(state.auth.doc)

        {{:reply, {doc_json, state.auth.version}, state},
         %{status: :ok, version: state.auth.version}}
      end
    )
  end

  def handle_call(:get_version, _from, state) do
    state = schedule_idle_timeout(state)
    {:reply, state.auth.version, state}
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

  def handle_call({:subscribe, pid}, _from, state) when is_pid(pid) do
    state = schedule_idle_timeout(state)

    case Map.fetch(state.subscribers, pid) do
      {:ok, _ref} ->
        {:reply, :ok, state}

      :error ->
        ref = Process.monitor(pid)
        {:reply, :ok, %{state | subscribers: Map.put(state.subscribers, pid, ref)}}
    end
  end

  def handle_call({:subscribe, _non_pid}, _from, state) do
    state = schedule_idle_timeout(state)
    {:reply, {:error, :invalid_subscriber}, state}
  end

  def handle_call({:unsubscribe, pid}, _from, state) do
    state = schedule_idle_timeout(state)

    case Map.pop(state.subscribers, pid) do
      {nil, _} ->
        {:reply, :ok, state}

      {ref, subscribers} ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, %{state | subscribers: subscribers}}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case Map.fetch(state.subscribers, pid) do
      {:ok, ^ref} ->
        {:noreply, %{state | subscribers: Map.delete(state.subscribers, pid)}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:idle_timeout, token}, %{idle_token: token} = state) when not is_nil(token) do
    {:stop, :normal, state}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  # ── Init & Hydration ──────────────────────────────────────────────────

  defp init_server(opts) do
    with {:ok, schema} <- fetch_schema(opts),
         {:ok, cfg} <- parse_server_opts(opts),
         {:ok, broadcaster} <- init_broadcaster(Keyword.get(opts, :broadcaster)),
         {:ok, store} <- init_store(Keyword.get(opts, :store)),
         {:ok, auth} <- init_authority(schema, store, opts, cfg) do
      state = %{
        auth: auth,
        subscribers: %{},
        broadcaster: broadcaster,
        store: store,
        catch_up_on_mismatch: cfg.catch_up_on_mismatch,
        idle_timeout: cfg.idle_timeout,
        idle_timer: nil,
        idle_token: nil,
        before_receive: cfg.before_receive,
        max_steps_per_batch: cfg.max_steps_per_batch,
        max_step_bytes: cfg.max_step_bytes
      }

      {:ok, schedule_idle_timeout(state)}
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
      before_receive: Keyword.get(opts, :before_receive),
      max_steps_per_batch: Keyword.get(opts, :max_steps_per_batch),
      max_step_bytes: Keyword.get(opts, :max_step_bytes),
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
         :ok <- validate_before_receive(cfg.before_receive),
         :ok <- validate_non_neg_int_or_nil(cfg.max_steps_per_batch, :max_steps_per_batch),
         :ok <- validate_pos_int_or_nil(cfg.max_step_bytes, :max_step_bytes),
         :ok <- validate_pos_int_or_nil(cfg.max_history, :max_history),
         :ok <- validate_pos_int_or_nil(cfg.max_idempotency_keys, :max_idempotency_keys),
         :ok <- validate_non_neg_int(cfg.version, :version) do
      {:ok, cfg}
    end
  end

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
    cond do
      function_exported?(mod, :init, 1) ->
        case mod.init(s_opts) do
          {:ok, s_state} -> {:ok, {mod, s_state}}
          {:error, _reason} = err -> err
          other -> {:error, {:invalid_store_init, other}}
        end

      function_exported?(mod, :load, 1) and function_exported?(mod, :append_steps, 5) ->
        {:ok, {mod, s_opts}}

      true ->
        {:error, {:invalid_store, mod}}
    end
  rescue
    e -> {:error, {:store_init_failed, Exception.message(e)}}
  catch
    kind, reason -> {:error, {:store_init_failed, {kind, reason}}}
  end

  defp init_authority(schema, nil, opts, cfg) do
    hydrate_from_opts(schema, opts, cfg)
  end

  defp init_authority(schema, {mod, s_state}, opts, cfg) do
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

    with {:ok, doc} <- resolve_initial_doc(schema, opts),
         {:ok, steps} <- decode_history_steps(schema, raw_steps) do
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

    with {:ok, doc} <- resolve_store_doc(schema, raw_doc, opts),
         {:ok, steps} <- decode_history_steps(schema, raw_steps) do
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

  defp resolve_store_doc(schema, nil, opts), do: resolve_initial_doc(schema, opts)
  defp resolve_store_doc(_schema, %Node{} = doc, _opts), do: {:ok, doc}

  defp resolve_store_doc(schema, doc_json, _opts)
       when is_map(doc_json) and not is_struct(doc_json) do
    Node.decode(schema, doc_json)
  end

  defp resolve_store_doc(_schema, other, _opts), do: {:error, {:invalid_doc, other}}

  defp trim_loaded_history(steps, ids, max_history)
       when is_integer(max_history) and is_list(steps) and is_list(ids) do
    if length(steps) == length(ids) and length(steps) > max_history do
      {Enum.take(steps, -max_history), Enum.take(ids, -max_history)}
    else
      {steps, ids}
    end
  end

  defp trim_loaded_history(steps, ids, _max_history), do: {steps, ids}

  defp decode_history_steps(schema, raw_steps) do
    if proper_list?(raw_steps) do
      Enum.reduce_while(raw_steps, {:ok, []}, fn item, {:ok, acc} ->
        decode_history_step(schema, item, acc)
      end)
      |> case do
        {:ok, rev} -> {:ok, Enum.reverse(rev)}
        err -> err
      end
    else
      {:error, :steps_must_be_a_list}
    end
  end

  defp decode_history_step(schema, item, acc) when is_map(item) and not is_struct(item) do
    case Step.decode(schema, item) do
      {:ok, step} -> {:cont, {:ok, [step | acc]}}
      {:error, msg} -> {:halt, {:error, {:invalid_step, msg}}}
    end
  end

  defp decode_history_step(_schema, item, acc) do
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

  defp resolve_initial_doc(schema, opts) do
    doc_opt = Keyword.get(opts, :doc)
    doc_json_opt = Keyword.get(opts, :doc_json)

    cond do
      doc_opt != nil and doc_json_opt != nil ->
        {:error, {:invalid_option, "Pass either :doc or :doc_json, not both"}}

      doc_json_opt != nil ->
        Node.decode(schema, doc_json_opt)

      is_map(doc_opt) and not is_struct(doc_opt) ->
        Node.decode(schema, doc_opt)

      true ->
        {:ok, doc_opt}
    end
  end

  # ── Handle Call Implementations ────────────────────────────────────────

  defp handle_receive_steps(state, client_id, version, steps_json, opts) do
    idempotency_key = Keyword.get(opts, :idempotency_key)

    with :ok <-
           run_before_receive(state.before_receive, client_id, version, steps_json, state.auth),
         :ok <- validate_receive_guardrails(state, version, steps_json) do
      case check_server_idempotency(state.auth, idempotency_key, client_id, version, steps_json) do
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
          apply_fresh_receive_steps(state, client_id, version, steps_json, opts)
      end
    else
      err -> reply_receive_error(state, err)
    end
  end

  defp apply_fresh_receive_steps(state, client_id, version, steps_json, opts) do
    with :ok <- check_version(state.auth, version, state.catch_up_on_mismatch),
         {:ok, steps} <- deserialize_steps(state.auth.schema, steps_json),
         {:ok, new_auth} <- Authority.receive_steps(state.auth, client_id, version, steps, opts),
         {:ok, new_state} <- commit_steps(state, new_auth, steps, client_id) do
      stop_meta = %{status: :ok, version: new_auth.version, step_count: length(steps)}
      {{:reply, {:ok, new_auth.version}, new_state}, stop_meta}
    else
      err -> reply_receive_error(state, err)
    end
  end

  defp reply_receive_error(state, {:error, reason} = err) do
    {{:reply, err, state}, %{status: :error, reason: normalize_telemetry_reason(reason)}}
  end

  defp reply_receive_error(state, {:error, reason, _msg} = err) do
    {{:reply, err, state}, %{status: :error, reason: normalize_telemetry_reason(reason)}}
  end

  defp check_server_idempotency(_auth, nil, _client_id, _version, _steps_json), do: :miss

  defp check_server_idempotency(auth, key, client_id, version, steps_json) do
    case Authority.fetch_idempotency_entry(auth, key) do
      :error ->
        :miss

      {:ok, {accepted_version, ^client_id, ^version, recorded_fp}} ->
        if server_payload_matches?(auth.schema, steps_json, recorded_fp) do
          {:replay, accepted_version}
        else
          :conflict
        end

      {:ok, _different_entry} ->
        :conflict
    end
  end

  defp server_payload_matches?(schema, steps_json, recorded_fp) do
    case Authority.fingerprint_steps(steps_json) do
      {:ok, ^recorded_fp} ->
        true

      _ ->
        case deserialize_steps(schema, steps_json) do
          {:ok, steps} -> Authority.fingerprint_steps(steps) == {:ok, recorded_fp}
          _ -> false
        end
    end
  end

  defp handle_transform(state, client_id, fun) when is_function(fun, 1) do
    with {:ok, steps} <- invoke_transform(fun, state.auth.doc),
         {:ok, new_auth, new_state} <- apply_transform_steps(state, client_id, steps) do
      stop_meta = %{status: :ok, version: new_auth.version, step_count: length(steps)}
      {{:reply, {:ok, new_auth.version}, new_state}, stop_meta}
    else
      {:error, reason} = err ->
        {{:reply, err, state}, %{status: :error, reason: normalize_telemetry_reason(reason)}}

      {:error, reason, _msg} = err ->
        {{:reply, err, state}, %{status: :error, reason: normalize_telemetry_reason(reason)}}
    end
  end

  defp handle_transform(state, _client_id, _fun) do
    err = {:error, :invalid_transform_fun}
    {{:reply, err, state}, %{status: :error, reason: :invalid_transform_fun}}
  end

  defp apply_transform_steps(state, _client_id, []), do: {:ok, state.auth, state}

  defp apply_transform_steps(state, client_id, steps) do
    with {:ok, new_auth} <-
           Authority.receive_steps(state.auth, client_id, state.auth.version, steps),
         {:ok, new_state} <- commit_steps(state, new_auth, steps, client_id) do
      {:ok, new_auth, new_state}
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
      doc: auth.doc,
      authority_version: auth.version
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
  defp normalize_hook_result({:error, _reason, _msg} = err), do: err
  defp normalize_hook_result(other), do: {:error, {:invalid_before_receive_return, other}}

  defp validate_receive_guardrails(state, version, steps_json) do
    with :ok <- validate_version_type(version),
         :ok <- validate_steps_list(steps_json),
         :ok <- validate_batch_limits(steps_json, state) do
      check_step_bytes(steps_json, state.max_step_bytes)
    end
  end

  defp validate_version_type(version) when is_integer(version), do: :ok
  defp validate_version_type(_version), do: {:error, :invalid_version}

  defp validate_steps_list(steps_json) do
    if proper_list?(steps_json), do: :ok, else: {:error, :invalid_step, "steps must be a list"}
  end

  defp validate_batch_limits(steps_json, state) do
    batch_len = length(steps_json)
    over_batch? = is_integer(state.max_steps_per_batch) and batch_len > state.max_steps_per_batch
    over_history? = is_integer(state.auth.max_history) and batch_len > state.auth.max_history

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
    case Jason.encode_to_iodata(step_json) do
      {:ok, iodata} ->
        if IO.iodata_length(iodata) > max_bytes, do: {:error, :step_too_large}, else: :ok

      {:error, _} ->
        if byte_size(:erlang.term_to_binary(step_json)) > max_bytes do
          {:error, :step_too_large}
        else
          {:error, :invalid_step, "Invalid step JSON"}
        end
    end
  end

  defp check_version(%{version: version}, version, _catch_up), do: :ok
  defp check_version(_auth, _version, false), do: {:error, :version_mismatch}

  defp check_version(%{version: current_version}, version, true)
       when version < 0 or version > current_version do
    {:error, :invalid_version}
  end

  defp check_version(auth, version, true) do
    case Authority.steps_since(auth, version) do
      {:ok, missed_steps, missed_ids} ->
        missed_json = Enum.map(missed_steps, &Step.to_json/1)

        {:error,
         {:version_mismatch, %{version: auth.version, steps: missed_json, client_ids: missed_ids}}}

      {:error, _reason} = err ->
        err
    end
  end

  defp proper_list?([]), do: true
  defp proper_list?([_ | rest]), do: proper_list?(rest)
  defp proper_list?(_), do: false

  # ── Commit, Store, Broadcast & Subscribers ────────────────────────────

  defp commit_steps(state, new_auth, [], _client_id), do: {:ok, %{state | auth: new_auth}}

  defp commit_steps(state, new_auth, steps, client_id) do
    steps_json_out = Enum.map(steps, &Step.to_json/1)
    client_ids = List.duplicate(client_id, length(steps))

    with :ok <- persist_steps(state.store, new_auth, steps_json_out, client_ids) do
      payload = %{
        version: new_auth.version,
        steps: steps_json_out,
        client_ids: client_ids
      }

      if map_size(state.subscribers) > 0 do
        notify_subscribers(state.subscribers, payload)
      end

      if state.broadcaster != nil do
        safe_broadcast(state.broadcaster, payload)
      end

      {:ok, %{state | auth: new_auth}}
    end
  end

  defp persist_steps(nil, _new_auth, _steps_json, _client_ids), do: :ok

  defp persist_steps({mod, s_state}, new_auth, steps_json, client_ids) do
    doc_json = Node.to_json(new_auth.doc)

    case mod.append_steps(s_state, new_auth.version, steps_json, client_ids, doc_json) do
      :ok -> :ok
      {:error, reason} -> {:error, {:store_failed, reason}}
      other -> {:error, {:store_failed, {:invalid_store_return, other}}}
    end
  rescue
    e -> {:error, {:store_failed, Exception.message(e)}}
  catch
    kind, reason -> {:error, {:store_failed, {kind, reason}}}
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

  defp invoke_transform(fun, doc) do
    case fun.(doc) do
      {:ok, tr} -> extract_transform_steps(tr)
      {:error, _reason} = err -> err
      tr when is_map(tr) -> extract_transform_steps(tr)
      _other -> {:error, :invalid_transform}
    end
  rescue
    e -> {:error, {:transform_failed, Exception.message(e)}}
  catch
    kind, reason -> {:error, {:transform_failed, {kind, reason}}}
  end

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

  defp deserialize_steps(schema, steps_json) do
    steps_json
    |> Enum.reduce_while([], fn step_json, acc ->
      case Step.decode(schema, step_json) do
        {:ok, step} -> {:cont, [step | acc]}
        {:error, msg} -> {:halt, {:error, :invalid_step, msg}}
      end
    end)
    |> case do
      {:error, _, _} = err -> err
      rev_steps -> {:ok, Enum.reverse(rev_steps)}
    end
  end

  # ── Idle Timeout ──────────────────────────────────────────────────────

  defp schedule_idle_timeout(%{idle_timeout: nil} = state), do: state

  defp schedule_idle_timeout(%{idle_timeout: timeout, idle_timer: old_timer} = state) do
    if old_timer != nil, do: Process.cancel_timer(old_timer)
    token = make_ref()
    timer = Process.send_after(self(), {:idle_timeout, token}, timeout)
    %{state | idle_timer: timer, idle_token: token}
  end
end
