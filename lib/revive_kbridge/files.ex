defmodule ReviveKbridge.Files do
  @moduledoc """
  Manages G-code file storage on disk and metadata persistence in SQLite.
  """

  import Ecto.Query
  alias ReviveKbridge.Repo
  alias ReviveKbridge.Files.GcodeFile
  alias ReviveKbridge.GcodeMeta

  def gcode_dir do
    data_dir = Application.get_env(:revive_kbridge, :data_dir, "priv/data")
    dir = Path.join(data_dir, "gcodes")
    File.mkdir_p!(dir)
    dir
  end

  def list_files do
    Repo.all(from f in GcodeFile, order_by: [desc: f.inserted_at, desc: f.id])
  end

  def get_file(id), do: Repo.get(GcodeFile, id)

  def get_file_by_filename(filename) when is_binary(filename) do
    base = Path.basename(filename)

    Repo.one(
      from f in GcodeFile,
        where: f.filename == ^filename or f.filename == ^base,
        order_by: [desc: f.id],
        limit: 1
    )
  end

  def store_upload(filename, binary) when is_binary(filename) and is_binary(binary) do
    safe_name = Path.basename(filename)
    meta = GcodeMeta.parse(binary)
    unique_name = "#{String.slice(meta.md5, 0, 8)}_#{safe_name}"
    path = Path.join(gcode_dir(), unique_name)
    File.write!(path, binary)

    attrs = %{
      filename: safe_name,
      storage_path: path,
      size_bytes: byte_size(binary),
      md5: meta.md5,
      thumbnail_b64: meta.thumbnail_b64,
      est_print_time_sec: meta.est_print_time_sec,
      filament_used_mm: meta.filament_used_mm,
      layer_count: meta.layer_count,
      layer_height: meta.layer_height,
      first_layer_height: meta.first_layer_height,
      gcode_filaments: meta.gcode_filaments,
      objects_skip_parts: meta.objects_skip_parts
    }

    case Repo.one(from f in GcodeFile, where: f.md5 == ^meta.md5 and f.filename == ^safe_name, limit: 1) do
      nil ->
        %GcodeFile{} |> GcodeFile.changeset(attrs) |> Repo.insert()

      existing ->
        existing |> GcodeFile.changeset(attrs) |> Repo.update()
    end
  end

  def update_file_objects(filename, objects, svg_image \\ "") do
    case get_file_by_filename(filename) do
      nil ->
        {:error, :not_found}

      file ->
        file
        |> GcodeFile.changeset(%{
          objects_skip_parts: List.wrap(objects),
          svg_image: svg_image || file.svg_image
        })
        |> Repo.update()
    end
  end

  def delete_file(%GcodeFile{} = file) do
    if file.storage_path != "" and File.exists?(file.storage_path) do
      File.rm(file.storage_path)
    end

    Repo.delete(file)
  end
end
