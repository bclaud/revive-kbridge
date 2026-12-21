defmodule ReviveKbridge.Printers.Printer do
  use Ecto.Schema
  import Ecto.Changeset

  schema "printers" do
    field :name, :string
    field :ip, :string
    field :mqtt_port, :integer, default: 9883
    field :moonraker_port, :integer
    field :username, :string, default: ""
    field :password, :string, default: ""
    field :device_id, :string, default: ""
    field :mode_id, :string, default: "20030"
    field :model, :string, default: "Anycubic Kobra X"
    field :enabled, :boolean, default: true
    field :auto_leveling, :boolean, default: true
    field :vibration_compensation, :boolean, default: false
    field :camera_on_print, :boolean, default: false
    field :adapt_kobra_gcode, :boolean, default: true
    field :poll_interval_sec, :integer, default: 3
    field :power_on_url, :string, default: ""
    field :power_off_url, :string, default: ""
    field :power_status_url, :string, default: ""
    field :slot_profiles, :map, default: %{}

    timestamps(type: :utc_datetime)
  end

  @required_fields [:name, :ip, :moonraker_port]
  @optional_fields [
    :mqtt_port,
    :username,
    :password,
    :device_id,
    :mode_id,
    :model,
    :enabled,
    :auto_leveling,
    :vibration_compensation,
    :camera_on_print,
    :adapt_kobra_gcode,
    :poll_interval_sec,
    :power_on_url,
    :power_off_url,
    :power_status_url,
    :slot_profiles
  ]

  def changeset(printer, attrs) do
    printer
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate_required(@required_fields)
    |> validate_number(:mqtt_port, greater_than: 0, less_than: 65536)
    |> validate_number(:moonraker_port, greater_than: 0, less_than: 65536)
    |> validate_number(:poll_interval_sec, greater_than_or_equal_to: 1, less_than_or_equal_to: 60)
    |> unique_constraint(:moonraker_port)
  end
end
