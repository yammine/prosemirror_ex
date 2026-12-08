defmodule CollabDemoWeb.Router do
  use Phoenix.Router
  import Phoenix.Controller
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :put_root_layout, html: {CollabDemoWeb.Layouts, :root}
  end

  scope "/", CollabDemoWeb do
    pipe_through :browser

    live "/", StudioLive, :index
    live "/rooms/:room_id", StudioLive, :show
  end
end
