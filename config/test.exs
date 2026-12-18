import Config

config :revive_kbridge, ReviveKbridge.Repo,
  database: Path.expand("../priv/data/revive_kbridge_test#{System.get_env("MIX_TEST_PARTITION")}.db", __DIR__),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

config :revive_kbridge,
  start_fleet: false,
  start_moonraker_listeners: false,
  data_dir: Path.expand("../priv/data/test", __DIR__),
  certs_dir: Path.expand("../priv/certs", __DIR__)

config :revive_kbridge, ReviveKbridgeWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "test_secret_key_base_revive_kbridge_elixir_64_bytes_minimum_length_pad_1234567890",
  server: false

config :logger, level: :warning
config :phoenix, :plug_init_mode, :runtime
