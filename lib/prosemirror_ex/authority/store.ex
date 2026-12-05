defmodule ProsemirrorEx.Authority.Store do
  @moduledoc """
  Behaviour for persisting and hydrating `ProsemirrorEx.Authority.Server` state.

  Implementations may store snapshots and/or step logs in ETS, Postgres/Ecto,
  files, or any durable backend.

  ## Appending Steps (`append_steps/4` vs `append_steps/5`)

  A store must implement at least one of `append_steps/4` or `append_steps/5`:

  - `append_steps(state, new_version, steps_json, client_ids)` — preferred for
    step-log stores using periodic `save_snapshot/3`, because
    `ProsemirrorEx.Authority.Server` skips O(doc_size)
    `ProsemirrorEx.Model.Node.to_json/1` serialization on every step batch
    between snapshots.
  - `append_steps(state, new_version, steps_json, client_ids, doc_json)` —
    receives the full serialized `doc_json` on every batch for stores that update
    a document snapshot row alongside every step write.

  If both arities are exported, `Authority.Server` prefers `append_steps/4`.

  ## Optimistic Concurrency & Single-Writer Fencing

  `append_steps/4` receives `(state, new_version, steps_json, client_ids)` and
  `append_steps/5` additionally receives `doc_json`. The exact pre-batch version
  the authority expects the store to be at is:

      expected_version = new_version - length(steps_json)

  In multi-node or supervised deployments, durable stores (e.g., Postgres/Ecto)
  should enforce optimistic version concurrency using `expected_version` — for
  example via a `UNIQUE(doc_id, version)` constraint on step rows or an atomic
  `UPDATE documents SET version = $new_version WHERE id = $id AND version = $expected_version`.

  If a store detects that another writer has already advanced the document past
  `expected_version` (or revoked this authority's lease/fencing token), it should
  return `{:error, :stale_authority}`. `ProsemirrorEx.Authority.Server` treats
  `{:error, :stale_authority}` as fatal: it replies `{:error, :stale_authority}`
  to the caller and immediately stops with
  `{:shutdown, {:stale_authority, current_version}}` so a fenced node retires
  cleanly under `restart: :transient` instead of respawning a duplicate owner.

  ## Error Handling & Snapshots

  - Explicit `{:error, reason}` (other than `:stale_authority`) is treated as a
    clean rejection and rolled back safely in memory.
  - Unexpected exceptions or exits during `append_steps/4` or `append_steps/5`
    are ambiguous (the write may have committed before the error); set
    `crash_on_store_error: true` on `Authority.Server` in production so
    ambiguous errors stop the server and let the supervisor rehydrate cleanly
    instead of risking memory/DB split-brain.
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
              client_ids :: [term()]
            ) :: :ok | {:error, :stale_authority | term()}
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

  @optional_callbacks [init: 1, append_steps: 4, append_steps: 5, save_snapshot: 3]
end
