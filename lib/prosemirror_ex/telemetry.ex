defmodule ProsemirrorEx.Telemetry do
  @moduledoc """
  Optional `:telemetry` wrapper for `ProsemirrorEx`.

  When the optional `:telemetry` dependency is not present or the `:telemetry`
  application has not been started, all functions are safe zero-overhead
  no-ops and the library compiles without warnings.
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

  @doc """
  Emit a `:telemetry` event when `:telemetry` is loaded and started.
  """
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

  @doc """
  Execute `fun` inside a `:telemetry` span (`:start`, `:stop`, `:exception`).

  `fun` must return `{result, stop_metadata}` where `stop_metadata` is merged
  into `start_metadata` for the `:stop` event.
  """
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
