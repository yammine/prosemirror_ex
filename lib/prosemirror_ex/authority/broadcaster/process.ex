defmodule ProsemirrorEx.Authority.Broadcaster.Process do
  @moduledoc """
  Local process broadcaster adapter for `ProsemirrorEx.Authority.Server`.

  Sends `{event, payload}` (defaulting `event` to `:authority_update`) to a
  target PID or registered process name.

  ## Options

  - `:target` - required PID or registered atom name
  - `:event` (optional) - atom message tag (default `:authority_update`)
  """

  @behaviour ProsemirrorEx.Authority.Broadcaster

  @impl true
  @spec init(keyword() | pid()) :: {:ok, map()} | {:error, term()}
  def init(pid) when is_pid(pid) do
    {:ok, %{target: pid, event: :authority_update}}
  end

  def init(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case Keyword.validate(opts, [:target, :event]) do
        {:ok, validated} ->
          target = Keyword.get(validated, :target)
          event = Keyword.get(validated, :event, :authority_update)
          validate_opts(target, event)

        {:error, _unknown} ->
          {:error, :invalid_broadcaster_opts}
      end
    else
      {:error, :invalid_broadcaster_opts}
    end
  end

  def init(_opts), do: {:error, :invalid_broadcaster_opts}

  @impl true
  @spec broadcast(map() | keyword() | pid(), ProsemirrorEx.Authority.Broadcaster.payload()) ::
          :ok | {:error, term()}
  def broadcast(%{target: target, event: event}, payload) do
    send(target, {event, payload})
    :ok
  end

  def broadcast(pid, payload) when is_pid(pid) do
    send(pid, {:authority_update, payload})
    :ok
  end

  def broadcast(opts, payload) when is_list(opts) do
    with {:ok, state} <- init(opts) do
      broadcast(state, payload)
    end
  end

  def broadcast(_state, _payload), do: {:error, :invalid_broadcaster_state}

  defp validate_opts(nil, _event), do: {:error, :missing_target}

  defp validate_opts(target, event) do
    cond do
      not valid_target?(target) -> {:error, :invalid_target}
      not (is_atom(event) and not is_nil(event)) -> {:error, :invalid_event}
      true -> {:ok, %{target: target, event: event}}
    end
  end

  defp valid_target?(target) when is_pid(target), do: true
  defp valid_target?(target) when is_atom(target) and not is_nil(target), do: true
  defp valid_target?({name, node}) when is_atom(name) and is_atom(node), do: true
  defp valid_target?(_), do: false
end
