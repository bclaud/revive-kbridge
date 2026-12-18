defmodule ReviveKbridge.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    if :ets.whereis(:revive_kbridge_thumb_cache) == :undefined do
      :ets.new(:revive_kbridge_thumb_cache, [:named_table, :public, :set, read_concurrency: true])
    end

    children =
      [
        ReviveKbridge.Repo,
        {Phoenix.PubSub, name: ReviveKbridge.PubSub},
        {Registry, keys: :unique, name: ReviveKbridge.PrinterRegistry},
        {DynamicSupervisor, strategy: :one_for_one, name: ReviveKbridge.Fleet.Supervisor},
        ReviveKbridgeWeb.Endpoint
      ] ++ fleet_boot_children()

    opts = [strategy: :one_for_one, name: ReviveKbridge.Supervisor]
    Supervisor.start_link(children, opts)
  end

  @impl true
  def config_change(changed, _new, removed) do
    ReviveKbridgeWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  defp fleet_boot_children do
    if Application.get_env(:revive_kbridge, :start_fleet, true) do
      [{Task, fn -> ReviveKbridge.Fleet.start_all_enabled() end}]
    else
      []
    end
  end
end
