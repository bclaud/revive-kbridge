defmodule ReviveKbridge.Printer.Supervisor do
  @moduledoc """
  `:rest_for_one` supervisor for a single printer's runtime subtree:
  State -> MqttClient -> Camera -> optional per-printer Moonraker Bandit listener.
  """

  use Supervisor
  alias ReviveKbridge.Printers.Printer

  def via(printer_id), do: {:via, Registry, {ReviveKbridge.PrinterRegistry, {:sup, printer_id}}}

  def start_link(%Printer{} = printer) do
    Supervisor.start_link(__MODULE__, printer, name: via(printer.id))
  end

  @impl true
  def init(%Printer{} = printer) do
    base_children = [
      {ReviveKbridge.Printer.State, printer},
      {ReviveKbridge.Printer.MqttClient, printer},
      {ReviveKbridge.Printer.Camera, printer}
    ]

    children =
      if Application.get_env(:revive_kbridge, :start_moonraker_listeners, true) and
           is_integer(printer.moonraker_port) and printer.moonraker_port > 0 do
        base_children ++
          [
            Supervisor.child_spec(
              {Bandit,
               plug: {ReviveKbridge.Moonraker.Router, printer_id: printer.id},
               port: printer.moonraker_port,
               ip: {0, 0, 0, 0}},
              id: {:moonraker_bandit, printer.id}
            )
          ]
      else
        base_children
      end

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
