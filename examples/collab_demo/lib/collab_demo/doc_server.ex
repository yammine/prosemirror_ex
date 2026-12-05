defmodule CollabDemo.DocServer do
  @moduledoc """
  Document collaboration server for `CollabDemo`, backed by
  `ProsemirrorEx.Authority.Server`.
  """

  alias ProsemirrorEx.Authority.Broadcaster.PhoenixPubSub
  alias ProsemirrorEx.Authority.Server
  alias ProsemirrorEx.Model.Schema

  @default_pubsub CollabDemo.PubSub
  @default_topic "collab:doc"

  @forwarded_opts [
    :max_history,
    :idle_timeout,
    :hibernate_after,
    :before_receive,
    :max_steps_per_batch,
    :max_step_bytes,
    :store,
    :version,
    :steps,
    :step_client_ids
  ]

  @doc """
  Returns the supervision child specification, delegating to
  `ProsemirrorEx.Authority.Server.child_spec/1` with `:transient` restart.
  """
  def child_spec(opts \\ [])

  def child_spec(opts) when is_list(opts) do
    id = Keyword.get(opts, :id) || Keyword.get(opts, :name) || __MODULE__
    restart = Keyword.get(opts, :restart, :transient)

    opts
    |> Keyword.put(:id, id)
    |> Keyword.put(:restart, restart)
    |> Server.child_spec()
    |> Map.put(:start, {__MODULE__, :start_link, [opts]})
  end

  def child_spec(_opts), do: child_spec([])

  @doc """
  Starts the document authority server linked to the calling process.
  """
  def start_link(opts \\ [])

  def start_link(opts) when is_list(opts) do
    opts
    |> build_server_opts()
    |> Server.start_link()
  end

  def start_link(_opts), do: start_link([])

  @doc """
  Returns `{doc_json, version}` for the current document.
  """
  def get_doc(server \\ __MODULE__) do
    Server.get_doc(server)
  end

  @doc """
  Returns the current document version.
  """
  def get_version(server \\ __MODULE__) do
    Server.get_version(server)
  end

  @doc """
  Submits client steps JSON to the authority server.
  """
  def receive_steps(server \\ __MODULE__, client_id, version, steps_json) do
    Server.receive_steps(server, client_id, version, steps_json)
  end

  @doc """
  Returns `{:ok, steps_json, client_ids}` since `version`, or `{:error, reason}`.
  """
  def steps_since(server \\ __MODULE__, version) do
    Server.steps_since(server, version)
  end

  @doc """
  Builds the Tiptap-compatible ProseMirror schema used by the demo editor.
  """
  def build_schema do
    Schema.new(%{
      "nodes" => [
        {"doc", %{"content" => "block+"}},
        {"paragraph", %{"content" => "inline*", "group" => "block"}},
        {"heading",
         %{
           "content" => "inline*",
           "group" => "block",
           "attrs" => %{"level" => %{"default" => 1}}
         }},
        {"blockquote", %{"content" => "block+", "group" => "block"}},
        {"bullet_list", %{"content" => "list_item+", "group" => "block"}},
        {"ordered_list",
         %{
           "content" => "list_item+",
           "group" => "block",
           "attrs" => %{"start" => %{"default" => 1}}
         }},
        {"list_item", %{"content" => "paragraph block*"}},
        {"horizontal_rule", %{"group" => "block"}},
        {"code_block", %{"content" => "text*", "group" => "block", "code" => true}},
        {"hard_break", %{"group" => "inline", "inline" => true}},
        {"text", %{"group" => "inline"}}
      ],
      "marks" => [
        {"bold", %{}},
        {"italic", %{}},
        {"code", %{}},
        {"strike", %{}}
      ]
    })
  end

  @doc """
  Builds the initial demo document for the given `schema`.
  """
  def initial_doc(schema) do
    Schema.node(schema, "doc", nil, [
      Schema.node(schema, "heading", %{"level" => 1}, [
        Schema.text(schema, "Collaborative Editing Demo")
      ]),
      Schema.node(schema, "paragraph", nil, [
        Schema.text(schema, "Type in either editor — changes sync in real time.")
      ])
    ])
  end

  defp build_server_opts(opts) do
    schema = Keyword.get(opts, :schema) || build_schema()

    doc_opt =
      case {Keyword.has_key?(opts, :doc), Keyword.has_key?(opts, :doc_json)} do
        {false, false} -> [doc: initial_doc(schema)]
        _ -> Keyword.take(opts, [:doc, :doc_json])
      end

    broadcaster =
      if Keyword.has_key?(opts, :broadcaster) do
        Keyword.get(opts, :broadcaster)
      else
        pubsub = Keyword.get(opts, :pubsub, @default_pubsub)
        topic = Keyword.get(opts, :topic, @default_topic)

        broadcaster_opts =
          case Keyword.fetch(opts, :event) do
            {:ok, event} -> [pubsub: pubsub, topic: topic, event: event]
            :error -> [pubsub: pubsub, topic: topic]
          end

        {PhoenixPubSub, broadcaster_opts}
      end

    base_opts =
      [
        schema: schema,
        name: Keyword.get(opts, :name, __MODULE__),
        broadcaster: broadcaster,
        catch_up_on_mismatch: Keyword.get(opts, :catch_up_on_mismatch, true)
      ] ++ doc_opt

    Enum.reduce(@forwarded_opts, base_opts, fn key, acc ->
      case Keyword.fetch(opts, key) do
        {:ok, val} -> Keyword.put(acc, key, val)
        :error -> acc
      end
    end)
  end
end
