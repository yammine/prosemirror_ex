defmodule CollabDemo.EtsStore do
  @moduledoc """
  Zero-database ETS implementation of `ProsemirrorEx.Authority.Store`.

  Persists snapshots (every `snapshot_every` steps) and an append-only step log
  in an application-owned ETS table so documents survive `Authority.Server`
  crashes and supervisor restarts cleanly without losing a single edit.
  """

  @behaviour ProsemirrorEx.Authority.Store

  @default_table :collab_demo_ets_store

  @doc """
  Creates the application-owned ETS table if it does not already exist.
  """
  def ensure_table(table \\ @default_table) do
    case :ets.whereis(table) do
      :undefined ->
        :ets.new(table, [:named_table, :public, :set, read_concurrency: true])

      _tid ->
        table
    end
  end

  @doc """
  Returns persistence statistics for a given `room_id`.
  """
  def stats(room_id, table \\ @default_table) do
    ensure_table(table)

    case :ets.lookup(table, {:room, room_id}) do
      [{_, data}] ->
        %{
          snapshot_version: data.snapshot_version,
          persisted_version: data.version,
          tail_steps: length(data.steps),
          has_snapshot: not is_nil(data.snapshot_doc)
        }

      [] ->
        %{
          snapshot_version: 0,
          persisted_version: 0,
          tail_steps: 0,
          has_snapshot: false
        }
    end
  end

  @doc """
  Clears stored state for `room_id` (useful in tests or room resets).
  """
  def clear(room_id, table \\ @default_table) do
    ensure_table(table)
    :ets.delete(table, {:room, room_id})
    :ok
  end

  @impl true
  def init(opts) do
    room_id = Keyword.fetch!(opts, :room_id)
    table = Keyword.get(opts, :table, @default_table)
    schema = Keyword.get(opts, :schema)
    ensure_table(table)
    {:ok, %{room_id: room_id, table: table, schema: schema}}
  end

  @impl true
  def load(%{room_id: room_id, table: table, schema: schema}) do
    ensure_table(table)

    case :ets.lookup(table, {:room, room_id}) do
      [{_, %{snapshot_doc: doc_json} = data}] when is_map(doc_json) ->
        head_doc_json = replay_tail(doc_json, data.steps, schema)

        {:ok,
         %{
           doc_json: head_doc_json,
           version: data.version,
           steps: data.steps,
           client_ids: data.client_ids
         }}

      _ ->
        {:ok, nil}
    end
  end

  defp replay_tail(doc_json, [], _schema), do: doc_json

  defp replay_tail(doc_json, steps, schema) do
    s = schema || CollabDemo.Studio.schema()
    doc0 = ProsemirrorEx.Model.Node.from_json(s, doc_json)

    final_doc =
      Enum.reduce(steps, doc0, fn step_json, acc ->
        step = ProsemirrorEx.Transform.Step.from_json(s, step_json)
        %{doc: next_doc} = ProsemirrorEx.Transform.Step.apply(step, acc)
        next_doc
      end)

    ProsemirrorEx.Model.Node.to_json(final_doc)
  end

  @impl true
  def append_steps(%{room_id: room_id, table: table}, new_version, steps_json, client_ids) do
    ensure_table(table)
    expected_version = new_version - length(steps_json)

    case :ets.lookup(table, {:room, room_id}) do
      [{_, %{version: current} = data}] when current == expected_version ->
        updated = %{
          data
          | version: new_version,
            steps: data.steps ++ steps_json,
            client_ids: data.client_ids ++ client_ids
        }

        :ets.insert(table, {{:room, room_id}, updated})
        :ok

      [{_, %{version: current}}] when current != expected_version ->
        {:error, :stale_authority}

      [] ->
        # First step before initial snapshot was saved; record step tail cleanly
        entry = %{
          snapshot_doc: nil,
          snapshot_version: expected_version,
          version: new_version,
          steps: steps_json,
          client_ids: client_ids
        }

        :ets.insert(table, {{:room, room_id}, entry})
        :ok
    end
  end

  @impl true
  def save_snapshot(%{room_id: room_id, table: table}, version, doc_json) do
    ensure_table(table)

    entry = %{
      snapshot_doc: doc_json,
      snapshot_version: version,
      version: version,
      steps: [],
      client_ids: []
    }

    :ets.insert(table, {{:room, room_id}, entry})
    :ok
  end
end
