defmodule ProsemirrorEx.Authority.Store do
  @moduledoc """
  Behaviour for persisting and hydrating `ProsemirrorEx.Authority.Server` state.

  Implementations may store snapshots and/or step logs in ETS, Postgres/Ecto,
  files, or any durable backend.

  ## Optimistic Concurrency & Single-Writer Fencing

  `append_steps/5` receives `(state, new_version, steps_json, client_ids, doc_json)`.
  The exact pre-batch version the authority expects the store to be at is:

      expected_version = new_version - length(steps_json)

  In multi-node or supervised deployments, durable stores (e.g., Postgres/Ecto)
  should enforce optimistic version concurrency using `expected_version` — for
  example via a `UNIQUE(doc_id, version)` constraint on step rows or an atomic
  `UPDATE documents SET version = $new_version WHERE id = $id AND version = $expected_version`.

  If a store detects that another writer has already advanced the document past
  `expected_version` (or revoked this authority's lease/fencing token), it should
  return `{:error, :stale_authority}`. `ProsemirrorEx.Authority.Server` treats
  `{:error, :stale_authority}` as fatal: it replies `{:error, :stale_authority}`
  to the caller and immediately stops with `{:stale_authority, current_version}`
  so the supervisor terminates or rehydrates the stale authority from durable truth.

  ## Error Handling & Snapshots

  - Explicit `{:error, reason}` (other than `:stale_authority`) is treated as a
    clean rejection and rolled back safely in memory.
  - Unexpected exceptions or exits during `append_steps/5` are ambiguous (the
    write may have committed before the error); set `crash_on_store_error: true`
    on `Authority.Server` in production so ambiguous errors stop the server and
    let the supervisor rehydrate cleanly instead of risking memory/DB split-brain.
  - Implement the optional `save_snapshot/3` callback and configure
    `snapshot_every: n` on `Authority.Server` to persist periodic snapshots every
    `n` accepted steps as well as on graceful idle shutdown / `terminate/2`.
  """

  @callback init(opts :: keyword()) :: {:ok, state :: term()} | {:error, term()}
  @callback load(state :: term()) :: {:ok, map() | nil} | {:error, term()}
  @callback append_steps(
              state :: term(),
              new_version :: non_neg_integer(),
              steps_json :: [map()],
              client_ids :: [term()],
              doc_json :: map()
            ) :: :ok | {:error, :stale_authority | term()}
  @callback save_snapshot(
              state :: term(),
              version :: non_neg_integer(),
              doc_json :: map()
            ) :: :ok | {:error, term()}

  @optional_callbacks [init: 1, save_snapshot: 3]
end
