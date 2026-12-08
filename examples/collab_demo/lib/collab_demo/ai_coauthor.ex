defmodule CollabDemo.AiCoauthor do
  @moduledoc """
  Deterministic zero-API-key streaming AI co-author powered by
  `ProsemirrorEx.Authority.StreamSession`.

  Streams realistic GFM Markdown tokens (heading + task checklist + pipe table)
  concurrently alongside live human edits, then atomically promotes the raw
  streamed Markdown into native ProseMirror blocks via
  `StreamSession.finish(session, format: :markdown)`. Supports one-click
  atomic rollback via `StreamSession.cancel/1`.
  """

  alias CollabDemo.Studio
  alias ProsemirrorEx.Authority.StreamSession

  @pubsub CollabDemo.PubSub

  @chunks [
    "## AI Co-Author ",
    "Release Audit\n\n",
    "- [x] **Zero required runtime deps** ",
    "on Elixir 1.18+ / OTP 27+\n",
    "- [x] **34 cross-language JS conformance tests** ",
    "verified against upstream ProseMirror\n",
    "- [ ] Finalize live Studio walkthrough\n\n",
    "| Metric | Result | Guarantee |\n",
    "| --- | --- | --- |\n",
    "| `Authority.Server` | 180K steps/sec | Atomic OT rebase |\n",
    "| `HTML.to_heex/1` | XSS-sanitized | Zero external parser |\n",
    "| `StreamSession` | Race-free AI | 1-step cancel rollback |"
  ]

  @doc """
  Starts a supervised streaming AI task for `room_id`.

  Options:
  - `:chunk_delay_ms` — delay between streamed chunks (default `120` ms; set `0` in tests)
  - `:chunks` — custom list of string chunks
  - `:format` — `:markdown` (default) or `:text`
  """
  def start_stream(room_id, opts \\ []) do
    delay_ms = Keyword.get(opts, :chunk_delay_ms, 120)
    chunks = Keyword.get(opts, :chunks, @chunks)
    format = Keyword.get(opts, :format, :markdown)

    with {:ok, server, insert_pos} <- Studio.prepare_ai_slot(room_id) do
      Task.Supervisor.start_child(CollabDemo.AiTaskSupervisor, fn ->
        run_stream(room_id, server, insert_pos, chunks, delay_ms, format)
      end)
    end
  end

  @doc """
  Requests mid-flight cancellation of a running AI stream task PID, triggering
  atomic `StreamSession.cancel/1` rollback.
  """
  def cancel_stream(pid) when is_pid(pid) do
    send(pid, :cancel_ai_stream)
    :ok
  end

  def cancel_stream(_), do: :ok

  defp run_stream(room_id, server, insert_pos, chunks, delay_ms, format) do
    broadcast(room_id, {:ai_stream, %{status: :streaming, streamed: 0, total: length(chunks)}})

    case StreamSession.start(server, "ai-coauthor", insert_pos) do
      {:ok, session} ->
        stream_chunks(room_id, session, chunks, 0, length(chunks), delay_ms, format)

      {:error, reason} ->
        broadcast(room_id, {:ai_stream, %{status: :error, reason: inspect(reason)}})
    end
  end

  defp stream_chunks(room_id, session, [], count, total, _delay_ms, format) do
    case StreamSession.finish(session, format: format) do
      {:ok, final_session} ->
        broadcast(
          room_id,
          {:ai_stream,
           %{
             status: :finished,
             streamed: count,
             total: total,
             version: final_session.version,
             format: format
           }}
        )

      {:error, reason} ->
        broadcast(room_id, {:ai_stream, %{status: :error, reason: inspect(reason)}})
    end
  end

  defp stream_chunks(room_id, session, [chunk | rest], count, total, delay_ms, format) do
    cancelled? =
      receive do
        :cancel_ai_stream -> true
      after
        delay_ms -> false
      end

    if cancelled? do
      case StreamSession.cancel(session) do
        {:ok, cancelled_session} ->
          broadcast(
            room_id,
            {:ai_stream,
             %{
               status: :cancelled,
               streamed: count,
               total: total,
               version: cancelled_session.version
             }}
          )

        {:error, reason} ->
          broadcast(room_id, {:ai_stream, %{status: :error, reason: inspect(reason)}})
      end
    else
      case StreamSession.push(session, chunk) do
        {:ok, next_session} ->
          next_count = count + 1

          broadcast(
            room_id,
            {:ai_stream,
             %{
               status: :streaming,
               streamed: next_count,
               total: total,
               version: next_session.version
             }}
          )

          stream_chunks(room_id, next_session, rest, next_count, total, delay_ms, format)

        {:error, reason} ->
          broadcast(room_id, {:ai_stream, %{status: :error, reason: inspect(reason)}})
      end
    end
  end

  defp broadcast(room_id, msg) do
    Phoenix.PubSub.broadcast(@pubsub, Studio.topic(room_id), msg)
  end
end
