defmodule ReviveKbridge.Printer.MqttClient do
  @moduledoc """
  GenServer managing the persistent mTLS MQTT 3.1.1 connection to a single
  Anycubic Kobra printer on port 9883.
  """

  use GenServer
  require Logger

  alias ReviveKbridge.Anycubic.{Models, MqttCodec, Protocol}
  alias ReviveKbridge.Printer.State
  alias ReviveKbridge.Printers.Printer

  @backoff_ms [2_000, 4_000, 8_000, 15_000, 30_000, 60_000]
  @ping_interval_ms 30_000

  defstruct [
    :printer,
    :sock,
    :ping_timer,
    :poll_timer,
    :reconnect_timer,
    buf: <<>>,
    packet_id: 1,
    attempt: 0,
    status: :disconnected,
    pending_msgid: %{},
    pending_report: %{}
  ]

  def via(printer_id), do: {:via, Registry, {ReviveKbridge.PrinterRegistry, {:mqtt, printer_id}}}

  def start_link(%Printer{} = printer) do
    GenServer.start_link(__MODULE__, printer, name: via(printer.id))
  end

  def reconnect(printer_id) do
    with_pid(printer_id, &GenServer.cast(&1, :reconnect_now))
  end

  def publish(printer_id, msg_type, action, data \\ nil, timeout_ms \\ 5_000) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:mqtt, printer_id}) do
      [{pid, _}] ->
        if timeout_ms <= 0 do
          GenServer.cast(pid, {:publish, :slicer, msg_type, action, data})
          {:ok, :sent}
        else
          try do
            GenServer.call(pid, {:publish, :slicer, msg_type, action, data, timeout_ms}, timeout_ms + 1_000)
          catch
            :exit, _ -> {:error, :timeout}
          end
        end

      [] ->
        {:error, :not_running}
    end
  end

  def publish_web(printer_id, msg_type, action, data \\ nil) do
    with_pid(printer_id, &GenServer.cast(&1, {:publish, :web, msg_type, action, data}))
  end

  def dispatch_command(printer_id, cmd, timeout_ms \\ 0)

  def dispatch_command(printer_id, {:slicer, msg_type, action, data}, timeout_ms) do
    publish(printer_id, msg_type, action, data, timeout_ms)
  end

  def dispatch_command(printer_id, {:web, msg_type, action, data}, _timeout_ms) do
    publish_web(printer_id, msg_type, action, data)
  end

  def set_temperature(printer_id, nozzle, bed) do
    st = State.get(printer_id)
    printing? = st != nil and st.print_state == "printing"
    taskid = (st && st.taskid) || "-1"
    mode_id = (st && get_in(st.printer_config, [:mode_id])) || "20030"
    {clamped_nozzle, clamped_bed} = Models.clamp_temps(mode_id, nozzle, bed)

    Protocol.set_temperature(clamped_nozzle, clamped_bed, printing?, taskid)
    |> Enum.each(&dispatch_command(printer_id, &1, 0))
  end

  def set_fan(printer_id, pct), do: dispatch_command(printer_id, Protocol.set_fan(pct), 0)

  def set_light(printer_id, on?, brightness \\ 80),
    do: dispatch_command(printer_id, Protocol.set_light(on?, brightness), 0)

  def pause(printer_id) do
    taskid = (State.get(printer_id) || %{taskid: "-1"}).taskid
    dispatch_command(printer_id, Protocol.pause_print(taskid), 0)
  end

  def resume(printer_id) do
    taskid = (State.get(printer_id) || %{taskid: "-1"}).taskid
    dispatch_command(printer_id, Protocol.resume_print(taskid), 0)
  end

  def cancel(printer_id) do
    taskid = (State.get(printer_id) || %{taskid: "-1"}).taskid
    dispatch_command(printer_id, Protocol.stop_print(taskid), 0)
  end

  def home_all(printer_id), do: dispatch_command(printer_id, Protocol.home_all(), 0)
  def home_xy(printer_id), do: dispatch_command(printer_id, Protocol.home_xy(), 0)
  def home_z(printer_id), do: dispatch_command(printer_id, Protocol.home_z(), 0)
  def home_axis(printer_id, axis), do: dispatch_command(printer_id, Protocol.home_axis(axis), 0)

  def jog(printer_id, axis, dir, step),
    do: dispatch_command(printer_id, Protocol.jog(axis, dir, step), 0)

  def turn_off_motors(printer_id), do: dispatch_command(printer_id, Protocol.turn_off_motors(), 0)

  def set_speed_mode(printer_id, mode) do
    taskid = (State.get(printer_id) || %{taskid: "-1"}).taskid
    dispatch_command(printer_id, Protocol.set_speed_mode(mode, taskid), 0)
  end

  def start_camera(printer_id), do: dispatch_command(printer_id, Protocol.start_camera(), 8_000)
  def stop_camera(printer_id), do: dispatch_command(printer_id, Protocol.stop_camera(), 0)

  def set_ams_slot(printer_id, global_index, material, color) do
    st = State.get(printer_id)
    {box_id, local_slot} = Protocol.global_to_box_slot(global_index, (st && st.ams_slots) || [], (st && st.filament_mode) || "toolhead")
    dispatch_command(printer_id, Protocol.set_ams_slot(box_id, local_slot, material, color), 0)
  end

  def feed_ams(printer_id, global_index, feed_type) do
    st = State.get(printer_id)
    {box_id, local_slot} = Protocol.global_to_box_slot(global_index, (st && st.ams_slots) || [], (st && st.filament_mode) || "toolhead")
    dispatch_command(printer_id, Protocol.feed_ams(box_id, local_slot, feed_type), 0)
  end

  def ace_dry(printer_id, action, target_temp \\ 45, duration_min \\ 240) do
    st = State.get(printer_id)

    ace_ids =
      ((st && st.ams_boxes) || [])
      |> Enum.map(& &1["id"])
      |> Enum.filter(&(is_integer(&1) and &1 >= 0))
      |> case do
        [] -> [0]
        ids -> ids
      end

    dispatch_command(printer_id, Protocol.ace_dry(ace_ids, action, target_temp, duration_min), 0)
  end

  def start_print(printer_id, opts) do
    dispatch_command(printer_id, Protocol.start_print(opts), 15_000)
  end

  def skip_objects(printer_id, names) do
    dispatch_command(printer_id, Protocol.skip_objects(names), 5_000)
  end

  def query_skip_objects(printer_id) do
    dispatch_command(printer_id, Protocol.query_skip_objects(), 3_000)
  end

  def list_local_files(printer_id) do
    dispatch_command(printer_id, Protocol.list_local_files(), 8_000)
  end

  def file_details(printer_id, filename) do
    dispatch_command(printer_id, Protocol.file_details(filename), 8_000)
  end

  def delete_local_files(printer_id, filenames) when is_list(filenames) do
    dispatch_command(printer_id, Protocol.delete_local_files(filenames), 8_000)
  end

  def update_printer(printer_id, %Printer{} = printer) do
    with_pid(printer_id, &GenServer.cast(&1, {:update_printer, printer}))
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl true
  def init(%Printer{} = printer) do
    state = %__MODULE__{printer: printer}
    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    {:noreply, do_connect(state)}
  end

  @impl true
  def handle_cast(:reconnect_now, state) do
    state = close_socket(state)
    {:noreply, do_connect(%{state | attempt: 0})}
  end

  def handle_cast({:update_printer, %Printer{} = printer}, state) do
    State.update_printer_config(printer.id, printer)
    state = close_socket(%{state | printer: printer, attempt: 0})
    {:noreply, do_connect(state)}
  end

  def handle_cast({:publish, channel, msg_type, action, data}, state) do
    if state.status == :connected and state.sock != nil do
      {_id, payload} = Protocol.build_envelope(msg_type, action, data)
      topic = topic_for(channel, state.printer, msg_type)
      _ = :ssl.send(state.sock, MqttCodec.encode_publish(topic, payload))
    end

    {:noreply, state}
  end

  @impl true
  def handle_call({:publish, channel, msg_type, action, data, timeout_ms}, from, state) do
    if state.status != :connected or state.sock == nil do
      {:reply, {:error, :disconnected}, state}
    else
      {msgid, payload} = Protocol.build_envelope(msg_type, action, data)
      topic = topic_for(channel, state.printer, msg_type)
      report_key = "#{msg_type}/report"

      case :ssl.send(state.sock, MqttCodec.encode_publish(topic, payload)) do
        :ok ->
          timer = Process.send_after(self(), {:req_timeout, msgid, report_key}, timeout_ms)
          entry = %{from: from, timer: timer, msgid: msgid, report_key: report_key, action: action}

          pending_msgid = Map.put(state.pending_msgid, msgid, entry)

          pending_report =
            if Map.has_key?(state.pending_report, report_key) do
              state.pending_report
            else
              Map.put(state.pending_report, report_key, entry)
            end

          {:noreply, %{state | pending_msgid: pending_msgid, pending_report: pending_report}}

        {:error, reason} ->
          state = handle_disconnect(state, "MQTT send failed: #{inspect(reason)}")
          {:reply, {:error, reason}, state}
      end
    end
  end

  @impl true
  def handle_info({:ssl, sock, chunk}, %{sock: sock} = state) do
    {packets, rest} = MqttCodec.decode_packets(state.buf <> chunk)

    next_state =
      Enum.reduce(packets, %{state | buf: rest}, fn pkt, acc ->
        handle_packet(pkt, acc)
      end)

    {:noreply, next_state}
  end

  def handle_info({:ssl_closed, sock}, %{sock: sock} = state) do
    {:noreply, handle_disconnect(state, "Connection closed by printer")}
  end

  def handle_info({:ssl_error, sock, reason}, %{sock: sock} = state) do
    {:noreply, handle_disconnect(state, "TLS error: #{inspect(reason)}")}
  end

  def handle_info(:reconnect, state) do
    {:noreply, do_connect(%{state | reconnect_timer: nil})}
  end

  def handle_info(:ping, %{status: :connected, sock: sock} = state) when sock != nil do
    case :ssl.send(sock, MqttCodec.encode_pingreq()) do
      :ok ->
        timer = Process.send_after(self(), :ping, @ping_interval_ms)
        {:noreply, %{state | ping_timer: timer}}

      {:error, reason} ->
        {:noreply, handle_disconnect(state, "Ping failed: #{inspect(reason)}")}
    end
  end

  def handle_info(:ping, state), do: {:noreply, state}

  def handle_info(:poll, %{status: :connected, sock: sock} = state) when sock != nil do
    send_fire_and_forget(state, :slicer, "info", "query", nil)
    send_fire_and_forget(state, :slicer, "multiColorBox", "getInfo", nil)

    st = State.get(state.printer.id)

    if st && st.print_state in ["printing", "preheating", "auto_leveling", "checking", "init"] do
      send_fire_and_forget(state, :slicer, "print", "query", nil)
    end

    interval = max(1, state.printer.poll_interval_sec || 3) * 1000
    timer = Process.send_after(self(), :poll, interval)
    {:noreply, %{state | poll_timer: timer}}
  end

  def handle_info(:poll, state), do: {:noreply, state}

  def handle_info({:req_timeout, msgid, report_key}, state) do
    case Map.pop(state.pending_msgid, msgid) do
      {nil, _} ->
        {:noreply, state}

      {entry, pending_msgid} ->
        GenServer.reply(entry.from, {:error, :timeout})
        pending_report = drop_report_if_same(state.pending_report, report_key, msgid)
        {:noreply, %{state | pending_msgid: pending_msgid, pending_report: pending_report}}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    close_socket(state)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Internals
  # ---------------------------------------------------------------------------

  defp do_connect(%{printer: p} = state) do
    certs_dir = Application.get_env(:revive_kbridge, :certs_dir, "priv/certs")
    certfile = Path.join(certs_dir, "anycubic_slicer.crt")
    keyfile = Path.join(certs_dir, "anycubic_slicer.key")

    cond do
      p.ip == "" or p.username == "" or p.device_id == "" ->
        State.set_offline(p.id, "Missing printer IP or MQTT credentials")
        schedule_reconnect(state)

      not File.exists?(certfile) or not File.exists?(keyfile) ->
        State.set_offline(p.id, "Missing anycubic_slicer.crt / .key in #{certs_dir}")
        schedule_reconnect(state)

      true ->
        ssl_opts = [
          :binary,
          active: true,
          verify: :verify_none,
          certfile: String.to_charlist(certfile),
          keyfile: String.to_charlist(keyfile),
          keepalive: true
        ]

        host = String.to_charlist(p.ip)

        case :ssl.connect(host, p.mqtt_port || 9883, ssl_opts, 5_000) do
          {:ok, sock} ->
            configure_tcp_keepalive(sock)
            client_id = "revive_kbridge_#{p.id}"
            pkt = MqttCodec.encode_connect(client_id, p.username, p.password)

            case :ssl.send(sock, pkt) do
              :ok ->
                %{state | sock: sock, status: :handshaking, buf: <<>>}

              {:error, reason} ->
                :ssl.close(sock)
                handle_disconnect(state, "MQTT CONNECT send failed: #{inspect(reason)}")
            end

          {:error, reason} ->
            handle_disconnect(state, "Connect failed (#{p.ip}:#{p.mqtt_port}): #{inspect(reason)}")
        end
    end
  end

  defp handle_packet({:connack, 0}, state) do
    p = state.printer
    pid = state.packet_id
    sub = MqttCodec.encode_subscribe(pid, Protocol.sub_topic(p.mode_id, p.device_id))
    _ = :ssl.send(state.sock, sub)

    State.set_connected(p.id)
    Logger.info("[Printer #{p.id} - #{p.name}] MQTT connected to #{p.ip}:#{p.mqtt_port}")

    send_fire_and_forget(state, :slicer, "info", "query", nil)
    send_fire_and_forget(state, :slicer, "multiColorBox", "getInfo", nil)

    ping_timer = Process.send_after(self(), :ping, @ping_interval_ms)
    poll_timer = Process.send_after(self(), :poll, max(1, p.poll_interval_sec || 3) * 1000)

    %{
      state
      | status: :connected,
        attempt: 0,
        packet_id: pid + 1,
        ping_timer: ping_timer,
        poll_timer: poll_timer
    }
  end

  defp handle_packet({:connack, rc}, state) do
    handle_disconnect(state, "MQTT CONNACK rejected (rc=#{rc})")
  end

  defp handle_packet({:publish, topic, raw_payload, _qos, _pid}, state) do
    suffix = Protocol.topic_suffix(topic)

    case Jason.decode(raw_payload) do
      {:ok, payload} ->
        State.apply_mqtt_message(state.printer.id, suffix, payload)
        resolve_pending(state, suffix, payload)

      {:error, _} ->
        state
    end
  end

  defp handle_packet(_other, state), do: state

  defp resolve_pending(state, suffix, payload) do
    bare_ack? =
      String.ends_with?(suffix, "/response") or
        (payload["type"] in [nil, ""] and payload["action"] in [nil, ""])

    if bare_ack? do
      state
    else
      do_resolve_pending(state, suffix, payload)
    end
  end

  defp do_resolve_pending(state, suffix, payload) do
    msgid = payload["msgid"]

    state =
      case msgid && Map.pop(state.pending_msgid, msgid) do
        {nil, _} ->
          state

        {entry, pending_msgid} ->
          Process.cancel_timer(entry.timer)
          GenServer.reply(entry.from, {:ok, payload})
          pending_report = drop_report_if_same(state.pending_report, entry.report_key, msgid)
          %{state | pending_msgid: pending_msgid, pending_report: pending_report}

        _ ->
          state
      end

    payload_action = payload["action"]

    case Map.get(state.pending_report, suffix) do
      %{msgid: entry_msgid, action: entry_action} = entry
      when entry_msgid == msgid or is_nil(msgid) or
             (not is_nil(entry_action) and entry_action == payload_action) ->
        Process.cancel_timer(entry.timer)
        GenServer.reply(entry.from, {:ok, payload})

        %{
          state
          | pending_msgid: Map.delete(state.pending_msgid, entry_msgid),
            pending_report: Map.delete(state.pending_report, suffix)
        }

      _ ->
        state
    end
  end

  defp drop_report_if_same(pending_report, report_key, msgid) do
    case Map.get(pending_report, report_key) do
      %{msgid: ^msgid} -> Map.delete(pending_report, report_key)
      _ -> pending_report
    end
  end

  defp handle_disconnect(state, reason) do
    state = close_socket(state)
    State.set_offline(state.printer.id, reason)

    Enum.each(state.pending_msgid, fn {_id, entry} ->
      Process.cancel_timer(entry.timer)
      GenServer.reply(entry.from, {:error, :disconnected})
    end)

    schedule_reconnect(%{state | pending_msgid: %{}, pending_report: %{}})
  end

  defp close_socket(state) do
    if state.ping_timer, do: Process.cancel_timer(state.ping_timer)
    if state.poll_timer, do: Process.cancel_timer(state.poll_timer)
    if state.reconnect_timer, do: Process.cancel_timer(state.reconnect_timer)
    if state.sock, do: :ssl.close(state.sock)

    %{
      state
      | sock: nil,
        status: :disconnected,
        ping_timer: nil,
        poll_timer: nil,
        reconnect_timer: nil,
        buf: <<>>
    }
  end

  defp schedule_reconnect(state) do
    delay = Enum.at(@backoff_ms, min(state.attempt, length(@backoff_ms) - 1))
    timer = Process.send_after(self(), :reconnect, delay)
    %{state | reconnect_timer: timer, attempt: state.attempt + 1}
  end

  defp send_fire_and_forget(state, channel, msg_type, action, data) do
    {_id, payload} = Protocol.build_envelope(msg_type, action, data)
    topic = topic_for(channel, state.printer, msg_type)
    _ = :ssl.send(state.sock, MqttCodec.encode_publish(topic, payload))
  end

  defp topic_for(:slicer, p, msg_type), do: Protocol.pub_topic(p.mode_id, p.device_id, msg_type)
  defp topic_for(:web, p, msg_type), do: Protocol.web_topic(p.mode_id, p.device_id, msg_type)

  defp configure_tcp_keepalive(ssl_sock) do
    try do
      # Best-effort Linux TCP keepalive probes (TCP_KEEPIDLE=5s, INTVL=3s, CNT=3)
      :ssl.setopts(ssl_sock, [{:raw, 6, 4, <<5::native-32>>}, {:raw, 6, 5, <<3::native-32>>}, {:raw, 6, 6, <<3::native-32>>}])
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end
  end

  defp with_pid(printer_id, fun) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:mqtt, printer_id}) do
      [{pid, _}] -> fun.(pid)
      [] -> {:error, :not_running}
    end
  end
end
