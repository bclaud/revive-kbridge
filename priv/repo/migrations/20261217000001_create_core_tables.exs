defmodule ReviveKbridge.Repo.Migrations.CreateCoreTables do
  use Ecto.Migration

  def change do
    create table(:printers) do
      add :name, :string, null: false
      add :ip, :string, null: false
      add :mqtt_port, :integer, null: false, default: 9883
      add :moonraker_port, :integer, null: false
      add :username, :string, null: false, default: ""
      add :password, :string, null: false, default: ""
      add :device_id, :string, null: false, default: ""
      add :mode_id, :string, null: false, default: "20030"
      add :model, :string, null: false, default: "Anycubic Kobra X"
      add :enabled, :boolean, null: false, default: true
      add :auto_leveling, :boolean, null: false, default: true
      add :vibration_compensation, :boolean, null: false, default: false
      add :camera_on_print, :boolean, null: false, default: false
      add :poll_interval_sec, :integer, null: false, default: 3
      add :power_on_url, :string, null: false, default: ""
      add :power_off_url, :string, null: false, default: ""
      add :power_status_url, :string, null: false, default: ""
      add :slot_profiles, :map, null: false

      timestamps(type: :utc_datetime)
    end

    create unique_index(:printers, [:moonraker_port])

    create table(:gcode_files) do
      add :filename, :string, null: false
      add :storage_path, :string, null: false
      add :size_bytes, :integer, null: false, default: 0
      add :md5, :string, null: false, default: ""
      add :thumbnail_b64, :text, null: false, default: ""
      add :est_print_time_sec, :integer, null: false, default: 0
      add :filament_used_mm, :float, null: false, default: 0.0
      add :layer_count, :integer, null: false, default: 0
      add :layer_height, :float, null: false, default: 0.0
      add :first_layer_height, :float, null: false, default: 0.0
      add :gcode_filaments, {:array, :map}, null: false
      add :objects_skip_parts, {:array, :string}, null: false
      add :svg_image, :text, null: false, default: ""

      timestamps(type: :utc_datetime)
    end

    create index(:gcode_files, [:filename])

    create table(:print_jobs) do
      add :printer_id, references(:printers, on_delete: :delete_all), null: false
      add :gcode_file_id, references(:gcode_files, on_delete: :nilify_all)
      add :filename, :string, null: false
      add :status, :string, null: false, default: "printing"
      add :started_at, :utc_datetime
      add :ended_at, :utc_datetime
      add :duration_sec, :integer, null: false, default: 0
      add :filament_assignments, :map, null: false

      timestamps(type: :utc_datetime)
    end

    create index(:print_jobs, [:printer_id, :started_at])
  end
end
