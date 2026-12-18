defmodule ReviveKbridge.Moonraker.Objects do
  @moduledoc """
  Builds Moonraker/Klipper-compatible status objects, file metadata, webcam
  descriptors, and history payloads from `ReviveKbridge.Printer.State`.
  """

  alias ReviveKbridge.Anycubic.Protocol
  alias ReviveKbridge.{Files, Jobs}
  alias ReviveKbridge.Printer.State

  @moonraker_version "v0.9.3-1"
  @klipper_version "v0.12.0-1"

  def moonraker_version, do: @moonraker_version
  def klipper_version, do: @klipper_version

  def server_info(ws_count \\ 0) do
    %{
      "klippy_connected" => true,
      "klippy_state" => "ready",
      "components" => ["file_manager", "job_state", "virtual_sdcard"],
      "failed_components" => [],
      "registered_directories" => ["gcodes"],
      "warnings" => [],
      "websocket_count" => ws_count,
      "moonraker_version" => @moonraker_version,
      "api_version" => [1, 3, 0],
      "api_version_string" => "1.3.0"
    }
  end

  def printer_info(%State{} = s) do
    %{
      "state" => "ready",
      "state_message" => "Printer is ready",
      "hostname" => "revive-kbridge-#{s.printer_id}",
      "klipper_path" => "/home/pi/klipper",
      "python_path" => "/home/pi/klippy-env/bin/python",
      "log_file" => "/tmp/klippy.log",
      "config_file" => "/home/pi/printer.cfg",
      "software_version" => @klipper_version,
      "cpu_info" => s.name
    }
  end

  def machine_system_info(%State{} = s) do
    %{
      "system_info" => %{
        "cpu_info" => %{
          "cpu_count" => 4,
          "bits" => "64bit",
          "processor" => "x86_64",
          "cpu_desc" => "Revive KBridge (#{s.name})",
          "serial_number" => "",
          "hardware_desc" => "",
          "model" => s.model,
          "total_memory" => 524_288,
          "memory_units" => "kB"
        },
        "sd_info" => %{},
        "distribution" => %{"name" => "NixOS", "id" => "nixos", "version" => "1.0", "version_parts" => %{}},
        "available_services" => [],
        "service_state" => %{},
        "network" => %{},
        "canbus" => %{}
      }
    }
  end

  def build_printer_objects(%State{} = s) do
    z = estimate_current_z(s)

    %{
      "extruder" => %{
        "temperature" => s.nozzle_temp,
        "target" => s.nozzle_target,
        "power" => 0.0
      },
      "heater_bed" => %{
        "temperature" => s.bed_temp,
        "target" => s.bed_target,
        "power" => 0.0
      },
      "print_stats" => %{
        "state" => s.print_state,
        "filename" => s.filename,
        "print_duration" => s.print_duration,
        "total_duration" => s.print_duration,
        "remain_time" => s.remain_time,
        "info" => %{
          "current_layer" => s.curr_layer,
          "total_layer" => s.total_layers
        }
      },
      "display_status" => %{
        "progress" => s.progress,
        "message" => ""
      },
      "virtual_sdcard" => %{
        "progress" => s.progress,
        "is_active" => s.print_state == "printing",
        "file_path" => s.filename,
        "file_position" => if(s.progress > 0, do: trunc(s.progress * 1_000_000), else: 0)
      },
      "toolhead" => %{
        "position" => [0, 0, z, 0],
        "homed_axes" => "xyz",
        "print_time" => s.print_duration,
        "estimated_print_time" => s.print_duration
      },
      "mmu" => build_mmu_object(s),
      "heaters" => %{
        "available_heaters" => ["extruder", "heater_bed"],
        "available_sensors" => [],
        "available_monitors" => []
      },
      "webhooks" => %{
        "state" => "ready",
        "state_message" => "Printer is ready"
      },
      "gcode_move" => %{
        "speed_factor" => speed_factor(s.print_speed_mode),
        "extrude_factor" => 1.0,
        "speed" => 0,
        "gcode_position" => [0, 0, z, 0],
        "absolute_coordinates" => true,
        "absolute_extrude" => true,
        "homing_origin" => [0, 0, 0, 0],
        "position" => [0, 0, z, 0]
      },
      "motion_report" => %{
        "live_position" => [0, 0, z, 0],
        "live_velocity" => 0.0,
        "live_extruder_velocity" => 0.0
      },
      "fan" => %{
        "speed" => (s.fan_speed || 0) / 100.0,
        "rpm" => nil
      },
      "history" => %{
        "job_totals" => %{
          "total_jobs" => 0,
          "total_time" => 0,
          "total_print_time" => 0,
          "total_filament_used" => 0.0,
          "longest_job" => 0,
          "longest_print" => 0
        },
        "current_job" => nil
      }
    }
  end

  def filter_objects(%State{} = s, []), do: build_printer_objects(s)

  def filter_objects(%State{} = s, keys) when is_list(keys) do
    all = build_printer_objects(s)
    Map.take(all, keys)
  end

  def filter_objects(%State{} = s, keys) when is_map(keys) do
    all = build_printer_objects(s)

    if map_size(keys) == 0 do
      all
    else
      Map.take(all, Map.keys(keys))
    end
  end

  def file_metadata(%State{} = s, filename) do
    tracked? = filename != "" and filename == s.filename
    gf = if filename != "", do: safe_file(filename), else: nil

    layer_h =
      cond do
        tracked? and s.layer_height > 0 -> s.layer_height
        gf && gf.layer_height > 0 -> gf.layer_height
        true -> 0.0
      end

    first_h =
      cond do
        tracked? and s.first_layer_height > 0 -> s.first_layer_height
        gf && gf.first_layer_height > 0 -> gf.first_layer_height
        true -> layer_h
      end

    total_layers =
      cond do
        tracked? and s.total_layers > 0 -> s.total_layers
        gf && gf.layer_count > 0 -> gf.layer_count
        s.buried_cache["task_name"] == filename -> s.buried_cache["total_layers"] || 0
        true -> 0
      end

    est_time =
      cond do
        tracked? and s.slicer_time > 0 -> s.slicer_time
        gf && gf.est_print_time_sec > 0 -> gf.est_print_time_sec
        s.buried_cache["task_name"] == filename -> s.buried_cache["estimate_duration"] || 0
        true -> 0
      end

    size_bytes =
      cond do
        gf && gf.size_bytes > 0 -> gf.size_bytes
        s.buried_cache["task_name"] == filename -> s.buried_cache["gcode_size"] || 0
        true -> 0
      end

    object_height =
      if layer_h > 0 and total_layers > 0 do
        Float.round(first_h + max(0, total_layers - 1) * layer_h, 3)
      else
        nil
      end

    %{
      "filename" => filename,
      "size" => if(size_bytes > 0, do: size_bytes, else: 1),
      "modified" => System.system_time(:second) * 1.0,
      "estimated_time" => if(est_time > 0, do: est_time, else: nil),
      "layer_height" => if(layer_h > 0, do: layer_h, else: nil),
      "first_layer_height" => if(first_h > 0, do: first_h, else: nil),
      "layer_count" => if(total_layers > 0, do: total_layers, else: nil),
      "object_height" => object_height,
      "thumbnails" => []
    }
  end

  def history_list(printer_id, limit \\ 50) do
    jobs =
      try do
        Jobs.list_jobs(printer_id: printer_id, limit: limit)
      rescue
        _ -> []
      end

    mapped =
      Enum.map(jobs, fn j ->
        start_ts = if j.started_at, do: DateTime.to_unix(j.started_at) * 1.0, else: 0.0
        dur = j.duration_sec || 0

        %{
          "job_id" => to_string(j.id),
          "exists" => true,
          "end_time" => if(start_ts > 0 and dur > 0, do: start_ts + dur, else: nil),
          "filament_used" => 0.0,
          "filename" => j.filename,
          "metadata" => %{},
          "print_duration" => dur,
          "status" => j.status || "completed",
          "start_time" => start_ts,
          "total_duration" => dur
        }
      end)

    %{"count" => length(mapped), "jobs" => mapped}
  end

  def webcams_list(%State{} = s, host_header \\ nil) do
    base =
      case host_header do
        h when is_binary(h) and h != "" -> "http://#{h}"
        _ -> "http://127.0.0.1:#{s.moonraker_port}"
      end

    %{
      "webcams" => [
        %{
          "name" => "Revive KBridge (#{s.name})",
          "location" => "printer",
          "service" => "mjpegstreamer",
          "enabled" => true,
          "icon" => "mdiWebcam",
          "target_fps" => 5,
          "target_fps_idle" => 2,
          "stream_url" => "#{base}/api/camera/stream",
          "snapshot_url" => "#{base}/api/camera/snapshot",
          "flip_horizontal" => false,
          "flip_vertical" => false,
          "rotation" => 0,
          "aspect_ratio" => "16:9",
          "extra_data" => %{}
        }
      ]
    }
  end

  defp build_mmu_object(%State{} = s) do
    slots = s.ams_slots || []

    {statuses, materials, colors, temps} =
      slots
      |> Enum.with_index()
      |> Enum.reduce({[], [], [], []}, fn {slot, idx}, {st_acc, mat_acc, col_acc, tmp_acc} ->
        gidx = slot["global_index"] || idx

        if Protocol.slot_occupied?(slot) do
          mat = Protocol.normalize_material(slot["type"] || "PLA")
          {nozzle_temp, _bed} = Protocol.default_temps_for_material(mat)
          hex = slot["color"] |> Protocol.rgb_to_hex() |> String.trim_leading("#")
          g_status = if s.loaded_slot == gidx, do: 2, else: 1
          {[g_status | st_acc], [mat | mat_acc], [hex | col_acc], [nozzle_temp | tmp_acc]}
        else
          {[0 | st_acc], ["" | mat_acc], ["" | col_acc], [0 | tmp_acc]}
        end
      end)

    %{
      "enabled" => slots != [],
      "num_gates" => length(slots),
      "gate" => s.loaded_slot,
      "filament" => if(s.loaded_slot >= 0, do: "Loaded", else: "Unloaded"),
      "action" => "Idle",
      "gate_status" => Enum.reverse(statuses),
      "gate_material" => Enum.reverse(materials),
      "gate_color" => Enum.reverse(colors),
      "gate_temperature" => Enum.reverse(temps)
    }
  end

  defp safe_file(filename) do
    Files.get_file_by_filename(filename)
  rescue
    _ -> nil
  end

  defp estimate_current_z(%State{layer_height: lh, first_layer_height: fh, curr_layer: cl})
       when lh > 0 and cl > 0 do
    first = if fh > 0, do: fh, else: lh
    Float.round(first + max(0, cl - 1) * lh, 3)
  end

  defp estimate_current_z(_), do: 0.0

  defp speed_factor(1), do: 0.5
  defp speed_factor(2), do: 1.0
  defp speed_factor(3), do: 1.3
  defp speed_factor(4), do: 1.5
  defp speed_factor(_), do: 1.0
end
