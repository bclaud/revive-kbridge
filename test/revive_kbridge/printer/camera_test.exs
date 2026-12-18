defmodule ReviveKbridge.Printer.CameraTest do
  use ExUnit.Case, async: false

  alias ReviveKbridge.Printer.Camera
  alias ReviveKbridge.Printers.Printer

  test "does not sleep on HTTP 429 Retry-After: 3600 and reports error quickly" do
    {:ok, listen_sock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen_sock)

    server_pid =
      spawn(fn ->
        accept_429_loop(listen_sock)
      end)

    printer = %Printer{id: 999_001, name: "Mock K4", ip: "127.0.0.1", moonraker_port: 17_999}
    {:ok, cam_pid} = start_supervised({Camera, printer})

    on_exit(fn ->
      Process.exit(server_pid, :kill)
      :gen_tcp.close(listen_sock)
    end)

    Camera.set_url(printer.id, "http://127.0.0.1:#{port}/flv")
    assert :ok = Camera.subscribe_fmp4(printer.id)

    # First 429 triggers one stop_camera + 1s + start_camera + 1.5s retry, second 429 emits final error without sleeping 3600s
    assert_receive {:fmp4_status, 999_001, "Starting printer camera capture (retrying…)"}, 1_000
    assert_receive {:fmp4_error, 999_001, "HTTP 429: Camera locked on printer" <> _}, 4_500
    assert Process.alive?(cam_pid)
  end

  test "streams FLV H.264 over HTTP 206 Partial Content" do
    {:ok, listen_sock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen_sock)

    sps = <<0x67, 66, 0, 30, 0xD9, 0x00, 0xA0, 0x47, 0xFE, 0x88>>
    pps = <<0x68, 0xCE, 0x3C, 0x80>>
    avcc = <<1, 66, 0, 30, 0xFF, 0xE1, byte_size(sps)::16, sps::binary, 1, byte_size(pps)::16, pps::binary>>

    flv_body =
      <<"FLV", 1, 1, 9::32, 0::32>> <>
        flv_tag(9, 0, <<0x17, 0, 0::24, avcc::binary>>) <>
        flv_tag(9, 100, <<0x17, 1, 0::24, 0, 0, 0, 4, 0x65, 1, 2, 3>>) <>
        flv_tag(9, 140, <<0x27, 1, 0::24, 0, 0, 0, 4, 0x41, 4, 5, 6>>)

    server_pid =
      spawn(fn ->
        case :gen_tcp.accept(listen_sock) do
          {:ok, sock} ->
            _ = :gen_tcp.recv(sock, 0, 1_000)

            resp =
              "HTTP/1.1 206 Partial Content\r\n" <>
                "Content-Type: video/x-flv\r\n" <>
                "Content-Length: #{byte_size(flv_body)}\r\n" <>
                "Connection: close\r\n\r\n" <>
                flv_body

            _ = :gen_tcp.send(sock, resp)
            :gen_tcp.close(sock)

          _ ->
            :ok
        end
      end)

    printer = %Printer{id: 999_002, name: "Mock KX", ip: "127.0.0.1", moonraker_port: 17_998}
    {:ok, _cam_pid} = start_supervised({Camera, printer})

    on_exit(fn ->
      Process.exit(server_pid, :kill)
      :gen_tcp.close(listen_sock)
    end)

    Camera.set_url(printer.id, "http://127.0.0.1:#{port}/live/tok")
    assert :ok = Camera.subscribe_fmp4(printer.id)

    assert_receive {:fmp4_init, 999_002, "avc1.42001e", _init_seg}, 2_000
    assert_receive {:fmp4_media, 999_002, _media_seg, true}, 2_000
  end

  test "Camera.stop/1 stops an active fMP4 stream and notifies subscribers" do
    {:ok, listen_sock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen_sock)

    sps = <<0x67, 66, 0, 30, 0xD9, 0x00, 0xA0, 0x47, 0xFE, 0x88>>
    pps = <<0x68, 0xCE, 0x3C, 0x80>>
    avcc = <<1, 66, 0, 30, 0xFF, 0xE1, byte_size(sps)::16, sps::binary, 1, byte_size(pps)::16, pps::binary>>

    flv_body =
      <<"FLV", 1, 1, 9::32, 0::32>> <>
        flv_tag(9, 0, <<0x17, 0, 0::24, avcc::binary>>) <>
        flv_tag(9, 100, <<0x17, 1, 0::24, 0, 0, 0, 4, 0x65, 1, 2, 3>>) <>
        flv_tag(9, 140, <<0x27, 1, 0::24, 0, 0, 0, 4, 0x41, 4, 5, 6>>)

    server_pid =
      spawn(fn ->
        case :gen_tcp.accept(listen_sock) do
          {:ok, sock} ->
            _ = :gen_tcp.recv(sock, 0, 1_000)

            resp =
              "HTTP/1.1 206 Partial Content\r\n" <>
                "Content-Type: video/x-flv\r\n\r\n" <>
                flv_body

            _ = :gen_tcp.send(sock, resp)
            Process.sleep(5_000)
            :gen_tcp.close(sock)

          _ ->
            :ok
        end
      end)

    printer = %Printer{id: 999_003, name: "Mock Stop", ip: "127.0.0.1", moonraker_port: 17_997}
    {:ok, cam_pid} = start_supervised({Camera, printer})

    on_exit(fn ->
      Process.exit(server_pid, :kill)
      :gen_tcp.close(listen_sock)
    end)

    Camera.set_url(printer.id, "http://127.0.0.1:#{port}/live/tok")
    assert :ok = Camera.subscribe_fmp4(printer.id)

    assert_receive {:fmp4_init, 999_003, "avc1.42001e", _init_seg}, 2_000
    assert_receive {:fmp4_media, 999_003, _media_seg, true}, 2_000

    Camera.stop(printer.id)
    assert_receive {:fmp4_stopped, 999_003}, 1_000
    refute_receive {:fmp4_error, 999_003, _}, 200
    assert :sys.get_state(cam_pid).fmp4_task == nil
    assert :sys.get_state(cam_pid).stopped == true
  end

  test "streams FLV H.264 over HTTP/1.1 Transfer-Encoding: chunked" do
    {:ok, listen_sock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen_sock)

    sps = <<0x67, 66, 0, 30, 0xD9, 0x00, 0xA0, 0x47, 0xFE, 0x88>>
    pps = <<0x68, 0xCE, 0x3C, 0x80>>
    avcc = <<1, 66, 0, 30, 0xFF, 0xE1, byte_size(sps)::16, sps::binary, 1, byte_size(pps)::16, pps::binary>>

    part1 =
      <<"FLV", 1, 1, 9::32, 0::32>> <>
        flv_tag(9, 0, <<0x17, 0, 0::24, avcc::binary>>)

    part2 =
      flv_tag(9, 100, <<0x17, 1, 0::24, 0, 0, 0, 4, 0x65, 1, 2, 3>>) <>
        flv_tag(9, 140, <<0x27, 1, 0::24, 0, 0, 0, 4, 0x41, 4, 5, 6>>)

    chunk1 = Integer.to_string(byte_size(part1), 16) <> "\r\n" <> part1 <> "\r\n"
    chunk2 = Integer.to_string(byte_size(part2), 16) <> "\r\n" <> part2 <> "\r\n"

    server_pid =
      spawn(fn ->
        case :gen_tcp.accept(listen_sock) do
          {:ok, sock} ->
            _ = :gen_tcp.recv(sock, 0, 1_000)

            hdrs =
              "HTTP/1.1 200 OK\r\nContent-Type: video/x-flv\r\nTransfer-Encoding: chunked\r\n\r\n"

            _ = :gen_tcp.send(sock, hdrs <> chunk1)
            Process.sleep(30)
            _ = :gen_tcp.send(sock, chunk2)
            Process.sleep(500)
            :gen_tcp.close(sock)

          _ ->
            :ok
        end
      end)

    printer = %Printer{id: 999_004, name: "Mock Chunked", ip: "127.0.0.1", moonraker_port: 17_996}
    {:ok, _cam_pid} = start_supervised({Camera, printer})

    on_exit(fn ->
      Process.exit(server_pid, :kill)
      :gen_tcp.close(listen_sock)
    end)

    Camera.set_url(printer.id, "http://127.0.0.1:#{port}/live/chunked")
    assert :ok = Camera.subscribe_fmp4(printer.id)

    assert_receive {:fmp4_init, 999_004, "avc1.42001e", _init_seg}, 2_000
    assert_receive {:fmp4_media, 999_004, _media_seg, true}, 2_000
  end

  defp flv_tag(kind, ts, body) do
    size = byte_size(body)
    ts_low = Bitwise.band(ts, 0xFFFFFF)
    ts_high = Bitwise.band(Bitwise.bsr(ts, 24), 0xFF)
    tag = <<kind::8, size::24, ts_low::24, ts_high::8, 0::24, body::binary>>
    tag <> <<byte_size(tag)::32>>
  end

  defp accept_429_loop(listen_sock) do
    case :gen_tcp.accept(listen_sock) do
      {:ok, sock} ->
        _ = :gen_tcp.recv(sock, 0, 1_000)

        resp =
          "HTTP/1.1 429 Too Many Requests\r\n" <>
            "Retry-After: 3600\r\n" <>
            "Content-Length: 0\r\n" <>
            "Connection: close\r\n\r\n"

        _ = :gen_tcp.send(sock, resp)
        :gen_tcp.close(sock)
        accept_429_loop(listen_sock)

      {:error, _} ->
        :ok
    end
  end
end
