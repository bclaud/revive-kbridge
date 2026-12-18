import Config

config :revive_kbridge,
  ecto_repos: [ReviveKbridge.Repo],
  generators: [timestamp_type: :utc_datetime]

config :revive_kbridge, ReviveKbridgeWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: ReviveKbridgeWeb.ErrorHTML, json: ReviveKbridgeWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: ReviveKbridge.PubSub,
  live_view: [signing_salt: "kxBr1dg3S4lt"]

config :esbuild,
  version: "0.27.2",
  path: System.get_env("MIX_ESBUILD_PATH"),
  revive_kbridge: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets --external:/fonts/* --external:/images/*),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => Path.expand("../deps", __DIR__)}
  ]

config :tailwind,
  version: "4.3.5",
  path: System.get_env("MIX_TAILWIND_PATH"),
  revive_kbridge: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/app.css
    ),
    cd: Path.expand("..", __DIR__)
  ]

config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

config :phoenix, :json_library, Jason

config :mime, :types, %{
  "text/x-gcode" => ["gcode"],
  "application/x-bgcode" => ["bgcode"]
}

import_config "#{config_env()}.exs"
