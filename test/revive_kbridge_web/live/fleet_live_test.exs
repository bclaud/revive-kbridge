defmodule ReviveKbridgeWeb.FleetLiveTest do
  use ReviveKbridgeWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias ReviveKbridge.{Fleet, Printers}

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
end
