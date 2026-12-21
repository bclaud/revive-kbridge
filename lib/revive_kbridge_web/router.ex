defmodule ReviveKbridgeWeb.Router do
  use ReviveKbridgeWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {ReviveKbridgeWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  scope "/", ReviveKbridgeWeb do
    pipe_through :browser

    live_session :default, on_mount: [ReviveKbridgeWeb.NavHook] do
      live "/", FleetLive, :index
      live "/printers/:id", PrinterLive, :show
      live "/files", FilesLive, :index
      live "/gcode-adapter", GcodeAdapterLive, :index
    end

    get "/files/:id/download", FileController, :download
  end

  scope "/camera", ReviveKbridgeWeb do
    get "/:id/snapshot", CameraController, :snapshot
    get "/:id/stream", CameraController, :stream
    get "/:id/fmp4", CameraController, :fmp4
  end
end
