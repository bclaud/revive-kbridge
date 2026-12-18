defmodule ReviveKbridge.Anycubic.Uploader do
  @moduledoc """
  Uploads G-code files directly to the Anycubic printer's HTTP server on port 18910
  (`POST /gcode_upload?s=<token>`).
  """

  @doc """
  Uploads a G-code file on disk to the printer using the session token inside `upload_url`.
  """
  def upload_gcode(host, upload_url, filepath, remote_filename \\ nil) do
    with {:ok, token} <- extract_token(upload_url),
         {:ok, file_data} <- File.read(filepath) do
      name = remote_filename || Path.basename(filepath)
      boundary = "------------------------a3a050b927d92a4c"
      sep = "--#{boundary}\r\n"
      end_mark = "--#{boundary}--\r\n"

      part_filename =
        sep <>
          ~s(Content-Disposition: form-data; name="filename"\r\n\r\n) <>
          name <> "\r\n"

      part_gcode =
        sep <>
          ~s(Content-Disposition: form-data; name="gcode"; filename="#{name}"\r\n) <>
          "Content-Type: application/octet-stream\r\n\r\n" <>
          file_data <> "\r\n"

      body = part_filename <> part_gcode <> end_mark
      device_uuid = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

      headers =
        "POST /gcode_upload?s=#{token} HTTP/1.1\r\n" <>
          "Host: #{host}:18910\r\n" <>
          "User-Agent: AnycubicSlicerNext/1.3.9.4\r\n" <>
          "Accept: */*\r\n" <>
          "X-BBL-Client-Name: AnycubicSlicerNext\r\n" <>
          "X-BBL-Client-Type: slicer\r\n" <>
          "X-BBL-Client-Version: 01.03.09.04\r\n" <>
          "X-BBL-Device-ID: #{device_uuid}\r\n" <>
          "X-BBL-Language: en-US\r\n" <>
          "X-BBL-OS-Type: linux\r\n" <>
          "X-BBL-OS-Version: 10.0.26200\r\n" <>
          "X-File-Length: #{byte_size(file_data)}\r\n" <>
          "Content-Type: multipart/form-data; boundary=#{boundary}\r\n" <>
          "Content-Length: #{byte_size(body)}\r\n" <>
          "Connection: close\r\n\r\n"

      send_raw_http(host, 18910, headers <> body)
    end
  end

  defp extract_token(url) when is_binary(url) do
    case String.split(url, "?s=", parts: 2) do
      [_, token] when token != "" -> {:ok, token}
      _ -> {:error, :missing_upload_token}
    end
  end

  defp extract_token(_), do: {:error, :missing_upload_token}

  defp send_raw_http(host, port, payload) do
    host_charlist = String.to_charlist(host)

    case :gen_tcp.connect(host_charlist, port, [:binary, active: false, packet: :raw], 10_000) do
      {:ok, sock} ->
        try do
          with :ok <- :gen_tcp.send(sock, payload),
               {:ok, response} <- recv_all(sock, []) do
            parse_http_json(response)
          end
        after
          :gen_tcp.close(sock)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 180_000) do
      {:ok, chunk} -> recv_all(sock, [chunk | acc])
      {:error, :closed} -> {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}
      {:error, :timeout} -> {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}
      {:error, reason} -> {:error, reason}
    end
  end

  defp parse_http_json(response) do
    resp_body =
      case :binary.split(response, "\r\n\r\n") do
        [_, body] -> body
        [body] -> body
      end

    case Jason.decode(resp_body) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _} -> {:error, {:unexpected_upload_response, String.slice(resp_body, 0, 200)}}
    end
  end
end
