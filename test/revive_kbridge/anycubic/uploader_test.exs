defmodule ReviveKbridge.Anycubic.UploaderTest do
  use ExUnit.Case, async: true

  alias ReviveKbridge.Anycubic.Uploader

  test "streams multipart file in chunks and emits monotonic uploading then processing progress" do
    {:ok, listen_sock} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen_sock)

    tmp_path =
      Path.join(System.tmp_dir!(), "uploader_stream_#{System.unique_integer([:positive])}.gcode")

    payload = :binary.copy("G1 X10 Y10 E0.1\n", 16_384)
    total_size = byte_size(payload)
    File.write!(tmp_path, payload)

    parent = self()

    server_pid =
      spawn(fn ->
        {:ok, sock} = :gen_tcp.accept(listen_sock)
        req = read_until_body_complete(sock, <<>>)
        send(parent, {:received_req, req})

        resp_body = ~s({"code":200,"msg":"ok"})

        resp =
          "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{byte_size(resp_body)}\r\nConnection: close\r\n\r\n" <>
            resp_body

        :ok = :gen_tcp.send(sock, resp)
        :gen_tcp.close(sock)
      end)

    on_exit(fn ->
      File.rm(tmp_path)
      Process.exit(server_pid, :kill)
      :gen_tcp.close(listen_sock)
    end)

    assert {:ok, %{"code" => 200, "msg" => "ok"}} =
             Uploader.upload_gcode("127.0.0.1", "http://127.0.0.1:18910/upload?s=tok123", tmp_path, "big_plate.gcode",
               port: port,
               chunk_size: 16_384,
               throttle_ms: 0,
               on_progress: fn evt -> send(parent, {:progress, evt}) end
             )

    assert_receive {:received_req, raw_req}, 2_000
    [raw_headers, raw_body] = :binary.split(raw_req, "\r\n\r\n")
    assert raw_headers =~ "POST /gcode_upload?s=tok123 HTTP/1.1"
    assert raw_headers =~ "X-File-Length: #{total_size}"
    assert raw_headers =~ "Content-Length: #{byte_size(raw_body)}"
    assert raw_body =~ ~s(name="filename"\r\n\r\nbig_plate.gcode\r\n)
    assert raw_body =~ payload

    events = drain_progress([])
    assert hd(events).phase == :uploading
    assert hd(events).sent_bytes == 0
    assert hd(events).total_bytes == total_size

    last = List.last(events)
    assert last.phase == :processing
    assert last.sent_bytes == total_size
    assert last.total_bytes == total_size

    uploading_sent =
      events
      |> Enum.filter(&(&1.phase == :uploading))
      |> Enum.map(& &1.sent_bytes)

    assert length(uploading_sent) >= 3
    assert uploading_sent == Enum.sort(uploading_sent)
  end

  test "throttles intermediate uploading progress callbacks when throttle_ms is high" do
    {:ok, listen_sock} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen_sock)

    tmp_path =
      Path.join(System.tmp_dir!(), "uploader_throttle_#{System.unique_integer([:positive])}.gcode")

    payload = :binary.copy("G1 X5 Y5 E0.2\n", 10_000)
    File.write!(tmp_path, payload)

    server_pid =
      spawn(fn ->
        {:ok, sock} = :gen_tcp.accept(listen_sock)
        _req = read_until_body_complete(sock, <<>>)
        body = ~s({"code":200})

        :ok =
          :gen_tcp.send(
            sock,
            "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body
          )

        :gen_tcp.close(sock)
      end)

    on_exit(fn ->
      File.rm(tmp_path)
      Process.exit(server_pid, :kill)
      :gen_tcp.close(listen_sock)
    end)

    parent = self()

    assert {:ok, %{"code" => 200}} =
             Uploader.upload_gcode("127.0.0.1", "http://127.0.0.1:18910/upload?s=tok", tmp_path, "plate.gcode",
               port: port,
               chunk_size: 4_096,
               throttle_ms: 5_000,
               on_progress: fn evt -> send(parent, {:progress, evt}) end
             )

    events = drain_progress([])
    assert Enum.map(events, & &1.phase) == [:uploading, :processing]
    assert hd(events).sent_bytes == 0
    assert List.last(events).sent_bytes == byte_size(payload)
  end

  defp read_until_body_complete(sock, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [headers, body] ->
        content_len =
          case Regex.run(~r/Content-Length:\s*(\d+)/i, headers) do
            [_, n] -> String.to_integer(n)
            _ -> 0
          end

        if byte_size(body) >= content_len do
          acc
        else
          read_more(sock, acc)
        end

      _ ->
        read_more(sock, acc)
    end
  end

  defp read_more(sock, acc) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, chunk} -> read_until_body_complete(sock, acc <> chunk)
      {:error, _} -> acc
    end
  end

  defp drain_progress(acc) do
    receive do
      {:progress, evt} -> drain_progress([evt | acc])
    after
      50 -> Enum.reverse(acc)
    end
  end
end
