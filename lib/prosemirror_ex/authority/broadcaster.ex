defmodule ProsemirrorEx.Authority.Broadcaster do
  @moduledoc """
  Behaviour for broadcasting accepted authority steps to external consumers
  (such as `Phoenix.PubSub` topics or local processes).
  """

  @type payload :: %{
          version: non_neg_integer(),
          steps: [map()],
          client_ids: [term()]
        }

  @callback init(opts :: keyword()) :: {:ok, state :: term()} | {:error, term()}
  @callback broadcast(state :: term(), payload :: payload()) :: :ok | {:error, term()}

  @optional_callbacks [init: 1]
end
