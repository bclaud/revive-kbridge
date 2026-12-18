defmodule ReviveKbridge.Files.GcodeFile do
  use Ecto.Schema
  import Ecto.Changeset

  schema "gcode_files" do
    field :filename, :string
    field :storage_path, :string
    field :size_bytes, :integer, default: 0
    field :md5, :string, default: ""
    field :thumbnail_b64, :string, default: ""
    field :est_print_time_sec, :integer, default: 0
    field :filament_used_mm, :float, default: 0.0
    field :layer_count, :integer, default: 0
    field :layer_height, :float, default: 0.0
    field :first_layer_height, :float, default: 0.0
    field :gcode_filaments, {:array, :map}, default: []
    field :objects_skip_parts, {:array, :string}, default: []
    field :svg_image, :string, default: ""

    timestamps(type: :utc_datetime)
  end

  def changeset(gcode_file, attrs) do
    gcode_file
    |> cast(attrs, [
      :filename,
      :storage_path,
      :size_bytes,
      :md5,
      :thumbnail_b64,
      :est_print_time_sec,
      :filament_used_mm,
      :layer_count,
      :layer_height,
      :first_layer_height,
      :gcode_filaments,
      :objects_skip_parts,
      :svg_image
    ])
    |> validate_required([:filename, :storage_path])
  end
end
