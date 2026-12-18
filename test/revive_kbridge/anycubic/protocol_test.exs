defmodule ReviveKbridge.Anycubic.ProtocolTest do
  use ExUnit.Case, async: true

  alias ReviveKbridge.Anycubic.Protocol

  test "maps Firmware 2.0 preparation states to printing and identifies preparation states" do
    assert Protocol.kobra_to_klipper_state("free") == "standby"
    assert Protocol.kobra_to_klipper_state("nozzle_heating") == "printing"
    assert Protocol.kobra_to_klipper_state("z_offset_calibrating") == "printing"
    assert Protocol.kobra_to_klipper_state("finished") == "complete"
    assert Protocol.kobra_to_klipper_state("paused") == "paused"

    assert Protocol.preparation_state?("nozzle_wiping")
    refute Protocol.preparation_state?("printing")
  end

  test "detects AMS topology and aggregates slots" do
    boxes = [
      %{
        "id" => 0,
        "loaded_slot" => 1,
        "slots" => [
          %{"index" => 0, "status" => 5, "type" => "PLA", "color" => [255, 0, 0]},
          %{"index" => 1, "status" => 5, "type" => "PETG", "color" => [0, 255, 0]},
          %{"index" => 2, "status" => 0, "type" => "", "color" => [0, 0, 0]},
          %{"index" => 3, "status" => 5, "type" => "PLA", "color" => [0, 0, 255]}
        ]
      }
    ]

    assert Protocol.detect_filament_mode(boxes) == "ace_direct"
    {slots, loaded} = Protocol.aggregate_slots(boxes, "ace_direct")
    assert length(slots) == 4
    assert loaded == 1

    lane = Protocol.build_lane_data(slots)
    assert map_size(lane) == 4
    assert lane["lane0"] == %{"lane" => "0", "color" => "#FF0000", "material" => "PLA", "nozzle_temp" => 210, "bed_temp" => 60}
    assert lane["lane1"] == %{"lane" => "1", "color" => "#00FF00", "material" => "PETG", "nozzle_temp" => 240, "bed_temp" => 80}
    assert lane["lane2"] == %{"lane" => "2", "color" => "", "material" => "", "nozzle_temp" => 0, "bed_temp" => 0}
    assert lane["lane3"]["color"] == "#0000FF"

    bbl = Protocol.build_bbl_ams_data(slots)
    assert bbl["ams_exist_bits"] == "1"
    assert bbl["tray_exist_bits"] == "B"
    trays = bbl["ams"] |> hd() |> Map.fetch!("tray")
    assert length(trays) == 4
    assert Enum.at(trays, 2)["tray_slot_placeholder"] == "1"
    assert Enum.at(trays, 1)["tray_type"] == "PETG"
  end

  test "start_print uses root filepath slash to avoid firmware error 10111" do
    {:slicer, "print", "start", data} = Protocol.start_print(filename: "benchy.gcode")
    assert data["filepath"] == "/"
    assert data["filename"] == "benchy.gcode"
  end

  test "sorts out-of-order slots by index, normalizes RGB, and checks slot_occupied?" do
    boxes = [
      %{
        "id" => 0,
        "loaded_slot" => 2,
        "slots" => [
          %{"index" => 2, "status" => 5, "type" => "PLA", "color" => [10, 20, 30, 255]},
          %{"index" => 0, "status" => 4, "type" => "PETG", "color" => [99, 99, 99]}
        ]
      }
    ]

    {slots, loaded} = Protocol.aggregate_slots(boxes, "ace_direct")
    assert loaded == 2
    assert [s0, s2] = slots
    assert s0["global_index"] == 0
    refute Protocol.slot_occupied?(s0)
    assert s2["global_index"] == 2
    assert s2["color"] == [10, 20, 30]
    assert Protocol.slot_occupied?(s2)
  end

  test "materials_compatible?, default_slot_assignments, and build_assigned_ams_box_mapping handle sparse Kobra 4 slots" do
    assert Protocol.materials_compatible?("PLA", "PLA+")
    assert Protocol.materials_compatible?("PETG-CF", "PETG")
    refute Protocol.materials_compatible?("PETG", "PLA")

    # Kobra 4 ACE with slot 0 empty and slots 1 (yellow PLA) & 2 (purple PLA) loaded
    slots = [
      %{"global_index" => 0, "status" => 4, "type" => "PETG", "color" => [0, 0, 0]},
      %{"global_index" => 1, "status" => 5, "type" => "PLA", "color" => [254, 209, 65]},
      %{"global_index" => 2, "status" => 5, "type" => "PLA", "color" => [101, 88, 177]},
      %{"global_index" => 3, "status" => 4, "type" => "PETG", "color" => [255, 255, 255]}
    ]

    gcode_filaments = [
      %{"slot_index" => 0, "color_hex" => "#6558B1", "material" => "PLA+", "is_used" => true},
      %{"slot_index" => 1, "color_hex" => "#FED141", "material" => "PLA", "is_used" => false}
    ]

    {channels, assignments} = Protocol.default_slot_assignments(gcode_filaments, slots)
    assert length(channels) == 2
    # Channel 0 matches purple slot 2 or index-close slot 1 -> must pick a loaded slot (1 or 2), never empty 0
    assert assignments[0] in [1, 2]

    mapping =
      Protocol.build_assigned_ams_box_mapping(
        [
          %{"paint_index" => 0, "slot_index" => 2, "is_used" => true, "paint_color" => "#6558B1", "material" => "PLA+"},
          %{"paint_index" => 1, "slot_index" => 1, "is_used" => false, "paint_color" => "#FED141", "material" => "PLA"}
        ],
        slots,
        "ace_direct"
      )

    assert [
             %{
               "paint_index" => 0,
               "ams_index" => 2,
               "paint_color" => [101, 88, 177, 255],
               "ams_color" => [101, 88, 177, 255],
               "material_type" => "PLA"
             }
           ] == mapping
  end

  test "active_print? recognizes active and preparing Firmware 2.0 states" do
    assert Protocol.active_print?(%{print_state: "standby", kobra_state: "heating"})
    assert Protocol.active_print?(%{print_state: "paused", kobra_state: "paused"})
    refute Protocol.active_print?(%{print_state: "standby", kobra_state: "free"})
    refute Protocol.active_print?(%{print_state: "complete", kobra_state: "finished"})
  end

  test "home_all, home_xy, home_z, and jog use Firmware 2.0 axis codes and signed distance" do
    assert {:slicer, "axis", "move", %{"axis" => 5, "move_type" => 2, "distance" => 0}} = Protocol.home_all()
    assert {:slicer, "axis", "move", %{"axis" => 4, "move_type" => 2, "distance" => 0}} = Protocol.home_xy()
    assert {:slicer, "axis", "move", %{"axis" => 3, "move_type" => 2, "distance" => 0}} = Protocol.home_z()
    assert {:slicer, "axis", "move", %{"axis" => 1, "move_type" => 1, "distance" => -0.1}} = Protocol.jog(1, -1, 0.1)
    assert {:slicer, "axis", "move", %{"axis" => 2, "move_type" => 1, "distance" => 10}} = Protocol.jog(2, 1, 10.0)
  end

  test "check_filament_mismatch detects empty slots, material mismatches, and compatible PLA/PLA+" do
    slots = [
      %{"global_index" => 0, "status" => 4, "type" => "PLA"},
      %{"global_index" => 1, "status" => 5, "type" => "PLA+"},
      %{"global_index" => 2, "status" => 5, "type" => "PETG"}
    ]

    assert [] ==
             Protocol.check_filament_mismatch(
               [%{"slot_index" => 1, "material" => "PLA", "is_used" => true}],
               slots
             )

    assert [
             %{"slot_index" => 0, "gcode_material" => "PLA", "ams_material" => nil, "reason" => "empty"},
             %{"slot_index" => 2, "gcode_material" => "PLA", "ams_material" => "PETG", "reason" => "mismatch"}
           ] ==
             Protocol.check_filament_mismatch(
               [
                 %{"slot_index" => 0, "material" => "PLA", "is_used" => true},
                 %{"slot_index" => 1, "material" => "PLA", "is_used" => true},
                 %{"slot_index" => 2, "material" => "PLA", "is_used" => true}
               ],
               slots
             )
  end
end
