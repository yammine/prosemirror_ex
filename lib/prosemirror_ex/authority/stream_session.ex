defmodule ProsemirrorEx.Authority.StreamSession do
  @moduledoc """
  Race-free streaming AI/LLM co-authoring session over `ProsemirrorEx.Authority.Server`.

  Combines `ProsemirrorEx.Changeset.StreamCursor` with atomic 2-arity
  `ProsemirrorEx.Authority.Server.transform/4` calls so every incoming token chunk,
  optional Markdown finalization, and cancellation rebases and commits inside a
  single GenServer call with zero race window against concurrent human edits.

  ## Usage

      {:ok, session} = StreamSession.start(server, "ai-assistant", pos)
      {:ok, session} = StreamSession.push(session, "Hello ")
      {:ok, session} = StreamSession.push(session, "**world**")
      {:ok, session} = StreamSession.finish(session, format: :markdown)

  Or drive any Elixir `Enumerable` / `Stream` end-to-end:

      {:ok, session} =
        StreamSession.stream(server, "ai-assistant", pos, token_stream,
          format: :markdown,
          on_error: :cancel,
          on_chunk: fn session, chunk -> send(liveview, {:ai_chunk, session.version, chunk}) end
        )
  """

  alias ProsemirrorEx.Authority.Server
  alias ProsemirrorEx.Changeset.StreamCursor
  alias ProsemirrorEx.Markdown
  alias ProsemirrorEx.Model.Node

  @default_timeout 5_000

  @start_opts [:marks, :assoc, :timeout, :markdown_opts]
  @finish_opts [:format, :markdown_opts, :timeout]
  @stream_opts [:marks, :assoc, :timeout, :format, :markdown_opts, :on_error, :on_chunk]

  @enforce_keys [:server, :client_id, :cursor, :version]
  defstruct [
    :server,
    :client_id,
    :cursor,
    :version,
    buffer: [],
    status: :active,
    opts: []
  ]

  @type status :: :active | :deleted | :finalized | :cancelled

  @type t :: %__MODULE__{
          server: GenServer.server(),
          client_id: term(),
          cursor: StreamCursor.t(),
          version: non_neg_integer(),
          buffer: [String.t()],
          status: status(),
          opts: keyword()
        }

  @doc """
  Start a new streaming session against `server` at UTF-16 document position `pos`.

  Fetches the canonical `%Node{}` directly via `Authority.Server.get_doc_node/2`
  without JSON serialization overhead and initializes a `StreamCursor` at `pos`.
  Out-of-range, non-inline, or mid-surrogate positions return
  `{:error, {:invalid_position, message}}` instead of raising.

  ## Options

  - `:marks` — explicit list of `Mark.t()` to apply to inserted chunks (defaults to
    the marks active at `pos`)
  - `:assoc` — cursor mapping bias (`-1` or `1`, defaults to `1`)
  - `:timeout` — `GenServer.call/3` timeout in milliseconds or `:infinity`
    (default `5_000`); inherited by subsequent `push/2`, `finish/2`, and `cancel/1` calls
  - `:markdown_opts` — default options forwarded to `ProsemirrorEx.Markdown.parse/3`
    when finalizing with `format: :markdown`
  """
  @spec start(GenServer.server(), term(), integer(), keyword()) ::
          {:ok, t()} | {:error, term()}
  def start(server, client_id, pos, opts \\ [])

  def start(_server, _client_id, pos, opts) when not is_integer(pos) and is_list(opts) do
    validate_start_opts!(opts)
    {:error, :invalid_position}
  end

  def start(server, client_id, pos, opts) when is_integer(pos) and is_list(opts) do
    validated = validate_start_opts!(opts)
    timeout = Keyword.get(validated, :timeout, @default_timeout)
    cursor_opts = Keyword.take(validated, [:marks, :assoc])
    session_opts = Keyword.take(validated, [:timeout, :markdown_opts])

    case Server.get_doc_node(server, timeout: timeout) do
      {%Node{} = doc, version} ->
        case init_cursor(doc, pos, cursor_opts) do
          {:ok, cursor} ->
            {:ok,
             %__MODULE__{
               server: server,
               client_id: client_id,
               cursor: cursor,
               version: version,
               buffer: [],
               status: :active,
               opts: session_opts
             }}

          {:error, _} = err ->
            err
        end

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Atomically rebase the cursor (if concurrent edits occurred) and insert a UTF-8
  `chunk` into the authority document in a single `Authority.Server.transform/4` call.

  Returns `{:ok, updated_session}` on success, or `{:error, reason}` such as
  `:invalid_utf8`, `:cursor_deleted`, `:cursor_finalized`, `:cursor_cancelled`,
  or `:history_unavailable`.
  """
  @spec push(t(), String.t()) :: {:ok, t()} | {:error, term()}
  def push(%__MODULE__{} = session, chunk) when not is_binary(chunk) do
    case check_active(session) do
      :ok -> {:error, :invalid_utf8}
      {:error, _} = err -> err
    end
  end

  def push(%__MODULE__{} = session, chunk) when is_binary(chunk) do
    with :ok <- check_active(session),
         :ok <- validate_utf8(chunk) do
      do_push(session, chunk)
    end
  end

  @doc """
  Finalize the streaming session.

  ## Options

  - `:format` — `:text` (default) or `:markdown`. When `:markdown` and
    `accumulated_text/1` is non-empty, atomically rebases the cursor inside
    `Authority.Server.transform/4`, parses the accumulated Markdown with
    `ProsemirrorEx.Markdown.parse/3`, replaces the streamed range with the
    parsed rich ProseMirror blocks via `StreamCursor.replace/3`, and finalizes
    the cursor. When `:text` (or when no text has been pushed), finalizes the
    session locally without mutating the document.
  - `:markdown_opts` — options forwarded to `ProsemirrorEx.Markdown.parse/3`
    (overrides any `:markdown_opts` passed to `start/4`)
  - `:timeout` — `GenServer.call/3` timeout in milliseconds or `:infinity`
    (overrides any `:timeout` passed to `start/4`)
  """
  @spec finish(t(), keyword()) :: {:ok, t()} | {:error, term()}
  def finish(%__MODULE__{} = session, opts \\ []) when is_list(opts) do
    validated = validate_finish_opts!(opts)
    format = Keyword.get(validated, :format, :text)

    case check_active(session) do
      :ok ->
        do_finish(session, format, validated)

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Atomically rebase the cursor and remove all content streamed by this session
  in a single invertible `Authority.Server.transform/4` step.

  Returns `{:ok, cancelled_session}` or `{:error, reason}`.
  """
  @spec cancel(t()) :: {:ok, t()} | {:error, term()}
  def cancel(%__MODULE__{} = session) do
    case check_active(session) do
      :ok ->
        do_cancel(session)

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Return all text chunks pushed to this session so far as a single binary.
  """
  @spec accumulated_text(t()) :: String.t()
  def accumulated_text(%__MODULE__{buffer: buffer}) do
    buffer
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  @doc """
  Drive a full streaming session from an Elixir `Enumerable` (such as a `Stream`
  of LLM tokens): calls `start/4`, pushes each chunk via `push/2`, and finalizes
  via `finish/2`.

  ## Options

  Accepts all options from `start/4` and `finish/2`, plus:
  - `:on_error` — `:keep` (default) keeps any already-streamed chunks in the
    document on push/finish failure; `:cancel` attempts `cancel/1` to remove
    partial output before returning `{:error, reason}`.
  - `:on_chunk` — optional 2-arity callback `(updated_session, chunk) -> any()`
    invoked after each successfully pushed chunk.
  """
  @spec stream(GenServer.server(), term(), integer(), Enumerable.t(), keyword()) ::
          {:ok, t()} | {:error, term()}
  def stream(server, client_id, pos, enumerable, opts \\ []) when is_list(opts) do
    validated = validate_stream_opts!(opts)
    on_error = Keyword.get(validated, :on_error, :keep)
    on_chunk = Keyword.get(validated, :on_chunk)
    start_opts = Keyword.take(validated, @start_opts)
    finish_opts = Keyword.take(validated, @finish_opts)

    case start(server, client_id, pos, start_opts) do
      {:ok, session} ->
        drive_stream(session, enumerable, finish_opts, on_error, on_chunk)

      {:error, _} = err ->
        err
    end
  end

  # ── Private Implementation ────────────────────────────────────────────

  defp do_push(session, chunk) do
    timeout = Keyword.get(session.opts, :timeout, @default_timeout)

    transform_fun = fn current_doc, ctx ->
      with {:ok, rebased_cursor} <- rebase_cursor(session.cursor, session.version, ctx) do
        StreamCursor.insert(rebased_cursor, current_doc, chunk)
      end
    end

    case Server.transform(session.server, session.client_id, transform_fun, timeout: timeout) do
      {:ok, new_version, next_cursor} ->
        next_buffer = if chunk == "", do: session.buffer, else: [chunk | session.buffer]

        {:ok,
         %{
           session
           | cursor: next_cursor,
             version: new_version,
             buffer: next_buffer
         }}

      {:error, _} = err ->
        err
    end
  end

  defp do_finish(session, :text, _opts) do
    {:ok, %{session | cursor: StreamCursor.finalize(session.cursor), status: :finalized}}
  end

  defp do_finish(session, :markdown, opts) do
    text = accumulated_text(session)

    if text == "" do
      {:ok, %{session | cursor: StreamCursor.finalize(session.cursor), status: :finalized}}
    else
      finalize_markdown(session, text, opts)
    end
  end

  defp finalize_markdown(session, text, opts) do
    timeout = Keyword.get(opts, :timeout, Keyword.get(session.opts, :timeout, @default_timeout))
    md_opts = Keyword.get(opts, :markdown_opts, Keyword.get(session.opts, :markdown_opts, []))

    transform_fun = fn current_doc, ctx ->
      with {:ok, rebased_cursor} <- rebase_cursor(session.cursor, session.version, ctx),
           {:ok, parsed_doc} <- Markdown.parse(ctx.schema, text, md_opts),
           {:ok, tr, replaced_cursor} <-
             StreamCursor.replace(rebased_cursor, current_doc, parsed_doc) do
        {:ok, tr, StreamCursor.finalize(replaced_cursor)}
      end
    end

    case Server.transform(session.server, session.client_id, transform_fun, timeout: timeout) do
      {:ok, new_version, finalized_cursor} ->
        {:ok,
         %{
           session
           | cursor: finalized_cursor,
             version: new_version,
             status: :finalized
         }}

      {:error, _} = err ->
        err
    end
  end

  defp do_cancel(session) do
    timeout = Keyword.get(session.opts, :timeout, @default_timeout)

    transform_fun = fn current_doc, ctx ->
      with {:ok, rebased_cursor} <- rebase_cursor(session.cursor, session.version, ctx) do
        StreamCursor.cancel(rebased_cursor, current_doc)
      end
    end

    case Server.transform(session.server, session.client_id, transform_fun, timeout: timeout) do
      {:ok, new_version, cancelled_cursor} ->
        {:ok,
         %{
           session
           | cursor: cancelled_cursor,
             version: new_version,
             status: :cancelled
         }}

      {:error, _} = err ->
        err
    end
  end

  defp drive_stream(session, enumerable, finish_opts, on_error, on_chunk) do
    reduce_result =
      Enum.reduce_while(enumerable, {:ok, session}, fn chunk, {:ok, acc_session} ->
        case push(acc_session, chunk) do
          {:ok, next_session} ->
            if on_chunk != nil, do: on_chunk.(next_session, chunk)
            {:cont, {:ok, next_session}}

          {:error, reason} ->
            {:halt, {:error, reason, acc_session}}
        end
      end)

    case reduce_result do
      {:ok, streamed_session} ->
        case finish(streamed_session, finish_opts) do
          {:ok, final_session} ->
            {:ok, final_session}

          {:error, reason} ->
            maybe_cancel_on_error(streamed_session, on_error, reason)
            {:error, reason}
        end

      {:error, reason, last_session} ->
        maybe_cancel_on_error(last_session, on_error, reason)
        {:error, reason}
    end
  end

  defp maybe_cancel_on_error(session, :cancel, reason) when reason != :cursor_deleted do
    _ = cancel(session)
    :ok
  end

  defp maybe_cancel_on_error(_session, _on_error, _reason), do: :ok

  defp rebase_cursor(cursor, session_version, %{
         version: server_version,
         mapping_since: mapping_since
       }) do
    if server_version == session_version do
      {:ok, cursor}
    else
      case mapping_since.(session_version) do
        {:ok, mapping} ->
          mapped = StreamCursor.map(cursor, mapping)

          if mapped.deleted or mapped.status == :deleted do
            {:error, :cursor_deleted}
          else
            {:ok, mapped}
          end

        {:error, _} = err ->
          err
      end
    end
  end

  defp init_cursor(doc, pos, cursor_opts) do
    {:ok, StreamCursor.new(doc, pos, cursor_opts)}
  rescue
    e in ArgumentError -> {:error, {:invalid_position, Exception.message(e)}}
  end

  defp check_active(%__MODULE__{status: :deleted}), do: {:error, :cursor_deleted}
  defp check_active(%__MODULE__{status: :finalized}), do: {:error, :cursor_finalized}
  defp check_active(%__MODULE__{status: :cancelled}), do: {:error, :cursor_cancelled}

  defp check_active(%__MODULE__{cursor: %StreamCursor{deleted: true}}),
    do: {:error, :cursor_deleted}

  defp check_active(%__MODULE__{cursor: %StreamCursor{status: :deleted}}),
    do: {:error, :cursor_deleted}

  defp check_active(%__MODULE__{cursor: %StreamCursor{status: :finalized}}),
    do: {:error, :cursor_finalized}

  defp check_active(%__MODULE__{cursor: %StreamCursor{status: :cancelled}}),
    do: {:error, :cursor_cancelled}

  defp check_active(%__MODULE__{status: :active}), do: :ok

  defp validate_utf8(chunk) do
    if String.valid?(chunk), do: :ok, else: {:error, :invalid_utf8}
  end

  # ── Option Validation ─────────────────────────────────────────────────

  defp validate_start_opts!(opts) do
    validated = Keyword.validate!(opts, @start_opts)
    validate_timeout!(Keyword.get(validated, :timeout, @default_timeout))
    validate_assoc!(Keyword.get(validated, :assoc, 1))
    validate_marks!(Keyword.get(validated, :marks))
    validate_markdown_opts!(Keyword.get(validated, :markdown_opts, []))
    validated
  end

  defp validate_finish_opts!(opts) do
    validated = Keyword.validate!(opts, @finish_opts)
    validate_format!(Keyword.get(validated, :format, :text))
    validate_timeout!(Keyword.get(validated, :timeout, @default_timeout))
    validate_markdown_opts!(Keyword.get(validated, :markdown_opts, []))
    validated
  end

  defp validate_stream_opts!(opts) do
    validated = Keyword.validate!(opts, @stream_opts)
    validate_format!(Keyword.get(validated, :format, :text))
    validate_timeout!(Keyword.get(validated, :timeout, @default_timeout))
    validate_assoc!(Keyword.get(validated, :assoc, 1))
    validate_marks!(Keyword.get(validated, :marks))
    validate_markdown_opts!(Keyword.get(validated, :markdown_opts, []))
    validate_on_error!(Keyword.get(validated, :on_error, :keep))
    validate_on_chunk!(Keyword.get(validated, :on_chunk))
    validated
  end

  defp validate_format!(format) when format in [:text, :markdown], do: :ok

  defp validate_format!(other) do
    raise ArgumentError, "expected :format to be :text or :markdown, got: #{inspect(other)}"
  end

  defp validate_on_error!(mode) when mode in [:keep, :cancel], do: :ok

  defp validate_on_error!(other) do
    raise ArgumentError, "expected :on_error to be :keep or :cancel, got: #{inspect(other)}"
  end

  defp validate_on_chunk!(nil), do: :ok
  defp validate_on_chunk!(fun) when is_function(fun, 2), do: :ok

  defp validate_on_chunk!(other) do
    raise ArgumentError,
          "expected :on_chunk to be a 2-arity function or nil, got: #{inspect(other)}"
  end

  defp validate_timeout!(:infinity), do: :ok
  defp validate_timeout!(ms) when is_integer(ms) and ms >= 0, do: :ok

  defp validate_timeout!(other) do
    raise ArgumentError,
          "expected :timeout to be a non-negative integer or :infinity, got: #{inspect(other)}"
  end

  defp validate_assoc!(assoc) when is_integer(assoc), do: :ok

  defp validate_assoc!(other) do
    raise ArgumentError, "expected :assoc to be an integer, got: #{inspect(other)}"
  end

  defp validate_marks!(nil), do: :ok
  defp validate_marks!(marks) when is_list(marks), do: :ok

  defp validate_marks!(other) do
    raise ArgumentError, "expected :marks to be a list or nil, got: #{inspect(other)}"
  end

  defp validate_markdown_opts!(md_opts) do
    if Keyword.keyword?(md_opts) do
      :ok
    else
      raise ArgumentError,
            "expected :markdown_opts to be a keyword list, got: #{inspect(md_opts)}"
    end
  end
end

defimpl Inspect, for: ProsemirrorEx.Authority.StreamSession do
  import Inspect.Algebra

  alias ProsemirrorEx.Authority.StreamSession
  alias ProsemirrorEx.Changeset.StreamCursor

  def inspect(%StreamSession{} = session, opts) do
    {from, to} =
      case session.cursor do
        %StreamCursor{} = cursor -> StreamCursor.range(cursor)
        _ -> {nil, nil}
      end

    buffered_bytes =
      if is_list(session.buffer), do: IO.iodata_length(session.buffer), else: 0

    concat([
      "#ProsemirrorEx.Authority.StreamSession<client_id: ",
      to_doc(session.client_id, opts),
      ", status: ",
      to_doc(session.status, opts),
      ", version: ",
      to_doc(session.version, opts),
      ", range: ",
      to_doc({from, to}, opts),
      ", bytes: ",
      Integer.to_string(buffered_bytes),
      ">"
    ])
  end
end
