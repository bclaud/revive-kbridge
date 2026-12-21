defmodule ReviveKbridge.Moonraker.RouterTest do
  use ReviveKbridge.DataCase, async: false
  import Plug.Test

  alias ReviveKbridge.Moonraker.Router
  alias ReviveKbridge.Printer.State
  alias ReviveKbridge.Printers

  setup do
    {:ok, printer} =
      Printers.create_printer(%{
        name: "Test Kobra X",
        ip: "127.0.0.1",
        moonraker_port: 17_125,
        username: "u",
        password: "p",
        device_id: "d1",
        mode_id: "20030"
      })

    {:ok, _sup} = ReviveKbridge.Fleet.start_printer(printer)

    on_exit(fn ->
      ReviveKbridge.Fleet.stop_printer(printer.id)
    end)

    {:ok, printer: printer, opts: Router.init(printer_id: printer.id)}
  end

  test "serves Moonraker info, objects query, lane_data, webcams, and history", %{printer: printer, opts: opts} do
    State.apply_mqtt_message(printer.id, "multiColorBox/report", %{
      "data" => %{
        "multi_color_box" => [
          %{
            "id" => 0,
            "loaded_slot" => 0,
            "slots" => [
              %{"index" => 0, "status" => 5, "type" => "PLA", "color" => [10, 20, 30]},
              %{"index" => 1, "status" => 0, "type" => "", "color" => [0, 0, 0]}
            ]
          }
        ]
      }
    })

    # Give cast a moment to apply
    _ = State.get(printer.id)

    conn = conn(:get, "/server/info") |> Router.call(opts)
    assert conn.status == 200
    assert Jason.decode!(conn.resp_body)["result"]["klippy_state"] == "ready"

    conn = conn(:get, "/printer/objects/query?objects=extruder,mmu") |> Router.call(opts)
    assert conn.status == 200
    status = Jason.decode!(conn.resp_body)["result"]["status"]
    assert Map.has_key?(status, "extruder")
    assert status["mmu"]["num_gates"] == 2
    assert status["mmu"]["gate_status"] == [2, 0]
    assert status["mmu"]["gate_material"] == ["PLA", ""]
    assert status["mmu"]["gate_color"] == ["0A141E", ""]
    assert status["mmu"]["gate_temperature"] == [210, 0]

    conn = conn(:get, "/server/database/item?namespace=lane_data&key=test") |> Router.call(opts)
    assert conn.status == 200
    lane = Jason.decode!(conn.resp_body)["result"]["value"]
    assert lane["lane0"]["material"] == "PLA"
    assert lane["lane0"]["color"] == "#0A141E"
    assert lane["lane1"]["material"] == ""

    conn = conn(:get, "/server/files/directory?path=gcodes") |> Router.call(opts)
    assert conn.status == 200
    assert Jason.decode!(conn.resp_body)["result"]["disk_usage"]["free"] > 0

    conn = conn(:get, "/server/webcams/list") |> Router.call(opts)
    assert conn.status == 200
    assert length(Jason.decode!(conn.resp_body)["result"]["webcams"]) == 1

    conn = conn(:get, "/server/history/list?limit=10") |> Router.call(opts)
    assert conn.status == 200
    assert Jason.decode!(conn.resp_body)["result"]["count"] == 0

    conn = conn(:get, "/api/state") |> Router.call(opts)
    assert conn.status == 200
    api_state = Jason.decode!(conn.resp_body)
    assert length(api_state["ams_slots"]) == 2
    assert length(api_state["ams_boxes"]) == 1
  end

  test "redirects GET / on Moonraker port to the printer's Cockpit UI", %{printer: printer, opts: opts} do
    ui_port = Keyword.get(ReviveKbridgeWeb.Endpoint.config(:http) || [], :port, 7120)

    conn =
      conn(:get, "/")
      |> Map.put(:host, "192.168.1.10")
      |> Router.call(opts)

    assert conn.status == 302
    assert Plug.Conn.get_resp_header(conn, "location") == ["http://192.168.1.10:#{ui_port}/printers/#{printer.id}"]
  end

  test "accepts OrcaSlicer upload when multipart path is empty string or slash, rejects .3mf", %{opts: opts} do
    tmp = Path.join(System.tmp_dir!(), "orca_test_#{System.unique_integer([:positive])}.gcode")
    File.write!(tmp, "; layer_height = 0.2\nG28\nG1 X10 Y10\n")

    on_exit(fn ->
      File.rm(tmp)
    end)

    for path_val <- ["", "/"] do
      upload = %Plug.Upload{
        path: tmp,
        filename: "SpeedTestStructure_plate(01)_PLA_0.2_37m18s.gcode"
      }

      c =
        conn(:post, "/api/files/local", %{"file" => upload, "path" => path_val})
        |> Router.call(opts)

      assert c.status == 201
      body = Jason.decode!(c.resp_body)
      assert body["done"] == true
      assert body["files"]["local"]["name"] == "SpeedTestStructure_plate(01)_PLA_0.2_37m18s.gcode"

      if gf = ReviveKbridge.Files.get_file_by_filename("SpeedTestStructure_plate(01)_PLA_0.2_37m18s.gcode") do
        ReviveKbridge.Files.delete_file(gf)
      end
    end

    bad_upload = %Plug.Upload{path: tmp, filename: "model.3mf"}
    bad_conn = conn(:post, "/api/files/local", %{"file" => bad_upload, "path" => ""}) |> Router.call(opts)
    assert bad_conn.status == 400
  end

  test "upload with print=true blocks auto-start on filament mismatch and sets file_ready", %{printer: printer, opts: opts} do
    State.apply_mqtt_message(printer.id, "multiColorBox/report", %{
      "data" => %{
        "multi_color_box" => [
          %{
            "id" => 0,
            "loaded_slot" => 1,
            "slots" => [
              %{"index" => 0, "status" => 4, "type" => "PETG", "color" => [0, 0, 0]},
              %{"index" => 1, "status" => 5, "type" => "PLA", "color" => [255, 255, 0]}
            ]
          }
        ]
      }
    })

    _ = State.get(printer.id)

    tmp = Path.join(System.tmp_dir!(), "mismatch_#{System.unique_integer([:positive])}.gcode")

    File.write!(tmp, """
    ; filament_colour = #FF0000
    ; filament_type = PLA
    T0
    G1 X10 Y10 E1.0
    ; layer_height = 0.2
    """)

    on_exit(fn ->
      File.rm(tmp)
      if gf = ReviveKbridge.Files.get_file_by_filename("mismatch_test.gcode"), do: ReviveKbridge.Files.delete_file(gf)
    end)

    upload = %Plug.Upload{path: tmp, filename: "mismatch_test.gcode"}

    c =
      conn(:post, "/api/files/local", %{"file" => upload, "path" => "", "print" => "true"})
      |> Router.call(opts)

    assert c.status == 201
    body = Jason.decode!(c.resp_body)
    assert body["filament_mismatch"] == true
    assert [%{"reason" => "empty", "slot_index" => 0}] = body["mismatch_details"]

    st = State.get(printer.id)
    assert st.file_ready == "mismatch_test.gcode"
    assert length(st.filament_mismatch) == 1
  end

  test "adapts Klipper G-code on upload when adapt_kobra_gcode is enabled and skips when disabled",
       %{printer: printer, opts: opts} do
    raw_gcode = """
    ; gcode_flavor = klipper
    ; layer_height = 0.2
    SET_PRESSURE_ADVANCE ADVANCE=0.036; Override pressure advance value
    SET_VELOCITY_LIMIT ACCEL=500 ACCEL_TO_DECEL=250 MINIMUM_CRUISE_RATIO=0.5
    SET_VELOCITY_LIMIT SQUARE_CORNER_VELOCITY=9
    G1 X10 Y10 E0.5
    """

    expected_adapted = """
    ; gcode_flavor = klipper
    ; layer_height = 0.2
    M900 K0.036 ; Override pressure advance value
    M204 S500
    SET_VELOCITY_LIMIT SQUARE_CORNER_VELOCITY=9
    G1 X10 Y10 E0.5
    """

    tmp = Path.join(System.tmp_dir!(), "adapt_#{System.unique_integer([:positive])}.gcode")
    File.write!(tmp, raw_gcode)

    on_exit(fn ->
      File.rm(tmp)

      for name <- ["adapt_on.gcode", "adapt_off.gcode"] do
        if gf = ReviveKbridge.Files.get_file_by_filename(name), do: ReviveKbridge.Files.delete_file(gf)
      end
    end)

    # Default enabled (adapt_kobra_gcode: true)
    assert printer.adapt_kobra_gcode == true

    c1 =
      conn(:post, "/api/files/local", %{
        "file" => %Plug.Upload{path: tmp, filename: "adapt_on.gcode"},
        "path" => ""
      })
      |> Router.call(opts)

    assert c1.status == 201
    gf1 = ReviveKbridge.Files.get_file_by_filename("adapt_on.gcode")
    assert File.read!(gf1.storage_path) == expected_adapted
    assert gf1.size_bytes == byte_size(expected_adapted)
    assert gf1.md5 == (:crypto.hash(:md5, expected_adapted) |> Base.encode16(case: :lower))

    # Disable live on printer
    {:ok, _updated} = ReviveKbridge.Fleet.update_printer(printer, %{adapt_kobra_gcode: false})
    _ = State.get(printer.id)

    c2 =
      conn(:post, "/api/files/local", %{
        "file" => %Plug.Upload{path: tmp, filename: "adapt_off.gcode"},
        "path" => ""
      })
      |> Router.call(opts)

    assert c2.status == 201
    gf2 = ReviveKbridge.Files.get_file_by_filename("adapt_off.gcode")
    assert File.read!(gf2.storage_path) == raw_gcode
    assert gf2.size_bytes == byte_size(raw_gcode)
    assert gf2.md5 == (:crypto.hash(:md5, raw_gcode) |> Base.encode16(case: :lower))
  end
end
