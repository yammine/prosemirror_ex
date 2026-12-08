defmodule CollabDemoWeb.DocChannel do
  use Phoenix.Channel

  alias CollabDemo.{DocServer, Studio}
  alias ProsemirrorEx.Authority.Server

  @default_topic "collab:doc"

  @impl true
  def join("doc:main", _params, socket) do
    doc_server = socket.assigns[:doc_server] || DocServer
    pubsub = socket.assigns[:pubsub] || CollabDemo.PubSub
    topic = socket.assigns[:topic] || @default_topic

    Phoenix.PubSub.subscribe(pubsub, topic)
    {doc_json, version} = DocServer.get_doc(doc_server)

    socket = assign(socket, doc_server: doc_server, room_id: nil, last_version: version)
    {:ok, %{"doc" => doc_json, "version" => version}, socket}
  end

  def join("doc:studio:" <> room_id, _params, socket) do
    case Studio.ensure_room(room_id) do
      {:ok, pid} ->
        pubsub = socket.assigns[:pubsub] || CollabDemo.PubSub
        topic = Studio.topic(room_id)

        Phoenix.PubSub.subscribe(pubsub, topic)
        {doc_json, version} = Server.get_doc(pid)
        fingerprint = Server.schema_fingerprint(pid)

        socket =
          assign(socket,
            doc_server: nil,
            room_id: room_id,
            last_version: version
          )

        {:ok,
         %{
           "doc" => doc_json,
           "version" => version,
           "schemaFingerprint" => fingerprint
         }, socket}

      {:error, _reason} ->
        {:error, %{"reason" => "not_found"}}
    end
  end

  def join("doc:" <> _other, _params, _socket) do
    {:error, %{"reason" => "not_found"}}
  end

  @impl true
  def handle_in(
        "steps",
        %{"version" => version, "steps" => steps, "clientID" => client_id} = payload,
        socket
      ) do
    server = resolve_server(socket)
    opts = receive_steps_opts(payload)

    case Server.receive_steps(server, client_id, version, steps, opts) do
      {:ok, new_version} ->
        {:reply, {:ok, %{"version" => new_version}}, socket}

      {:error,
       {:version_mismatch, %{version: current_version, steps: steps_json, client_ids: client_ids}}} ->
        {:reply,
         {:error,
          %{
            "reason" => "version_mismatch",
            "version" => current_version,
            "steps" => steps_json,
            "clientIDs" => client_ids
          }}, socket}

      {:error, :version_mismatch} ->
        {:reply, {:error, %{"reason" => "version_mismatch"}}, socket}

      {:error, :history_unavailable} ->
        {doc_json, current_version} = Server.get_doc(server)

        {:reply,
         {:error,
          %{
            "reason" => "history_unavailable",
            "doc" => doc_json,
            "version" => current_version
          }}, assign(socket, :last_version, current_version)}

      {:error, {reason, message}} when reason in [:invalid_step, :step_failed] ->
        {:reply,
         {:error,
          %{
            "reason" => format_reason(reason),
            "message" => if(is_binary(message), do: message, else: inspect(message))
          }}, socket}

      {:error, reason} ->
        {:reply, {:error, %{"reason" => format_reason(reason)}}, socket}
    end
  end

  def handle_in("steps", _payload, socket) do
    {:reply, {:error, %{"reason" => "invalid_payload"}}, socket}
  end

  def handle_in("steps_since", %{"version" => version}, socket) do
    server = resolve_server(socket)

    case Server.steps_since(server, version) do
      {:ok, steps_json, client_ids} ->
        head_version = version + length(steps_json)
        last_version = max(Map.get(socket.assigns, :last_version, 0), head_version)

        {:reply,
         {:ok,
          %{
            "version" => head_version,
            "steps" => steps_json,
            "clientIDs" => client_ids
          }}, assign(socket, :last_version, last_version)}

      {:error, :history_unavailable} ->
        {doc_json, current_version} = Server.get_doc(server)

        {:reply,
         {:error,
          %{
            "reason" => "history_unavailable",
            "doc" => doc_json,
            "version" => current_version
          }}, assign(socket, :last_version, current_version)}

      {:error, reason} ->
        {:reply, {:error, %{"reason" => format_reason(reason)}}, socket}
    end
  end

  def handle_in("steps_since", _payload, socket) do
    {:reply, {:error, %{"reason" => "invalid_payload"}}, socket}
  end

  @impl true
  def handle_info({tag, payload}, socket) when tag in [:authority_update, :new_steps] do
    last_version = Map.get(socket.assigns, :last_version, 0)
    step_count = length(payload.steps)
    expected_version = last_version + step_count

    cond do
      payload.version <= last_version ->
        {:noreply, socket}

      payload.version == expected_version ->
        push_steps(socket, payload.version, payload.steps, payload.client_ids)

      payload.version > expected_version ->
        catch_up_gap(socket, last_version)

      true ->
        overlap = expected_version - payload.version

        push_steps(
          socket,
          payload.version,
          Enum.drop(payload.steps, overlap),
          Enum.drop(payload.client_ids, overlap)
        )
    end
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp resolve_server(%{assigns: %{room_id: room_id}}) when is_binary(room_id) do
    {:ok, pid} = Studio.ensure_room(room_id)
    pid
  end

  defp resolve_server(socket) do
    socket.assigns[:doc_server] || DocServer
  end

  defp push_steps(socket, version, steps, client_ids) do
    push(socket, "steps", %{
      "version" => version,
      "steps" => steps,
      "clientIDs" => client_ids
    })

    {:noreply, assign(socket, :last_version, version)}
  end

  defp catch_up_gap(socket, last_version) do
    server = resolve_server(socket)

    case Server.steps_since(server, last_version) do
      {:ok, [], _client_ids} ->
        {:noreply, socket}

      {:ok, missed_steps, missed_client_ids} ->
        new_version = last_version + length(missed_steps)
        push_steps(socket, new_version, missed_steps, missed_client_ids)

      {:error, :history_unavailable} ->
        {doc_json, current_version} = Server.get_doc(server)

        push(socket, "doc_reset", %{
          "doc" => doc_json,
          "version" => current_version
        })

        {:noreply, assign(socket, :last_version, current_version)}

      {:error, _reason} ->
        {:noreply, socket}
    end
  end

  defp receive_steps_opts(payload) do
    key =
      case Map.fetch(payload, "idempotencyKey") do
        {:ok, val} when not is_nil(val) -> val
        _ -> Map.get(payload, "idempotency_key")
      end

    if is_nil(key), do: [], else: [idempotency_key: key]
  end

  defp format_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_reason({reason, _detail}) when is_atom(reason), do: Atom.to_string(reason)
  defp format_reason(reason), do: inspect(reason)
end
