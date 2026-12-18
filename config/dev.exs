import Config

config :revive_kbridge, ReviveKbridge.Repo,
  database: Path.expand("../priv/data/revive_kbridge_dev.db", __DIR__),
  pool_size: 5,
  stacktrace: true,
  show_sensitive_data_on_connection_error: true

config :revive_kbridge,
  start_fleet: true,
  data_dir: Path.expand("../priv/data", __DIR__),
  certs_dir: Path.expand("../priv/certs", __DIR__)

port = String.to_integer(System.get_env("PORT") || "7120")

config :revive_kbridge, ReviveKbridgeWeb.Endpoint,
  http: [ip: {0, 0, 0, 0}, port: port],
  check_origin: false,
  code_reloader: true,
  debug_errors: true,
  secret_key_base: "dev_secret_key_base_revive_kbridge_elixir_64_bytes_minimum_length_pad_1234567890",
  watchers: [
    esbuild: {Esbuild, :install_and_run, [:revive_kbridge, ~w(--sourcemap=inline --watch)]},
    tailwind: {Tailwind, :install_and_run, [:revive_kbridge, ~w(--watch)]}
  ],
  live_reload: [
    web_console_logger: true,
    patterns: [
      ~r"priv/static/(?!uploads/).*(js|css|png|jpeg|jpg|gif|svg)$",
      ~r"lib/revive_kbridge_web/(controllers|live|components)/.*(ex|heex)$"
    ]
  ]

config :logger, :default_formatter, format: "[$level] $message\n"
config :phoenix, :stacktrace_depth, 20
config :phoenix, :plug_init_mode, :runtime
