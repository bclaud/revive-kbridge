defmodule ReviveKbridgeWeb.FleetLiveTest do
  use ReviveKbridgeWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias ReviveKbridge.{Fleet, Printers}
  alias ReviveKbridge.Printer.State

  test "mounts fleet dashboard, adds a printer live without restart, and navigates to cockpit", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/")
    assert html =~ "Printer Fleet"
    assert html =~ "No printers configured yet"

    view |> element("button", "+ Add Printer") |> render_click()
    view |> element("button", "Manual Config") |> render_click()

    view
    |> form("#manual-printer-form",
      manual: %{
        name: "Farm Kobra 1",
        ip: "127.0.0.1",
        moonraker_port: "17130",
        mode_id: "20030",
        username: "u1",
        password: "p1",
        device_id: "dev123"
      }
    )
    |> render_submit()

    rendered = render(view)
    assert rendered =~ "Farm Kobra 1"
    assert rendered =~ "Moonraker :17130"

    [printer] = Printers.list_printers()

    on_exit(fn ->
      Fleet.stop_printer(printer.id)
    end)

    {:ok, _cockpit, cockpit_html} = live(conn, ~p"/printers/#{printer.id}")
    assert cockpit_html =~ "Farm Kobra 1"
    assert cockpit_html =~ "Live Camera"
    assert cockpit_html =~ "Temperatures &amp; Controls"

    {:ok, _files_view, files_html} = live(conn, ~p"/files")
    assert files_html =~ "G-Code Library"
  end

  test "Stop button on Fleet card requires confirmation modal", %{conn: conn} do
    {:ok, printer} =
      Printers.create_printer(%{
        name: "Stop Modal Fleet Kobra",
        ip: "127.0.0.1",
        moonraker_port: 17_136,
        mode_id: "20030",
        username: "u1",
        password: "p1",
        device_id: "dev_stop_fleet"
      })

    {:ok, _} = Fleet.start_printer(printer)

    on_exit(fn ->
      Fleet.stop_printer(printer.id)
    end)

    {:ok, view, _initial_html} = live(conn, ~p"/")
    Process.sleep(50)

    State.apply_mqtt_message(printer.id, "print/report", %{
      "state" => "printing",
      "data" => %{
        "filename" => "fleet_plate.gcode",
        "progress" => 62,
        "curr_layer" => 40,
        "total_layers" => 80,
        "remain_time" => 25,
        "taskid" => "task-fleet-1"
      }
    })

    _ = State.get(printer.id)
    Process.sleep(50)

    html = render(view)
    assert html =~ "printer-card-#{printer.id}"
    refute html =~ "stop-print-modal"

    # Clicking Stop opens the confirmation modal
    view |> element("#printer-card-#{printer.id} button[phx-click=open_stop_print_modal]") |> render_click()
    modal_html = render(view)
    assert modal_html =~ "stop-print-modal"
    assert modal_html =~ "Stop Modal Fleet Kobra"
    assert modal_html =~ "fleet_plate.gcode"
    refute modal_html =~ "Stop print command sent"

    # Clicking Keep Printing dismisses without stopping
    view |> element("#stop-print-modal button", "Keep Printing") |> render_click()
    refute render(view) =~ "stop-print-modal"
    refute render(view) =~ "Stop print command sent"

    # Re-open and confirm stop
    view |> element("#printer-card-#{printer.id} button[phx-click=open_stop_print_modal]") |> render_click()
    assert render(view) =~ "stop-print-modal"

    view |> element("#stop-print-modal button", "■ Yes, Stop Print") |> render_click()
    confirmed_html = render(view)
    refute confirmed_html =~ "stop-print-modal"
    assert confirmed_html =~ "Stop print command sent to Stop Modal Fleet Kobra"
  end
end
