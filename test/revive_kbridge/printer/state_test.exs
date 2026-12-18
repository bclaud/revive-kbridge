defmodule ReviveKbridge.Printer.StateTest do
  use ExUnit.Case, async: true

  alias ReviveKbridge.Anycubic.Protocol
  alias ReviveKbridge.Printer.State

  test "reduces tempature/report, info/report, and print/report including guards and terminal reset" do
    s0 = %State{printer_id: 1, name: "Kobra X", ip: "192.168.1.50", moonraker_port: 7125}

    s1 =
      State.reduce_mqtt_message(s0, "tempature/report", %{
        "data" => %{
          "curr_nozzle_temp" => 210.5,
          "target_nozzle_temp" => 215,
          "curr_hotbed_temp" => 60.0,
          "target_hotbed_temp" => 60
        }
      })

    assert s1.nozzle_temp == 210.5
    assert s1.nozzle_target == 215.0
    assert s1.bed_temp == 60.0

    # Preparation state progress (e.g. nozzle_heating reporting 50%) must not overwrite print progress
    s2 =
      State.reduce_mqtt_message(s1, "print/report", %{
        "state" => "nozzle_heating",
        "data" => %{"filename" => "benchy.gcode", "progress" => 50}
      })

    assert s2.print_state == "printing"
    assert s2.kobra_state == "nozzle_heating"
    assert s2.progress == 0.0

    # Real printing progress updates normally
    s3 =
      State.reduce_mqtt_message(s2, "print/report", %{
        "state" => "printing",
        "data" => %{"filename" => "benchy.gcode", "progress" => 42, "curr_layer" => 12, "total_layers" => 100}
      })

    assert s3.progress == 0.42
    assert s3.curr_layer == 12
    assert s3.total_layers == 100

    # Terminal finished state resets job fields cleanly
    s4 =
      State.reduce_mqtt_message(s3, "print/report", %{
        "state" => "finished",
        "data" => %{"filename" => "benchy.gcode"}
      })

    assert s4.print_state == "complete"
    assert s4.progress == 0.0
    assert s4.filename == ""
    assert s4.curr_layer == 0

    s5 =
      State.reduce_mqtt_message(s4, "video/report", %{
        "data" => %{"rtspUrl" => "http://192.168.1.37:18088/flv"}
      })

    assert s5.camera_url == "http://192.168.1.37:18088/flv"
  end

  test "stopping on printer clears stale progress, layers, and filename across stopped and info free reports" do
    s0 =
      %State{
        printer_id: 2,
        name: "Kobra 4",
        ip: "192.168.1.37",
        moonraker_port: 7126,
        kobra_state: "printing",
        print_state: "printing",
        filename: "Dinex3D.gcode",
        progress: 0.65,
        curr_layer: 45,
        total_layers: 120,
        print_duration: 1800,
        remain_time: 2400,
        file_ready: "Dinex3D.gcode",
        taskid: "42"
      }

    # Case 1: print/report stops with non-zero fields in the same payload (must stay cleared)
    s_stopped =
      State.reduce_mqtt_message(s0, "print/report", %{
        "state" => "stopped",
        "data" => %{
          "filename" => "Dinex3D.gcode",
          "progress" => 65,
          "curr_layer" => 45,
          "total_layers" => 120,
          "print_time" => 30,
          "remain_time" => 40,
          "taskid" => "42"
        }
      })

    assert s_stopped.kobra_state == "stopped"
    assert s_stopped.print_state == "standby"
    assert s_stopped.progress == 0.0
    assert s_stopped.filename == ""
    assert s_stopped.file_ready == ""
    assert s_stopped.curr_layer == 0
    assert s_stopped.total_layers == 0
    assert s_stopped.print_duration == 0
    assert s_stopped.remain_time == 0
    assert s_stopped.taskid == "-1"
    refute Protocol.active_print?(s_stopped)

    # Case 2: info/report says data.state == "free" even if stale project object still says "printing"
    s_info_free =
      State.reduce_mqtt_message(s0, "info/report", %{
        "data" => %{
          "state" => "free",
          "project" => %{
            "state" => "printing",
            "filename" => "old.gcode",
            "progress" => 55,
            "curr_layer" => 12,
            "total_layers" => 30,
            "print_time" => 10,
            "remain_time" => 20
          }
        }
      })

    assert s_info_free.kobra_state == "free"
    assert s_info_free.print_state == "standby"
    assert s_info_free.filename == ""
    assert s_info_free.progress == 0.0
    assert s_info_free.curr_layer == 0
    assert s_info_free.total_layers == 0
    assert s_info_free.file_ready == ""
    refute Protocol.active_print?(s_info_free)

    # Case 3: info/report data.state == "free" when already idle must preserve file_ready
    s_idle_ready =
      %State{
        printer_id: 2,
        name: "Kobra 4",
        kobra_state: "free",
        print_state: "standby",
        file_ready: "queued.gcode"
      }

    s_still_ready =
      State.reduce_mqtt_message(s_idle_ready, "info/report", %{
        "data" => %{"state" => "free", "project" => %{}}
      })

    assert s_still_ready.file_ready == "queued.gcode"
    refute Protocol.active_print?(s_still_ready)
  end
end
