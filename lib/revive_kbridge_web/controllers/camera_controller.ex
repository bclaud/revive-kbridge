defmodule ReviveKbridgeWeb.CameraController do
  use ReviveKbridgeWeb, :controller

  alias ReviveKbridge.Printer.Camera
  alias ReviveKbridgeWeb.CameraSocket

  def snapshot(conn, %{"id" => id_str}) do
    with {id, ""} <- Integer.parse(id_str),
         jpeg when is_binary(jpeg) and byte_size(jpeg) > 0 <- Camera.get_snapshot(id) do
      conn
      |> put_resp_content_type("image/jpeg")
      |> put_resp_header("cache-control", "no-store")
      |> send_resp(200, jpeg)
    else
      _ -> send_resp(conn, 503, "Camera unavailable")
    end
  end

  def stream(conn, %{"id" => id_str}) do
    with {id, ""} <- Integer.parse(id_str),
         :ok <- Camera.subscribe(id) do
      conn =
        conn
        |> put_resp_header("content-type", "multipart/x-mixed-replace; boundary=frame")
        |> put_resp_header("cache-control", "no-store")
        |> send_chunked(200)

      stream_mjpeg_loop(conn, id)
    else
      _ -> send_resp(conn, 503, "Camera unavailable")
    end
  end

  def fmp4(conn, %{"id" => id_str}) do
    case Integer.parse(id_str) do
      {id, ""} ->
        conn
        |> WebSockAdapter.upgrade(CameraSocket, %{printer_id: id}, timeout: 60_000)
        |> halt()

      _ ->
        send_resp(conn, 400, "Invalid printer id")
    end
  end

  defp stream_mjpeg_loop(conn, printer_id) do
    receive do
      {:camera_frame, ^printer_id, jpeg} ->
        chunk_data =
          "--frame\r\nContent-Type: image/jpeg\r\nContent-Length: #{byte_size(jpeg)}\r\n\r\n" <>
            jpeg <> "\r\n"

        case Plug.Conn.chunk(conn, chunk_data) do
          {:ok, conn} ->
            stream_mjpeg_loop(conn, printer_id)

          {:error, _} ->
            Camera.unsubscribe(printer_id)
            conn
        end
    after
      15_000 ->
        Camera.unsubscribe(printer_id)
        conn
    end
  end
end
