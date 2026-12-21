defmodule ReviveKbridgeWeb.FleetLive do
  use ReviveKbridgeWeb, :live_view

  alias ReviveKbridge.Anycubic.Discovery
  alias ReviveKbridge.Anycubic.Protocol
  alias ReviveKbridge.{Fleet, Printers}
  alias ReviveKbridge.Printer.MqttClient

  @impl true
  def mount(_params, _session, socket) do
    states = Fleet.list_states()

    {:ok,
     socket
     |> assign(:states, states)
     |> assign(:online_summary, online_summary(states))
     |> assign(:show_add_modal, false)
     |> assign(:add_mode, "auto")
     |> assign(:scanning, false)
     |> assign(:scan_done, false)
     |> assign(:discovered, [])
     |> assign(:stop_print_printer_id, nil)
     |> assign(:pair_form, to_form(%{"ip" => "", "name" => "", "moonraker_port" => ""}, as: :pair))
     |> assign(
       :manual_form,
       to_form(
         %{
           "name" => "",
           "ip" => "",
           "moonraker_port" => to_string(Printers.next_available_moonraker_port()),
           "username" => "",
           "password" => "",
           "device_id" => "",
           "mode_id" => "20030"
         },
         as: :manual
       )
     )}
  end

  @impl true
  def handle_info({:printer_state, updated}, socket) do
    states =
      Enum.map(socket.assigns.states, fn st ->
        if st.printer_id == updated.printer_id, do: updated, else: st
      end)

    stop_print_printer_id =
      if socket.assigns.stop_print_printer_id == updated.printer_id and
           not Protocol.active_print?(updated) do
        nil
      else
        socket.assigns.stop_print_printer_id
      end

    {:noreply,
     socket
     |> assign(:states, states)
     |> assign(:stop_print_printer_id, stop_print_printer_id)
     |> assign(:online_summary, online_summary(states))}
  end

  def handle_info(:fleet_changed, socket) do
    states = Fleet.list_states()

    stop_print_printer_id =
      case socket.assigns.stop_print_printer_id do
        nil ->
          nil

        id ->
          if Enum.any?(states, &(&1.printer_id == id and Protocol.active_print?(&1))) do
            id
          else
            nil
          end
      end

    {:noreply,
     socket
     |> assign(:states, states)
     |> assign(:stop_print_printer_id, stop_print_printer_id)
     |> assign(:online_summary, online_summary(states))}
  end

  @impl true
  def handle_async(:ssdp_scan, {:ok, {:ok, found}}, socket) do
    {:noreply, socket |> assign(:scanning, false) |> assign(:scan_done, true) |> assign(:discovered, found)}
  end

  def handle_async(:ssdp_scan, _other, socket) do
    {:noreply, socket |> assign(:scanning, false) |> assign(:scan_done, true) |> put_flash(:error, "LAN scan failed")}
  end

  @impl true
  def handle_event("open_add_modal", _params, socket) do
    next_port = to_string(Printers.next_available_moonraker_port())

    {:noreply,
     socket
     |> assign(:show_add_modal, true)
     |> assign(:scan_done, false)
     |> assign(:discovered, [])
     |> assign(:pair_form, to_form(%{"ip" => "", "name" => "", "moonraker_port" => next_port}, as: :pair))
     |> assign(
       :manual_form,
       to_form(
         %{
           "name" => "",
           "ip" => "",
           "moonraker_port" => next_port,
           "username" => "",
           "password" => "",
           "device_id" => "",
           "mode_id" => "20030"
         },
         as: :manual
       )
     )}
  end

  def handle_event("close_add_modal", _params, socket) do
    {:noreply, assign(socket, :show_add_modal, false)}
  end

  def handle_event("switch_add_mode", %{"mode" => mode}, socket) do
    {:noreply, assign(socket, :add_mode, mode)}
  end

  def handle_event("scan_lan", _params, socket) do
    {:noreply,
     socket
     |> assign(:scanning, true)
     |> assign(:scan_done, false)
     |> assign(:discovered, [])
     |> start_async(:ssdp_scan, fn -> Discovery.discover() end)}
  end

  def handle_event("pair_discovered", %{"ip" => ip, "name" => name}, socket) do
    case Fleet.pair_and_add_printer(ip, %{"name" => name}) do
      {:ok, printer} ->
        states = Fleet.list_states()

        {:noreply,
         socket
         |> assign(:states, states)
         |> assign(:online_summary, online_summary(states))
         |> assign(:show_add_modal, false)
         |> put_flash(:info, "Paired #{printer.name} on Moonraker port :#{printer.moonraker_port}")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Pairing failed: #{inspect(reason)}")}
    end
  end

  def handle_event("pair_printer", %{"pair" => params}, socket) do
    case Fleet.pair_and_add_printer(params["ip"] || "", params) do
      {:ok, printer} ->
        states = Fleet.list_states()

        {:noreply,
         socket
         |> assign(:states, states)
         |> assign(:online_summary, online_summary(states))
         |> assign(:show_add_modal, false)
         |> put_flash(:info, "Paired #{printer.name} (Moonraker :#{printer.moonraker_port})")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Could not pair printer: #{inspect(reason)}")}
    end
  end

  def handle_event("add_manual_printer", %{"manual" => params}, socket) do
    attrs = %{
      name: params["name"],
      ip: params["ip"],
      moonraker_port: parse_int(params["moonraker_port"], Printers.next_available_moonraker_port()),
      username: params["username"] || "",
      password: params["password"] || "",
      device_id: params["device_id"] || "",
      mode_id: if(params["mode_id"] in [nil, ""], do: "20030", else: params["mode_id"])
    }

    case Fleet.add_printer(attrs) do
      {:ok, printer} ->
        states = Fleet.list_states()

        {:noreply,
         socket
         |> assign(:states, states)
         |> assign(:online_summary, online_summary(states))
         |> assign(:show_add_modal, false)
         |> put_flash(:info, "Added #{printer.name} (Moonraker :#{printer.moonraker_port})")}

      {:error, changeset} ->
        {:noreply, put_flash(socket, :error, "Invalid printer settings: #{inspect(changeset.errors)}")}
    end
  end

  def handle_event("pause_print", %{"id" => id_str}, socket) do
    MqttClient.pause(String.to_integer(id_str))
    {:noreply, socket}
  end

  def handle_event("resume_print", %{"id" => id_str}, socket) do
    MqttClient.resume(String.to_integer(id_str))
    {:noreply, socket}
  end

  def handle_event("open_stop_print_modal", %{"id" => id_str}, socket) do
    with {id, ""} <- Integer.parse(id_str),
         st when not is_nil(st) <-
           Enum.find(socket.assigns.states, &(&1.printer_id == id and Protocol.active_print?(&1))) do
      {:noreply, assign(socket, :stop_print_printer_id, id)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("close_stop_print_modal", _params, socket) do
    {:noreply, assign(socket, :stop_print_printer_id, nil)}
  end

  def handle_event("confirm_stop_print", _params, socket) do
    case socket.assigns.stop_print_printer_id do
      nil ->
        {:noreply, socket}

      id ->
        name =
          case Enum.find(socket.assigns.states, &(&1.printer_id == id)) do
            nil -> "printer"
            st -> st.name
          end

        MqttClient.cancel(id)

        {:noreply,
         socket
         |> assign(:stop_print_printer_id, nil)
         |> put_flash(:info, "Stop print command sent to #{name}")}
    end
  end

  def handle_event("toggle_light", %{"id" => id_str, "on" => on_str}, socket) do
    id = String.to_integer(id_str)
    MqttClient.set_light(id, on_str == "true")
    {:noreply, socket}
  end

  defp online_summary(states) do
    online = Enum.count(states, & &1.connected)
    "#{online} / #{length(states)} Online"
  end

  defp parse_int(str, default) do
    case Integer.parse(to_string(str || "")) do
      {n, _} when n > 0 -> n
      _ -> default
    end
  end

  @impl true
  def render(assigns) do
    stop_print_target =
      if assigns.stop_print_printer_id do
        Enum.find(
          assigns.states,
          &(&1.printer_id == assigns.stop_print_printer_id and Protocol.active_print?(&1))
        )
      else
        nil
      end

    assigns = assign(assigns, :stop_print_target, stop_print_target)

    ~H"""
    <div class="space-y-6">
      <div class="flex flex-wrap items-center justify-between gap-4">
        <div>
          <h1 class="text-2xl font-semibold tracking-tight text-white">Printer Fleet</h1>
          <p class="text-sm text-slate-400">
            Live multi-printer control plane — hot add/remove printers without restarting Moonraker bridges.
          </p>
        </div>

        <button
          type="button"
          phx-click="open_add_modal"
          class="inline-flex items-center gap-2 rounded-lg bg-violet-600 px-4 py-2 text-sm font-semibold text-white shadow-sm transition hover:bg-violet-500 cursor-pointer"
        >
          + Add Printer
        </button>
      </div>

      <div
        :if={@states == []}
        class="rounded-2xl border border-dashed border-slate-800 bg-slate-900/40 p-12 text-center"
      >
        <h2 class="text-lg font-medium text-slate-200">No printers configured yet</h2>
        <p class="mt-1 text-sm text-slate-400">
          Scan your LAN via SSDP or pair an Anycubic Kobra printer by IP to start its Moonraker bridge.
        </p>
        <button
          type="button"
          phx-click="open_add_modal"
          class="mt-5 inline-flex items-center gap-2 rounded-lg bg-violet-600 px-4 py-2 text-sm font-semibold text-white hover:bg-violet-500 cursor-pointer"
        >
          + Add Your First Printer
        </button>
      </div>

      <div class="grid grid-cols-1 gap-5 md:grid-cols-2 xl:grid-cols-3">
        <div
          :for={st <- @states}
          id={"printer-card-#{st.printer_id}"}
          class="flex flex-col justify-between rounded-2xl border border-slate-800 bg-slate-900/70 p-5 shadow-lg transition hover:border-slate-700"
        >
          <div class="space-y-4">
            <div class="flex items-start justify-between gap-3">
              <div class="min-w-0">
                <div class="flex items-center gap-2">
                  <.link
                    navigate={~p"/printers/#{st.printer_id}"}
                    class="truncate text-lg font-semibold text-white hover:text-violet-300"
                  >
                    <%= st.name %>
                  </.link>
                </div>
                <p class="mt-0.5 truncate text-xs text-slate-400">
                  <%= st.model %> · <%= st.ip %>
                  <span :if={st.firmware_version != ""}>· FW <%= st.firmware_version %></span>
                </p>
              </div>

              <div class="flex flex-col items-end gap-1.5 shrink-0">
                <span class={"inline-flex items-center rounded-full border px-2.5 py-0.5 text-xs font-medium #{status_badge_class(st.kobra_state, st.connected)}"}>
                  <%= status_label(st.kobra_state, st.connected) %>
                </span>
                <span class="rounded bg-slate-800 px-2 py-0.5 font-mono text-[11px] text-slate-300">
                  Moonraker :<%= st.moonraker_port %>
                </span>
              </div>
            </div>

            <div class="grid grid-cols-2 gap-3">
              <div class="rounded-xl border border-slate-800/80 bg-slate-950/60 p-3">
                <div class="flex items-center justify-between text-xs text-slate-400">
                  <span>Nozzle</span>
                  <span class="font-mono text-slate-200">
                    <%= Float.round(st.nozzle_temp, 1) %>° / <%= trunc(st.nozzle_target) %>°C
                  </span>
                </div>
                <div class="mt-2 h-1.5 w-full overflow-hidden rounded-full bg-slate-800">
                  <div
                    class="h-full bg-orange-400 transition-all"
                    style={"width: #{min(100, trunc(st.nozzle_temp / 3.2))}%"}
                  >
                  </div>
                </div>
              </div>

              <div class="rounded-xl border border-slate-800/80 bg-slate-950/60 p-3">
                <div class="flex items-center justify-between text-xs text-slate-400">
                  <span>Bed</span>
                  <span class="font-mono text-slate-200">
                    <%= Float.round(st.bed_temp, 1) %>° / <%= trunc(st.bed_target) %>°C
                  </span>
                </div>
                <div class="mt-2 h-1.5 w-full overflow-hidden rounded-full bg-slate-800">
                  <div
                    class="h-full bg-sky-400 transition-all"
                    style={"width: #{min(100, trunc(st.bed_temp / 1.2))}%"}
                  >
                  </div>
                </div>
              </div>
            </div>

            <div
              :if={st.upload_progress}
              id={"fleet-upload-progress-#{st.printer_id}"}
              class="rounded-xl border border-sky-500/40 bg-sky-950/30 p-3 space-y-2"
            >
              <% up = st.upload_progress %>
              <% up_total = max(0, up[:total_bytes] || 0) %>
              <% up_sent = max(0, min(up_total, up[:sent_bytes] || 0)) %>
              <% up_pct = upload_percent(up) %>
              <div class="flex items-center justify-between gap-2 text-xs">
                <span class="flex items-center gap-2 min-w-0 font-medium text-sky-200">
                  <svg class="h-3.5 w-3.5 shrink-0 animate-spin text-sky-400" xmlns="http://www.w3.org/2000/svg" fill="none" viewBox="0 0 24 24">
                    <circle class="opacity-25" cx="12" cy="12" r="10" stroke="currentColor" stroke-width="3"></circle>
                    <path class="opacity-85" fill="currentColor" d="M4 12a8 8 0 018-8v3a5 5 0 00-5 5H4z"></path>
                  </svg>
                  <span class="truncate"><%= up[:filename] || "Transferring…" %></span>
                </span>
                <span class="shrink-0 font-mono font-semibold text-white"><%= up_pct %>%</span>
              </div>
              <div class="h-1.5 w-full overflow-hidden rounded-full bg-slate-800">
                <div
                  class={"h-full bg-sky-500 transition-all duration-200 #{if up[:phase] in [:preparing, :processing], do: "animate-pulse"}"}
                  style={"width: #{if up[:phase] == :preparing and up_pct == 0, do: 100, else: up_pct}%"}
                >
                </div>
              </div>
              <div class="flex items-center justify-between gap-2 text-[11px] font-mono text-slate-400">
                <span><%= format_bytes(up_sent) %> / <%= format_bytes(up_total) %></span>
                <span :if={sp = format_speed(up[:speed_bps])} class="text-sky-300"><%= sp %></span>
              </div>
            </div>

            <div
              :if={Protocol.active_print?(st)}
              class="rounded-xl border border-slate-800/80 bg-slate-950/60 p-3 space-y-2"
            >
              <div class="flex items-center justify-between gap-2 text-xs">
                <span class="truncate font-medium text-slate-200"><%= st.filename %></span>
                <span class="shrink-0 font-mono font-semibold text-emerald-300">
                  <%= round(st.progress * 100) %>%
                </span>
              </div>
              <div class="h-2 w-full overflow-hidden rounded-full bg-slate-800">
                <div
                  class="h-full bg-emerald-500 transition-all"
                  style={"width: #{min(100, max(0, round(st.progress * 100)))}%"}
                >
                </div>
              </div>
              <div class="flex flex-wrap items-center justify-between gap-2 text-[11px] text-slate-400">
                <span>Layer <%= st.curr_layer %> / <%= st.total_layers %></span>
                <span>
                  Left <%= format_duration(st.remain_time) %>
                  <span :if={finish = format_finish_clock(st.remain_time)} class="text-slate-300">
                    (<%= finish %>)
                  </span>
                </span>
              </div>
            </div>

            <div :if={st.ams_slots != []} class="flex flex-wrap gap-1.5">
              <div
                :for={slot <- st.ams_slots}
                class={"inline-flex items-center gap-1.5 rounded-lg border px-2 py-1 text-xs #{cond do
                  st.loaded_slot == slot["global_index"] -> "border-violet-500/60 bg-violet-950/40 text-white"
                  slot_occupied?(slot) -> "border-slate-800 bg-slate-950/50 text-slate-300"
                  true -> "border-slate-800/60 bg-slate-950/20 text-slate-500"
                end}"}
              >
                <span
                  :if={slot_occupied?(slot)}
                  class="h-3 w-3 rounded-full border border-white/20"
                  style={"background-color: #{slot_rgb_hex(slot)}"}
                >
                </span>
                <span
                  :if={not slot_occupied?(slot)}
                  class="h-3 w-3 rounded-full border border-dashed border-slate-600 bg-transparent"
                >
                </span>
                <span class="font-mono text-[11px]"><%= slot["global_index"] + 1 %></span>
                <span><%= if slot_occupied?(slot), do: slot["type"] || "PLA", else: "Empty" %></span>
              </div>
            </div>

            <p :if={not st.connected and st.connection_error} class="truncate text-xs text-rose-400">
              <%= st.connection_error %>
            </p>
          </div>

          <div class="mt-5 flex items-center justify-between gap-2 border-t border-slate-800/80 pt-3">
            <div class="flex items-center gap-1.5">
              <button
                :if={st.print_state == "printing"}
                type="button"
                phx-click="pause_print"
                phx-value-id={st.printer_id}
                class="rounded-lg border border-amber-500/40 bg-amber-500/10 px-2.5 py-1 text-xs font-medium text-amber-200 hover:bg-amber-500/20 cursor-pointer"
              >
                Pause
              </button>
              <button
                :if={st.print_state == "paused"}
                type="button"
                phx-click="resume_print"
                phx-value-id={st.printer_id}
                class="rounded-lg border border-emerald-500/40 bg-emerald-500/10 px-2.5 py-1 text-xs font-medium text-emerald-200 hover:bg-emerald-500/20 cursor-pointer"
              >
                Resume
              </button>
              <button
                :if={Protocol.active_print?(st)}
                type="button"
                phx-click="open_stop_print_modal"
                phx-value-id={st.printer_id}
                class="rounded-lg border border-rose-500/40 bg-rose-500/10 px-2.5 py-1 text-xs font-medium text-rose-200 hover:bg-rose-500/20 cursor-pointer"
              >
                Stop
              </button>
              <button
                type="button"
                phx-click="toggle_light"
                phx-value-id={st.printer_id}
                phx-value-on={to_string(not st.light_on)}
                class="rounded-lg border border-slate-700 bg-slate-800/70 px-2.5 py-1 text-xs font-medium text-slate-200 hover:bg-slate-700 cursor-pointer"
              >
                Light <%= if st.light_on, do: "On", else: "Off" %>
              </button>
            </div>

            <.link
              navigate={~p"/printers/#{st.printer_id}"}
              class="rounded-lg bg-slate-800 px-3 py-1.5 text-xs font-semibold text-white hover:bg-slate-700"
            >
              Cockpit →
            </.link>
          </div>
        </div>
      </div>

      <%!-- Add Printer Modal --%>
      <div
        :if={@show_add_modal}
        id="add-printer-modal"
        class="fixed inset-0 z-50 flex items-center justify-center bg-black/75 p-4 backdrop-blur-sm"
      >
        <div class="w-full max-w-lg rounded-2xl border border-slate-800 bg-slate-900 p-6 shadow-2xl">
          <div class="flex items-center justify-between">
            <h2 class="text-lg font-semibold text-white">Add Printer</h2>
            <button
              type="button"
              phx-click="close_add_modal"
              class="rounded-lg px-2 py-1 text-sm text-slate-400 hover:bg-slate-800 hover:text-white cursor-pointer"
            >
              ✕
            </button>
          </div>

          <div class="mt-4 flex gap-2 border-b border-slate-800 pb-3">
            <button
              type="button"
              phx-click="switch_add_mode"
              phx-value-mode="auto"
              class={"rounded-lg px-3 py-1.5 text-xs font-semibold cursor-pointer #{if @add_mode == "auto", do: "bg-violet-600 text-white", else: "bg-slate-800 text-slate-300"}"}
            >
              Auto-Pair (LAN / SSDP)
            </button>
            <button
              type="button"
              phx-click="switch_add_mode"
              phx-value-mode="manual"
              class={"rounded-lg px-3 py-1.5 text-xs font-semibold cursor-pointer #{if @add_mode == "manual", do: "bg-violet-600 text-white", else: "bg-slate-800 text-slate-300"}"}
            >
              Manual Config
            </button>
          </div>

          <div :if={@add_mode == "auto"} class="mt-4 space-y-4">
            <div class="flex items-center justify-between rounded-xl border border-slate-800 bg-slate-950/60 p-3">
              <div>
                <p class="text-sm font-medium text-slate-200">Scan Local Network</p>
                <p class="text-xs text-slate-400">SSDP + /24 LAN probe on port 18910</p>
              </div>
              <button
                type="button"
                phx-click="scan_lan"
                disabled={@scanning}
                class="rounded-lg bg-slate-800 px-3 py-1.5 text-xs font-semibold text-white hover:bg-slate-700 disabled:opacity-50 cursor-pointer"
              >
                <%= if @scanning, do: "Scanning...", else: "Scan LAN" %>
              </button>
            </div>

            <p
              :if={@scan_done and not @scanning and @discovered == []}
              class="rounded-lg border border-amber-500/30 bg-amber-950/30 px-3 py-2 text-xs text-amber-200"
            >
              No Anycubic printers found on the LAN. Make sure LAN Mode is enabled on the printer, or enter its IP manually below.
            </p>

            <div :if={@discovered != []} class="space-y-2">
              <div
                :for={d <- @discovered}
                class="flex items-center justify-between rounded-lg border border-emerald-500/30 bg-emerald-950/30 px-3 py-2"
              >
                <div>
                  <p class="text-sm font-medium text-white"><%= d.device_name %></p>
                  <p class="text-xs text-slate-400"><%= d.ip %> · modeId <%= d.mode_id %></p>
                </div>
                <button
                  type="button"
                  phx-click="pair_discovered"
                  phx-value-ip={d.ip}
                  phx-value-name={d.device_name}
                  class="rounded-lg bg-emerald-600 px-3 py-1 text-xs font-semibold text-white hover:bg-emerald-500 cursor-pointer"
                >
                  Pair
                </button>
              </div>
            </div>

            <.form for={@pair_form} id="pair-printer-form" phx-submit="pair_printer" class="space-y-3">
              <div>
                <label class="block text-xs font-medium text-slate-300">Printer IP Address</label>
                <input
                  type="text"
                  name="pair[ip]"
                  value={@pair_form[:ip].value}
                  placeholder="192.168.178.94"
                  required
                  class="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-white focus:border-violet-500 focus:outline-none"
                />
              </div>
              <div class="grid grid-cols-2 gap-3">
                <div>
                  <label class="block text-xs font-medium text-slate-300">Display Name (optional)</label>
                  <input
                    type="text"
                    name="pair[name]"
                    value={@pair_form[:name].value}
                    placeholder="Kobra X Left"
                    class="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-white focus:border-violet-500 focus:outline-none"
                  />
                </div>
                <div>
                  <label class="block text-xs font-medium text-slate-300">Moonraker Port</label>
                  <input
                    type="number"
                    name="pair[moonraker_port]"
                    value={@pair_form[:moonraker_port].value}
                    class="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-white focus:border-violet-500 focus:outline-none"
                  />
                </div>
              </div>
              <button
                type="submit"
                class="w-full rounded-lg bg-violet-600 py-2 text-sm font-semibold text-white hover:bg-violet-500 cursor-pointer"
              >
                Pair & Start Bridge
              </button>
            </.form>
          </div>

          <.form
            :if={@add_mode == "manual"}
            for={@manual_form}
            id="manual-printer-form"
            phx-submit="add_manual_printer"
            class="mt-4 space-y-3"
          >
            <div class="grid grid-cols-2 gap-3">
              <div>
                <label class="block text-xs font-medium text-slate-300">Printer Name</label>
                <input
                  type="text"
                  name="manual[name]"
                  value={@manual_form[:name].value}
                  placeholder="Kobra X Lab"
                  required
                  class="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-white"
                />
              </div>
              <div>
                <label class="block text-xs font-medium text-slate-300">Printer IP</label>
                <input
                  type="text"
                  name="manual[ip]"
                  value={@manual_form[:ip].value}
                  placeholder="192.168.1.50"
                  required
                  class="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-white"
                />
              </div>
            </div>
            <div class="grid grid-cols-2 gap-3">
              <div>
                <label class="block text-xs font-medium text-slate-300">Moonraker Port</label>
                <input
                  type="number"
                  name="manual[moonraker_port]"
                  value={@manual_form[:moonraker_port].value}
                  required
                  class="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-white"
                />
              </div>
              <div>
                <label class="block text-xs font-medium text-slate-300">Mode ID</label>
                <input
                  type="text"
                  name="manual[mode_id]"
                  value={@manual_form[:mode_id].value}
                  class="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-white"
                />
              </div>
            </div>
            <div class="grid grid-cols-2 gap-3">
              <div>
                <label class="block text-xs font-medium text-slate-300">MQTT Username</label>
                <input
                  type="text"
                  name="manual[username]"
                  value={@manual_form[:username].value}
                  class="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-white"
                />
              </div>
              <div>
                <label class="block text-xs font-medium text-slate-300">MQTT Password</label>
                <input
                  type="text"
                  name="manual[password]"
                  value={@manual_form[:password].value}
                  class="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-white"
                />
              </div>
            </div>
            <div>
              <label class="block text-xs font-medium text-slate-300">Device ID (32-char hex)</label>
              <input
                type="text"
                name="manual[device_id]"
                value={@manual_form[:device_id].value}
                class="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-white"
              />
            </div>
            <button
              type="submit"
              class="w-full rounded-lg bg-violet-600 py-2 text-sm font-semibold text-white hover:bg-violet-500 cursor-pointer"
            >
              Save & Start Bridge
            </button>
          </.form>
        </div>
      </div>

      <.stop_print_modal target={@stop_print_target} />
    </div>
    """
  end
end
