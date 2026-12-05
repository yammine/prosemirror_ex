defmodule CollabDemoWeb.DocChannel do
  use Phoenix.Channel

  @default_topic "collab:doc"

  @impl true
  def join("doc:main", _params, socket) do
    doc_server = socket.assigns[:doc_server] || CollabDemo.DocServer
    pubsub = socket.assigns[:pubsub] || CollabDemo.PubSub
    topic = socket.assigns[:topic] || @default_topic

    Phoenix.PubSub.subscribe(pubsub, topic)
    {doc_json, version} = CollabDemo.DocServer.get_doc(doc_server)

    socket = assign(socket, doc_server: doc_server, last_version: version)
    {:ok, %{"doc" => doc_json, "version" => version}, socket}
  end

  def join("doc:" <> _other, _params, _socket) do
    {:error, %{"reason" => "not_found"}}
  end

  @impl true
  def handle_in(
        "steps",
        %{"version" => version, "steps" => steps, "clientID" => client_id},
        socket
      ) do
    doc_server = socket.assigns[:doc_server] || CollabDemo.DocServer

    case CollabDemo.DocServer.receive_steps(doc_server, client_id, version, steps) do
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

      {:error, reason} ->
        {:reply, {:error, %{"reason" => format_reason(reason)}}, socket}

      {:error, reason, message} ->
        {:reply, {:error, %{"reason" => format_reason(reason), "message" => message}}, socket}
    end
  end

  def handle_in("steps", _payload, socket) do
    {:reply, {:error, %{"reason" => "invalid_payload"}}, socket}
  end

  @impl true
  def handle_info({tag, payload}, socket) when tag in [:authority_update, :new_steps] do
    last_version = Map.get(socket.assigns, :last_version, -1)

    if payload.version > last_version do
      push(socket, "steps", %{
        "version" => payload.version,
        "steps" => payload.steps,
        "clientIDs" => payload.client_ids
      })

      {:noreply, assign(socket, :last_version, payload.version)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp format_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_reason({reason, _detail}) when is_atom(reason), do: Atom.to_string(reason)
  defp format_reason(reason), do: inspect(reason)
end
