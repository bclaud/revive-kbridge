defmodule ReviveKbridge.Anycubic.Protocol do
  @moduledoc """
  Anycubic Kobra X / S1 MQTT topic builders, state mappings, command payload
  builders, and AMS/ACE slot topology helpers.
  """

  import Bitwise

  @kobra_to_klipper %{
    "free" => "standby",
    "busy" => "printing",
    "printing" => "printing",
    "preheating" => "printing",
    "auto_leveling" => "printing",
    "checking" => "printing",
    "updated" => "printing",
    "init" => "printing",
    "nozzle_heating" => "printing",
    "nozzle_cooling" => "printing",
    "nozzle_wiping" => "printing",
    "nozzle_purging" => "printing",
    "hotbed_heating" => "printing",
    "z_offset_calibrating" => "printing",
    "frequency_sweeping" => "printing",
    "extfilbox_filament_feeding" => "printing",
    "hotbed_cooling_off" => "printing",
    "pausing" => "paused",
    "paused" => "paused",
    "pause" => "paused",
    "resuming" => "printing",
    "resumed" => "printing",
    "stopping" => "printing",
    "stop_print" => "printing",
    "canceling" => "printing",
    "cancelling" => "printing",
    "heating" => "printing",
    "leveling" => "printing",
    "preparing" => "printing",
    "downloading" => "printing",
    "running" => "printing",
    "working" => "printing",
    "start" => "printing",
    "starting" => "printing",
    "printing_pause" => "paused",
    "print_pause" => "paused",
    "pause_print" => "paused",
    "stoped" => "standby",
    "stopped" => "standby",
    "stop" => "standby",
    "finished" => "complete",
    "failed" => "error",
    "canceled" => "standby",
    "cancelled" => "standby",
    "idle" => "standby"
  }

  @preparation_states MapSet.new([
                        "preheating",
                        "auto_leveling",
                        "checking",
                        "updated",
                        "init",
                        "heating",
                        "leveling",
                        "preparing",
                        "downloading",
                        "start",
                        "starting",
                        "nozzle_heating",
                        "nozzle_cooling",
                        "nozzle_wiping",
                        "nozzle_purging",
                        "hotbed_heating",
                        "z_offset_calibrating",
                        "frequency_sweeping",
                        "extfilbox_filament_feeding",
                        "hotbed_cooling_off"
                      ])

  @tray_info_idx %{
    "PLA" => "GFPLA",
    "PLA+" => "GFPLA+",
    "PLA SILK" => "GFPLA Silk",
    "PLA-SILK" => "GFPLA Silk",
    "PLASILK" => "GFPLA Silk",
    "SILK PLA" => "GFPLA Silk",
    "PLA MATTE" => "GFPLA",
    "PLA-MATTE" => "GFPLA",
    "PLA MARBLE" => "GFPLA",
    "PLA WOOD" => "GFPLA",
    "PETG" => "GFPETG",
    "PETG+" => "GFPETG",
    "ABS" => "GFABS",
    "ASA" => "GFASA",
    "TPU" => "GFTPU 95A",
    "TPE" => "GFTPU 95A",
    "PVA" => "GFPVA",
    "PLA-CF" => "OGFL98",
    "PLA CF" => "OGFL98",
    "PETG-CF" => "OGFG98",
    "PETG CF" => "OGFG98",
    "PA" => "OGFN99",
    "PA-CF" => "OGFN98",
    "PA CF" => "OGFN98",
    "PC" => "OGFC99",
    "HIPS" => "OGFS98"
  }

  def kobra_to_klipper_state(kobra_state, default \\ "printing") do
    Map.get(@kobra_to_klipper, to_string(kobra_state), default)
  end

  def preparation_state?(kobra_state) do
    MapSet.member?(@preparation_states, to_string(kobra_state))
  end

  def terminal_state?(kobra_state) do
    to_string(kobra_state) in ["finished", "stoped", "stopped", "canceled", "cancelled", "stop"]
  end

  def idle_or_terminal_state?(kobra_state) do
    to_string(kobra_state) in [
      "free",
      "idle",
      "standby",
      "finished",
      "stoped",
      "stopped",
      "canceled",
      "cancelled",
      "stop",
      "failed"
    ]
  end

  def active_print?(%{} = state) do
    pstate = Map.get(state, :print_state) || Map.get(state, "print_state") || ""
    kstate = Map.get(state, :kobra_state) || Map.get(state, "kobra_state") || ""

    pstate in ["printing", "paused"] or
      (kstate not in ["", "offline"] and not idle_or_terminal_state?(kstate))
  end

  def active_print?(_), do: false

  def pub_topic(mode_id, device_id, msg_type) do
    "anycubic/anycubicCloud/v1/slicer/printer/#{mode_id}/#{device_id}/#{msg_type}"
  end

  def web_topic(mode_id, device_id, msg_type) do
    "anycubic/anycubicCloud/v1/web/printer/#{mode_id}/#{device_id}/#{msg_type}"
  end

  def sub_topic(mode_id, device_id) do
    "anycubic/anycubicCloud/v1/printer/public/#{mode_id}/#{device_id}/#"
  end

  def topic_suffix(topic) when is_binary(topic) do
    case String.split(topic, "/") do
      parts when length(parts) >= 2 ->
        parts |> Enum.take(-2) |> Enum.join("/")

      _ ->
        topic
    end
  end

  def build_envelope(msg_type, action, data \\ nil, msgid \\ nil) do
    id = msgid || generate_uuid()

    payload =
      %{
        "type" => msg_type,
        "action" => action,
        "msgid" => id,
        "timestamp" => System.system_time(:millisecond),
        "data" => data
      }
      |> Jason.encode!()

    {id, payload}
  end

  # ---------------------------------------------------------------------------
  # Command descriptors: {channel, msg_type, action, data}
  # ---------------------------------------------------------------------------

  def query_info, do: {:slicer, "info", "query", nil}
  def query_status, do: {:slicer, "status", "query", nil}
  def query_print, do: {:slicer, "print", "query", nil}
  def query_multicolor_box, do: {:slicer, "multiColorBox", "getInfo", nil}

  def set_temperature(nozzle, bed, printing? \\ false, taskid \\ "-1")

  def set_temperature(nozzle, bed, true, taskid) do
    cmds = []

    cmds =
      if nozzle != nil do
        [{:web, "print", "update", %{"taskid" => taskid, "settings" => %{"target_nozzle_temp" => trunc(nozzle)}}} | cmds]
      else
        cmds
      end

    cmds =
      if bed != nil do
        [{:web, "print", "update", %{"taskid" => taskid, "settings" => %{"target_hotbed_temp" => trunc(bed)}}} | cmds]
      else
        cmds
      end

    Enum.reverse(cmds)
  end

  def set_temperature(nozzle, bed, false, _taskid) do
    # Note: firmware topic spelling is literally "tempature"
    cond do
      nozzle != nil and bed != nil ->
        [{:web, "tempature", "set", %{"type" => 2, "target_nozzle_temp" => trunc(nozzle), "target_hotbed_temp" => trunc(bed)}}]

      nozzle != nil ->
        [{:web, "tempature", "set", %{"type" => 0, "target_nozzle_temp" => trunc(nozzle), "target_hotbed_temp" => 0}}]

      bed != nil ->
        [{:web, "tempature", "set", %{"type" => 1, "target_nozzle_temp" => 0, "target_hotbed_temp" => trunc(bed)}}]

      true ->
        []
    end
  end

  def set_fan(pct), do: {:slicer, "fan", "setSpeed", %{"fan_speed_pct" => trunc(pct)}}

  def set_light(on?, brightness \\ 80) do
    {:slicer, "light", "control",
     %{"type" => 3, "status" => if(on?, do: 1, else: 0), "brightness" => trunc(brightness)}}
  end

  def start_camera, do: {:slicer, "video", "startCapture", nil}
  def stop_camera, do: {:slicer, "video", "stopCapture", nil}

  def pause_print(taskid \\ "-1"), do: {:slicer, "print", "pause", %{"taskid" => taskid}}
  def resume_print(taskid \\ "-1"), do: {:slicer, "print", "resume", %{"taskid" => taskid}}
  def stop_print(taskid \\ "-1"), do: {:slicer, "print", "stop", %{"taskid" => taskid}}

  def set_speed_mode(mode, taskid \\ "-1") do
    {:web, "print", "update", %{"taskid" => taskid, "settings" => %{"print_speed_mode" => trunc(mode)}}}
  end

  def move_axis(axis, move_type, distance) do
    {:slicer, "axis", "move", %{"axis" => axis, "move_type" => move_type, "distance" => distance}}
  end

  def jog(axis, dir, step) when axis in [1, 2, 3] and dir in [-1, 1] do
    raw = dir * step

    dist =
      if is_integer(raw) or raw == trunc(raw) do
        trunc(raw)
      else
        Float.round(raw * 1.0, 2)
      end

    move_axis(axis, 1, dist)
  end

  def home_all, do: move_axis(5, 2, 0)
  def home_xy, do: move_axis(4, 2, 0)
  def home_z, do: move_axis(3, 2, 0)
  def home_axis(axis), do: move_axis(axis, 2, 0)
  def turn_off_motors, do: {:slicer, "axis", "turnOff", nil}

  def set_ams_slot(box_id, local_slot, material, color) when is_list(color) do
    {:web, "multiColorBox", "setInfo",
     %{
       "multi_color_box" => [
         %{
           "id" => box_id,
           "slots" => [%{"index" => local_slot, "type" => String.upcase(to_string(material)), "color" => color}]
         }
       ]
     }}
  end

  def feed_ams(box_id, local_slot, feed_type) do
    {:slicer, "multiColorBox", "feedFilament",
     %{
       "multi_color_box" => [
         %{"id" => box_id, "feed_status" => %{"slot_index" => local_slot, "type" => feed_type}}
       ]
     }}
  end

  def ace_dry(ace_ids, :start, target_temp, duration_min) do
    t = max(30, min(80, trunc(target_temp)))
    d = max(10, min(24 * 60, trunc(duration_min)))

    {:slicer, "multiColorBox", "setDry",
     %{
       "multi_color_box" =>
         Enum.map(ace_ids, fn id ->
           %{
             "id" => id,
             "drying_status" => %{
               "status" => 1,
               "target_temp" => t,
               "duration" => d,
               "remain_time" => d
             }
           }
         end)
     }}
  end

  def ace_dry(ace_ids, :stop, _target_temp, _duration_min) do
    {:slicer, "multiColorBox", "setDry",
     %{
       "multi_color_box" =>
         Enum.map(ace_ids, fn id ->
           %{"id" => id, "drying_status" => %{"status" => 0}}
         end)
     }}
  end

  def query_skip_objects, do: {:slicer, "skip", "query_obj", nil}

  def skip_objects(names) when is_list(names) do
    {:slicer, "skip", "start", %{"objects_skip_parts" => names}}
  end

  def file_details(filename) do
    {:slicer, "file", "fileDetails", %{"root" => "local", "filename" => filename}}
  end

  def list_local_files(page_num \\ 1, page_size \\ 200) do
    {:slicer, "file", "listLocal", %{"page_num" => page_num, "page_size" => page_size, "path" => "/"}}
  end

  def delete_local_files(filenames) when is_list(filenames) do
    files =
      filenames
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.map(&%{"path" => "/", "filename" => &1})

    {:slicer, "file", "deleteBatch", %{"root" => "local", "files" => files}}
  end

  def start_print(opts) do
    filename = Keyword.fetch!(opts, :filename)
    url = Keyword.get(opts, :url, "")
    md5 = Keyword.get(opts, :md5, "")
    filesize = Keyword.get(opts, :filesize, 0)
    ams_box_mapping = Keyword.get(opts, :ams_box_mapping, [])
    auto_leveling = Keyword.get(opts, :auto_leveling, 1)
    vibration_compensation = Keyword.get(opts, :vibration_compensation, 0)
    excluded_objects = Keyword.get(opts, :excluded_objects, [])

    data = %{
      "taskid" => "-1",
      "url" => url,
      "filename" => filename,
      "md5" => md5,
      "filepath" => "/",
      "filetype" => 1,
      "project_type" => 1,
      "filesize" => filesize,
      "ams_settings" => %{
        "use_ams" => length(ams_box_mapping) > 0,
        "ams_box_mapping" => ams_box_mapping
      },
      "task_settings" => %{
        "auto_leveling" => auto_leveling,
        "vibration_compensation" => vibration_compensation,
        "flow_calibration" => 0,
        "dry_mode" => 0,
        "ai_settings" => %{"status" => 0, "count" => 0, "type" => 1},
        "timelapse" => %{"status" => 0, "count" => 0, "type" => 64},
        "drying_settings" => %{
          "status" => 0,
          "target_temp" => 0,
          "duration" => 0,
          "remain_time" => 0
        },
        "model_objects_skip_parts" => excluded_objects
      }
    }

    {:slicer, "print", "start", data}
  end

  # ---------------------------------------------------------------------------
  # AMS / ACE Topology & Slot Helpers
  # ---------------------------------------------------------------------------

  def slot_occupied?(%{"status" => 5}), do: true
  def slot_occupied?(_), do: false

  def detect_filament_mode(boxes) when is_list(boxes) do
    has_toolhead = Enum.any?(boxes, fn b -> b["id"] == -1 end)
    has_ace = Enum.any?(boxes, fn b -> (b["id"] || -1) >= 0 end)

    cond do
      has_ace and has_toolhead -> "ace_hub"
      has_ace -> "ace_direct"
      true -> "toolhead"
    end
  end

  def aggregate_slots(boxes, mode) when is_list(boxes) do
    toolhead = Enum.find(boxes, fn b -> b["id"] == -1 end)

    ace_boxes =
      boxes
      |> Enum.filter(fn b -> (b["id"] || -1) >= 0 end)
      |> Enum.sort_by(& &1["id"])

    case mode do
      "toolhead" ->
        if toolhead do
          raw = toolhead["slots"] || []

          slots =
            raw
            |> indexed_slots(max(length(raw), 1))
            |> Enum.map(fn {idx, s} -> normalize_slot(s, idx, -1, idx) end)

          loaded =
            case toolhead["loaded_slot"] do
              l when is_integer(l) and l >= 0 -> l
              _ -> -1
            end

          {slots, loaded}
        else
          {[], -1}
        end

      "ace_direct" ->
        Enum.reduce(ace_boxes, {[], -1}, fn ace, {acc_slots, acc_loaded} ->
          ace_id = trunc(ace["id"])
          base = ace_id * 4

          box_slots =
            (ace["slots"] || [])
            |> indexed_slots(4)
            |> Enum.map(fn {local_idx, s} -> normalize_slot(s, base + local_idx, ace_id, local_idx) end)

          loaded =
            case ace["loaded_slot"] do
              l when is_integer(l) and l >= 0 and l < 4 -> base + l
              _ -> acc_loaded
            end

          {acc_slots ++ box_slots, loaded}
        end)

      "ace_hub" ->
        {th_slots, th_loaded} =
          if toolhead do
            slots =
              (toolhead["slots"] || [])
              |> indexed_slots(3)
              |> Enum.map(fn {local_idx, s} -> normalize_slot(s, local_idx, -1, local_idx) end)

            loaded =
              case toolhead["loaded_slot"] do
                l when is_integer(l) and l >= 0 and l <= 2 -> l
                _ -> -1
              end

            {slots, loaded}
          else
            {[], -1}
          end

        Enum.reduce(ace_boxes, {th_slots, th_loaded}, fn ace, {acc_slots, acc_loaded} ->
          ace_id = trunc(ace["id"])
          base = 3 + ace_id * 4

          box_slots =
            (ace["slots"] || [])
            |> indexed_slots(4)
            |> Enum.map(fn {local_idx, s} -> normalize_slot(s, base + local_idx, ace_id, local_idx) end)

          loaded =
            case ace["loaded_slot"] do
              l when is_integer(l) and l >= 0 -> base + l
              _ -> acc_loaded
            end

          {acc_slots ++ box_slots, loaded}
        end)
    end
  end

  defp indexed_slots(raw_slots, limit) do
    if Enum.any?(raw_slots, &is_integer(&1["index"])) do
      raw_slots
      |> Enum.filter(fn s -> is_integer(s["index"]) and s["index"] >= 0 and s["index"] < limit end)
      |> Enum.uniq_by(& &1["index"])
      |> Enum.sort_by(& &1["index"])
      |> Enum.map(fn s -> {s["index"], s} end)
    else
      raw_slots
      |> Enum.take(limit)
      |> Enum.with_index()
      |> Enum.map(fn {s, idx} -> {idx, s} end)
    end
  end

  defp normalize_slot(s, global_index, box_id, local_idx) do
    rgb =
      case s["color"] do
        [r, g, b | _] -> [clamp_byte(r), clamp_byte(g), clamp_byte(b)]
        _ -> [255, 255, 255]
      end

    s
    |> Map.put("global_index", global_index)
    |> Map.put("box_id", box_id)
    |> Map.put("index", local_idx)
    |> Map.put("color", rgb)
  end

  defp clamp_byte(v) when is_number(v), do: v |> trunc() |> max(0) |> min(255)
  defp clamp_byte(_), do: 255

  def global_to_box_slot(global_index, ams_slots, filament_mode) do
    case Enum.find(ams_slots, fn s -> s["global_index"] == global_index end) do
      %{"box_id" => box_id} = s ->
        {box_id, s["index"] || global_index}

      nil ->
        ace_present = Enum.any?(ams_slots, fn s -> (s["box_id"] || -1) >= 0 end)

        cond do
          filament_mode == "ace_direct" and ace_present ->
            {div(global_index, 4), rem(global_index, 4)}

          not ace_present or global_index < 3 ->
            {-1, global_index}

          true ->
            offset = global_index - 3
            {div(offset, 4), rem(offset, 4)}
        end
    end
  end

  def slot_to_print_ams_index(global_index, ams_slots, "ace_hub") do
    {box_id, local_slot} = global_to_box_slot(global_index, ams_slots, "ace_hub")

    if box_id >= 0 do
      4 + box_id * 4 + local_slot
    else
      global_index
    end
  end

  def slot_to_print_ams_index(global_index, _ams_slots, _mode), do: global_index

  def build_auto_ams_box_mapping(ams_slots, filament_mode, gcode_filaments \\ nil) do
    loaded =
      ams_slots
      |> Enum.filter(fn s -> s["status"] == 5 end)
      |> Enum.map(fn s -> {s["global_index"], s} end)

    used_indices =
      case gcode_filaments do
        list when is_list(list) ->
          used =
            list
            |> Enum.filter(&(&1["is_used"] || &1[:is_used]))
            |> Enum.map(&(&1["slot_index"] || &1[:slot_index]))
            |> Enum.reject(&is_nil/1)
            |> MapSet.new()

          if MapSet.size(used) > 0, do: used, else: nil

        _ ->
          nil
      end

    loaded =
      if used_indices do
        Enum.filter(loaded, fn {gidx, _} -> MapSet.member?(used_indices, gidx) end)
      else
        loaded
      end

    if loaded == [] do
      []
    else
      loaded_map = Map.new(loaded)
      max_idx = loaded_map |> Map.keys() |> Enum.max()
      fallback_slot = Map.fetch!(loaded_map, max_idx)
      fallback_ams = slot_to_print_ams_index(max_idx, ams_slots, filament_mode)

      for i <- 0..max_idx do
        case Map.get(loaded_map, i) do
          nil ->
            %{
              "paint_index" => i,
              "ams_index" => fallback_ams,
              "paint_color" => [255, 255, 255, 255],
              "ams_color" => slot_color_rgba(fallback_slot),
              "material_type" => fallback_slot["type"] || "PLA"
            }

          slot ->
            %{
              "paint_index" => i,
              "ams_index" => slot_to_print_ams_index(i, ams_slots, filament_mode),
              "paint_color" => [255, 255, 255, 255],
              "ams_color" => slot_color_rgba(slot),
              "material_type" => slot["type"] || "PLA"
            }
        end
      end
    end
  end

  def slot_color_rgba(%{"color" => [r, g, b | _]}), do: [trunc(r), trunc(g), trunc(b), 255]
  def slot_color_rgba(_), do: [255, 255, 255, 255]

  def rgb_to_hex([r, g, b | _]) do
    "#" <>
      ([r, g, b]
       |> Enum.map(fn v -> v |> clamp_byte() |> Integer.to_string(16) |> String.pad_leading(2, "0") end)
       |> Enum.join())
  end

  def rgb_to_hex(_), do: "#FFFFFF"

  def hex_to_rgba(hex) when is_binary(hex) do
    c = hex |> String.trim() |> String.trim_leading("#")

    c =
      if String.length(c) == 3 do
        <<a::binary-size(1), b::binary-size(1), d::binary-size(1)>> = c
        a <> a <> b <> b <> d <> d
      else
        c
      end

    case Regex.run(~r/^([0-9A-Fa-f]{2})([0-9A-Fa-f]{2})([0-9A-Fa-f]{2})/, c) do
      [_, r, g, b] ->
        [String.to_integer(r, 16), String.to_integer(g, 16), String.to_integer(b, 16), 255]

      _ ->
        [255, 255, 255, 255]
    end
  end

  def hex_to_rgba(_), do: [255, 255, 255, 255]

  def materials_compatible?(gcode_mat, slot_mat) do
    gm = normalize_material(gcode_mat)
    sm = normalize_material(slot_mat)

    cond do
      gm == "" or sm == "" -> true
      gm == sm -> true
      String.starts_with?(gm, "PLA") and String.starts_with?(sm, "PLA") -> true
      String.starts_with?(gm, "PETG") and String.starts_with?(sm, "PETG") -> true
      true -> false
    end
  end

  @doc """
  Compares used G-code filament channels with occupied printer slots at matching indices.
  Returns a list of mismatch maps (`reason: "empty" | "mismatch"`), or `[]` when compatible
  (or when no slot telemetry is available).
  """
  def check_filament_mismatch(nil, _ams_slots), do: []
  def check_filament_mismatch([], _ams_slots), do: []

  def check_filament_mismatch(gcode_filaments, ams_slots) when is_list(gcode_filaments) do
    occupied =
      (ams_slots || [])
      |> Enum.filter(fn s -> slot_occupied?(s) and to_string(s["type"] || "") != "" end)
      |> Map.new(fn s -> {s["global_index"], s} end)

    if map_size(occupied) == 0 do
      []
    else
      Enum.flat_map(gcode_filaments, fn f ->
        is_used = Map.get(f, "is_used", Map.get(f, :is_used, true))
        idx = Map.get(f, "slot_index", Map.get(f, :slot_index, -1))
        gcode_mat = f |> Map.get("material", Map.get(f, :material, "")) |> to_string() |> String.trim()

        if is_used == false or gcode_mat == "" or idx < 0 do
          []
        else
          case Map.get(occupied, idx) do
            nil ->
              [%{"slot_index" => idx, "gcode_material" => String.upcase(gcode_mat), "ams_material" => nil, "reason" => "empty"}]

            slot ->
              ams_mat = to_string(slot["type"] || "")

              if ams_mat != "" and not materials_compatible?(gcode_mat, ams_mat) do
                [
                  %{
                    "slot_index" => idx,
                    "gcode_material" => String.upcase(gcode_mat),
                    "ams_material" => String.upcase(ams_mat),
                    "reason" => "mismatch"
                  }
                ]
              else
                []
              end
          end
        end
      end)
    end
  end

  def default_slot_assignments(gcode_filaments, ams_slots) do
    loaded =
      ams_slots
      |> Enum.filter(&slot_occupied?/1)
      |> Enum.sort_by(& &1["global_index"])

    channels =
      cond do
        is_list(gcode_filaments) and gcode_filaments != [] ->
          gcode_filaments

        loaded != [] ->
          first = hd(loaded)

          [
            %{
              "slot_index" => 0,
              "color_hex" => rgb_to_hex(first["color"]),
              "material" => first["type"] || "PLA",
              "is_used" => true
            }
          ]

        true ->
          []
      end

    {assignments, _used} =
      channels
      |> Enum.with_index()
      |> Enum.reduce({%{}, MapSet.new()}, fn {ch, idx}, {acc_map, used_slots} ->
        paint_idx = ch["slot_index"] || idx
        gc_mat = ch["material"] || "PLA"
        gc_rgb = hex_to_rgba(ch["color_hex"] || "#FFFFFF") |> Enum.take(3)

        compatible = Enum.filter(loaded, &materials_compatible?(gc_mat, &1["type"]))

        chosen =
          case compatible do
            [] ->
              nil

            pool ->
              pool
              |> Enum.sort_by(fn s ->
                gidx = s["global_index"]
                in_use_penalty = if MapSet.member?(used_slots, gidx), do: 1, else: 0
                slot_rgb = Enum.take(s["color"] || [255, 255, 255], 3)
                {in_use_penalty, abs(gidx - paint_idx), color_dist_sq(gc_rgb, slot_rgb), gidx}
              end)
              |> hd()
          end

        gidx = if chosen, do: chosen["global_index"], else: -1
        next_used = if gidx >= 0, do: MapSet.put(used_slots, gidx), else: used_slots
        {Map.put(acc_map, paint_idx, gidx), next_used}
      end)

    {channels, assignments}
  end

  def build_assigned_ams_box_mapping(assignments, ams_slots, filament_mode) when is_list(assignments) do
    slot_map = Map.new(ams_slots, fn s -> {s["global_index"], s} end)

    assignments
    |> Enum.with_index()
    |> Enum.flat_map(fn {a, idx} ->
      is_used = Map.get(a, "is_used", Map.get(a, :is_used, true))
      global_slot = Map.get(a, "slot_index", Map.get(a, :slot_index, -1))
      paint_idx = Map.get(a, "paint_index", Map.get(a, :paint_index, idx))
      slot = Map.get(slot_map, global_slot)

      if is_used != false and is_integer(global_slot) and global_slot >= 0 and slot_occupied?(slot) do
        paint_color =
          case Map.get(a, "paint_color", Map.get(a, :paint_color)) do
            list when is_list(list) and length(list) >= 3 -> list
            hex when is_binary(hex) -> hex_to_rgba(hex)
            _ -> [255, 255, 255, 255]
          end

        mat = Map.get(a, "material", Map.get(a, :material, "PLA"))

        [
          %{
            "paint_index" => paint_idx,
            "ams_index" => slot_to_print_ams_index(global_slot, ams_slots, filament_mode),
            "paint_color" => paint_color,
            "ams_color" => slot_color_rgba(slot),
            "material_type" => slot["type"] || mat || "PLA"
          }
        ]
      else
        []
      end
    end)
  end

  defp color_dist_sq([r1, g1, b1], [r2, g2, b2]) do
    (r1 - r2) * (r1 - r2) + (g1 - g2) * (g1 - g2) + (b1 - b2) * (b1 - b2)
  end

  defp color_dist_sq(_, _), do: 0

  def normalize_material(mat) do
    m =
      mat
      |> to_string()
      |> String.upcase()
      |> String.trim()
      |> String.replace("-", " ")
      |> String.replace("_", " ")

    aliases = %{
      "PLAPLUS" => "PLA+",
      "PLA PLUS" => "PLA+",
      "SILK PLA" => "PLA SILK",
      "PLASILK" => "PLA SILK",
      "TPE" => "TPU",
      "PETG PLUS" => "PETG+",
      "PA6" => "PA",
      "PA12" => "PA",
      "PA66" => "PA"
    }

    Map.get(aliases, m, m)
  end

  def default_temps_for_material(material) do
    m = normalize_material(material)

    cond do
      String.starts_with?(m, "PLA") -> {210, 60}
      String.starts_with?(m, "PETG") -> {240, 80}
      m in ["ABS", "ASA"] -> {260, 100}
      m in ["TPU", "TPE"] -> {220, 50}
      String.starts_with?(m, "PA") -> {270, 90}
      m == "PC" -> {275, 100}
      m in ["PVA", "HIPS"] -> {215, 60}
      true -> {210, 60}
    end
  end

  @doc """
  Builds stock OrcaSlicer `MoonrakerPrinterAgent::fetch_moonraker_filament_data`
  `lane_data` map (`"lane0"`, `"lane1"`, ...), preserving physical slot positions
  for empty slots.
  """
  def build_lane_data(slots, slot_profiles \\ %{})

  def build_lane_data([], _slot_profiles), do: %{}

  def build_lane_data(slots, slot_profiles) when is_list(slots) do
    slots
    |> Enum.with_index()
    |> Map.new(fn {slot, i} ->
      gidx = slot["global_index"] || i
      key = "lane#{gidx}"

      if slot_occupied?(slot) do
        material = normalize_material(slot["type"] || "PLA")
        {nozzle_temp, bed_temp} = default_temps_for_material(material)
        profile = Map.get(slot_profiles || %{}, to_string(gidx), %{})

        entry = %{
          "lane" => Integer.to_string(gidx),
          "color" => rgb_to_hex(slot["color"]),
          "material" => material,
          "bed_temp" => bed_temp,
          "nozzle_temp" => nozzle_temp
        }

        entry =
          case profile["id"] do
            id when is_binary(id) and id != "" -> Map.put(entry, "filament_id", id)
            _ -> entry
          end

        {key, entry}
      else
        {key,
         %{
           "lane" => Integer.to_string(gidx),
           "color" => "",
           "material" => "",
           "bed_temp" => 0,
           "nozzle_temp" => 0
         }}
      end
    end)
  end

  @doc """
  Builds Bambu-style `DevFilaSystemParser::ParseV1_0` AMS payload JSON.
  """
  def build_bbl_ams_data(slots, slot_profiles \\ %{})

  def build_bbl_ams_data([], _slot_profiles) do
    %{"ams" => [], "ams_exist_bits" => "0", "tray_exist_bits" => "0"}
  end

  def build_bbl_ams_data(slots, slot_profiles) when is_list(slots) do
    total = length(slots)
    ams_count = div(total + 3, 4)

    {ams_array, ams_bits, tray_bits} =
      Enum.reduce(0..(ams_count - 1), {[], 0, 0}, fn ams_id, {acc_ams, acc_ams_bits, acc_tray_bits} ->
        acc_ams_bits = acc_ams_bits ||| 1 <<< ams_id
        max_slot = min(3, total - ams_id * 4 - 1)

        {trays, acc_tray_bits} =
          Enum.reduce(0..max_slot, {[], acc_tray_bits}, fn slot_id, {acc_trays, tbits} ->
            slot_index = ams_id * 4 + slot_id
            slot = Enum.at(slots, slot_index, %{})
            occupied? = slot["status"] == 5

            if occupied? do
              tbits = tbits ||| 1 <<< slot_index
              color_hex = format_tray_color(slot["color"])
              material = normalize_material(slot["type"] || "PLA")
              profile = Map.get(slot_profiles, to_string(slot_index), %{})
              vendor = profile["vendor"] || "Generic"
              fila_name = profile["name"] || "Generic #{material}"
              tray_idx = profile["id"] || Map.get(@tray_info_idx, material, "OGFL99")

              tray = %{
                "id" => Integer.to_string(slot_id),
                "tag_uid" => "0000000000000000",
                "tray_info_idx" => tray_idx,
                "tray_type" => material,
                "tray_color" => color_hex,
                "tray_sub_brands" => vendor,
                "name" => fila_name,
                "vendor_name" => vendor,
                "filament_id" => tray_idx,
                "filament_vendor" => vendor,
                "filament_name" => fila_name,
                "preset" => fila_name
              }

              {acc_trays ++ [tray], tbits}
            else
              tray = %{
                "id" => Integer.to_string(slot_id),
                "tag_uid" => "0000000000000000",
                "tray_info_idx" => "",
                "tray_type" => "",
                "tray_color" => "00000000",
                "tray_slot_placeholder" => "1"
              }

              {acc_trays ++ [tray], tbits}
            end
          end)

        ams_entry = %{"id" => Integer.to_string(ams_id), "info" => "0002", "tray" => trays}
        {acc_ams ++ [ams_entry], acc_ams_bits, acc_tray_bits}
      end)

    %{
      "ams" => ams_array,
      "ams_exist_bits" => Integer.to_string(ams_bits, 16),
      "tray_exist_bits" => Integer.to_string(tray_bits, 16)
    }
  end

  defp format_tray_color([r, g, b | _]) do
    [r, g, b]
    |> Enum.map(fn v ->
      v |> trunc() |> max(0) |> min(255) |> Integer.to_string(16) |> String.pad_leading(2, "0")
    end)
    |> Enum.join()
    |> Kernel.<>("FF")
    |> String.upcase()
  end

  defp format_tray_color(hex) when is_binary(hex) and byte_size(hex) >= 6 do
    (hex |> String.trim_leading("#") |> String.slice(0, 6) |> String.upcase()) <> "FF"
  end

  defp format_tray_color(_), do: "FFFFFFFF"

  defp generate_uuid do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)
    c = (c &&& 0x0FFF) ||| 0x4000
    d = (d &&& 0x3FFF) ||| 0x8000

    [
      Base.encode16(<<a::32>>, case: :lower),
      Base.encode16(<<b::16>>, case: :lower),
      Base.encode16(<<c::16>>, case: :lower),
      Base.encode16(<<d::16>>, case: :lower),
      Base.encode16(<<e::48>>, case: :lower)
    ]
    |> Enum.join("-")
  end
end
