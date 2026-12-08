defmodule ProsemirrorEx.Authority.Broadcaster.PhoenixPubSub do
  @moduledoc """
  `Phoenix.PubSub` broadcaster adapter for `ProsemirrorEx.Authority.Server`.

  Relies on the optional `:phoenix_pubsub` dependency. When `:phoenix_pubsub` is
  not installed, `init/1` and `broadcast/2` return an explicit
  `{:error, {:phoenix_pubsub_unavailable, reason}}` tuple without raising
  `UndefinedFunctionError`.

  ## Options

  - `:pubsub` (required) - PubSub server name or pid
  - `:topic` (required) - non-empty binary topic string
  - `:event` (optional) - atom tuple tag (default `:authority_update`)
  """

  @behaviour ProsemirrorEx.Authority.Broadcaster

  @impl true
  @spec init(keyword()) :: {:ok, map()} | {:error, term()}
  def init(opts) when is_list(opts) do
    with {:module, mod} <- ensure_pubsub_loaded(),
         true <- Keyword.keyword?(opts) || {:error, :invalid_broadcaster_opts},
         {:ok, validated} <- validate_known_opts(opts),
         {:ok, pubsub} <- validate_pubsub(Keyword.get(validated, :pubsub)),
         {:ok, topic} <- validate_topic(Keyword.get(validated, :topic)),
         {:ok, event} <- validate_event(validated) do
      {:ok, %{pubsub: pubsub, topic: topic, event: event, pubsub_mod: mod}}
    else
      {:error, _reason} = err -> err
    end
  end

  def init(_opts), do: {:error, :invalid_broadcaster_opts}

  @impl true
  @spec broadcast(map() | keyword(), ProsemirrorEx.Authority.Broadcaster.payload()) ::
          :ok | {:error, term()}
  def broadcast(%{pubsub: pubsub, topic: topic, event: event, pubsub_mod: mod}, payload)
      when is_atom(mod) and not is_nil(mod) do
    mod.broadcast(pubsub, topic, {event, payload})
  end

  def broadcast(%{pubsub: pubsub, topic: topic, event: event}, payload) do
    case ensure_pubsub_loaded() do
      {:module, mod} ->
        mod.broadcast(pubsub, topic, {event, payload})

      {:error, _reason} = err ->
        err
    end
  end

  def broadcast(opts, payload) when is_list(opts) do
    with {:ok, state} <- init(opts) do
      broadcast(state, payload)
    end
  end

  def broadcast(_state, _payload), do: {:error, :invalid_broadcaster_state}

  defp ensure_pubsub_loaded do
    case Code.ensure_loaded(pubsub_mod()) do
      {:module, mod} -> {:module, mod}
      {:error, reason} -> {:error, {:phoenix_pubsub_unavailable, reason}}
    end
  end

  defp validate_known_opts(opts) do
    case Keyword.validate(opts, [:pubsub, :topic, :event]) do
      {:ok, validated} -> {:ok, validated}
      {:error, _unknown} -> {:error, :invalid_broadcaster_opts}
    end
  end

  defp validate_pubsub(nil), do: {:error, :missing_pubsub}
  defp validate_pubsub(pubsub), do: {:ok, pubsub}

  defp validate_topic(nil), do: {:error, :missing_topic}
  defp validate_topic(topic) when is_binary(topic) and topic != "", do: {:ok, topic}
  defp validate_topic(_topic), do: {:error, :invalid_topic}

  defp validate_event(opts) do
    event = Keyword.get(opts, :event, :authority_update)

    if is_atom(event) and not is_nil(event) do
      {:ok, event}
    else
      {:error, :invalid_event}
    end
  end

  defp pubsub_mod, do: Phoenix.PubSub
end
