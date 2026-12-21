defmodule ReviveKbridgeWeb.GcodeAdapterLiveTest do
  use ReviveKbridgeWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias ReviveKbridge.{Fleet, Printers}
  alias ReviveKbridge.Printer.State

  test "renders /gcode-adapter explanation and reflects live per-printer toggle", %{conn: conn} do
    {:ok, printer} =
      Printers.create_printer(%{
        name: "Adapter Test Kobra 4",
        ip: "127.0.0.1",
        moonraker_port: 17_135,
        mode_id: "20028",
        model: "Anycubic Kobra 4",
        username: "u1",
        password: "p1",
        device_id: "dev_adapter"
      })

    {:ok, _} = Fleet.start_printer(printer)

    on_exit(fn ->
      Fleet.stop_printer(printer.id)
    end)

    {:ok, _view, html} = live(conn, ~p"/gcode-adapter")
    assert html =~ "Kobra G-Code Adapter"
    assert html =~ "Anycubic Slicer Next 2.0.0.7"
    assert html =~ "M204 S500"
    assert html =~ "M900 K0.036 ; Override pressure advance value"
    assert html =~ "SET_VELOCITY_LIMIT SQUARE_CORNER_VELOCITY=9"
    assert html =~ "M75 ; The first extruder is ready."
    assert html =~ "G1 Z0.200 ; for object exclusion"
    assert html =~ "paint_info"
    assert html =~ "project_info"
    assert html =~ "Adapter Test Kobra 4"
    assert html =~ "Enabled"

    {:ok, cockpit, cockpit_html} = live(conn, ~p"/printers/#{printer.id}")
    assert cockpit_html =~ "Adapt Kobra G-code (M204/M900)"
    assert cockpit_html =~ ~s(href="/gcode-adapter")
    assert has_element?(cockpit, "#printer-settings input[name='printer[adapt_kobra_gcode]'][type='checkbox']")

    cockpit
    |> form("#printer-settings form", %{
      "printer" => %{
        "name" => printer.name,
        "ip" => printer.ip,
        "moonraker_port" => to_string(printer.moonraker_port),
        "mode_id" => printer.mode_id,
        "auto_leveling" => "true",
        "camera_on_print" => "false",
        "adapt_kobra_gcode" => "false"
      }
    })
    |> render_submit()

    updated = Printers.get_printer!(printer.id)
    assert updated.adapt_kobra_gcode == false

    st = State.get(printer.id)
    assert st.printer_config[:adapt_kobra_gcode] == false

    {:ok, adapter_view, adapter_html} = live(conn, ~p"/gcode-adapter")
    assert has_element?(adapter_view, "#adapter-printer-#{printer.id}", "Disabled")
    assert adapter_html =~ "Adapter Test Kobra 4"
  end
end
