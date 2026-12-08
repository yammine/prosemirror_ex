defmodule CollabDemoWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :collab_demo

  @session_options [
    store: :cookie,
    key: "_collab_demo_key",
    signing_salt: "collab_salt",
    same_site: "Lax"
  ]

  socket "/socket", CollabDemoWeb.UserSocket, websocket: true

  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]]

  plug Plug.Static,
    at: "/",
    from: :collab_demo,
    gzip: false,
    only: CollabDemoWeb.static_paths()

  plug Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library()

  plug Plug.Session, @session_options

  plug CollabDemoWeb.Router
end
