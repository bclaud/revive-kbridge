defmodule ReviveKbridge.Printer.State do
  @moduledoc """
  Per-printer GenServer holding normalized telemetry, Klipper-mapped print state,
  AMS/ACE slot state, skip state, and KV store. Broadcasts updates over PubSub.
  """

  use GenServer
  require Logger

  alias ReviveKbridge.Anycubic.Protocol
  alias ReviveKbridge.Files
  alias ReviveKbridge.Jobs
  alias ReviveKbridge.Printers.Printer

  @enforce_keys [:printer_id]
  defstruct [
    :printer_id,
    :updated_at,
    name: "Anycubic Kobra X",
    ip: "",
    moonraker_port: 7125,
    model: "Anycubic Kobra X",
    connected: false,
    connection_error: nil,
    kobra_state: "offline",
    print_state: "error",
    firmware_version: "",
    nozzle_temp: 0.0,
    nozzle_target: 0.0,
    bed_temp: 0.0,
    bed_target: 0.0,
    progress: 0.0,
    curr_layer: 0,
    total_layers: 0,
    print_duration: 0,
    remain_time: 0,
    slicer_time: 0,
    layer_height: 0.0,
    first_layer_height: 0.0,
    filename: "",
    file_ready: "",
    last_uploaded_file: "",
    last_upload_url: "",
    last_upload_md5: "",
    last_upload_size: 0,
    taskid: "-1",
    fan_speed: 0,
    print_speed_mode: 2,
    light_on: false,
    light_brightness: 80,
    upload_url: "",
    camera_url: "",
    filament_mode: "toolhead",
    ams_boxes: [],
    ams_slots: [],
    loaded_slot: -1,
    ace_drying: %{
      "status" => 0,
      "target_temp" => 0,
      "duration" => 0,
      "remain_time" => 0,
      "humidity" => nil,
      "current_temp" => nil,
      "units" => []
    },
    skip_objects: [],
    filament_mismatch: [],
    thumbnail_b64: "",
    current_job_id: nil,
    current_job_filename: "",
    buried_cache: %{},
    upload_progress: nil,
    kv_store: %{},
    printer_config: %{}
  ]

  def via(printer_id), do: {:via, Registry, {ReviveKbridge.PrinterRegistry, {:state, printer_id}}}

  def start_link(%Printer{} = printer) do
    GenServer.start_link(__MODULE__, printer, name: via(printer.id))
  end

  def get(printer_id) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:state, printer_id}) do
      [{pid, _}] -> GenServer.call(pid, :get)
      [] -> nil
    end
  end

  def apply_mqtt_message(printer_id, suffix, payload) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:state, printer_id}) do
      [{pid, _}] -> GenServer.cast(pid, {:mqtt_message, suffix, payload})
      [] -> :ok
    end
  end

  def set_connected(printer_id) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:state, printer_id}) do
      [{pid, _}] -> GenServer.cast(pid, :connected)
      [] -> :ok
    end
  end

  def set_offline(printer_id, reason \\ nil) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:state, printer_id}) do
      [{pid, _}] -> GenServer.cast(pid, {:offline, reason})
      [] -> :ok
    end
  end

  def update_printer_config(printer_id, %Printer{} = printer) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:state, printer_id}) do
      [{pid, _}] -> GenServer.cast(pid, {:update_printer_config, printer})
      [] -> :ok
    end
  end

  def record_upload(printer_id, attrs) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:state, printer_id}) do
      [{pid, _}] -> GenServer.call(pid, {:record_upload, attrs})
      [] -> {:error, :not_running}
    end
  end

  def set_skip_objects(printer_id, names) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:state, printer_id}) do
      [{pid, _}] -> GenServer.cast(pid, {:set_skip_objects, names})
      [] -> :ok
    end
  end

  def update_ams_slot_optimistic(printer_id, global_index, material, rgb) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:state, printer_id}) do
      [{pid, _}] -> GenServer.cast(pid, {:update_ams_slot_optimistic, global_index, material, rgb})
      [] -> :ok
    end
  end

  def update_light_optimistic(printer_id, on?, brightness) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:state, printer_id}) do
      [{pid, _}] -> GenServer.cast(pid, {:update_light_optimistic, on?, brightness})
      [] -> :ok
    end
  end

  def clear_file_ready(printer_id) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:state, printer_id}) do
      [{pid, _}] -> GenServer.cast(pid, :clear_file_ready)
      [] -> :ok
    end
  end

  def set_upload_progress(printer_id, progress) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:state, printer_id}) do
      [{pid, _}] -> GenServer.cast(pid, {:set_upload_progress, progress})
      [] -> :ok
    end
  end

  def get_kv(printer_id, namespace, key) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:state, printer_id}) do
      [{pid, _}] -> GenServer.call(pid, {:get_kv, namespace, key})
      [] -> nil
    end
  end

  def put_kv(printer_id, namespace, key, value) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:state, printer_id}) do
      [{pid, _}] -> GenServer.call(pid, {:put_kv, namespace, key, value})
      [] -> :ok
    end
  end

  # Pure state reducer (also unit-tested directly)
  def reduce_mqtt_message(%__MODULE__{} = state, "tempature/report", payload) do
    d = payload["data"] || %{}

    %{
      state
      | nozzle_temp: to_float(d["curr_nozzle_temp"], state.nozzle_temp),
        nozzle_target: to_float(d["target_nozzle_temp"], state.nozzle_target),
        bed_temp: to_float(d["curr_hotbed_temp"], state.bed_temp),
        bed_target: to_float(d["target_hotbed_temp"], state.bed_target),
        updated_at: DateTime.utc_now()
    }
  end

  def reduce_mqtt_message(%__MODULE__{} = state, "info/report", payload) do
    d = payload["data"] || %{}
    project = d["project"] || %{}
    device_state = d["state"] || ""
    proj_state = project["state"] || ""
    was_active? = Protocol.active_print?(state)

    kobra_state =
      cond do
        device_state in ["free", "idle"] ->
          if Protocol.terminal_state?(proj_state), do: proj_state, else: device_state

        proj_state != "" ->
          proj_state

        true ->
          device_state
      end

    state =
      if kobra_state != "" do
        %{
          state
          | kobra_state: kobra_state,
            print_state: Protocol.kobra_to_klipper_state(kobra_state, "standby")
        }
      else
        state
      end

    state =
      cond do
        kobra_state != "" and Protocol.idle_or_terminal_state?(kobra_state) ->
          clear_print_telemetry(state, kobra_state, was_active?)

        map_size(project) > 0 ->
          prep? = Protocol.preparation_state?(kobra_state)

          %{
            state
            | filename: project["filename"] || state.filename,
              progress:
                if(Map.has_key?(project, "progress") and not prep?,
                  do: to_float(project["progress"], 0.0) / 100.0,
                  else: state.progress
                ),
              print_duration:
                if(Map.has_key?(project, "print_time"),
                  do: to_int(project["print_time"]) * 60,
                  else: state.print_duration
                ),
              remain_time:
                if(Map.has_key?(project, "remain_time"),
                  do: to_int(project["remain_time"]) * 60,
                  else: state.remain_time
                ),
              curr_layer: Map.get(project, "curr_layer", state.curr_layer),
              total_layers: Map.get(project, "total_layers", state.total_layers),
              taskid: if(Map.has_key?(project, "taskid"), do: to_string(project["taskid"]), else: state.taskid)
          }

        true ->
          state
      end

    t = d["temp"] || %{}

    state =
      if map_size(t) > 0 do
        %{
          state
          | nozzle_temp: to_float(t["curr_nozzle_temp"], state.nozzle_temp),
            nozzle_target: to_float(t["target_nozzle_temp"], state.nozzle_target),
            bed_temp: to_float(t["curr_hotbed_temp"], state.bed_temp),
            bed_target: to_float(t["target_hotbed_temp"], state.bed_target)
        }
      else
        state
      end

    urls = d["urls"] || %{}

    %{
      state
      | firmware_version: d["version"] || state.firmware_version,
        upload_url: urls["fileUploadurl"] || state.upload_url,
        camera_url: urls["rtspUrl"] || urls["flvUrl"] || urls["videoUrl"] || state.camera_url,
        fan_speed:
          if(Map.has_key?(d, "fan_speed_pct"),
            do: to_int(d["fan_speed_pct"]),
            else: state.fan_speed
          ),
        print_speed_mode:
          if(Map.has_key?(d, "print_speed_mode"),
            do: to_int(d["print_speed_mode"]),
            else: state.print_speed_mode
          ),
        updated_at: DateTime.utc_now()
    }
  end

  def reduce_mqtt_message(%__MODULE__{} = state, "print/report", payload) do
    d = payload["data"] || %{}
    kobra_state = payload["state"] || ""
    prep? = Protocol.preparation_state?(kobra_state)
    was_active? = Protocol.active_print?(state)
    settings = d["settings"] || %{}

    state =
      if kobra_state != "" do
        %{
          state
          | kobra_state: kobra_state,
            print_state: Protocol.kobra_to_klipper_state(kobra_state, "printing")
        }
      else
        state
      end

    if kobra_state != "" and Protocol.idle_or_terminal_state?(kobra_state) do
      state
      |> clear_print_telemetry(kobra_state, was_active?)
      |> maybe_apply_print_speed_mode(settings)
      |> Map.put(:updated_at, DateTime.utc_now())
    else
      %{
        state
        | filename: d["filename"] || state.filename,
          progress:
            if(Map.has_key?(d, "progress") and not prep?,
              do: to_float(d["progress"], 0.0) / 100.0,
              else: state.progress
            ),
          print_duration:
            if(Map.has_key?(d, "print_time"),
              do: to_int(d["print_time"]) * 60,
              else: state.print_duration
            ),
          remain_time:
            if(Map.has_key?(d, "remain_time"),
              do: to_int(d["remain_time"]) * 60,
              else: state.remain_time
            ),
          curr_layer: Map.get(d, "curr_layer", state.curr_layer),
          total_layers: Map.get(d, "total_layers", state.total_layers),
          taskid: if(Map.has_key?(d, "taskid"), do: to_string(d["taskid"]), else: state.taskid),
          updated_at: DateTime.utc_now()
      }
      |> maybe_apply_print_speed_mode(settings)
    end
  end

  def reduce_mqtt_message(%__MODULE__{} = state, "multiColorBox/report", payload) do
    data = payload["data"]

    if payload["state"] == "failed" or not is_map(data) do
      state
    else
      boxes = data["multi_color_box"] || []

      if boxes == [] do
        state
      else
        mode = Protocol.detect_filament_mode(boxes)
        {slots, loaded} = Protocol.aggregate_slots(boxes, mode)
        ace_drying = parse_ace_drying(data, boxes, state.ace_drying)

        %{
          state
          | filament_mode: mode,
            ams_boxes: boxes,
            ams_slots: if(slots != [], do: slots, else: state.ams_slots),
            loaded_slot: loaded,
            ace_drying: ace_drying,
            updated_at: DateTime.utc_now()
        }
      end
    end
  end

  def reduce_mqtt_message(%__MODULE__{} = state, "light/report", payload) do
    d = payload["data"] || %{}

    %{
      state
      | light_on: to_int(d["status"]) != 0,
        light_brightness: to_int(d["brightness"], state.light_brightness),
        updated_at: DateTime.utc_now()
    }
  end

  def reduce_mqtt_message(%__MODULE__{} = state, "skip/report", payload) do
    d = payload["data"] || %{}
    incoming = d["objects_skip_parts"] || d["skipped"] || d["skipped_parts"] || []

    merged =
      if state.print_state in ["printing", "paused"] and state.skip_objects != [] do
        Enum.uniq(state.skip_objects ++ Enum.map(incoming, &to_string/1))
      else
        Enum.map(incoming, &to_string/1)
      end

    %{state | skip_objects: merged, updated_at: DateTime.utc_now()}
  end

  def reduce_mqtt_message(%__MODULE__{} = state, "buried/report", payload) do
    d = payload["data"] || %{}
    task_name = d["task_name"] || ""

    if task_name == "" do
      state
    else
      cache = %{
        "task_name" => task_name,
        "gcode_size" => to_int(d["gcode_size"]),
        "estimate_duration" => to_int(d["estimate_duration"]),
        "total_layers" => to_int(d["total_layers"])
      }

      %{state | buried_cache: cache, updated_at: DateTime.utc_now()}
    end
  end

  def reduce_mqtt_message(%__MODULE__{} = state, "video/report", payload) do
    d = payload["data"]

    url =
      if is_map(d) do
        d["rtspUrl"] || d["flvUrl"] || d["url"]
      else
        nil
      end

    if is_binary(url) and url != "" do
      %{state | camera_url: url, updated_at: DateTime.utc_now()}
    else
      state
    end
  end

  def reduce_mqtt_message(%__MODULE__{} = state, _suffix, _payload), do: state

  defp clear_print_telemetry(%__MODULE__{} = state, kobra_state, was_active?) do
    cleared = %{
      state
      | progress: 0.0,
        filename: "",
        print_duration: 0,
        remain_time: 0,
        slicer_time: 0,
        layer_height: 0.0,
        first_layer_height: 0.0,
        curr_layer: 0,
        total_layers: 0,
        thumbnail_b64: "",
        skip_objects: [],
        taskid: "-1"
    }

    if Protocol.terminal_state?(kobra_state) or was_active? do
      %{cleared | file_ready: "", filament_mismatch: []}
    else
      cleared
    end
  end

  defp maybe_apply_print_speed_mode(state, %{"print_speed_mode" => mode}) do
    %{state | print_speed_mode: to_int(mode)}
  end

  defp maybe_apply_print_speed_mode(state, _settings), do: state

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl true
  def init(%Printer{} = printer) do
    state = %__MODULE__{
      printer_id: printer.id,
      name: printer.name,
      ip: printer.ip,
      moonraker_port: printer.moonraker_port,
      model: printer.model,
      printer_config: Map.from_struct(printer),
      updated_at: DateTime.utc_now()
    }

    {:ok, state}
  end

  @impl true
  def handle_call(:get, _from, state), do: {:reply, state, state}

  def handle_call({:record_upload, attrs}, _from, state) do
    next =
      state
      |> Map.merge(attrs)
      |> Map.put(:updated_at, DateTime.utc_now())

    broadcast(next)
    {:reply, next, next}
  end

  def handle_call({:get_kv, ns, key}, _from, state) do
    val = get_in(state.kv_store, [ns, key])
    {:reply, val, state}
  end

  def handle_call({:put_kv, ns, key, value}, _from, state) do
    kv = Map.update(state.kv_store, ns, %{key => value}, &Map.put(&1, key, value))
    next = %{state | kv_store: kv}
    {:reply, :ok, next}
  end

  @impl true
  def handle_cast({:mqtt_message, suffix, payload}, state) do
    prev_cam_url = state.camera_url
    prev_job_id = state.current_job_id
    next = reduce_mqtt_message(state, suffix, payload)

    if next.camera_url != "" and next.camera_url != prev_cam_url do
      ReviveKbridge.Printer.Camera.set_url(state.printer_id, next.camera_url)
    end

    next = handle_job_lifecycle(next, prev_job_id, suffix, payload)
    next = maybe_update_file_objects(next, suffix, payload)

    broadcast(next)
    {:noreply, next}
  end

  def handle_cast(:connected, state) do
    next = %{
      state
      | connected: true,
        connection_error: nil,
        kobra_state: if(state.kobra_state == "offline", do: "free", else: state.kobra_state),
        print_state: if(state.print_state == "error", do: "standby", else: state.print_state),
        updated_at: DateTime.utc_now()
    }

    broadcast(next)
    {:noreply, next}
  end

  def handle_cast({:offline, reason}, state) do
    next = %{
      state
      | connected: false,
        connection_error: reason,
        kobra_state: "offline",
        print_state: "error",
        updated_at: DateTime.utc_now()
    }

    broadcast(next)
    {:noreply, next}
  end

  def handle_cast({:update_printer_config, %Printer{} = printer}, state) do
    next = %{
      state
      | name: printer.name,
        ip: printer.ip,
        moonraker_port: printer.moonraker_port,
        model: printer.model,
        printer_config: Map.from_struct(printer),
        updated_at: DateTime.utc_now()
    }

    broadcast(next)
    {:noreply, next}
  end

  def handle_cast({:set_skip_objects, names}, state) do
    next = %{state | skip_objects: List.wrap(names), updated_at: DateTime.utc_now()}
    broadcast(next)
    {:noreply, next}
  end

  def handle_cast({:update_ams_slot_optimistic, global_index, material, rgb}, state) do
    slots =
      Enum.map(state.ams_slots, fn s ->
        if s["global_index"] == global_index do
          s |> Map.put("type", String.upcase(to_string(material))) |> Map.put("color", rgb)
        else
          s
        end
      end)

    next = %{state | ams_slots: slots, updated_at: DateTime.utc_now()}
    broadcast(next)
    {:noreply, next}
  end

  def handle_cast({:update_light_optimistic, on?, brightness}, state) do
    next = %{state | light_on: on?, light_brightness: brightness, updated_at: DateTime.utc_now()}
    broadcast(next)
    {:noreply, next}
  end

  def handle_cast(:clear_file_ready, state) do
    next = %{state | file_ready: "", filament_mismatch: [], updated_at: DateTime.utc_now()}
    broadcast(next)
    {:noreply, next}
  end

  def handle_cast({:set_upload_progress, progress}, state) do
    next = %{state | upload_progress: progress, updated_at: DateTime.utc_now()}
    broadcast(next)
    {:noreply, next}
  end

  defp handle_job_lifecycle(next, prev_job_id, suffix, payload)
       when suffix in ["print/report", "info/report"] do
    kobra_state = next.kobra_state

    cond do
      kobra_state == "printing" and is_nil(prev_job_id) and next.filename != "" ->
        file = safe_get_file(next.filename)

        case Jobs.start_job(next.printer_id, next.filename, %{
               gcode_file_id: file && file.id
             }) do
          {:ok, job} ->
            %{next | current_job_id: job.id, current_job_filename: next.filename}

          _ ->
            next
        end

      kobra_state == "finished" and not is_nil(prev_job_id) ->
        _ = Jobs.finish_job(prev_job_id, "completed")
        %{next | current_job_id: nil, current_job_filename: ""}

      kobra_state in ["stoped", "stopped", "canceled", "cancelled", "stop", "free", "idle"] and
          not is_nil(prev_job_id) ->
        _ = Jobs.finish_job(prev_job_id, "cancelled")
        %{next | current_job_id: nil, current_job_filename: ""}

      true ->
        # Check failed print state from payload
        if (payload["state"] == "failed" or kobra_state == "failed") and not is_nil(prev_job_id) do
          _ = Jobs.finish_job(prev_job_id, "error")
          %{next | current_job_id: nil, current_job_filename: ""}
        else
          next
        end
    end
  end

  defp handle_job_lifecycle(next, _prev_job_id, _suffix, _payload), do: next

  defp maybe_update_file_objects(next, "file/report", payload) do
    d = payload["data"] || %{}
    details = d["file_details"] || %{}
    thumb = details["thumbnail"] || details["png_image"] || ""
    file_name = d["filename"] || details["filename"] || next.last_uploaded_file
    objs = details["objects_skip_parts"] || []
    svg = details["svg_image"] || ""

    if objs != [] and file_name != "" do
      try do
        Files.update_file_objects(file_name, objs, svg)
      rescue
        _ -> :ok
      end
    end

    update_thumb? =
      thumb != "" and
        (file_name == next.filename or
           (next.print_state not in ["printing", "paused"] and file_name == next.last_uploaded_file))

    if update_thumb? do
      %{next | thumbnail_b64: thumb}
    else
      next
    end
  end

  defp maybe_update_file_objects(next, _suffix, _payload), do: next

  defp safe_get_file(filename) do
    Files.get_file_by_filename(filename)
  rescue
    _ -> nil
  end

  defp broadcast(%__MODULE__{} = state) do
    Phoenix.PubSub.broadcast(ReviveKbridge.PubSub, "printer:#{state.printer_id}", {:printer_state, state})
    Phoenix.PubSub.broadcast(ReviveKbridge.PubSub, "fleet", {:printer_state, state})
  end

  defp parse_ace_drying(data, boxes, current) do
    ace_box = Enum.find(boxes, fn b -> (b["id"] || -1) >= 0 end) || %{}

    src =
      data["drying_status"] ||
        data["drying_settings"] ||
        ace_box["drying_status"] ||
        ace_box["drying_settings"] ||
        %{}

    humidity =
      src["humidity"] || ace_box["humidity"] || ace_box["current_humidity"] || current["humidity"]

    current_temp =
      src["current_temp"] || ace_box["current_temp"] || ace_box["temp"] || current["current_temp"]

    %{
      "status" => to_int(src["status"], current["status"] || 0),
      "target_temp" => to_int(src["target_temp"], current["target_temp"] || 0),
      "duration" => normalize_minutes(src["duration"], current["duration"] || 0),
      "remain_time" => normalize_minutes(src["remain_time"], current["remain_time"] || 0),
      "humidity" => humidity,
      "current_temp" => current_temp
    }
  end

  defp normalize_minutes(nil, default), do: default

  defp normalize_minutes(raw, _default) do
    v = to_int(raw)
    if v > 24 * 60, do: max(0, round(v / 60)), else: max(0, v)
  end

  defp to_float(nil, default), do: default
  defp to_float(v, _default) when is_float(v), do: v
  defp to_float(v, _default) when is_integer(v), do: v * 1.0

  defp to_float(v, default) when is_binary(v) do
    case Float.parse(v) do
      {f, _} -> f
      :error -> default
    end
  end

  defp to_float(_, default), do: default

  defp to_int(v, default \\ 0)
  defp to_int(nil, default), do: default
  defp to_int(v, _default) when is_integer(v), do: v
  defp to_int(v, _default) when is_float(v), do: trunc(v)

  defp to_int(v, default) when is_binary(v) do
    case Integer.parse(v) do
      {i, _} -> i
      :error -> default
    end
  end

  defp to_int(_, default), do: default
end
