defmodule ProsemirrorEx.Authority.Store do
  @moduledoc """
  Behaviour for persisting and hydrating `ProsemirrorEx.Authority.Server` state.

  Implementations may store snapshots and/or step logs in ETS, Postgres/Ecto,
  files, or any durable backend.
  """

  @callback init(opts :: keyword()) :: {:ok, state :: term()} | {:error, term()}
  @callback load(state :: term()) :: {:ok, map() | nil} | {:error, term()}
  @callback append_steps(
              state :: term(),
              new_version :: non_neg_integer(),
              steps_json :: [map()],
              client_ids :: [term()],
              doc_json :: map()
            ) :: :ok | {:error, term()}
  @callback save_snapshot(
              state :: term(),
              version :: non_neg_integer(),
              doc_json :: map()
            ) :: :ok | {:error, term()}

  @optional_callbacks [init: 1, save_snapshot: 3]
end
