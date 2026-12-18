defmodule ReviveKbridge.Moonraker.Socket do
  @moduledoc ~S"""
  WebSock implementation of Moonraker's JSON-RPC 2.0 `/websocket` endpoint
  for a single printer. Subscribes to `Phoenix.PubSub` `"printer:#{id}"`
  to push `notify_status_update` frames in real time.
  """

  @behaviour WebSock

  alias ReviveKbridge.Anycubic.Protocol
  alias ReviveKbridge.Fleet
  alias ReviveKbridge.Moonraker.Objects
  alias ReviveKbridge.Printer.{MqttClient, State}

  @impl true
  def init(%{printer_id: printer_id} = opts) do
    Phoenix.PubSub.subscribe(ReviveKbridge.PubSub, "printer:#{printer_id}")

    state = %{
      printer_id: printer_id,
      host_header: Map.get(opts, :host_header)
    }

    ready_frame =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "method" => "notify_klippy_ready",
        "params" => []
      })

    frames =
      case Fleet.get_state(printer_id) do
        nil ->
          [{:text, ready_frame}]

        printer_state ->
          status_frame = encode_status_update(printer_state)
          [{:text, ready_frame}, {:text, status_frame}]
      end

    {:push, frames, state}
  end

  @impl true
  def handle_in({raw, [opcode: :text]}, state) do
    case Jason.decode(raw) do
      {:ok, %{"method" => method} = req} ->
        rpc_id = Map.get(req, "id")
        params = normalize_params(Map.get(req, "params"))
        result = handle_rpc(method, params, state)

        if rpc_id != nil do
          reply = Jason.encode!(%{"jsonrpc" => "2.0", "id" => rpc_id, "result" => result})
          {:push, [{:text, reply}], state}
        else
          {:ok, state}
        end

      _ ->
        {:ok, state}
    end
  end

  def handle_in(_other, state), do: {:ok, state}

  @impl true
  def handle_info({:printer_state, printer_state}, state) do
    {:push, [{:text, encode_status_update(printer_state)}], state}
  end

  def handle_info(_msg, state), do: {:ok, state}

  @impl true
  def terminate(_reason, _state), do: :ok

  defp handle_rpc(method, params, state) do
    printer_state = Fleet.get_state(state.printer_id)

    cond do
      method in ["server.info", "server_info"] ->
        Objects.server_info()

      method in ["printer.info", "printer_info"] and printer_state != nil ->
        Objects.printer_info(printer_state)

      method == "printer.objects.list" and printer_state != nil ->
        %{"objects" => printer_state |> Objects.build_printer_objects() |> Map.keys()}

      method in ["printer.objects.query", "printer.objects.get", "printer.objects.subscribe"] and
          printer_state != nil ->
        objs = Map.get(params, "objects", %{})

        %{
          "status" => Objects.filter_objects(printer_state, objs),
          "eventtime" => System.system_time(:millisecond) / 1000.0
        }

      method == "printer.print.start" ->
        filename = Map.get(params, "filename", (printer_state && printer_state.last_uploaded_file) || "")

        case MqttClient.start_print(state.printer_id, filename: filename) do
          {:ok, _} -> "ok"
          _ -> "timeout"
        end

      method == "printer.print.pause" ->
        MqttClient.pause(state.printer_id)
        "ok"

      method == "printer.print.resume" ->
        MqttClient.resume(state.printer_id)
        "ok"

      method == "printer.print.cancel" ->
        MqttClient.cancel(state.printer_id)
        "ok"

      method == "machine.system_info" and printer_state != nil ->
        Objects.machine_system_info(printer_state)

      method == "machine.update.status" ->
        %{
          "busy" => false,
          "github_rate_limit" => 60,
          "github_requests_remaining" => 60,
          "github_limit_reset_time" => System.system_time(:second) + 3600,
          "version_info" => %{}
        }

      method == "server.files.list" ->
        []

      method == "server.files.metadata" and printer_state != nil ->
        filename = Map.get(params, "filename", printer_state.filename)
        Objects.file_metadata(printer_state, filename)

      method == "server.webcams.list" and printer_state != nil ->
        Objects.webcams_list(printer_state, state.host_header)

      method == "server.history.list" ->
        limit = Map.get(params, "limit", 50)
        Objects.history_list(state.printer_id, limit)

      method == "server.database.list" ->
        %{"namespaces" => ["lane_data", "mainsail", "obico"]}

      method == "server.database.get_item" and printer_state != nil ->
        ns = Map.get(params, "namespace", "")
        key = Map.get(params, "key", "")

        val =
          cond do
            ns == "lane_data" ->
              slot_profiles = Map.get(printer_state.printer_config, :slot_profiles, %{}) || %{}
              Protocol.build_lane_data(printer_state.ams_slots, slot_profiles)

            ns == "mainsail" and key == "presets" ->
              %{"presets" => %{}}

            true ->
              State.get_kv(state.printer_id, ns, key)
          end

        %{"namespace" => ns, "key" => key, "value" => val}

      method == "server.connection.identify" ->
        %{"connection_id" => state.printer_id * 1000 + :erlang.phash2(self(), 999)}

      method == "connection.register_remote_method" ->
        %{}

      method == "printer.gcode.script" ->
        handle_gcode_script(state.printer_id, Map.get(params, "script", ""))
        "ok"

      true ->
        %{}
    end
  end

  defp handle_gcode_script(printer_id, script) when is_binary(script) do
    cmd = script |> String.trim() |> String.upcase()

    cond do
      cmd in ["PAUSE", "M25"] -> MqttClient.pause(printer_id)
      cmd in ["RESUME", "M24"] -> MqttClient.resume(printer_id)
      cmd in ["CANCEL_PRINT", "M524"] -> MqttClient.cancel(printer_id)
      cmd == "G28" -> MqttClient.home_all(printer_id)
      cmd in ["M84", "M18"] -> MqttClient.turn_off_motors(printer_id)
      true -> :ok
    end
  end

  defp normalize_params([first | _]) when is_map(first), do: first
  defp normalize_params(map) when is_map(map), do: map
  defp normalize_params(_), do: %{}

  defp encode_status_update(printer_state) do
    Jason.encode!(%{
      "jsonrpc" => "2.0",
      "method" => "notify_status_update",
      "params" => [
        Objects.build_printer_objects(printer_state),
        System.system_time(:millisecond) / 1000.0
      ]
    })
  end
end
