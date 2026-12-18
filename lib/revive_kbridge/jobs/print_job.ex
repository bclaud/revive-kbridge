defmodule ReviveKbridge.Jobs.PrintJob do
  use Ecto.Schema
  import Ecto.Changeset

  schema "print_jobs" do
    belongs_to :printer, ReviveKbridge.Printers.Printer
    belongs_to :gcode_file, ReviveKbridge.Files.GcodeFile

    field :filename, :string
    field :status, :string, default: "printing"
    field :started_at, :utc_datetime
    field :ended_at, :utc_datetime
    field :duration_sec, :integer, default: 0
    field :filament_assignments, :map, default: %{}

    timestamps(type: :utc_datetime)
  end

  def changeset(job, attrs) do
    job
    |> cast(attrs, [
      :printer_id,
      :gcode_file_id,
      :filename,
      :status,
      :started_at,
      :ended_at,
      :duration_sec,
      :filament_assignments
    ])
    |> validate_required([:printer_id, :filename, :status])
  end
end
