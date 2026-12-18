defmodule ReviveKbridge.Printer.Camera do
  @moduledoc """
  Per-printer camera manager supporting:
  1. Single-connection direct `:gen_tcp` HTTP-FLV -> fMP4 (MSE) remuxing via `ReviveKbridge.Camera.FlvRemuxer`
     with automatic stall detection and coordinated `stopCapture`/`startCapture` 429 recovery.
  2. Lazy `ffmpeg` Port demuxing for JPEG snapshots and non-FLV streams (RTSP / MJPEG fallback).
  """

  use GenServer
  require Logger

  alias ReviveKbridge.Camera.FlvRemuxer
  alias ReviveKbridge.Printer.MqttClient
  alias ReviveKbridge.Printers.Printer

  @jpeg_soi <<0xFF, 0xD8>>
  @jpeg_eoi <<0xFF, 0xD9>>
  @idle_timeout_ms 20_000
  @header_timeout_ms 10_000
  @stall_timeout_ms 10_000

  defstruct [
    :printer_id,
    :port,
    :idle_timer,
    :fmp4_task,
    :fmp4_ref,
    :retry_task,
    :fmp4_codec,
    :fmp4_init,
    :last_error,
    camera_url: "",
    latest_jpeg: nil,
    subscribers: MapSet.new(),
    fmp4_subscribers: MapSet.new(),
    capture_retried: false,
    resetting: false,
    stopped: false,
    buf: <<>>
  ]

  def via(printer_id), do: {:via, Registry, {ReviveKbridge.PrinterRegistry, {:camera, printer_id}}}

  def start_link(%Printer{} = printer) do
    GenServer.start_link(__MODULE__, printer, name: via(printer.id))
  end

  def set_url(printer_id, url) when is_binary(url) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:camera, printer_id}) do
      [{pid, _}] -> GenServer.cast(pid, {:set_url, url})
      [] -> :ok
    end
  end

  def get_snapshot(printer_id) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:camera, printer_id}) do
      [{pid, _}] -> GenServer.call(pid, :get_snapshot)
      [] -> nil
    end
  end

  def subscribe(printer_id) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:camera, printer_id}) do
      [{pid, _}] -> GenServer.call(pid, {:subscribe, self()})
      [] -> {:error, :not_running}
    end
  end

  def unsubscribe(printer_id) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:camera, printer_id}) do
      [{pid, _}] -> GenServer.cast(pid, {:unsubscribe, self()})
      [] -> :ok
    end
  end

  def subscribe_fmp4(printer_id) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:camera, printer_id}) do
      [{pid, _}] -> GenServer.call(pid, {:subscribe_fmp4, self()})
      [] -> {:error, :not_running}
    end
  end

  def unsubscribe_fmp4(printer_id) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:camera, printer_id}) do
      [{pid, _}] -> GenServer.cast(pid, {:unsubscribe_fmp4, self()})
      [] -> :ok
    end
  end

  def start(printer_id) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:camera, printer_id}) do
      [{pid, _}] -> GenServer.cast(pid, :start)
      [] -> :ok
    end
  end

  def cycle_reset(printer_id) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:camera, printer_id}) do
      [{pid, _}] -> GenServer.cast(pid, :cycle_reset)
      [] -> :ok
    end
  end

  def reset(printer_id) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:camera, printer_id}) do
      [{pid, _}] -> GenServer.cast(pid, :reset)
      [] -> :ok
    end
  end

  def stop(printer_id) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:camera, printer_id}) do
      [{pid, _}] -> GenServer.cast(pid, :stop)
      [] -> :ok
    end
  end

  @impl true
  def init(%Printer{} = printer) do
    {:ok, %__MODULE__{printer_id: printer.id}}
  end

  @impl true
  def handle_call(:get_snapshot, _from, state) do
    state = state |> touch_idle_timer() |> ensure_started()
    {:reply, state.latest_jpeg, state}
  end

  def handle_call({:subscribe, pid}, _from, state) do
    Process.monitor(pid)
    subs = MapSet.put(state.subscribers, pid)
    state = %{state | subscribers: subs} |> cancel_idle_timer() |> ensure_started()

    if state.latest_jpeg do
      send(pid, {:camera_frame, state.printer_id, state.latest_jpeg})
    end

    {:reply, :ok, state}
  end

  def handle_call({:subscribe_fmp4, pid}, _from, state) do
    Process.monitor(pid)
    subs = MapSet.put(state.fmp4_subscribers, pid)
    state = %{state | fmp4_subscribers: subs, stopped: false}

    cond do
      state.camera_url == "" ->
        send(pid, {:fmp4_error, state.printer_id, "Waiting for camera URL from printer (try clicking Start)"})

        state =
          if not state.capture_retried and is_nil(state.retry_task) do
            Task.start(fn -> MqttClient.start_camera(state.printer_id) end)
            %{state | capture_retried: true}
          else
            state
          end

        {:reply, :ok, state}

      not http_url?(state.camera_url) ->
        send(pid, {:fmp4_unsupported, state.printer_id})
        {:reply, :ok, state}

      state.resetting ->
        send(pid, {:fmp4_status, state.printer_id, "Resetting printer camera capture…"})
        {:reply, :ok, state}

      true ->
        state = ensure_fmp4_started(%{state | last_error: nil})

        if state.fmp4_codec && state.fmp4_init do
          send(pid, {:fmp4_init, state.printer_id, state.fmp4_codec, state.fmp4_init})
        end

        {:reply, :ok, state}
    end
  end

  @impl true
  def handle_cast({:set_url, url}, state) do
    if url != "" and url != state.camera_url do
      was_mjpeg? = state.port != nil
      was_fmp4? = state.fmp4_task != nil

      state =
        state
        |> cancel_retry_task()
        |> stop_port()
        |> stop_fmp4()
        |> Map.merge(%{camera_url: url, capture_retried: false, resetting: false, last_error: nil})

      state =
        if not state.stopped and (was_mjpeg? or MapSet.size(state.subscribers) > 0),
          do: ensure_started(state),
          else: state

      state =
        if not state.stopped and (was_fmp4? or MapSet.size(state.fmp4_subscribers) > 0) and http_url?(url),
          do: ensure_fmp4_started(state),
          else: state

      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  def handle_cast({:unsubscribe, pid}, state) do
    subs = MapSet.delete(state.subscribers, pid)
    state = %{state | subscribers: subs}
    state = if MapSet.size(subs) == 0, do: touch_idle_timer(state), else: state
    {:noreply, state}
  end

  def handle_cast({:unsubscribe_fmp4, pid}, state) do
    subs = MapSet.delete(state.fmp4_subscribers, pid)
    state = %{state | fmp4_subscribers: subs}
    state = if MapSet.size(subs) == 0, do: state |> cancel_retry_task() |> stop_fmp4(), else: state
    {:noreply, state}
  end

  def handle_cast(:start, state) do
    state = %{state | stopped: false, capture_retried: false, last_error: nil}

    cond do
      state.fmp4_task != nil or state.resetting ->
        {:noreply, state}

      state.camera_url == "" ->
        Task.start(fn -> MqttClient.start_camera(state.printer_id) end)
        {:noreply, %{state | capture_retried: true}}

      MapSet.size(state.fmp4_subscribers) > 0 and http_url?(state.camera_url) ->
        {:noreply, ensure_fmp4_started(state)}

      true ->
        {:noreply, state}
    end
  end

  def handle_cast(:cycle_reset, state) do
    state =
      state
      |> cancel_retry_task()
      |> stop_port()
      |> stop_fmp4()
      |> Map.merge(%{stopped: false, capture_retried: true, resetting: true, last_error: nil})

    notify_fmp4_status(state, "Resetting printer camera capture…")

    cam_pid = self()
    printer_id = state.printer_id

    {:ok, retry_pid} =
      Task.start(fn ->
        _ = MqttClient.stop_camera(printer_id)
        Process.sleep(1_000)
        _ = MqttClient.start_camera(printer_id)
        Process.sleep(1_500)
        send(cam_pid, :retry_fmp4)
      end)

    {:noreply, %{state | retry_task: retry_pid}}
  end

  def handle_cast(:reset, state) do
    state =
      state
      |> cancel_retry_task()
      |> stop_port()
      |> stop_fmp4()
      |> Map.merge(%{capture_retried: false, resetting: false, stopped: false, last_error: nil})

    state =
      if MapSet.size(state.subscribers) > 0, do: ensure_started(state), else: state

    state =
      if MapSet.size(state.fmp4_subscribers) > 0 and http_url?(state.camera_url),
        do: ensure_fmp4_started(state),
        else: state

    {:noreply, state}
  end

  def handle_cast(:stop, state) do
    state =
      state
      |> cancel_retry_task()
      |> stop_port()
      |> stop_fmp4()
      |> Map.merge(%{stopped: true, capture_retried: false, resetting: false, last_error: nil})

    Enum.each(state.fmp4_subscribers, fn sub ->
      send(sub, {:fmp4_stopped, state.printer_id})
    end)

    {:noreply, state}
  end

  @impl true
  def handle_info({port, {:data, chunk}}, %{port: port} = state) do
    {frames, rest} = extract_jpegs(state.buf <> chunk, [])

    state =
      case List.last(frames) do
        nil ->
          %{state | buf: rest}

        latest ->
          Enum.each(state.subscribers, fn sub ->
            send(sub, {:camera_frame, state.printer_id, latest})
          end)

          %{state | buf: rest, latest_jpeg: latest}
      end

    {:noreply, state}
  end

  def handle_info({port, {:exit_status, _code}}, %{port: port} = state) do
    {:noreply, %{state | port: nil, buf: <<>>}}
  end

  def handle_info({:fmp4_event, {:init, codec, init_seg}}, state) do
    Enum.each(state.fmp4_subscribers, fn sub ->
      send(sub, {:fmp4_init, state.printer_id, codec, init_seg})
    end)

    {:noreply, %{state | fmp4_codec: codec, fmp4_init: init_seg, last_error: nil, resetting: false}}
  end

  def handle_info({:fmp4_event, {:media, seg, key?}}, state) do
    Enum.each(state.fmp4_subscribers, fn sub ->
      send(sub, {:fmp4_media, state.printer_id, seg, key?})
    end)

    {:noreply, %{state | capture_retried: false, resetting: false, last_error: nil}}
  end

  def handle_info({:fmp4_unsupported_stream, _reason}, state) do
    Enum.each(state.fmp4_subscribers, fn sub ->
      send(sub, {:fmp4_unsupported, state.printer_id})
    end)

    {:noreply, stop_fmp4(state)}
  end

  def handle_info({:fmp4_stream_failed, reason}, state) do
    state = stop_fmp4(state)

    cond do
      state.stopped or MapSet.size(state.fmp4_subscribers) == 0 ->
        {:noreply, state}

      reason == :stall_timeout ->
        notify_fmp4_status(state, "Camera stream stalled — reconnecting…")
        cam_pid = self()

        {:ok, retry_pid} =
          Task.start(fn ->
            Process.sleep(1_000)
            send(cam_pid, :retry_fmp4)
          end)

        {:noreply, %{state | retry_task: retry_pid}}

      not state.capture_retried and retryable_camera_error?(reason) ->
        notify_fmp4_status(state, "Starting printer camera capture (retrying…)")
        cam_pid = self()
        printer_id = state.printer_id

        {:ok, retry_pid} =
          Task.start(fn ->
            if reason == {:http_status, 429} do
              _ = MqttClient.stop_camera(printer_id)
              Process.sleep(1_000)
            end

            _ = MqttClient.start_camera(printer_id)
            Process.sleep(1_500)
            send(cam_pid, :retry_fmp4)
          end)

        {:noreply, %{state | capture_retried: true, resetting: true, retry_task: retry_pid}}

      true ->
        msg = format_camera_error(reason)
        Logger.warning("[Camera #{state.printer_id}] fMP4 stream failed: #{msg}")
        notify_fmp4_error(state, msg)
        {:noreply, %{state | resetting: false, last_error: msg}}
    end
  end

  def handle_info(:retry_fmp4, state) do
    state = %{state | retry_task: nil, resetting: false}

    if not state.stopped and MapSet.size(state.fmp4_subscribers) > 0 and http_url?(state.camera_url) do
      {:noreply, ensure_fmp4_started(state)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, %{fmp4_ref: ref, fmp4_task: pid} = state) do
    {:noreply, %{state | fmp4_task: nil, fmp4_ref: nil}}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    subs = MapSet.delete(state.subscribers, pid)
    fmp4_subs = MapSet.delete(state.fmp4_subscribers, pid)

    state = %{state | subscribers: subs, fmp4_subscribers: fmp4_subs}
    state = if MapSet.size(subs) == 0, do: touch_idle_timer(state), else: state
    state = if MapSet.size(fmp4_subs) == 0, do: state |> cancel_retry_task() |> stop_fmp4(), else: state
    {:noreply, state}
  end

  def handle_info(:idle_stop, state) do
    if MapSet.size(state.subscribers) == 0 do
      {:noreply, stop_port(%{state | idle_timer: nil})}
    else
      {:noreply, %{state | idle_timer: nil}}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    state |> cancel_retry_task() |> stop_port() |> stop_fmp4()
    :ok
  end

  # ---------------------------------------------------------------------------
  # Streamers (Single Upstream Connection Enforced)
  # ---------------------------------------------------------------------------

  defp ensure_started(%{port: nil, camera_url: url} = state) when url != "" do
    # Enforce single upstream connection to printer :18088 (avoid 429 lockout)
    state = stop_fmp4(state)

    case System.find_executable("ffmpeg") do
      nil ->
        state

      ffmpeg ->
        input_args =
          if String.starts_with?(String.downcase(url), "rtsp://") do
            ["-probesize", "32", "-analyzeduration", "0", "-rtsp_transport", "tcp"]
          else
            ["-use_wallclock_as_timestamps", "1", "-probesize", "500000", "-analyzeduration", "500000"]
          end

        args =
          ["-loglevel", "error", "-fflags", "nobuffer", "-flags", "low_delay", "-timeout", "10000000"] ++
            input_args ++
            ["-i", url, "-vf", "fps=10,scale=640:-1", "-f", "image2pipe", "-vcodec", "mjpeg", "-q:v", "4", "pipe:1"]

        port =
          Port.open({:spawn_executable, ffmpeg}, [
            :binary,
            :exit_status,
            args: args
          ])

        %{state | port: port, buf: <<>>}
    end
  end

  defp ensure_started(state), do: state

  defp ensure_fmp4_started(%{fmp4_task: nil, camera_url: url} = state) when url != "" do
    # Close any fallback ffmpeg port first so printer never sees 2 connections
    state = stop_port(state)
    parent = self()

    {:ok, pid} =
      Task.start(fn ->
        stream_flv_tcp(url, parent)
      end)

    ref = Process.monitor(pid)
    %{state | fmp4_task: pid, fmp4_ref: ref}
  end

  defp ensure_fmp4_started(state), do: state

  defp stream_flv_tcp(url, parent) do
    uri = URI.parse(url)
    host = uri.host || ""
    port = uri.port || 80
    path = (uri.path || "/") <> if(uri.query && uri.query != "", do: "?" <> uri.query, else: "")

    host_hdr =
      if (uri.scheme == "http" and port == 80) or is_nil(uri.port) do
        host
      else
        "#{host}:#{port}"
      end

    case :gen_tcp.connect(String.to_charlist(host), port, [:binary, active: false, packet: :raw], 5_000) do
      {:ok, sock} ->
        try do
          req =
            "GET #{path} HTTP/1.1\r\n" <>
              "Host: #{host_hdr}\r\n" <>
              "Connection: close\r\n" <>
              "Accept: */*\r\n\r\n"

          with :ok <- :gen_tcp.send(sock, req),
               {:ok, status, chunked?, initial_body} <- read_http_headers(sock, <<>>) do
            if status in [200, 206] do
              pump_body(sock, initial_body, chunked?, %{buf: <<>>, mode: :size}, FlvRemuxer.new(), parent)
            else
              send(parent, {:fmp4_stream_failed, {:http_status, status}})
            end
          else
            {:error, reason} ->
              send(parent, {:fmp4_stream_failed, reason})
          end
        rescue
          e ->
            send(parent, {:fmp4_stream_failed, {:exception, Exception.message(e)}})
        after
          :gen_tcp.close(sock)
        end

      {:error, reason} ->
        send(parent, {:fmp4_stream_failed, {:tcp_connect, reason}})
    end
  end

  defp read_http_headers(sock, buf) do
    case :binary.match(buf, "\r\n\r\n") do
      {pos, 4} ->
        raw_hdrs = binary_part(buf, 0, pos)
        rest = binary_part(buf, pos + 4, byte_size(buf) - pos - 4)

        case Regex.run(~r|^HTTP/\d\.\d\s+(\d{3})|i, raw_hdrs) do
          [_, code_str] ->
            status = String.to_integer(code_str)
            chunked? = Regex.match?(~r/^transfer-encoding:\s*.*chunked/mi, raw_hdrs)
            {:ok, status, chunked?, rest}

          _ ->
            {:error, {:flv_error, "invalid HTTP response"}}
        end

      :nomatch ->
        if byte_size(buf) > 16_384 do
          {:error, {:flv_error, "HTTP header too large"}}
        else
          case :gen_tcp.recv(sock, 0, @header_timeout_ms) do
            {:ok, chunk} -> read_http_headers(sock, buf <> chunk)
            {:error, :timeout} -> {:error, :stall_timeout}
            {:error, :closed} -> {:error, :eof}
            {:error, reason} -> {:error, {:tcp_recv, reason}}
          end
        end
    end
  end

  defp pump_body(sock, initial_chunk, chunked?, cstate, remuxer, parent) do
    case feed_body_chunk(initial_chunk, chunked?, cstate, remuxer, parent) do
      {:cont, next_cstate, next_remuxer} ->
        case :gen_tcp.recv(sock, 0, @stall_timeout_ms) do
          {:ok, chunk} -> pump_body(sock, chunk, chunked?, next_cstate, next_remuxer, parent)
          {:error, :timeout} -> send(parent, {:fmp4_stream_failed, :stall_timeout})
          {:error, :closed} -> send(parent, {:fmp4_stream_failed, :eof})
          {:error, reason} -> send(parent, {:fmp4_stream_failed, {:tcp_recv, reason}})
        end

      :eof ->
        send(parent, {:fmp4_stream_failed, :eof})

      :unsupported ->
        send(parent, {:fmp4_unsupported_stream, :unsupported})

      {:error, reason} ->
        send(parent, {:fmp4_stream_failed, reason})
    end
  end

  defp feed_body_chunk(<<>>, _chunked?, cstate, remuxer, _parent), do: {:cont, cstate, remuxer}

  defp feed_body_chunk(chunk, false, cstate, remuxer, parent) do
    case FlvRemuxer.feed(remuxer, chunk) do
      {:ok, events, next_remuxer} ->
        Enum.each(events, &send(parent, {:fmp4_event, &1}))
        {:cont, cstate, next_remuxer}

      {:error, :unsupported} ->
        :unsupported

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp feed_body_chunk(chunk, true, cstate, remuxer, parent) do
    case decode_chunked(%{cstate | buf: cstate.buf <> chunk}, []) do
      {:ok, data, next_cstate, eof?} ->
        case feed_body_chunk(data, false, next_cstate, remuxer, parent) do
          {:cont, nc, nr} -> if(eof?, do: :eof, else: {:cont, nc, nr})
          other -> other
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp decode_chunked(%{mode: :size, buf: buf} = state, acc) do
    case :binary.match(buf, "\r\n") do
      {pos, 2} ->
        line = binary_part(buf, 0, pos)
        rest = binary_part(buf, pos + 2, byte_size(buf) - pos - 2)
        hex = line |> String.split(";", parts: 2) |> hd() |> String.trim()

        case Integer.parse(hex, 16) do
          {0, _} ->
            {:ok, IO.iodata_to_binary(Enum.reverse(acc)), %{state | buf: <<>>, mode: :size}, true}

          {len, _} when len > 0 ->
            decode_chunked(%{state | buf: rest, mode: {:bytes, len}}, acc)

          _ ->
            {:error, {:flv_error, "bad HTTP chunk size"}}
        end

      :nomatch ->
        {:ok, IO.iodata_to_binary(Enum.reverse(acc)), state, false}
    end
  end

  defp decode_chunked(%{mode: {:bytes, rem}, buf: buf} = state, acc) do
    avail = byte_size(buf)

    cond do
      avail == 0 ->
        {:ok, IO.iodata_to_binary(Enum.reverse(acc)), state, false}

      avail >= rem ->
        take = binary_part(buf, 0, rem)
        rest = binary_part(buf, rem, avail - rem)
        decode_chunked(%{state | buf: rest, mode: :crlf}, [take | acc])

      true ->
        decode_chunked(%{state | buf: <<>>, mode: {:bytes, rem - avail}}, [buf | acc])
    end
  end

  defp decode_chunked(%{mode: :crlf, buf: buf} = state, acc) do
    case buf do
      <<"\r\n", rest::binary>> -> decode_chunked(%{state | buf: rest, mode: :size}, acc)
      _ when byte_size(buf) < 2 -> {:ok, IO.iodata_to_binary(Enum.reverse(acc)), state, false}
      _ -> {:error, {:flv_error, "malformed HTTP chunk terminator"}}
    end
  end

  defp notify_fmp4_error(state, message) do
    Enum.each(state.fmp4_subscribers, fn sub ->
      send(sub, {:fmp4_error, state.printer_id, message})
    end)
  end

  defp notify_fmp4_status(state, message) do
    Enum.each(state.fmp4_subscribers, fn sub ->
      send(sub, {:fmp4_status, state.printer_id, message})
    end)
  end

  defp retryable_camera_error?({:http_status, 429}), do: true
  defp retryable_camera_error?({:http_status, 404}), do: true
  defp retryable_camera_error?({:tcp_connect, _}), do: true
  defp retryable_camera_error?({:tcp_recv, _}), do: true
  defp retryable_camera_error?(:stall_timeout), do: true
  defp retryable_camera_error?(_), do: false

  defp format_camera_error({:http_status, 429}),
    do: "HTTP 429: Camera locked on printer (close other viewers or click Reset in a moment)"

  defp format_camera_error({:http_status, code}),
    do: "HTTP #{code} from printer camera"

  defp format_camera_error(:eof),
    do: "Camera stream ended"

  defp format_camera_error(:stall_timeout),
    do: "Camera stream stalled"

  defp format_camera_error({:flv_error, msg}),
    do: "FLV stream error: #{msg}"

  defp format_camera_error({:exception, msg}),
    do: "Camera reader error: #{msg}"

  defp format_camera_error(reason),
    do: "Camera unavailable (#{inspect(reason)})"

  defp cancel_retry_task(%{retry_task: nil} = state), do: state

  defp cancel_retry_task(%{retry_task: pid} = state) do
    Process.exit(pid, :kill)
    %{state | retry_task: nil}
  end

  defp stop_port(%{port: nil} = state), do: state

  defp stop_port(%{port: port} = state) do
    try do
      Port.close(port)
    catch
      _, _ -> :ok
    end

    %{state | port: nil, buf: <<>>}
  end

  defp stop_fmp4(%{fmp4_task: nil} = state), do: state

  defp stop_fmp4(%{fmp4_task: pid, fmp4_ref: ref} = state) do
    if ref, do: Process.demonitor(ref, [:flush])
    Process.exit(pid, :shutdown)
    %{state | fmp4_task: nil, fmp4_ref: nil, fmp4_codec: nil, fmp4_init: nil}
  end

  defp http_url?(url) do
    lower = String.downcase(url)
    String.starts_with?(lower, "http://") or String.starts_with?(lower, "https://")
  end

  defp touch_idle_timer(state) do
    state = cancel_idle_timer(state)
    timer = Process.send_after(self(), :idle_stop, @idle_timeout_ms)
    %{state | idle_timer: timer}
  end

  defp cancel_idle_timer(%{idle_timer: nil} = state), do: state

  defp cancel_idle_timer(%{idle_timer: timer} = state) do
    Process.cancel_timer(timer)
    %{state | idle_timer: nil}
  end

  defp extract_jpegs(buf, acc) do
    case :binary.match(buf, @jpeg_soi) do
      :nomatch ->
        {Enum.reverse(acc), <<>>}

      {start_idx, _} ->
        tail = binary_part(buf, start_idx + 2, byte_size(buf) - start_idx - 2)

        case :binary.match(tail, @jpeg_eoi) do
          :nomatch ->
            {Enum.reverse(acc), binary_part(buf, start_idx, byte_size(buf) - start_idx)}

          {end_idx, _} ->
            frame = @jpeg_soi <> binary_part(tail, 0, end_idx + 2)
            rest = binary_part(tail, end_idx + 2, byte_size(tail) - end_idx - 2)
            extract_jpegs(rest, [frame | acc])
        end
    end
  end
end
