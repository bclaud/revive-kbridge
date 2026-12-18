defmodule ReviveKbridge.Anycubic.Uploader do
  @moduledoc """
  Streams G-code files directly to the Anycubic printer's HTTP server on port 18910
  (`POST /gcode_upload?s=<token>`) in fixed chunks with throttled progress callbacks.
  """

  require Logger

  @default_port 18910
  @default_chunk_size 65_536
  @default_throttle_ms 200

  @doc """
  Streams a G-code file on disk to the printer using the session token inside `upload_url`.

  Supported options:
    * `:port` - target TCP port (default `18910`)
    * `:chunk_size` - bytes read/sent per TCP write (default `65_536`)
    * `:throttle_ms` - minimum milliseconds between intermediate progress callbacks (default `200`)
    * `:on_progress` - 1-arity callback invoked with `%{phase, sent_bytes, total_bytes, speed_bps}`
  """
  def upload_gcode(host, upload_url, filepath, remote_filename \\ nil, opts \\ []) do
    port = Keyword.get(opts, :port, @default_port)
    chunk_size = max(1024, Keyword.get(opts, :chunk_size, @default_chunk_size))
    throttle_ms = max(0, Keyword.get(opts, :throttle_ms, @default_throttle_ms))
    on_progress = Keyword.get(opts, :on_progress)

    with {:ok, token} <- extract_token(upload_url),
         {:ok, %{size: file_size}} <- File.stat(filepath) do
      name = remote_filename || Path.basename(filepath)
      boundary = "------------------------a3a050b927d92a4c"
      sep = "--#{boundary}\r\n"
      end_mark = "--#{boundary}--\r\n"

      part_filename =
        sep <>
          ~s(Content-Disposition: form-data; name="filename"\r\n\r\n) <>
          name <> "\r\n"

      part_gcode_header =
        sep <>
          ~s(Content-Disposition: form-data; name="gcode"; filename="#{name}"\r\n) <>
          "Content-Type: application/octet-stream\r\n\r\n"

      suffix = "\r\n" <> end_mark

      body_length =
        byte_size(part_filename) + byte_size(part_gcode_header) + file_size + byte_size(suffix)

      device_uuid = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

      headers =
        "POST /gcode_upload?s=#{token} HTTP/1.1\r\n" <>
          "Host: #{host}:#{port}\r\n" <>
          "User-Agent: AnycubicSlicerNext/1.3.9.4\r\n" <>
          "Accept: */*\r\n" <>
          "X-BBL-Client-Name: AnycubicSlicerNext\r\n" <>
          "X-BBL-Client-Type: slicer\r\n" <>
          "X-BBL-Client-Version: 01.03.09.04\r\n" <>
          "X-BBL-Device-ID: #{device_uuid}\r\n" <>
          "X-BBL-Language: en-US\r\n" <>
          "X-BBL-OS-Type: linux\r\n" <>
          "X-BBL-OS-Version: 10.0.26200\r\n" <>
          "X-File-Length: #{file_size}\r\n" <>
          "Content-Type: multipart/form-data; boundary=#{boundary}\r\n" <>
          "Content-Length: #{body_length}\r\n" <>
          "Connection: close\r\n\r\n"

      prefix = headers <> part_filename <> part_gcode_header

      case stream_raw_http(host, port, prefix, filepath, file_size, suffix, chunk_size, throttle_ms, on_progress) do
        {:ok, _} = ok ->
          ok

        {:error, reason} = err ->
          Logger.warning("[Uploader] Failed uploading #{name} to #{host}:#{port}: #{inspect(reason)}")
          err
      end
    else
      {:error, reason} = err ->
        Logger.warning("[Uploader] Upload precheck failed for #{filepath}: #{inspect(reason)}")
        err
    end
  end

  defp extract_token(url) when is_binary(url) do
    case String.split(url, "?s=", parts: 2) do
      [_, token] when token != "" -> {:ok, token}
      _ -> {:error, :missing_upload_token}
    end
  end

  defp extract_token(_), do: {:error, :missing_upload_token}

  defp stream_raw_http(host, port, prefix, filepath, file_size, suffix, chunk_size, throttle_ms, on_progress) do
    host_charlist = String.to_charlist(host)

    case :gen_tcp.connect(host_charlist, port, [:binary, active: false, packet: :raw], 10_000) do
      {:ok, sock} ->
        try do
          started_ms = System.monotonic_time(:millisecond)
          emit_progress(on_progress, :uploading, 0, file_size, 0)

          with :ok <- :gen_tcp.send(sock, prefix),
               {:ok, final_bps} <-
                 stream_file_chunks(sock, filepath, file_size, chunk_size, throttle_ms, started_ms, on_progress),
               :ok <- :gen_tcp.send(sock, suffix),
               _ = emit_progress(on_progress, :processing, file_size, file_size, final_bps),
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

  defp stream_file_chunks(sock, filepath, total_bytes, chunk_size, throttle_ms, started_ms, on_progress) do
    case File.open(filepath, [:read, :binary, :raw]) do
      {:ok, fd} ->
        try do
          do_stream_chunks(fd, sock, 0, total_bytes, chunk_size, throttle_ms, started_ms, started_ms, on_progress)
        after
          File.close(fd)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp do_stream_chunks(fd, sock, sent, total, chunk_size, throttle_ms, started_ms, last_emit_ms, on_progress) do
    case :file.read(fd, chunk_size) do
      {:ok, chunk} ->
        case :gen_tcp.send(sock, chunk) do
          :ok ->
            next_sent = sent + byte_size(chunk)
            now_ms = System.monotonic_time(:millisecond)

            next_emit_ms =
              if on_progress != nil and now_ms - last_emit_ms >= throttle_ms do
                bps = compute_speed_bps(next_sent, now_ms - started_ms)
                emit_progress(on_progress, :uploading, next_sent, total, bps)
                now_ms
              else
                last_emit_ms
              end

            do_stream_chunks(fd, sock, next_sent, total, chunk_size, throttle_ms, started_ms, next_emit_ms, on_progress)

          {:error, reason} ->
            {:error, reason}
        end

      :eof ->
        elapsed_ms = System.monotonic_time(:millisecond) - started_ms
        {:ok, compute_speed_bps(sent, elapsed_ms)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp compute_speed_bps(bytes, elapsed_ms) when elapsed_ms > 0, do: round(bytes * 1000 / elapsed_ms)
  defp compute_speed_bps(_bytes, _elapsed_ms), do: 0

  defp emit_progress(nil, _phase, _sent, _total, _bps), do: :ok

  defp emit_progress(cb, phase, sent, total, bps) when is_function(cb, 1) do
    cb.(%{
      phase: phase,
      sent_bytes: sent,
      total_bytes: total,
      speed_bps: bps
    })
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
