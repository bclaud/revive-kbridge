defmodule ReviveKbridge.Repo do
  use Ecto.Repo,
    otp_app: :revive_kbridge,
    adapter: Ecto.Adapters.SQLite3
end
