defmodule ReviveKbridgeWeb.PrinterLive do
  use ReviveKbridgeWeb, :live_view

  alias ReviveKbridge.Anycubic.{Models, Protocol}
  alias ReviveKbridge.{Files, Fleet, GcodeMeta, Printers}
  alias ReviveKbridge.Printer.{Camera, MqttClient, State}
  alias ReviveKbridgeWeb.PrintDialog

  @material_presets [
    "PLA",
    "PLA+",
    "PLA Silk",
    "PLA Matte",
    "PLA-CF",
    "PETG",
    "PETG-CF",
    "ABS",
    "ASA",
    "TPU",
    "PA",
    "PC",
    "PVA",
    "HIPS"
  ]

  @color_swatches [
    {"Black", "#1F2328"},
    {"Charcoal", "#57606A"},
    {"Gray", "#B1B3B3"},
    {"White", "#F2F4F7"},
    {"Red", "#D93025"},
    {"Orange", "#F97316"},
    {"Yellow", "#FACC15"},
    {"Lime", "#84CC16"},
    {"Green", "#16A34A"},
    {"Teal", "#0D9488"},
    {"Sky", "#0EA5E9"},
    {"Blue", "#2563EB"},
    {"Purple", "#7C3AED"},
    {"Pink", "#EC4899"},
    {"Brown", "#7C4D3A"},
    {"Gold", "#D4AF37"}
  ]

  @impl true
  def mount(%{"id" => id_str}, _session, socket) do
    with {id, ""} <- Integer.parse(id_str),
         printer when not is_nil(printer) <- Printers.get_printer(id) do
      if connected?(socket) do
        Phoenix.PubSub.subscribe(ReviveKbridge.PubSub, "printer:#{id}")
      end

      st = Fleet.get_state(id)
      limits = Models.limits_for(printer.mode_id)

      {:ok,
       socket
       |> assign(:printer, printer)
       |> assign(:st, st)
       |> assign(:limits, limits)
       |> assign(:files, Files.list_files())
       |> assign(:preview_file, nil)
       |> assign(:print_dialog, nil)
       |> assign(:auto_opened_ready_file, nil)
       |> assign(:dismissed_ready_file, nil)
       |> assign(:show_skip_modal, false)
       |> assign(:skip_loading, false)
       |> assign(:skip_selected, MapSet.new())
       |> assign(:skip_objects_list, [])
       |> assign(:skip_svg, "")
       |> assign(:show_stop_print_modal, false)
       |> assign(:jog_step, 1.0)
       |> assign(:jog_custom_step, "")
       |> assign(:last_motion_msg, nil)
       |> assign(:editing_slot, nil)
       |> assign(:edit_slot_hex, "#FFFFFF")
       |> assign(:edit_slot_material, "PLA")
       |> assign(:material_presets, @material_presets)
       |> assign(:color_swatches, @color_swatches)
       |> assign(:temp_form, to_form(%{"nozzle" => trunc(st.nozzle_target), "bed" => trunc(st.bed_target)}, as: :temp))
       |> assign(:settings_form, to_form(Printers.change_printer(printer)))
       |> maybe_auto_open_ready_dialog()}
    else
      _ ->
        {:ok, socket |> put_flash(:error, "Printer not found") |> push_navigate(to: ~p"/")}
    end
  end

  @impl true
  def handle_info({:printer_state, updated}, socket)
      when updated.printer_id == socket.assigns.printer.id do
    new_file_ready? = updated.file_ready != "" and updated.file_ready != socket.assigns.st.file_ready

    socket =
      if new_file_ready? do
        socket
        |> assign(:dismissed_ready_file, nil)
        |> assign(:files, Files.list_files())
      else
        socket
      end

    socket =
      if socket.assigns.show_stop_print_modal and not Protocol.active_print?(updated) do
        assign(socket, :show_stop_print_modal, false)
      else
        socket
      end

    {:noreply,
     socket
     |> assign(:st, updated)
     |> maybe_auto_open_ready_dialog()}
  end

  def handle_info({:printer_state, _other}, socket), do: {:noreply, socket}

  def handle_info({:skip_refreshed, extra_objs, extra_svg}, socket) do
    matched =
      if socket.assigns.st.filename != "" do
        Files.get_file_by_filename(socket.assigns.st.filename)
      end

    objs =
      cond do
        matched && matched.objects_skip_parts != [] -> matched.objects_skip_parts
        extra_objs != [] -> extra_objs
        true -> socket.assigns.skip_objects_list
      end

    svg =
      cond do
        matched && matched.svg_image != "" -> matched.svg_image
        extra_svg != "" -> extra_svg
        true -> socket.assigns.skip_svg
      end

    {:noreply,
     socket
     |> assign(:skip_loading, false)
     |> assign(:skip_objects_list, objs)
     |> assign(:skip_svg, svg)}
  end

  @impl true
  def handle_async(:dispatch_print, {:ok, {:ok, filename}}, socket) do
    {:noreply, put_flash(socket, :info, "Sent #{filename} to #{socket.assigns.printer.name}")}
  end

  def handle_async(:dispatch_print, {:ok, {:error, {:upload_failed, reason}}}, socket) do
    {:noreply, put_flash(socket, :error, "Failed uploading to printer: #{inspect(reason)}")}
  end

  def handle_async(:dispatch_print, {:exit, reason}, socket) do
    {:noreply, put_flash(socket, :error, "Failed dispatching print: #{inspect(reason)}")}
  end

  @impl true
  def handle_event("set_temps", %{"temp" => %{"nozzle" => n_str, "bed" => b_str}}, socket) do
    nozzle = parse_num(n_str)
    bed = parse_num(b_str)
    MqttClient.set_temperature(socket.assigns.printer.id, nozzle, bed)
    {:noreply, put_flash(socket, :info, "Temperature targets sent")}
  end

  def handle_event("temp_preset", %{"nozzle" => n_str, "bed" => b_str}, socket) do
    n = String.to_integer(n_str)
    b = String.to_integer(b_str)
    MqttClient.set_temperature(socket.assigns.printer.id, n, b)
    {:noreply, assign(socket, :temp_form, to_form(%{"nozzle" => n, "bed" => b}, as: :temp))}
  end

  def handle_event("set_fan", %{"speed" => speed_str}, socket) do
    MqttClient.set_fan(socket.assigns.printer.id, String.to_integer(speed_str))
    {:noreply, socket}
  end

  def handle_event("set_speed", %{"mode" => mode_str}, socket) do
    MqttClient.set_speed_mode(socket.assigns.printer.id, String.to_integer(mode_str))
    {:noreply, socket}
  end

  def handle_event("toggle_light", _params, socket) do
    st = socket.assigns.st
    next_on = not st.light_on
    brightness = if(next_on, do: 100, else: 0)
    id = socket.assigns.printer.id
    MqttClient.set_light(id, next_on, brightness)
    State.update_light_optimistic(id, next_on, brightness)
    {:noreply, socket}
  end

  def handle_event("camera_start", _params, socket) do
    id = socket.assigns.printer.id
    Camera.start(id)
    {:noreply, push_event(socket, "camera_ensure_connected", %{})}
  end

  def handle_event("camera_stop", _params, socket) do
    id = socket.assigns.printer.id
    Task.start(fn -> MqttClient.stop_camera(id) end)
    Camera.stop(id)
    {:noreply, push_event(socket, "camera_stop", %{})}
  end

  def handle_event("camera_reset", _params, socket) do
    id = socket.assigns.printer.id
    Camera.cycle_reset(id)
    {:noreply, push_event(socket, "camera_ensure_connected", %{})}
  end

  def handle_event("home_all", _params, socket) do
    MqttClient.home_all(socket.assigns.printer.id)
    {:noreply, assign(socket, :last_motion_msg, "Home All (XYZ)")}
  end

  def handle_event("home_xy", _params, socket) do
    MqttClient.home_xy(socket.assigns.printer.id)
    {:noreply, assign(socket, :last_motion_msg, "Home XY")}
  end

  def handle_event("home_z", _params, socket) do
    MqttClient.home_z(socket.assigns.printer.id)
    {:noreply, assign(socket, :last_motion_msg, "Home Z")}
  end

  def handle_event("motors_off", _params, socket) do
    MqttClient.turn_off_motors(socket.assigns.printer.id)
    {:noreply, assign(socket, :last_motion_msg, "Motors Off")}
  end

  def handle_event("set_jog_step", %{"step" => step_str}, socket) do
    case parse_step(step_str) do
      {:ok, v} ->
        {:noreply, socket |> assign(:jog_step, v) |> assign(:jog_custom_step, "")}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("set_jog_custom_step", %{"custom_step" => raw}, socket) do
    case parse_step(raw) do
      {:ok, v} ->
        {:noreply, socket |> assign(:jog_step, v) |> assign(:jog_custom_step, raw)}

      :error ->
        {:noreply, assign(socket, :jog_custom_step, raw)}
    end
  end

  def handle_event("jog", %{"axis" => axis_str, "dir" => dir_str}, socket) do
    with {axis, ""} when axis in [1, 2, 3] <- Integer.parse(axis_str),
         {dir, ""} when dir in [-1, 1] <- Integer.parse(dir_str) do
      step = socket.assigns.jog_step
      MqttClient.jog(socket.assigns.printer.id, axis, dir, step)
      axis_label = case axis do
        1 -> "X"
        2 -> "Y"
        3 -> "Z"
      end
      sign = if dir > 0, do: "+", else: "-"
      {:noreply, assign(socket, :last_motion_msg, "#{axis_label} #{sign}#{format_step(step)} mm")}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("pause_print", _params, socket) do
    MqttClient.pause(socket.assigns.printer.id)
    {:noreply, put_flash(socket, :info, "Pause command sent")}
  end

  def handle_event("resume_print", _params, socket) do
    MqttClient.resume(socket.assigns.printer.id)
    {:noreply, put_flash(socket, :info, "Resume command sent")}
  end

  def handle_event("open_stop_print_modal", _params, socket) do
    {:noreply, assign(socket, :show_stop_print_modal, Protocol.active_print?(socket.assigns.st))}
  end

  def handle_event("close_stop_print_modal", _params, socket) do
    {:noreply, assign(socket, :show_stop_print_modal, false)}
  end

  def handle_event("confirm_stop_print", _params, socket) do
    if socket.assigns.show_stop_print_modal do
      MqttClient.cancel(socket.assigns.printer.id)

      {:noreply,
       socket
       |> assign(:show_stop_print_modal, false)
       |> put_flash(:info, "Stop print command sent")}
    else
      {:noreply, socket}
    end
  end

  def handle_event("clear_file_ready", _params, socket) do
    State.clear_file_ready(socket.assigns.printer.id)
    {:noreply, socket}
  end

  def handle_event("open_skip_modal", _params, socket) do
    st = socket.assigns.st
    gf = if st.filename != "", do: Files.get_file_by_filename(st.filename)
    objs = (gf && gf.objects_skip_parts) || []
    svg = (gf && gf.svg_image) || ""

    trigger_skip_refresh(socket.assigns.printer.id, st.filename, objs == [])

    {:noreply,
     socket
     |> assign(:show_skip_modal, true)
     |> assign(:skip_loading, true)
     |> assign(:skip_selected, MapSet.new())
     |> assign(:skip_objects_list, objs)
     |> assign(:skip_svg, svg)}
  end

  def handle_event("close_skip_modal", _params, socket) do
    {:noreply, assign(socket, :show_skip_modal, false)}
  end

  def handle_event("refresh_skip_modal", _params, socket) do
    st = socket.assigns.st
    trigger_skip_refresh(socket.assigns.printer.id, st.filename, socket.assigns.skip_objects_list == [])
    {:noreply, assign(socket, :skip_loading, true)}
  end

  def handle_event("toggle_skip_part", %{"name" => name}, socket) do
    if name in socket.assigns.st.skip_objects do
      {:noreply, socket}
    else
      selected =
        if MapSet.member?(socket.assigns.skip_selected, name) do
          MapSet.delete(socket.assigns.skip_selected, name)
        else
          MapSet.put(socket.assigns.skip_selected, name)
        end

      {:noreply, assign(socket, :skip_selected, selected)}
    end
  end

  def handle_event("confirm_skip_objects", _params, socket) do
    names = Enum.to_list(socket.assigns.skip_selected)
    id = socket.assigns.printer.id

    if names == [] do
      {:noreply, put_flash(socket, :error, "Select at least one object to skip")}
    else
      MqttClient.skip_objects(id, names)
      State.set_skip_objects(id, Enum.uniq(socket.assigns.st.skip_objects ++ names))

      {:noreply,
       socket
       |> assign(:skip_selected, MapSet.new())
       |> put_flash(:info, "Skipped #{length(names)} object(s)")}
    end
  end

  def handle_event("ams_feed", %{"slot" => slot, "type" => ftype}, socket) do
    MqttClient.feed_ams(socket.assigns.printer.id, String.to_integer(slot), String.to_integer(ftype))
    {:noreply, socket}
  end

  def handle_event("open_slot_modal", %{"slot" => slot_str}, socket) do
    gidx = String.to_integer(slot_str)
    slot = Enum.find(socket.assigns.st.ams_slots, &(&1["global_index"] == gidx))

    if slot do
      {:noreply,
       socket
       |> assign(:editing_slot, slot)
       |> assign(:edit_slot_hex, String.upcase(slot_rgb_hex(slot)))
       |> assign(:edit_slot_material, slot["type"] || "PLA")}
    else
      {:noreply, socket}
    end
  end

  def handle_event("close_slot_modal", _params, socket) do
    {:noreply, assign(socket, :editing_slot, nil)}
  end

  def handle_event("select_slot_swatch", %{"hex" => hex}, socket) do
    {:noreply, assign(socket, :edit_slot_hex, String.upcase(hex))}
  end

  def handle_event("pick_slot_color", %{"hex" => hex}, socket) do
    {:noreply, assign(socket, :edit_slot_hex, String.upcase(hex))}
  end

  def handle_event("select_slot_material", %{"material" => mat}, socket) do
    {:noreply, assign(socket, :edit_slot_material, mat)}
  end

  def handle_event("save_slot_modal", _params, socket) do
    case socket.assigns.editing_slot do
      nil ->
        {:noreply, socket}

      slot ->
        gidx = slot["global_index"]
        mat = socket.assigns.edit_slot_material
        hex = socket.assigns.edit_slot_hex
        rgb = hex_to_rgb(hex)
        pid = socket.assigns.printer.id

        MqttClient.set_ams_slot(pid, gidx, mat, rgb)
        State.update_ams_slot_optimistic(pid, gidx, mat, rgb)

        {:noreply,
         socket
         |> assign(:editing_slot, nil)
         |> put_flash(:info, "Slot #{gidx + 1} updated (#{String.upcase(mat)})")}
    end
  end

  def handle_event("ace_dry", %{"action" => "stop"}, socket) do
    MqttClient.ace_dry(socket.assigns.printer.id, :stop)
    {:noreply, socket}
  end

  def handle_event("ace_dry", %{"temp" => temp, "min" => dur}, socket) do
    MqttClient.ace_dry(socket.assigns.printer.id, :start, String.to_integer(temp), String.to_integer(dur))
    {:noreply, put_flash(socket, :info, "Started ACE dryer (#{temp}°C)")}
  end

  def handle_event("open_preview", %{"id" => id_str}, socket) do
    with {id, ""} <- Integer.parse(id_str),
         gf when not is_nil(gf) <- Files.get_file(id) do
      {:noreply, assign(socket, :preview_file, gf)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("close_preview", _params, socket) do
    {:noreply, assign(socket, :preview_file, nil)}
  end

  def handle_event("print_file", %{"file_id" => fid_str}, socket) do
    gf = Files.get_file(String.to_integer(fid_str))
    st = socket.assigns.st
    printer = socket.assigns.printer

    if gf do
      dialog = PrintDialog.init_dialog(gf, printer, st)

      {:noreply,
       socket
       |> assign(:preview_file, nil)
       |> assign(:print_dialog, dialog)}
    else
      {:noreply, put_flash(socket, :error, "File not found")}
    end
  end

  def handle_event("start_ready_direct", _params, socket) do
    st = socket.assigns.st
    printer = socket.assigns.printer

    if st.file_ready != "" do
      mapping = Protocol.build_auto_ams_box_mapping(st.ams_slots, st.filament_mode)

      _ =
        MqttClient.start_print(printer.id,
          filename: st.file_ready,
          ams_box_mapping: mapping,
          auto_leveling: if(printer.auto_leveling, do: 1, else: 0),
          vibration_compensation: if(printer.vibration_compensation, do: 1, else: 0)
        )

      {:noreply, put_flash(socket, :info, "Started #{st.file_ready} on #{printer.name}")}
    else
      {:noreply, socket}
    end
  end

  def handle_event("close_print_dialog", _params, socket) do
    {:noreply,
     socket
     |> assign(:print_dialog, nil)
     |> assign(:dismissed_ready_file, socket.assigns.st.file_ready)}
  end

  def handle_event("update_print_dialog", params, socket) do
    case socket.assigns.print_dialog do
      nil -> {:noreply, socket}
      dialog -> {:noreply, assign(socket, :print_dialog, PrintDialog.update_from_params(dialog, params))}
    end
  end

  def handle_event("toggle_print_dialog_objects", _params, socket) do
    case socket.assigns.print_dialog do
      nil -> {:noreply, socket}
      dialog -> {:noreply, assign(socket, :print_dialog, %{dialog | show_objects: not dialog.show_objects})}
    end
  end

  def handle_event("toggle_print_dialog_skip", %{"name" => name}, socket) do
    case socket.assigns.print_dialog do
      nil -> {:noreply, socket}
      dialog -> {:noreply, assign(socket, :print_dialog, PrintDialog.toggle_skip_object(dialog, name))}
    end
  end

  def handle_event("confirm_print_dialog", params, socket) do
    case socket.assigns.print_dialog do
      nil ->
        {:noreply, socket}

      dialog ->
        dialog = PrintDialog.update_from_params(dialog, params)
        missing = PrintDialog.missing_compatible_count(dialog)
        printer = socket.assigns.printer
        st = socket.assigns.st

        cond do
          st.upload_progress != nil ->
            {:noreply,
             socket
             |> assign(:print_dialog, dialog)
             |> put_flash(:error, "A transfer to #{printer.name} is already in progress")}

          dialog.loaded_slots != [] and missing > 0 ->
            {:noreply,
             socket
             |> assign(:print_dialog, dialog)
             |> put_flash(:error, "Assign compatible loaded slots for all #{missing} used filament channel(s)")}

          true ->
            gf = dialog.file

            already_uploaded? =
              st.file_ready == gf.filename and
                st.last_uploaded_file == gf.filename and
                st.last_upload_md5 == gf.md5

            {_mapping, _excluded, opts} = PrintDialog.build_start_print_opts(dialog, printer)

            {:noreply,
             socket
             |> assign(:print_dialog, nil)
             |> start_async(:dispatch_print, fn ->
               Fleet.dispatch_print(printer, gf, opts, already_uploaded?)
             end)}
        end
    end
  end

  def handle_event("save_settings", %{"printer" => params}, socket) do
    case Fleet.update_printer(socket.assigns.printer, params) do
      {:ok, updated} ->
        {:noreply,
         socket
         |> assign(:printer, updated)
         |> assign(:limits, Models.limits_for(updated.mode_id))
         |> assign(:settings_form, to_form(Printers.change_printer(updated)))
         |> put_flash(:info, "Printer settings updated live (no restart needed)")}

      {:error, changeset} ->
        {:noreply, assign(socket, :settings_form, to_form(changeset))}
    end
  end

  def handle_event("delete_printer", _params, socket) do
    {:ok, _} = Fleet.delete_printer(socket.assigns.printer)

    {:noreply,
     socket
     |> put_flash(:info, "Removed #{socket.assigns.printer.name}")
     |> push_navigate(to: ~p"/")}
  end

  defp parse_num(str) do
    case Integer.parse(to_string(str || "")) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp parse_step(str) do
    case Float.parse(String.trim(to_string(str || ""))) do
      {v, _} when v > 0 -> {:ok, min(260.0, max(0.1, Float.round(v * 1.0, 2)))}
      _ -> :error
    end
  end

  defp format_step(v) when is_number(v) do
    if v == trunc(v) do
      Integer.to_string(trunc(v))
    else
      :erlang.float_to_binary(v * 1.0, [:compact, decimals: 2])
    end
  end

  defp hex_to_rgb("#" <> hex) when byte_size(hex) == 6 do
    for <<a::binary-size(2) <- hex>> do
      String.to_integer(a, 16)
    end
  end

  defp hex_to_rgb(_), do: [255, 255, 255]

  defp maybe_auto_open_ready_dialog(socket) do
    st = socket.assigns.st

    should_open? =
      st.file_ready != "" and
        not Protocol.active_print?(st) and
        is_nil(socket.assigns.print_dialog) and
        st.file_ready != socket.assigns.auto_opened_ready_file and
        st.file_ready != socket.assigns.dismissed_ready_file

    if should_open? do
      case Files.get_file_by_filename(st.file_ready) do
        nil ->
          socket

        gf ->
          dialog = PrintDialog.init_dialog(gf, socket.assigns.printer, st)

          socket
          |> assign(:print_dialog, dialog)
          |> assign(:auto_opened_ready_file, st.file_ready)
      end
    else
      socket
    end
  end

  defp trigger_skip_refresh(printer_id, filename, fetch_details?) do
    live_pid = self()

    Task.start(fn ->
      _ = MqttClient.query_skip_objects(printer_id)

      {extra_objs, extra_svg} =
        if fetch_details? and filename != "" do
          case MqttClient.file_details(printer_id, filename) do
            {:ok, payload} ->
              details = get_in(payload, ["data", "file_details"]) || %{}
              {details["objects_skip_parts"] || [], details["svg_image"] || ""}

            _ ->
              {[], ""}
          end
        else
          {[], ""}
        end

      send(live_pid, {:skip_refreshed, extra_objs, extra_svg})
    end)
  end

  @impl true
  def render(assigns) do
    printing_active? = Protocol.active_print?(assigns.st)
    assigns = assign(assigns, :printing_active?, printing_active?)

    ~H"""
    <div class="space-y-6">
      <div class="flex flex-wrap items-center justify-between gap-4">
        <div class="flex items-center gap-3">
          <.link navigate={~p"/"} class="rounded-lg bg-slate-800 px-3 py-1.5 text-xs font-medium text-slate-300 hover:bg-slate-700">
            ← Fleet
          </.link>
          <div>
            <div class="flex items-center gap-2.5">
              <h1 class="text-2xl font-semibold text-white"><%= @st.name %></h1>
              <span class={"inline-flex items-center rounded-full border px-2.5 py-0.5 text-xs font-medium #{status_badge_class(@st.kobra_state, @st.connected)}"}>
                <%= status_label(@st.kobra_state, @st.connected) %>
              </span>
            </div>
            <p class="text-xs text-slate-400">
              <%= @st.model %> · <%= @st.ip %> · Moonraker http://&lt;host&gt;:<%= @st.moonraker_port %>
            </p>
          </div>
        </div>
      </div>

      <%!-- Live G-Code Transfer Indicator --%>
      <.upload_progress_banner
        :if={@st.upload_progress}
        id="upload-progress-card"
        progress={@st.upload_progress}
        printer_name={@st.name}
      />

      <%!-- Ready-to-Print Banner (uploaded via Moonraker, waiting to start) --%>
      <%= if not @printing_active? and @st.file_ready != "" do %>
        <% ready_gf = Enum.find(@files, &(&1.filename == @st.file_ready)) %>
        <div class="flex flex-wrap items-center justify-between gap-3 rounded-2xl border border-emerald-500/30 bg-emerald-950/25 p-4">
          <div class="flex items-center gap-3 min-w-0">
            <span class="text-lg">📄</span>
            <div class="min-w-0">
              <p class="text-xs font-semibold text-emerald-300">Ready to Print</p>
              <p class="truncate text-sm font-medium text-white" title={@st.file_ready}><%= @st.file_ready %></p>
            </div>
          </div>
          <div class="flex items-center gap-2">
            <%= if ready_gf do %>
              <button
                type="button"
                phx-click="print_file"
                phx-value-file_id={ready_gf.id}
                disabled={@st.upload_progress != nil}
                class="rounded-lg bg-emerald-600 px-3.5 py-1.5 text-xs font-semibold text-white hover:bg-emerald-500 disabled:opacity-50 disabled:cursor-not-allowed cursor-pointer"
              >
                ▶ Map Slots &amp; Print
              </button>
            <% else %>
              <button
                type="button"
                phx-click="start_ready_direct"
                disabled={@st.upload_progress != nil}
                class="rounded-lg bg-emerald-600 px-3.5 py-1.5 text-xs font-semibold text-white hover:bg-emerald-500 disabled:opacity-50 disabled:cursor-not-allowed cursor-pointer"
              >
                ▶ Start Print
              </button>
            <% end %>
            <button
              type="button"
              phx-click="clear_file_ready"
              class="rounded-lg border border-slate-700 bg-slate-800 px-3 py-1.5 text-xs font-medium text-slate-300 hover:bg-slate-700 cursor-pointer"
            >
              Clear
            </button>
          </div>
        </div>
      <% end %>

      <%!-- Active Print Job Preview & Controls --%>
      <%= if @printing_active? do %>
        <% matched_file = Enum.find(@files, &(&1.filename == @st.filename)) %>
        <% active_thumb =
          cond do
            @st.thumbnail_b64 != "" -> GcodeMeta.thumbnail_data_uri(@st.thumbnail_b64)
            matched_file && matched_file.thumbnail_b64 != "" -> GcodeMeta.thumbnail_data_uri(matched_file.thumbnail_b64)
            true -> ""
          end %>
        <% layer_h =
          cond do
            @st.layer_height > 0 -> @st.layer_height
            matched_file && matched_file.layer_height > 0 -> matched_file.layer_height
            true -> 0.0
          end %>
        <% z_mm = if @st.curr_layer > 0 and layer_h > 0, do: Float.round(@st.curr_layer * layer_h, 2), else: nil %>
        <% pct = min(100, max(0, round(@st.progress * 100))) %>
        <div id="active-print-card" class="flex flex-wrap items-center gap-4 rounded-2xl border border-slate-800 bg-slate-900/80 p-4">
          <div class="h-16 w-24 shrink-0 overflow-hidden rounded-xl border border-slate-800 bg-slate-950 flex items-center justify-center">
            <img :if={active_thumb != ""} src={active_thumb} alt={@st.filename} class="h-full w-full object-contain p-1" />
            <span :if={active_thumb == ""} class="text-xl text-slate-600">🧊</span>
          </div>
          <div class="min-w-0 flex-1 space-y-2">
            <div class="flex flex-wrap items-center justify-between gap-2">
              <p class="truncate text-sm font-semibold text-white" title={@st.filename}>
                <%= if @st.filename != "", do: @st.filename, else: "Active Print" %>
              </p>
              <div class="flex flex-wrap items-center gap-3 text-xs text-slate-400">
                <span :if={@st.total_layers > 0}>L <%= @st.curr_layer %> / <%= @st.total_layers %></span>
                <span :if={z_mm}>Z <%= z_mm %>mm</span>
                <span :if={@st.remain_time > 0}>
                  Left <%= format_duration(@st.remain_time) %>
                  <span :if={finish = format_finish_clock(@st.remain_time)} class="text-slate-300">
                    (<%= finish %>)
                  </span>
                </span>
                <span class="font-mono font-semibold text-violet-300"><%= pct %>%</span>
              </div>
            </div>
            <div class="h-2 w-full overflow-hidden rounded-full bg-slate-800">
              <div class="h-full rounded-full bg-violet-500 transition-all" style={"width: #{pct}%"}></div>
            </div>
          </div>
          <div class="flex flex-wrap items-center gap-2 shrink-0">
            <button
              :if={@st.print_state == "printing"}
              type="button"
              phx-click="pause_print"
              class="rounded-lg border border-amber-500/40 bg-amber-600/20 px-3 py-1.5 text-xs font-semibold text-amber-200 hover:bg-amber-600/30 cursor-pointer"
            >
              ⏸ Pause
            </button>
            <button
              :if={@st.print_state == "paused"}
              type="button"
              phx-click="resume_print"
              class="rounded-lg border border-emerald-500/40 bg-emerald-600/20 px-3 py-1.5 text-xs font-semibold text-emerald-200 hover:bg-emerald-600/30 cursor-pointer"
            >
              ▶ Resume
            </button>
            <button
              type="button"
              phx-click="open_skip_modal"
              class="rounded-lg border border-sky-500/40 bg-sky-600/20 px-3 py-1.5 text-xs font-semibold text-sky-200 hover:bg-sky-600/30 cursor-pointer"
            >
              ✂ Skip Objects
            </button>
            <button
              type="button"
              phx-click="open_stop_print_modal"
              class="rounded-lg border border-rose-500/50 bg-rose-600/25 px-3 py-1.5 text-xs font-semibold text-rose-100 hover:bg-rose-600/40 cursor-pointer"
            >
              ■ Stop Print
            </button>
          </div>
        </div>
      <% end %>

      <div class="grid grid-cols-1 gap-6 lg:grid-cols-3">
        <%!-- Camera Card (Zero-ffmpeg MSE fMP4 + MJPEG fallback) --%>
        <div class="lg:col-span-2 rounded-2xl border border-slate-800 bg-slate-900/70 p-4 space-y-3">
          <div class="flex items-center justify-between gap-2">
            <div class="min-w-0">
              <h2 class="text-sm font-semibold text-slate-200">Live Camera</h2>
              <p class="truncate font-mono text-[11px] text-slate-400">
                <%= if @st.camera_url != "", do: @st.camera_url, else: "No stream URL announced yet" %>
              </p>
            </div>
            <div class="flex flex-wrap items-center gap-2 shrink-0">
              <button
                type="button"
                phx-click="toggle_light"
                class={"rounded border px-2.5 py-1 text-xs font-medium cursor-pointer #{if @st.light_on, do: "border-amber-400/50 bg-amber-500/20 text-amber-200 hover:bg-amber-500/30", else: "border-slate-700 bg-slate-800 text-slate-200 hover:bg-slate-700"}"}
              >
                Light: <%= if @st.light_on, do: "ON", else: "OFF" %>
              </button>
              <span class="h-4 w-px bg-slate-800"></span>
              <button type="button" phx-click="camera_start" class="rounded bg-slate-800 px-2.5 py-1 text-xs text-slate-200 hover:bg-slate-700 cursor-pointer">
                Start
              </button>
              <button type="button" phx-click="camera_stop" class="rounded bg-slate-800 px-2.5 py-1 text-xs text-slate-200 hover:bg-slate-700 cursor-pointer">
                Stop
              </button>
              <button type="button" phx-click="camera_reset" class="rounded bg-slate-800 px-2.5 py-1 text-xs text-slate-200 hover:bg-slate-700 cursor-pointer">
                Reset
              </button>
            </div>
          </div>

          <div
            id={"mse-cam-#{@printer.id}"}
            phx-hook="MseCamera"
            phx-update="ignore"
            data-printer-id={@printer.id}
            class="relative aspect-video w-full overflow-hidden rounded-xl border border-slate-800 bg-black"
          >
            <video autoplay muted playsinline class="h-full w-full object-contain"></video>
            <img data-fallback alt="Camera stream" class="hidden h-full w-full object-contain" />
            <div
              data-cam-error
              class="absolute inset-0 flex items-center justify-center bg-black/75 p-4 text-center text-xs text-slate-300"
            >
              Camera off — click Start to view
            </div>
            <span
              data-cam-mode
              class="absolute top-2 right-2 rounded bg-black/70 px-2 py-0.5 font-mono text-[10px] text-slate-300"
            >
              off
            </span>
          </div>
        </div>

        <%!-- Thermal & Speed Controls --%>
        <div class="rounded-2xl border border-slate-800 bg-slate-900/70 p-4 space-y-4">
          <h2 class="text-sm font-semibold text-slate-200">Temperatures & Controls</h2>

          <div class="grid grid-cols-2 gap-3 text-center">
            <div class="rounded-xl bg-slate-950/70 p-3 border border-slate-800">
              <p class="text-xs text-slate-400">Nozzle (max <%= @limits.max_nozzle %>°C)</p>
              <p class="mt-1 font-mono text-xl font-bold text-orange-300">
                <%= Float.round(@st.nozzle_temp, 1) %>°C
              </p>
              <p class="text-xs text-slate-500">Target <%= trunc(@st.nozzle_target) %>°C</p>
            </div>
            <div class="rounded-xl bg-slate-950/70 p-3 border border-slate-800">
              <p class="text-xs text-slate-400">Bed (max <%= @limits.max_bed %>°C)</p>
              <p class="mt-1 font-mono text-xl font-bold text-sky-300">
                <%= Float.round(@st.bed_temp, 1) %>°C
              </p>
              <p class="text-xs text-slate-500">Target <%= trunc(@st.bed_target) %>°C</p>
            </div>
          </div>

          <.form for={@temp_form} phx-submit="set_temps" class="space-y-2">
            <div class="grid grid-cols-2 gap-2">
              <input
                type="number"
                name="temp[nozzle]"
                value={@temp_form[:nozzle].value}
                min="0"
                max={@limits.max_nozzle}
                placeholder="Nozzle °C"
                class="rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1.5 text-sm text-white"
              />
              <input
                type="number"
                name="temp[bed]"
                value={@temp_form[:bed].value}
                min="0"
                max={@limits.max_bed}
                placeholder="Bed °C"
                class="rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1.5 text-sm text-white"
              />
            </div>
            <button type="submit" class="w-full rounded-lg bg-violet-600 py-1.5 text-xs font-semibold text-white hover:bg-violet-500 cursor-pointer">
              Apply Temperatures
            </button>
          </.form>

          <div class="grid grid-cols-4 gap-1.5 text-xs">
            <button phx-click="temp_preset" phx-value-nozzle="0" phx-value-bed="0" class="rounded bg-slate-800 py-1 hover:bg-slate-700 cursor-pointer">Off</button>
            <button phx-click="temp_preset" phx-value-nozzle="210" phx-value-bed="60" class="rounded bg-slate-800 py-1 hover:bg-slate-700 cursor-pointer">PLA</button>
            <button phx-click="temp_preset" phx-value-nozzle="240" phx-value-bed="80" class="rounded bg-slate-800 py-1 hover:bg-slate-700 cursor-pointer">PETG</button>
            <button phx-click="temp_preset" phx-value-nozzle="260" phx-value-bed="100" class="rounded bg-slate-800 py-1 hover:bg-slate-700 cursor-pointer">ABS</button>
          </div>

          <div class="space-y-1.5 pt-2 border-t border-slate-800">
            <div class="flex justify-between text-xs text-slate-400">
              <span>Part Cooling Fan</span>
              <span class="font-mono text-slate-200"><%= @st.fan_speed %>%</span>
            </div>
            <form id="fan-speed-form" phx-change="set_fan">
              <input type="range" name="speed" min="0" max="100" value={@st.fan_speed} class="w-full accent-violet-500" />
            </form>
          </div>

          <div class="space-y-1.5">
            <span class="text-xs text-slate-400">Speed Mode</span>
            <div class="grid grid-cols-4 gap-1.5 text-xs">
              <%= for {label, mode} <- [{"Silent", 1}, {"Std", 2}, {"High", 3}, {"Ultra", 4}] do %>
                <button
                  phx-click="set_speed"
                  phx-value-mode={mode}
                  class={"rounded py-1 font-medium cursor-pointer #{if @st.print_speed_mode == mode, do: "bg-violet-600 text-white", else: "bg-slate-800 text-slate-300"}"}
                >
                  <%= label %>
                </button>
              <% end %>
            </div>
          </div>
        </div>
      </div>

      <div class="grid grid-cols-1 gap-6 lg:grid-cols-2">
        <%!-- Motion & Homing --%>
        <div id="motion-card" class="rounded-2xl border border-slate-800 bg-slate-900/70 p-4 space-y-4">
          <div class="flex flex-wrap items-center justify-between gap-2">
            <h2 class="text-sm font-semibold text-slate-200">Motion &amp; Homing</h2>
            <div class="flex items-center gap-2 text-xs">
              <span
                :if={@last_motion_msg}
                id="motion-last-status"
                class="rounded-full border border-emerald-500/40 bg-emerald-500/15 px-2.5 py-0.5 font-mono text-[11px] text-emerald-200"
              >
                <%= @last_motion_msg %>
              </span>
              <span class="rounded bg-slate-800 px-2 py-0.5 font-mono text-[11px] text-slate-300">
                Step: <%= format_step(@jog_step) %> mm
              </span>
            </div>
          </div>

          <div class="flex flex-wrap items-start justify-center gap-6 py-1">
            <%!-- XY Joypad --%>
            <div class="flex flex-col items-center gap-2">
              <div class="grid grid-cols-3 gap-1.5">
                <div></div>
                <button
                  type="button"
                  phx-click="jog"
                  phx-value-axis="2"
                  phx-value-dir="1"
                  title={"Y +#{format_step(@jog_step)} mm"}
                  class="flex h-12 w-12 items-center justify-center rounded-xl border border-slate-700 bg-slate-800/90 text-base font-bold text-slate-100 transition hover:border-violet-500/60 hover:bg-slate-700 active:scale-95 cursor-pointer"
                >
                  ▲
                </button>
                <div></div>

                <button
                  type="button"
                  phx-click="jog"
                  phx-value-axis="1"
                  phx-value-dir="-1"
                  title={"X -#{format_step(@jog_step)} mm"}
                  class="flex h-12 w-12 items-center justify-center rounded-xl border border-slate-700 bg-slate-800/90 text-base font-bold text-slate-100 transition hover:border-violet-500/60 hover:bg-slate-700 active:scale-95 cursor-pointer"
                >
                  ◀
                </button>
                <button
                  type="button"
                  phx-click="home_xy"
                  title="Home XY"
                  class="flex h-12 w-12 items-center justify-center rounded-xl border border-violet-500/40 bg-violet-600/20 text-sm font-semibold text-violet-200 transition hover:bg-violet-600/35 active:scale-95 cursor-pointer"
                >
                  ⌂
                </button>
                <button
                  type="button"
                  phx-click="jog"
                  phx-value-axis="1"
                  phx-value-dir="1"
                  title={"X +#{format_step(@jog_step)} mm"}
                  class="flex h-12 w-12 items-center justify-center rounded-xl border border-slate-700 bg-slate-800/90 text-base font-bold text-slate-100 transition hover:border-violet-500/60 hover:bg-slate-700 active:scale-95 cursor-pointer"
                >
                  ▶
                </button>

                <div></div>
                <button
                  type="button"
                  phx-click="jog"
                  phx-value-axis="2"
                  phx-value-dir="-1"
                  title={"Y -#{format_step(@jog_step)} mm"}
                  class="flex h-12 w-12 items-center justify-center rounded-xl border border-slate-700 bg-slate-800/90 text-base font-bold text-slate-100 transition hover:border-violet-500/60 hover:bg-slate-700 active:scale-95 cursor-pointer"
                >
                  ▼
                </button>
                <div></div>
              </div>
              <button
                type="button"
                phx-click="home_xy"
                class="w-full rounded-lg border border-slate-700 bg-slate-800 py-1.5 text-xs font-medium text-slate-200 hover:bg-slate-700 cursor-pointer"
              >
                Home XY
              </button>
            </div>

            <%!-- Z Rocker --%>
            <div class="flex flex-col items-center gap-2">
              <div class="grid grid-cols-1 gap-1.5">
                <button
                  type="button"
                  phx-click="jog"
                  phx-value-axis="3"
                  phx-value-dir="1"
                  title={"Z +#{format_step(@jog_step)} mm"}
                  class="flex h-12 w-16 items-center justify-center rounded-xl border border-slate-700 bg-slate-800/90 text-base font-bold text-slate-100 transition hover:border-sky-500/60 hover:bg-slate-700 active:scale-95 cursor-pointer"
                >
                  ▲
                </button>
                <div class="flex h-12 w-16 items-center justify-center rounded-xl border border-slate-800 bg-slate-950/70 font-mono text-xs font-semibold text-sky-300">
                  Z
                </div>
                <button
                  type="button"
                  phx-click="jog"
                  phx-value-axis="3"
                  phx-value-dir="-1"
                  title={"Z -#{format_step(@jog_step)} mm"}
                  class="flex h-12 w-16 items-center justify-center rounded-xl border border-slate-700 bg-slate-800/90 text-base font-bold text-slate-100 transition hover:border-sky-500/60 hover:bg-slate-700 active:scale-95 cursor-pointer"
                >
                  ▼
                </button>
              </div>
              <button
                type="button"
                phx-click="home_z"
                class="w-full rounded-lg border border-slate-700 bg-slate-800 py-1.5 text-xs font-medium text-slate-200 hover:bg-slate-700 cursor-pointer"
              >
                Home Z
              </button>
            </div>
          </div>

          <%!-- Unified Step Size Selector --%>
          <div class="flex flex-wrap items-center justify-center gap-2 pt-2 border-t border-slate-800/80">
            <span class="text-xs text-slate-400">Step</span>
            <div class="inline-flex rounded-xl border border-slate-800 bg-slate-950 p-0.5 text-xs">
              <%= for s <- [0.1, 1.0, 5.0, 10.0, 50.0] do %>
                <% active? = @jog_custom_step == "" and @jog_step == s %>
                <button
                  type="button"
                  phx-click="set_jog_step"
                  phx-value-step={format_step(s)}
                  class={"rounded-lg px-2.5 py-1 font-mono transition cursor-pointer #{if active?, do: "bg-violet-600 text-white font-semibold", else: "text-slate-300 hover:text-white"}"}
                >
                  <%= format_step(s) %>
                </button>
              <% end %>
            </div>
            <form id="jog-custom-step-form" phx-change="set_jog_custom_step" class="flex items-center gap-1">
              <input
                type="number"
                name="custom_step"
                min="0.1"
                max="260"
                step="0.1"
                value={@jog_custom_step}
                placeholder="Custom"
                class="w-20 rounded-lg border border-slate-700 bg-slate-950 px-2 py-1 text-center font-mono text-xs text-white placeholder-slate-500"
              />
              <span class="text-[11px] text-slate-500">mm</span>
            </form>
          </div>

          <%!-- Global Homing & Steppers --%>
          <div class="grid grid-cols-2 gap-2 pt-2 border-t border-slate-800/80">
            <button
              type="button"
              phx-click="home_all"
              data-confirm="Home all axes (X, Y, Z)?"
              class="rounded-xl bg-violet-600 py-2 text-xs font-semibold text-white hover:bg-violet-500 cursor-pointer"
            >
              ⌂ Home All (XYZ)
            </button>
            <button
              type="button"
              phx-click="motors_off"
              data-confirm="Disable stepper motors?"
              class="rounded-xl border border-slate-700 bg-slate-800 py-2 text-xs font-semibold text-slate-200 hover:bg-slate-700 cursor-pointer"
            >
              ⚡ Motors Off
            </button>
          </div>
        </div>

        <%!-- ACE / AMS Slots & Dryer --%>
        <div class="rounded-2xl border border-slate-800 bg-slate-900/70 p-4 space-y-4">
          <div class="flex flex-wrap items-center justify-between gap-2">
            <div>
              <h2 class="text-sm font-semibold text-slate-200">
                ACE / AMS Filaments (<%= filament_mode_label(@st.filament_mode) %>)
              </h2>
              <p
                :if={@st.filament_mode != "toolhead" and (@st.ace_drying["current_temp"] || @st.ace_drying["humidity"] || @st.ace_drying["status"] == 1)}
                class="mt-0.5 text-[11px] text-slate-400"
              >
                <span :if={@st.ace_drying["current_temp"]}>Temp <%= @st.ace_drying["current_temp"] %>°C</span>
                <span :if={@st.ace_drying["humidity"]}>· Humidity <%= @st.ace_drying["humidity"] %>%</span>
                <span :if={@st.ace_drying["status"] == 1} class="text-amber-300">
                  · Drying <%= @st.ace_drying["target_temp"] %>°C (<%= @st.ace_drying["remain_time"] %>m left)
                </span>
              </p>
            </div>
            <div :if={@st.filament_mode != "toolhead"} class="flex items-center gap-1.5 text-xs">
              <button phx-click="ace_dry" phx-value-temp="45" phx-value-min="240" class="rounded bg-slate-800 px-2 py-1 hover:bg-slate-700 cursor-pointer">Dry PLA</button>
              <button phx-click="ace_dry" phx-value-temp="50" phx-value-min="240" class="rounded bg-slate-800 px-2 py-1 hover:bg-slate-700 cursor-pointer">Dry PETG</button>
              <button phx-click="ace_dry" phx-value-action="stop" class="rounded bg-rose-950/60 border border-rose-500/30 px-2 py-1 text-rose-200 cursor-pointer">Stop Dry</button>
            </div>
          </div>

          <p :if={@st.ams_slots == []} class="text-xs text-slate-400">
            No AMS/ACE slot telemetry received yet.
          </p>

          <div class="grid grid-cols-2 gap-2.5 sm:grid-cols-4">
            <div
              :for={slot <- @st.ams_slots}
              class={"flex flex-col justify-between rounded-xl border p-3 text-center transition #{cond do
                @st.loaded_slot == slot["global_index"] -> "border-violet-500/70 bg-violet-950/35 ring-1 ring-violet-500/40"
                slot_occupied?(slot) -> "border-slate-800 bg-slate-950/60 hover:border-slate-600"
                true -> "border-slate-800/60 bg-slate-950/25 opacity-60"
              end}"}
            >
              <button
                :if={slot_occupied?(slot)}
                type="button"
                phx-click="open_slot_modal"
                phx-value-slot={slot["global_index"]}
                class="flex flex-col items-center gap-2 cursor-pointer group"
              >
                <span
                  class="h-11 w-11 rounded-full border-2 border-white/25 shadow-inner transition group-hover:scale-105"
                  style={"background-color: #{slot_rgb_hex(slot)}"}
                >
                </span>
                <div class="space-y-0.5">
                  <div class="text-xs font-semibold text-white">
                    <%= slot["type"] || "PLA" %>
                  </div>
                  <div class="text-[11px] text-slate-400">
                    Slot <%= slot["global_index"] + 1 %>
                    <span :if={@st.loaded_slot == slot["global_index"]} class="text-emerald-400 font-medium">· Loaded</span>
                  </div>
                  <div :if={slot["consumables_percent"]} class="text-[10px] text-slate-500">
                    <%= slot["consumables_percent"] %>%
                    <span :if={slot["brand_name"] && slot["brand_name"] != "public"}>· <%= slot["brand_name"] %></span>
                  </div>
                </div>
                <span class="text-[10px] text-violet-300/80 group-hover:text-violet-200">Edit ✎</span>
              </button>

              <div :if={not slot_occupied?(slot)} class="flex flex-col items-center justify-center gap-2 py-2">
                <span class="h-11 w-11 rounded-full border-2 border-dashed border-slate-700 bg-transparent"></span>
                <div class="space-y-0.5">
                  <div class="text-xs font-medium text-slate-400">Empty</div>
                  <div class="text-[11px] text-slate-500">Slot <%= slot["global_index"] + 1 %></div>
                </div>
              </div>

              <div :if={slot_occupied?(slot)} class="mt-2.5 grid grid-cols-2 gap-1 border-t border-slate-800/80 pt-2 text-[11px]">
                <button
                  type="button"
                  phx-click="ams_feed"
                  phx-value-slot={slot["global_index"]}
                  phx-value-type="1"
                  class="rounded bg-slate-800 py-1 text-slate-200 hover:bg-slate-700 cursor-pointer"
                >
                  Feed
                </button>
                <button
                  type="button"
                  phx-click="ams_feed"
                  phx-value-slot={slot["global_index"]}
                  phx-value-type="2"
                  class="rounded bg-slate-800 py-1 text-slate-200 hover:bg-slate-700 cursor-pointer"
                >
                  Retract
                </button>
              </div>
            </div>
          </div>
        </div>
      </div>

      <%!-- Quick Print & Printer Settings --%>
      <div class="grid grid-cols-1 gap-6 lg:grid-cols-2">
        <div class="rounded-2xl border border-slate-800 bg-slate-900/70 p-4 space-y-3">
          <h2 class="text-sm font-semibold text-slate-200">Quick Print from Library</h2>
          <p :if={@files == []} class="text-xs text-slate-400">
            No G-code files stored yet. <.link navigate={~p"/files"} class="text-violet-400 underline">Upload one here</.link>.
          </p>
          <div class="space-y-2 max-h-64 overflow-y-auto">
            <div :for={f <- @files} class="flex items-center justify-between gap-3 rounded-lg border border-slate-800 bg-slate-950/60 px-3 py-2">
              <% thumb_uri = GcodeMeta.thumbnail_data_uri(f.thumbnail_b64) %>
              <button
                type="button"
                phx-click="open_preview"
                phx-value-id={f.id}
                title="Click for model preview"
                class="h-12 w-16 shrink-0 overflow-hidden rounded-lg border border-slate-800 bg-slate-950 flex items-center justify-center cursor-pointer hover:border-slate-600"
              >
                <img :if={thumb_uri != ""} src={thumb_uri} alt={f.filename} class="h-full w-full object-contain p-0.5" />
                <span :if={thumb_uri == ""} class="text-xs text-slate-600">🧊</span>
              </button>
              <div class="min-w-0 flex-1">
                <button
                  type="button"
                  phx-click="open_preview"
                  phx-value-id={f.id}
                  title={f.filename}
                  class="block w-full truncate text-left text-xs font-medium text-white hover:text-violet-300 cursor-pointer"
                >
                  <%= f.filename %>
                </button>
                <p class="text-[11px] text-slate-400">
                  <%= format_bytes(f.size_bytes) %> · <%= format_duration(f.est_print_time_sec) %>
                  <span :if={f.layer_count > 0}>· <%= f.layer_count %>L</span>
                </p>
              </div>
              <button
                type="button"
                phx-click="print_file"
                phx-value-file_id={f.id}
                class="shrink-0 rounded bg-emerald-600 px-2.5 py-1 text-xs font-semibold text-white hover:bg-emerald-500 cursor-pointer"
              >
                Print
              </button>
            </div>
          </div>
        </div>

        <div id="printer-settings" class="rounded-2xl border border-slate-800 bg-slate-900/70 p-4 space-y-3">
          <div class="flex items-center justify-between">
            <h2 class="text-sm font-semibold text-slate-200">Printer Settings (Live Update)</h2>
            <button
              phx-click="delete_printer"
              data-confirm={"Remove #{@st.name} and stop its Moonraker listener?"}
              class="rounded-lg border border-rose-500/40 bg-rose-500/10 px-3 py-1 text-xs font-semibold text-rose-200 hover:bg-rose-500/20 cursor-pointer"
            >
              Delete Printer
            </button>
          </div>

          <.form for={@settings_form} phx-submit="save_settings" class="space-y-3">
            <div class="grid grid-cols-2 gap-3">
              <div>
                <label class="block text-xs text-slate-400">Name</label>
                <input type="text" name="printer[name]" value={@settings_form[:name].value} class="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1.5 text-sm text-white" />
              </div>
              <div>
                <label class="block text-xs text-slate-400">IP Address</label>
                <input type="text" name="printer[ip]" value={@settings_form[:ip].value} class="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1.5 text-sm text-white" />
              </div>
              <div>
                <label class="block text-xs text-slate-400">Moonraker Port</label>
                <input type="number" name="printer[moonraker_port]" value={@settings_form[:moonraker_port].value} class="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1.5 text-sm text-white" />
              </div>
              <div>
                <label class="block text-xs text-slate-400">Mode ID</label>
                <input type="text" name="printer[mode_id]" value={@settings_form[:mode_id].value} class="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1.5 text-sm text-white" />
              </div>
            </div>
            <div class="flex flex-wrap gap-4 text-xs text-slate-300">
              <label class="inline-flex items-center gap-2">
                <input type="hidden" name="printer[auto_leveling]" value="false" />
                <input type="checkbox" name="printer[auto_leveling]" value="true" checked={@settings_form[:auto_leveling].value} />
                Auto Leveling
              </label>
              <label class="inline-flex items-center gap-2">
                <input type="hidden" name="printer[camera_on_print]" value="false" />
                <input type="checkbox" name="printer[camera_on_print]" value="true" checked={@settings_form[:camera_on_print].value} />
                Camera Auto-Start
              </label>
              <div class="inline-flex items-center gap-1.5">
                <label class="inline-flex items-center gap-2 cursor-pointer">
                  <input type="hidden" name="printer[adapt_kobra_gcode]" value="false" />
                  <input type="checkbox" name="printer[adapt_kobra_gcode]" value="true" checked={@settings_form[:adapt_kobra_gcode].value} />
                  <span>Adapt Kobra G-code (M204/M900)</span>
                </label>
                <span
                  title="Rewrites OrcaSlicer Klipper SET_VELOCITY_LIMIT ACCEL= and SET_PRESSURE_ADVANCE ADVANCE= to M204 S and M900 K, synthesizes Anycubic flush-matrix/touchscreen metadata (paint_info, project_info, exclude_object, ams_info, statistics), injects M75 after initial T0, and prepends Layer-1 object-skip Z-sync — matching Anycubic Slicer Next 2.0.0.7 on Kobra X & Kobra 4 while keeping SQUARE_CORNER_VELOCITY intact and skipping .bgcode files."
                  class="inline-flex h-4 w-4 items-center justify-center rounded-full border border-slate-600 text-[10px] font-semibold text-slate-400 cursor-help"
                >
                  ?
                </span>
                <.link navigate={~p"/gcode-adapter"} class="text-violet-400 hover:text-violet-300 hover:underline">
                  Why?
                </.link>
              </div>
            </div>
            <button type="submit" class="w-full rounded-lg bg-violet-600 py-2 text-xs font-semibold text-white hover:bg-violet-500 cursor-pointer">
              Save Changes
            </button>
          </.form>
        </div>
      </div>

      <%!-- Edit Filament Slot Modal --%>
      <div
        :if={@editing_slot}
        id="slot-edit-modal"
        class="fixed inset-0 z-50 flex items-center justify-center bg-black/75 p-4 backdrop-blur-sm"
      >
        <div class="w-full max-w-md rounded-2xl border border-slate-800 bg-slate-900 p-6 shadow-2xl space-y-5">
          <div class="flex items-center justify-between">
            <h2 class="text-lg font-semibold text-white">
              Edit Slot <%= @editing_slot["global_index"] + 1 %>
            </h2>
            <button
              type="button"
              phx-click="close_slot_modal"
              class="rounded-lg px-2 py-1 text-sm text-slate-400 hover:bg-slate-800 hover:text-white cursor-pointer"
            >
              ✕
            </button>
          </div>

          <p
            :if={@editing_slot["edit_status"] == 0}
            class="rounded-lg border border-sky-500/30 bg-sky-950/30 px-3 py-2 text-xs text-sky-200"
          >
            Detected via RFID — printer may ignore manual edits.
          </p>

          <%!-- Color Preview + Native Custom Color Picker --%>
          <div class="flex items-center gap-4">
            <span
              class="h-14 w-14 shrink-0 rounded-full border-2 border-white/25 shadow-lg"
              style={"background-color: #{@edit_slot_hex}"}
            >
            </span>
            <div class="flex-1 space-y-1.5">
              <div class="flex items-center justify-between">
                <span class="text-xs font-medium text-slate-300">Filament Color</span>
                <span class="font-mono text-xs text-slate-400"><%= @edit_slot_hex %></span>
              </div>
              <form id="slot-color-picker-form" phx-change="pick_slot_color" class="flex items-center gap-2">
                <label class="inline-flex items-center gap-2 rounded-lg border border-slate-700 bg-slate-950 px-3 py-1.5 text-xs text-slate-200 hover:border-slate-500 cursor-pointer">
                  <input
                    type="color"
                    name="hex"
                    value={@edit_slot_hex}
                    class="h-5 w-6 cursor-pointer border-0 bg-transparent p-0"
                  />
                  <span>Custom Color…</span>
                </label>
              </form>
            </div>
          </div>

          <%!-- 16-Color Filament Swatches --%>
          <div class="space-y-1.5">
            <span class="block text-xs font-medium text-slate-300">Swatches</span>
            <div class="grid grid-cols-8 gap-2">
              <button
                :for={{label, hex} <- @color_swatches}
                type="button"
                title={label}
                phx-click="select_slot_swatch"
                phx-value-hex={hex}
                class={"h-7 w-7 rounded-full border transition hover:scale-110 cursor-pointer #{if String.upcase(@edit_slot_hex) == String.upcase(hex), do: "ring-2 ring-violet-400 ring-offset-2 ring-offset-slate-900 border-white", else: "border-white/20"}"}
                style={"background-color: #{hex}"}
              >
              </button>
            </div>
          </div>

          <%!-- Copy Color From Another Occupied Slot --%>
          <% other_occupied = Enum.filter(@st.ams_slots, fn s -> slot_occupied?(s) and s["global_index"] != @editing_slot["global_index"] end) %>
          <div :if={other_occupied != []} class="space-y-1.5">
            <span class="block text-xs font-medium text-slate-300">Copy from Slot</span>
            <div class="flex flex-wrap gap-1.5">
              <button
                :for={other <- other_occupied}
                type="button"
                phx-click="select_slot_swatch"
                phx-value-hex={slot_rgb_hex(other)}
                class="inline-flex items-center gap-1.5 rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1 text-xs text-slate-200 hover:border-slate-500 cursor-pointer"
              >
                <span class="h-3 w-3 rounded-full border border-white/20" style={"background-color: #{slot_rgb_hex(other)}"}></span>
                Slot <%= other["global_index"] + 1 %> (<%= other["type"] || "PLA" %>)
              </button>
            </div>
          </div>

          <%!-- 1-Click Material Preset Pills --%>
          <div class="space-y-1.5">
            <span class="block text-xs font-medium text-slate-300">Material</span>
            <div class="flex flex-wrap gap-1.5">
              <button
                :for={mat <- @material_presets}
                type="button"
                phx-click="select_slot_material"
                phx-value-material={mat}
                class={"rounded-lg border px-2.5 py-1 text-xs font-medium transition cursor-pointer #{if String.upcase(@edit_slot_material) == String.upcase(mat), do: "border-violet-500 bg-violet-600 text-white", else: "border-slate-700 bg-slate-950 text-slate-300 hover:border-slate-500"}"}
              >
                <%= mat %>
              </button>
            </div>
          </div>

          <div class="flex items-center justify-between gap-2 border-t border-slate-800 pt-4">
            <div class="flex gap-1.5">
              <button
                type="button"
                phx-click="ams_feed"
                phx-value-slot={@editing_slot["global_index"]}
                phx-value-type="1"
                class="rounded-lg border border-slate-700 bg-slate-800 px-3 py-1.5 text-xs font-medium text-slate-200 hover:bg-slate-700 cursor-pointer"
              >
                Feed
              </button>
              <button
                type="button"
                phx-click="ams_feed"
                phx-value-slot={@editing_slot["global_index"]}
                phx-value-type="2"
                class="rounded-lg border border-slate-700 bg-slate-800 px-3 py-1.5 text-xs font-medium text-slate-200 hover:bg-slate-700 cursor-pointer"
              >
                Retract
              </button>
            </div>

            <div class="flex gap-2">
              <button
                type="button"
                phx-click="close_slot_modal"
                class="rounded-lg bg-slate-800 px-3 py-1.5 text-xs font-medium text-slate-300 hover:bg-slate-700 cursor-pointer"
              >
                Cancel
              </button>
              <button
                type="button"
                phx-click="save_slot_modal"
                class="rounded-lg bg-violet-600 px-4 py-1.5 text-xs font-semibold text-white hover:bg-violet-500 cursor-pointer"
              >
                Save to Printer
              </button>
            </div>
          </div>
        </div>
      </div>

      <%!-- Quick Print Model Preview Modal --%>
      <div
        :if={@preview_file}
        id="cockpit-preview-modal"
        class="fixed inset-0 z-50 flex items-center justify-center bg-black/80 p-4 backdrop-blur-sm"
      >
        <% modal_thumb = GcodeMeta.thumbnail_data_uri(@preview_file.thumbnail_b64) %>
        <div class="w-full max-w-lg rounded-2xl border border-slate-800 bg-slate-900 p-6 shadow-2xl space-y-4">
          <div class="flex items-start justify-between gap-3">
            <div class="min-w-0">
              <h2 class="truncate text-base font-semibold text-white" title={@preview_file.filename}>
                <%= @preview_file.filename %>
              </h2>
              <p class="text-xs text-slate-400">
                <%= format_bytes(@preview_file.size_bytes) %> · <%= format_duration(@preview_file.est_print_time_sec) %>
                <span :if={@preview_file.layer_count > 0}>· <%= @preview_file.layer_count %> layers</span>
              </p>
            </div>
            <button
              type="button"
              phx-click="close_preview"
              class="rounded-lg px-2 py-1 text-sm text-slate-400 hover:bg-slate-800 hover:text-white cursor-pointer"
            >
              ✕
            </button>
          </div>

          <div class="flex max-h-72 items-center justify-center overflow-hidden rounded-xl border border-slate-800 bg-slate-950 p-3">
            <img :if={modal_thumb != ""} src={modal_thumb} alt={@preview_file.filename} class="max-h-64 w-full object-contain" />
            <span :if={modal_thumb == ""} class="py-10 text-xs text-slate-500">No embedded preview</span>
          </div>

          <div :if={@preview_file.gcode_filaments != []} class="flex flex-wrap gap-1.5">
            <span
              :for={fil <- @preview_file.gcode_filaments}
              class="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-950 px-2 py-1 text-xs text-slate-200"
            >
              <span class="h-3 w-3 rounded-full border border-white/20" style={"background-color: #{fil["color_hex"] || "#fff"}"}></span>
              <%= fil["material"] %>
            </span>
          </div>

          <div class="flex items-center justify-end gap-2 border-t border-slate-800 pt-3">
            <button
              type="button"
              phx-click="close_preview"
              class="rounded-lg bg-slate-800 px-3 py-1.5 text-xs font-medium text-slate-300 hover:bg-slate-700 cursor-pointer"
            >
              Close
            </button>
            <button
              type="button"
              phx-click="print_file"
              phx-value-file_id={@preview_file.id}
              class="rounded-lg bg-emerald-600 px-4 py-1.5 text-xs font-semibold text-white hover:bg-emerald-500 cursor-pointer"
            >
              Configure &amp; Print
            </button>
          </div>
        </div>
      </div>

      <%!-- Mid-Print Skip Objects Modal --%>
      <div
        :if={@show_skip_modal}
        id="skip-objects-modal"
        class="fixed inset-0 z-50 flex items-center justify-center bg-black/80 p-4 backdrop-blur-sm"
      >
        <div class="w-full max-w-lg rounded-2xl border border-slate-800 bg-slate-900 p-6 shadow-2xl space-y-4">
          <div class="flex items-center justify-between gap-3">
            <div>
              <h2 class="text-base font-semibold text-white">✂ Skip Objects (Mid-Print)</h2>
              <p class="text-xs text-slate-400">
                Select failed parts to stop printing them while the rest of the plate finishes.
              </p>
            </div>
            <div class="flex items-center gap-2">
              <button
                type="button"
                phx-click="refresh_skip_modal"
                class="rounded-lg bg-slate-800 px-2.5 py-1 text-xs text-slate-200 hover:bg-slate-700 cursor-pointer"
              >
                ↻ Refresh
              </button>
              <button
                type="button"
                phx-click="close_skip_modal"
                class="rounded-lg px-2 py-1 text-sm text-slate-400 hover:bg-slate-800 hover:text-white cursor-pointer"
              >
                ✕
              </button>
            </div>
          </div>

          <% svg_uri = GcodeMeta.svg_data_uri(@skip_svg) %>
          <div :if={svg_uri != ""} class="rounded-xl border border-slate-800 bg-slate-950 p-2">
            <img src={svg_uri} alt="Build plate layout" class="max-h-52 w-full object-contain" />
          </div>

          <p :if={@skip_loading} class="text-xs text-slate-400">Querying printer skip status…</p>

          <%= if @skip_objects_list == [] do %>
            <div class="rounded-xl border border-dashed border-slate-800 bg-slate-950/60 p-6 text-center text-xs text-slate-400">
              No object exclusion parts (`EXCLUDE_OBJECT_DEFINE`) found for this print yet.
            </div>
          <% else %>
            <div class="max-h-60 space-y-1.5 overflow-y-auto">
              <%= for obj <- @skip_objects_list do %>
                <% already_skipped? = obj in @st.skip_objects %>
                <% selected? = MapSet.member?(@skip_selected, obj) %>
                <button
                  type="button"
                  phx-click="toggle_skip_part"
                  phx-value-name={obj}
                  disabled={already_skipped?}
                  class={"flex w-full items-center justify-between rounded-xl border px-3 py-2 text-left text-xs transition #{cond do
                    already_skipped? -> "border-slate-800 bg-slate-950/40 text-slate-500 opacity-60 cursor-not-allowed line-through"
                    selected? -> "border-rose-500/60 bg-rose-950/40 text-rose-100 cursor-pointer"
                    true -> "border-slate-800 bg-slate-950/70 text-slate-200 hover:border-slate-700 cursor-pointer"
                  end}"}
                >
                  <span class="truncate"><%= PrintDialog.short_object_label(obj) %></span>
                  <span class="ml-2 shrink-0 text-[11px] font-medium">
                    <%= cond do
                      already_skipped? -> "Already Skipped"
                      selected? -> "Will Skip"
                      true -> "Printing"
                    end %>
                  </span>
                </button>
              <% end %>
            </div>
          <% end %>

          <div class="flex items-center justify-end gap-2 border-t border-slate-800 pt-3">
            <button
              type="button"
              phx-click="close_skip_modal"
              class="rounded-lg bg-slate-800 px-3.5 py-1.5 text-xs font-medium text-slate-300 hover:bg-slate-700 cursor-pointer"
            >
              Close
            </button>
            <button
              :if={@skip_objects_list != []}
              type="button"
              phx-click="confirm_skip_objects"
              disabled={MapSet.size(@skip_selected) == 0}
              class="rounded-lg bg-rose-600 px-4 py-1.5 text-xs font-semibold text-white hover:bg-rose-500 disabled:opacity-40 cursor-pointer"
            >
              ✂ Skip Selected (<%= MapSet.size(@skip_selected) %>)
            </button>
          </div>
        </div>
      </div>

      <PrintDialog.print_dialog dialog={@print_dialog} allow_printer_switch={false} />
      <.stop_print_modal target={if @show_stop_print_modal and @printing_active?, do: @st, else: nil} />
    </div>
    """
  end
end
