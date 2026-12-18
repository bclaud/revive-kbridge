defmodule ReviveKbridgeWeb.NavHook do
  @moduledoc """
  Shared LiveView `on_mount` hook providing live printer list (`:nav_printers`),
  active printer indicator (`:current_printer_id`), and 1-click printer switching
  across all pages in the sticky top navigation bar.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView

  alias ReviveKbridge.Fleet
  alias ReviveKbridge.Printer.State

  def on_mount(:default, params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(ReviveKbridge.PubSub, "fleet")
    end

    states = Fleet.list_states()

    current_printer_id =
      case params["id"] do
        id_str when is_binary(id_str) ->
          case Integer.parse(id_str) do
            {id, ""} -> id
            _ -> nil
          end

        _ ->
          nil
      end

    socket =
      socket
      |> assign(:nav_printers, states)
      |> assign(:current_printer_id, current_printer_id)
      |> assign(:current_view, socket.view)
      |> assign(:online_summary, online_summary(states))
      |> attach_hook(:nav_info, :handle_info, &handle_nav_info/2)
      |> attach_hook(:nav_event, :handle_event, &handle_nav_event/3)

    {:cont, socket}
  end

  defp handle_nav_info({:printer_state, %State{printer_id: pid} = updated}, socket) do
    nav_printers =
      socket.assigns.nav_printers
      |> Enum.map(fn st -> if st.printer_id == pid, do: updated, else: st end)

    socket =
      socket
      |> assign(:nav_printers, nav_printers)
      |> assign(:online_summary, online_summary(nav_printers))

    forward? =
      socket.view == ReviveKbridgeWeb.FleetLive or
        (socket.view == ReviveKbridgeWeb.PrinterLive and
           socket.assigns[:printer] != nil and
           socket.assigns.printer.id == pid)

    if forward?, do: {:cont, socket}, else: {:halt, socket}
  end

  defp handle_nav_info(:fleet_changed, socket) do
    states = Fleet.list_states()

    socket =
      socket
      |> assign(:nav_printers, states)
      |> assign(:online_summary, online_summary(states))

    if socket.view == ReviveKbridgeWeb.FleetLive, do: {:cont, socket}, else: {:halt, socket}
  end

  defp handle_nav_info(_other, socket), do: {:cont, socket}

  defp handle_nav_event("nav_switch_printer", %{"printer_id" => id_str}, socket) do
    case Integer.parse(to_string(id_str)) do
      {id, ""} -> {:halt, push_navigate(socket, to: "/printers/#{id}")}
      _ -> {:halt, socket}
    end
  end

  defp handle_nav_event(_event, _params, socket), do: {:cont, socket}

  defp online_summary([]), do: nil

  defp online_summary(states) do
    online = Enum.count(states, & &1.connected)
    "#{online} / #{length(states)} Online"
  end
end
