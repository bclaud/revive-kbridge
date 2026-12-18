import Config

if config_env() != :test do
  default_data_dir =
    if config_env() == :prod do
      Path.expand("~/.local/share/revive-kbridge")
    else
      Path.expand("../priv/data", __DIR__)
    end

  data_dir =
    System.get_env("REVIVE_KBRIDGE_DATA_DIR") ||
      System.get_env("KX_DATA_DIR") ||
      default_data_dir

  File.mkdir_p!(data_dir)

  config :revive_kbridge,
    data_dir: data_dir,
    certs_dir:
      System.get_env("REVIVE_KBRIDGE_CERTS_DIR") ||
        System.get_env("KX_CERTS_DIR") ||
        Application.app_dir(:revive_kbridge, "priv/certs")

  if config_env() == :prod do
    database_path = System.get_env("DATABASE_PATH") || Path.join(data_dir, "revive_kbridge.db")
    port = String.to_integer(System.get_env("PORT") || "7120")

    secret_key_base =
      System.get_env("SECRET_KEY_BASE") ||
        :crypto.strong_rand_bytes(64) |> Base.url_encode64(padding: false)

    config :revive_kbridge, ReviveKbridge.Repo,
      database: database_path,
      pool_size: String.to_integer(System.get_env("POOL_SIZE") || "5")

    config :revive_kbridge, ReviveKbridgeWeb.Endpoint,
      url: [host: System.get_env("PHX_HOST") || "localhost", port: port],
      http: [ip: {0, 0, 0, 0}, port: port],
      check_origin: false,
      secret_key_base: secret_key_base,
      server: true
  end
end
