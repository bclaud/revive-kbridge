defmodule ReviveKbridge.Printer.StateTest do
  use ExUnit.Case, async: true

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
end
