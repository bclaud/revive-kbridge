defmodule ReviveKbridge.GcodeAdapterTest do
  use ExUnit.Case, async: true

  alias ReviveKbridge.GcodeAdapter

  test "rewrites SET_PRESSURE_ADVANCE ADVANCE= with and without inline comments" do
    input = """
    SET_PRESSURE_ADVANCE ADVANCE=0.02; Override pressure advance value
    SET_PRESSURE_ADVANCE ADVANCE=0.036
    SET_PRESSURE_ADVANCE SMOOTH_TIME=0.04
    """

    {adapted, stats} = GcodeAdapter.adapt(input, "plate.gcode")

    assert stats == %{
             adapted?: true,
             accel_rewritten: 0,
             pa_rewritten: 2,
             metadata_injected?: false,
             m75_injected?: false,
             z_sync_injected?: false,
             skipped_binary?: false
           }

    assert adapted == """
           M900 K0.02 ; Override pressure advance value
           M900 K0.036
           SET_PRESSURE_ADVANCE SMOOTH_TIME=0.04
           """
  end

  test "rewrites SET_VELOCITY_LIMIT ACCEL= accurately without matching VELOCITY or ACCEL_TO_DECEL" do
    input = """
    SET_VELOCITY_LIMIT ACCEL=500 ACCEL_TO_DECEL=250 MINIMUM_CRUISE_RATIO=0.5
    SET_VELOCITY_LIMIT VELOCITY=350 ACCEL=10000
    SET_VELOCITY_LIMIT ACCEL=2500.0
    SET_VELOCITY_LIMIT ACCEL=1234.5
    SET_VELOCITY_LIMIT ACCEL_TO_DECEL=250
    SET_VELOCITY_LIMIT SQUARE_CORNER_VELOCITY=9
    SET_VELOCITY_LIMIT VELOCITY=350
    """

    {adapted, stats} = GcodeAdapter.adapt(input, "plate.gcode")

    assert stats == %{
             adapted?: true,
             accel_rewritten: 4,
             pa_rewritten: 0,
             metadata_injected?: false,
             m75_injected?: false,
             z_sync_injected?: false,
             skipped_binary?: false
           }

    assert adapted == """
           M204 S500
           M204 S10000
           M204 S2500
           M204 S1234.5
           SET_VELOCITY_LIMIT ACCEL_TO_DECEL=250
           SET_VELOCITY_LIMIT SQUARE_CORNER_VELOCITY=9
           SET_VELOCITY_LIMIT VELOCITY=350
           """
  end

  test "splits combined ACCEL= and SQUARE_CORNER_VELOCITY= onto two lines" do
    input = "SET_VELOCITY_LIMIT ACCEL=500 SQUARE_CORNER_VELOCITY=9; both\n"
    {adapted, stats} = GcodeAdapter.adapt(input, "combo.gcode")

    assert stats.adapted? == true
    assert stats.accel_rewritten == 1

    assert adapted ==
             "M204 S500 ; both\nSET_VELOCITY_LIMIT SQUARE_CORNER_VELOCITY=9\n"
  end

  test "preserves CRLF line endings, indentation, and comment lines" do
    input =
      "; SET_VELOCITY_LIMIT ACCEL=9999\r\n" <>
        "  SET_VELOCITY_LIMIT ACCEL=500 SQUARE_CORNER_VELOCITY=5; keep scv\r\n" <>
        "SET_PRESSURE_ADVANCE ADVANCE=0.036; pa\r\n" <>
        "G1 X10 Y10 E0.5\r\n"

    {adapted, stats} = GcodeAdapter.adapt(input, "crlf.gcode")

    assert stats == %{
             adapted?: true,
             accel_rewritten: 1,
             pa_rewritten: 1,
             metadata_injected?: false,
             m75_injected?: false,
             z_sync_injected?: false,
             skipped_binary?: false
           }

    assert adapted ==
             "; SET_VELOCITY_LIMIT ACCEL=9999\r\n" <>
               "  M204 S500 ; keep scv\r\n" <>
               "  SET_VELOCITY_LIMIT SQUARE_CORNER_VELOCITY=5\r\n" <>
               "M900 K0.036 ; pa\r\n" <>
               "G1 X10 Y10 E0.5\r\n"
  end

  test "skips binary .bgcode by magic header or extension" do
    bgcode_magic = "GCDE" <> <<1, 0, 0, 0, 0, 0>> <> "SET_VELOCITY_LIMIT ACCEL=500\n"
    assert {^bgcode_magic, stats1} = GcodeAdapter.adapt(bgcode_magic, "plate.gcode")

    assert stats1 == %{
             adapted?: false,
             accel_rewritten: 0,
             pa_rewritten: 0,
             metadata_injected?: false,
             m75_injected?: false,
             z_sync_injected?: false,
             skipped_binary?: true
           }

    ext_only = "SET_VELOCITY_LIMIT ACCEL=500\n"
    assert {^ext_only, stats2} = GcodeAdapter.adapt(ext_only, "plate.BGCODE")

    assert stats2 == %{
             adapted?: false,
             accel_rewritten: 0,
             pa_rewritten: 0,
             metadata_injected?: false,
             m75_injected?: false,
             z_sync_injected?: false,
             skipped_binary?: true
           }
  end

  test "is idempotent and returns original binary unchanged when no rewrites occur" do
    input = """
    ; gcode_flavor = klipper
    SET_PRESSURE_ADVANCE ADVANCE=0.036; Override pressure advance value
    SET_VELOCITY_LIMIT ACCEL=500 ACCEL_TO_DECEL=250 MINIMUM_CRUISE_RATIO=0.5
    SET_VELOCITY_LIMIT SQUARE_CORNER_VELOCITY=9
    G1 X1 Y1 E0.1
    """

    {once, stats1} = GcodeAdapter.adapt(input, "plate.gcode")
    assert stats1.adapted? == true

    {twice, stats2} = GcodeAdapter.adapt(once, "plate.gcode")
    assert twice == once

    assert stats2 == %{
             adapted?: false,
             accel_rewritten: 0,
             pa_rewritten: 0,
             metadata_injected?: false,
             m75_injected?: false,
             z_sync_injected?: false,
             skipped_binary?: false
           }
  end

  test "synthesizes Anycubic metadata, M75, and Layer-1 Z-sync for full OrcaSlicer files" do
    orca_gcode = """
    ; HEADER_BLOCK_START
    ; generated by OrcaSlicer 2.5.3 on 2026-12-21 at 17:05:30
    ; total layer number: 374
    ; filament: 1,3
    ; HEADER_BLOCK_END

    ; EXECUTABLE_BLOCK_START
    EXCLUDE_OBJECT_DEFINE NAME=Part_A CENTER=10,10 POLYGON=[[0,0],[20,0],[20,20],[0,20],[0,0]]
    EXCLUDE_OBJECT_DEFINE NAME=Part_B CENTER=50,50 POLYGON=[[40,40],[60,40],[60,60],[40,60],[40,40]]
    G9111 bedTemp=55 extruderTemp=220
    T0
    SET_PRESSURE_ADVANCE ADVANCE=0.02; Override pressure advance value
    ;LAYER_CHANGE
    ;Z:0.2
    ;HEIGHT:0.2
    SET_VELOCITY_LIMIT ACCEL=500 ACCEL_TO_DECEL=250 MINIMUM_CRUISE_RATIO=0.5
    SET_VELOCITY_LIMIT SQUARE_CORNER_VELOCITY=9
    EXCLUDE_OBJECT_START NAME=Part_A
    G1 X10 Y10 E0.5
    EXCLUDE_OBJECT_END NAME=Part_A
    EXCLUDE_OBJECT_START NAME=Part_B
    G1 X50 Y50 E0.5
    EXCLUDE_OBJECT_END NAME=Part_B
    T1
    ;LAYER_CHANGE
    ;Z:0.4
    EXCLUDE_OBJECT_START NAME=Part_A
    G1 X10 Y10 E0.5
    EXCLUDE_OBJECT_END NAME=Part_A
    ; EXECUTABLE_BLOCK_END

    ; CONFIG_BLOCK_START
    ; filament_colour = #FF0000;#00FF00;#0000FF
    ; filament_type = PLA;PETG;ABS
    ; flush_multiplier = 0.3
    ; flush_volumes_matrix = 0,147,166,79,0,109,84,74,0
    ; flush_volumes_vector = 140,140,140,140,140,140
    ; CONFIG_BLOCK_END

    ; filament used [mm] = 3775.04, 0.00, 1224.96
    ; estimated printing time (normal mode) = 1h 22m 44s
    """

    {adapted, stats} = GcodeAdapter.adapt(orca_gcode, "orca_plate.gcode")

    assert stats == %{
             adapted?: true,
             accel_rewritten: 1,
             pa_rewritten: 1,
             metadata_injected?: true,
             m75_injected?: true,
             z_sync_injected?: true,
             skipped_binary?: false
           }

    [header_part, after_header] = String.split(adapted, "; HEADER_BLOCK_END", parts: 2)
    assert header_part =~ "; exclude_object: 1"
    assert header_part =~ "; model_instances: 2"
    assert header_part =~ "; flush_multiplier_calculate_by_acnext: 1"

    [_, paint_json] = Regex.run(~r/^; paint_info = (.+)$/m, header_part)

    assert Jason.decode!(paint_json) == [
             %{"material_type" => "PLA", "paint_color" => [255, 0, 0], "paint_index" => 0},
             %{"material_type" => "ABS", "paint_color" => [0, 0, 255], "paint_index" => 2}
           ]

    [_, project_json] = Regex.run(~r/^; project_info = (.+)$/m, header_part)

    assert Jason.decode!(project_json) == %{
             "flush_multiplier" => 0.3,
             "flush_volumes_chan_multipliers" => [1.0, 1.0, 1.0, 1.0],
             "flush_volumes_matrix" => [0.0, 147.0, 166.0, 79.0, 0.0, 109.0, 84.0, 74.0, 0.0],
             "flush_volumes_vector" => [140.0, 140.0, 140.0, 140.0, 140.0, 140.0]
           }

    assert length(Regex.scan(~r/^M75 ; The first extruder is ready\.$/m, adapted)) == 1
    assert adapted =~ "T0\nM75 ; The first extruder is ready.\n"
    refute adapted =~ "T1\nM75"

    assert length(Regex.scan(~r/^G1 Z0\.200 ; for object exclusion$/m, adapted)) == 1
    assert adapted =~ "G1 Z0.200 ; for object exclusion\nEXCLUDE_OBJECT_START NAME=Part_A"
    refute adapted =~ "G1 Z0.200 ; for object exclusion\nEXCLUDE_OBJECT_START NAME=Part_B"

    assert after_header =~ "; ams_info = begin\n; paint_info = #{paint_json}\n; ams_info = end"

    assert after_header =~
             "; statistics = begin\n; used_filament = 5.00\n; print_time = 1h 22m 44s\n; total_layers = 374\n; statistics = end"

    # Idempotent on second pass
    {twice, stats2} = GcodeAdapter.adapt(adapted, "orca_plate.gcode")
    assert twice == adapted
    assert stats2.adapted? == false
  end

  test "leaves Anycubic Slicer Next 2.0.0.7 files byte-for-byte untouched" do
    anycubic_gcode = """
    ; HEADER_BLOCK_START
    ; generated by AnycubicSlicerNext 2.0.0.7 on 2026-12-21 at 17:04:08
    ; total layer number: 100
    ; exclude_object: 1
    ; model_instances: 1
    ; paint_info = [{"material_type":"PLA","paint_color":[255,255,0],"paint_index":0}]
    ; project_info = {"flush_multiplier":1.0,"flush_volumes_chan_multipliers":[1.0,1.0,1.0,1.0],"flush_volumes_matrix":[0.0,348.0,632.0,0.0],"flush_volumes_vector":[140.0,140.0,140.0,140.0]}
    ; flush_multiplier_calculate_by_acnext: 1
    ; HEADER_BLOCK_END

    ; EXECUTABLE_BLOCK_START
    EXCLUDE_OBJECT_DEFINE NAME=Cube CENTER=130,130 POLYGON=[[120,120],[140,120],[140,140],[120,140],[120,120]]
    M900 K0.034; Override pressure advance value
    T0
    M75 ; The first extruder is ready.
    ;LAYER_CHANGE
    ;Z:0.2
    M204 S500
    SET_VELOCITY_LIMIT SQUARE_CORNER_VELOCITY=5
    G1 Z0.200 ; for object exclusion
    EXCLUDE_OBJECT_START NAME=Cube
    G1 X130 Y130 E0.5
    EXCLUDE_OBJECT_END NAME=Cube
    ; EXECUTABLE_BLOCK_END

    ; ams_info = begin
    ; paint_info = [{"material_type":"PLA","paint_color":[255,255,0],"paint_index":0}]
    ; ams_info = end

    ; statistics = begin
    ; used_filament = 3.19
    ; print_time = 21m 47s
    ; total_layers = 100
    ; statistics = end
    """

    {result, stats} = GcodeAdapter.adapt(anycubic_gcode, "anycubic.gcode")
    assert result == anycubic_gcode
    assert stats.adapted? == false
    assert stats.metadata_injected? == false
    assert stats.m75_injected? == false
    assert stats.z_sync_injected? == false
  end
end
