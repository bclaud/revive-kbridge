defmodule ReviveKbridgeWeb.FileController do
  use ReviveKbridgeWeb, :controller

  alias ReviveKbridge.Files

  def download(conn, %{"id" => id_str}) do
    with {id, ""} <- Integer.parse(id_str),
         gf when not is_nil(gf) <- Files.get_file(id),
         true <- gf.storage_path != "" and File.exists?(gf.storage_path) do
      send_download(conn, {:file, gf.storage_path}, filename: gf.filename)
    else
      _ -> send_resp(conn, 404, "File not found")
    end
  end
end
