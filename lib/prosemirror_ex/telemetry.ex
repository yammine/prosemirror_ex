defmodule ProsemirrorEx.Telemetry do
  @moduledoc """
  Optional `:telemetry` instrumentation for `ProsemirrorEx`.

  When the optional `:telemetry` dependency is not present or the `:telemetry`
  application has not been started, all instrumentation is a zero-overhead
  no-op and the library compiles without warnings.

  ## Event Catalog

  All events are emitted under the `[:prosemirror_ex, ...]` prefix. Durations
  and monotonic times are reported in native Erlang time units (convert with
  `System.convert_time_unit(duration, :native, :microsecond)`).

  ### Transform Events

  #### `[:prosemirror_ex, :transform, :step]`

  Emitted on every `ProsemirrorEx.Transform.maybe_step/2` (and `step/2`) call.

  - **Measurements:**
    - `:duration` (`integer()`) — step execution duration in native time units.
  - **Metadata:**
    - `:step_type` (`module()`) — step struct module (for example
      `ProsemirrorEx.Transform.ReplaceStep`).
    - `:status` (`:ok | :error`) — whether the step applied cleanly.
    - `:reason` (`String.t()`) — failure message, present only when
      `status: :error`.

  ### Authority Core Events

  #### `[:prosemirror_ex, :authority, :receive_steps]`

  Emitted by `ProsemirrorEx.Authority.receive_steps/4-5`.

  - **Measurements:**
    - `:duration` (`integer()`) — execution duration in native time units.
    - `:step_count` (`non_neg_integer()`) — number of steps in the batch (`0`
      on idempotent replay or non-list input).
  - **Metadata:**
    - `:client_id` (`term()`) — submitting client identifier.
    - `:version` (`non_neg_integer()`) — resulting authority version on `:ok`
      or current authority version on `:error`.
    - `:status` (`:ok | :error`) — outcome of the submission.
    - `:idempotent_replay` (`true`) — present only when a duplicate
      `:idempotency_key` replayed an already-accepted batch.
    - `:reason` (`atom()`) — normalized error reason (such as
      `:invalid_version`, `:version_mismatch`, `:batch_too_large`,
      `:idempotency_conflict`, `:step_failed`), present only when
      `status: :error`.

  #### `[:prosemirror_ex, :authority, :steps_since]`

  Emitted by `ProsemirrorEx.Authority.steps_since/2`.

  - **Measurements:**
    - `:duration` (`integer()`) — execution duration in native time units.
    - `:step_count` (`non_neg_integer()`) — number of steps returned (`0` on
      error).
  - **Metadata:**
    - `:since` (`integer()`) — requested starting version.
    - `:status` (`:ok | :error`) — outcome of the history lookup.
    - `:reason` (`:invalid_version | :history_unavailable`) — present only when
      `status: :error`.

  ### Authority Server Spans

  `ProsemirrorEx.Authority.Server` wraps GenServer request handlers in standard
  `:telemetry` spans emitting `:start`, `:stop`, and `:exception` events:

  - `:start` measurements: `%{monotonic_time: integer(), system_time: integer()}`
  - `:stop` measurements: `%{duration: integer(), monotonic_time: integer()}`
  - `:exception` measurements: `%{duration: integer(), monotonic_time: integer()}`
  - All span events include `:telemetry_span_context` (`reference()`) in
    metadata; `:exception` events additionally include `:kind`, `:reason`, and
    `:stacktrace`.

  #### `[:prosemirror_ex, :authority_server, :receive_steps, :start | :stop | :exception]`

  - **`:start` metadata:** `:client_id`, `:version`.
  - **`:stop` metadata:** merges `:status` (`:ok | :error`), and on `:ok`
    includes `:version`, `:step_count`, plus `:idempotent_replay` (`true`,
    with `step_count: 0`) on idempotent replay; on `:error` includes `:reason`
    (`atom()`).

  #### `[:prosemirror_ex, :authority_server, :transform, :start | :stop | :exception]`

  - **`:start` metadata:** `:client_id`.
  - **`:stop` metadata:** merges `:status` (`:ok | :error`), and on `:ok`
    includes `:version`, `:step_count`, plus `:idempotent_replay` (`true`,
    with `step_count: 0`) on idempotent replay; on `:error` includes `:reason`
    (`atom()`).

  #### `[:prosemirror_ex, :authority_server, :get_doc, :start | :stop | :exception]`

  - **`:start` metadata:** `:version`.
  - **`:stop` metadata:** merges `:status` (`:ok`) and `:version`.

  #### `[:prosemirror_ex, :authority_server, :steps_since, :start | :stop | :exception]`

  - **`:start` metadata:** `:since`.
  - **`:stop` metadata:** merges `:status` (`:ok | :error`), plus
    `:step_count` on `:ok` or `:reason` (`atom()`) on `:error`.
  """

  @doc """
  Returns `true` if `:telemetry` is loaded and started.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    telemetry_started?() and Code.ensure_loaded?(telemetry_mod())
  end

  @doc false
  @spec enabled_module() :: {:ok, module()} | :disabled
  def enabled_module do
    enabled_mod()
  end

  @doc false
  @spec execute([atom()], map(), map()) :: :ok
  def execute(event, measurements, metadata \\ %{})
      when is_list(event) and is_map(measurements) and is_map(metadata) do
    case enabled_mod() do
      {:ok, mod} ->
        mod.execute(event, measurements, metadata)

      :disabled ->
        :ok
    end
  end

  @doc false
  @spec span([atom()], map(), (-> {result, map()})) :: result when result: var
  def span(event_prefix, start_metadata, fun)
      when is_list(event_prefix) and is_map(start_metadata) and is_function(fun, 0) do
    case enabled_mod() do
      {:ok, mod} ->
        start_time = System.monotonic_time()
        span_context = make_ref()
        start_meta = Map.put(start_metadata, :telemetry_span_context, span_context)
        do_span(mod, event_prefix, start_meta, fun, start_time)

      :disabled ->
        {result, _stop_metadata} = fun.()
        result
    end
  end

  defp do_span(mod, event_prefix, start_meta, fun, start_time) do
    mod.execute(
      event_prefix ++ [:start],
      %{monotonic_time: start_time, system_time: System.system_time()},
      start_meta
    )

    {result, stop_metadata} = fun.()
    stop_time = System.monotonic_time()
    duration = stop_time - start_time

    mod.execute(
      event_prefix ++ [:stop],
      %{duration: duration, monotonic_time: stop_time},
      start_meta
      |> Map.merge(stop_metadata)
      |> Map.put(:telemetry_span_context, start_meta.telemetry_span_context)
    )

    result
  rescue
    exception ->
      emit_exception(
        mod,
        event_prefix,
        start_meta,
        start_time,
        {:error, exception, __STACKTRACE__}
      )

      reraise exception, __STACKTRACE__
  catch
    kind, reason ->
      emit_exception(mod, event_prefix, start_meta, start_time, {kind, reason, __STACKTRACE__})
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp emit_exception(mod, event_prefix, start_meta, start_time, {kind, reason, stacktrace}) do
    stop_time = System.monotonic_time()
    duration = stop_time - start_time

    mod.execute(
      event_prefix ++ [:exception],
      %{duration: duration, monotonic_time: stop_time},
      Map.merge(start_meta, %{
        kind: kind,
        reason: reason,
        stacktrace: stacktrace
      })
    )
  end

  defp enabled_mod do
    with true <- telemetry_started?(),
         {:module, mod} <- Code.ensure_loaded(telemetry_mod()) do
      {:ok, mod}
    else
      _ -> :disabled
    end
  end

  defp telemetry_started? do
    :persistent_term.get(:telemetry, nil) != nil or
      :ets.whereis(:telemetry_handler_table) != :undefined
  end

  defp telemetry_mod, do: :telemetry
end
