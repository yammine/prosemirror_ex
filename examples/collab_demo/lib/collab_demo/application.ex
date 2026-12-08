defmodule CollabDemo.Application do
  use Application

  @impl true
  def start(_type, _args) do
    CollabDemo.EtsStore.ensure_table()
    CollabDemo.Studio.init_schema!()

    children = [
      {Phoenix.PubSub, name: CollabDemo.PubSub},
      {Registry, keys: :unique, name: CollabDemo.RoomRegistry},
      {DynamicSupervisor, strategy: :one_for_one, name: CollabDemo.RoomSupervisor},
      {Task.Supervisor, name: CollabDemo.AiTaskSupervisor},
      CollabDemo.DocServer,
      CollabDemoWeb.Endpoint
    ]

    opts = [strategy: :one_for_one, name: CollabDemo.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
