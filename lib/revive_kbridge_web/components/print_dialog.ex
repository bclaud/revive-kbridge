defmodule ReviveKbridgeWeb.PrintDialog do
  @moduledoc """
  Shared Print Setup & Filament Mapping Dialog component used by both
  `FilesLive` (G-Code Library) and `PrinterLive` (Printer Cockpit).
  """

  use Phoenix.Component
  import ReviveKbridgeWeb.CoreComponents, only: [format_bytes: 1, format_duration: 1]

  alias ReviveKbridge.Anycubic.Protocol
  alias ReviveKbridge.GcodeMeta

  def init_dialog(gcode_file, printer, state) do
    ams_slots = (state && state.ams_slots) || []
    filament_mode = (state && state.filament_mode) || "toolhead"

    loaded_slots =
      ams_slots
      |> Enum.filter(&Protocol.slot_occupied?/1)
      |> Enum.sort_by(& &1["global_index"])

    {channels, assignments} =
      Protocol.default_slot_assignments(gcode_file.gcode_filaments, ams_slots)

    %{
      file: gcode_file,
      printer_id: printer.id,
      printer_name: printer.name,
      channels: channels,
      assignments: assignments,
      loaded_slots: loaded_slots,
      ams_slots: ams_slots,
      filament_mode: filament_mode,
      mismatches: (state && Map.get(state, :filament_mismatch)) || [],
      excluded_objects: MapSet.new(),
      auto_leveling: printer.auto_leveling,
      vibration_compensation: printer.vibration_compensation,
      show_objects: false
    }
  end

  def refresh_printer(dialog, printer, state) do
    next = init_dialog(dialog.file, printer, state)

    %{
      next
      | excluded_objects: dialog.excluded_objects,
        show_objects: dialog.show_objects,
        mismatches: dialog.mismatches
    }
  end

  def update_from_params(dialog, params) do
    assignments =
      case params["slot"] do
        slot_params when is_map(slot_params) ->
          Enum.reduce(slot_params, dialog.assignments, fn {paint_str, slot_str}, acc ->
            with {pidx, ""} <- Integer.parse(to_string(paint_str)),
                 {gidx, ""} <- Integer.parse(to_string(slot_str)) do
              Map.put(acc, pidx, gidx)
            else
              _ -> acc
            end
          end)

        _ ->
          dialog.assignments
      end

    auto_leveling =
      case params["auto_leveling"] do
        "true" -> true
        "false" -> false
        _ -> dialog.auto_leveling
      end

    vibration_compensation =
      case params["vibration_compensation"] do
        "true" -> true
        "false" -> false
        _ -> dialog.vibration_compensation
      end

    %{
      dialog
      | assignments: assignments,
        auto_leveling: auto_leveling,
        vibration_compensation: vibration_compensation
    }
  end

  def toggle_skip_object(dialog, name) do
    excluded =
      if MapSet.member?(dialog.excluded_objects, name) do
        MapSet.delete(dialog.excluded_objects, name)
      else
        MapSet.put(dialog.excluded_objects, name)
      end

    %{dialog | excluded_objects: excluded}
  end

  def build_start_print_opts(dialog, printer) do
    assignment_entries =
      dialog.channels
      |> Enum.with_index()
      |> Enum.map(fn {ch, idx} ->
        paint_idx = ch["slot_index"] || idx
        gidx = Map.get(dialog.assignments, paint_idx, -1)

        %{
          "paint_index" => paint_idx,
          "slot_index" => gidx,
          "is_used" => ch["is_used"] != false,
          "paint_color" => Protocol.hex_to_rgba(ch["color_hex"] || "#FFFFFF"),
          "material" => ch["material"] || "PLA"
        }
      end)

    mapping =
      Protocol.build_assigned_ams_box_mapping(
        assignment_entries,
        dialog.ams_slots,
        dialog.filament_mode
      )

    excluded = Enum.to_list(dialog.excluded_objects)
    gf = dialog.file

    opts = [
      filename: gf.filename,
      url: "http://127.0.0.1:#{printer.moonraker_port}/serve/#{URI.encode(gf.filename)}",
      md5: gf.md5,
      filesize: gf.size_bytes,
      ams_box_mapping: mapping,
      excluded_objects: excluded,
      auto_leveling: if(dialog.auto_leveling, do: 1, else: 0),
      vibration_compensation: if(dialog.vibration_compensation, do: 1, else: 0)
    ]

    {mapping, excluded, opts}
  end

  def missing_compatible_count(dialog) do
    Enum.count(Enum.with_index(dialog.channels), fn {ch, idx} ->
      is_used = ch["is_used"] != false
      paint_idx = ch["slot_index"] || idx
      is_used and Map.get(dialog.assignments, paint_idx, -1) < 0
    end)
  end

  def short_object_label(name) when is_binary(name) do
    case Regex.run(~r/^(.+)\.stl_id_(\d+)_copy_(\d+)$/i, name) do
      [_, base, id_str, copy_str] ->
        id_num = String.to_integer(id_str) + 1
        copy_num = String.to_integer(copy_str) + 1
        if copy_num > 1, do: "#{base} ##{id_num} (#{copy_num})", else: "#{base} ##{id_num}"

      _ ->
        name
    end
  end

  def short_object_label(other), do: to_string(other || "")

  defp contrast_text_class(rgb) when is_list(rgb) do
    case rgb do
      [r, g, b | _] -> if(r * 0.299 + g * 0.587 + b * 0.114 > 150, do: "text-slate-950", else: "text-white")
      _ -> "text-slate-950"
    end
  end

  defp contrast_text_class(hex) when is_binary(hex) do
    contrast_text_class(Protocol.hex_to_rgba(hex))
  end

  defp contrast_text_class(_), do: "text-slate-950"

  attr :dialog, :map, default: nil
  attr :printers, :list, default: []
  attr :allow_printer_switch, :boolean, default: false

  def print_dialog(assigns) do
    ~H"""
    <div
      :if={@dialog}
      id="print-dialog-modal"
      class="fixed inset-0 z-50 flex items-center justify-center bg-black/80 p-4 backdrop-blur-sm"
    >
      <% gf = @dialog.file %>
      <% thumb_uri = GcodeMeta.thumbnail_data_uri(gf.thumbnail_b64) %>
      <% missing_count = missing_compatible_count(@dialog) %>
      <div class="w-full max-w-lg rounded-2xl border border-slate-800 bg-slate-900 p-6 shadow-2xl space-y-5 max-h-[90vh] overflow-y-auto">
        <div class="flex items-start justify-between gap-3">
          <div class="flex items-center gap-3 min-w-0">
            <div class="h-12 w-16 shrink-0 overflow-hidden rounded-lg border border-slate-800 bg-slate-950 flex items-center justify-center">
              <img :if={thumb_uri != ""} src={thumb_uri} alt={gf.filename} class="h-full w-full object-contain p-0.5" />
              <span :if={thumb_uri == ""} class="text-sm text-slate-600">🧊</span>
            </div>
            <div class="min-w-0">
              <h2 class="truncate text-base font-semibold text-white" title={gf.filename}>
                ▶ <%= gf.filename %>
              </h2>
              <p class="text-xs text-slate-400">
                <%= format_bytes(gf.size_bytes) %> · <%= format_duration(gf.est_print_time_sec) %>
                <span :if={gf.layer_count > 0}>· <%= gf.layer_count %>L</span>
              </p>
            </div>
          </div>
          <button
            type="button"
            phx-click="close_print_dialog"
            class="rounded-lg px-2 py-1 text-sm text-slate-400 hover:bg-slate-800 hover:text-white cursor-pointer"
          >
            ✕
          </button>
        </div>

        <form id="print-dialog-form" phx-change="update_print_dialog" phx-submit="confirm_print_dialog" class="space-y-4">
          <div :if={@allow_printer_switch and @printers != []} class="space-y-1.5">
            <label class="block text-xs font-medium text-slate-300">Target Printer</label>
            <select
              name="printer_id"
              class="w-full rounded-xl border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-white"
            >
              <option :for={p <- @printers} value={p.id} selected={p.id == @dialog.printer_id}>
                <%= p.name %> (<%= p.ip %>)
              </option>
            </select>
          </div>

          <div class="space-y-2" id="print-dialog-slots">
            <div class="flex items-center justify-between">
              <span class="text-xs font-medium text-slate-300">
                Filament Channel → <%= @dialog.printer_name %> Slot
              </span>
              <span class="text-[11px] text-slate-500">
                <%= length(@dialog.loaded_slots) %> loaded slot(s)
              </span>
            </div>

            <div
              :if={@dialog.mismatches != []}
              id="print-dialog-mismatch-banner"
              class="rounded-xl border border-amber-500/50 bg-amber-950/40 px-3 py-2.5 text-xs text-amber-200 space-y-1"
            >
              <p class="font-semibold text-amber-100">
                ⚠ Auto-start paused — filament mismatch detected:
              </p>
              <ul class="list-disc pl-4 space-y-0.5 text-[11px]">
                <li :for={m <- @dialog.mismatches}>
                  <%= if m["reason"] == "empty" do %>
                    Channel <%= (m["slot_index"] || 0) + 1 %> (<%= m["gcode_material"] %>) → Slot <%= (m["slot_index"] || 0) + 1 %> is empty
                  <% else %>
                    Channel <%= (m["slot_index"] || 0) + 1 %> expects <%= m["gcode_material"] %>, Slot <%= (m["slot_index"] || 0) + 1 %> has <%= m["ams_material"] %>
                  <% end %>
                </li>
              </ul>
            </div>

            <div
              :if={missing_count > 0}
              class="rounded-xl border border-amber-500/40 bg-amber-950/30 px-3 py-2 text-xs text-amber-200"
            >
              ⚠ <%= missing_count %> used filament channel(s) have no matching loaded slot on <%= @dialog.printer_name %>. Load or assign a compatible material first.
            </div>

            <div
              :if={@dialog.loaded_slots == []}
              class="rounded-xl border border-slate-800 bg-slate-950/70 px-3 py-4 text-center text-xs text-slate-400"
            >
              No loaded filament slots reported by <%= @dialog.printer_name %>.
            </div>

            <div :if={@dialog.loaded_slots != []} class="space-y-2">
              <%= for {ch, idx} <- Enum.with_index(@dialog.channels) do %>
                <% paint_idx = ch["slot_index"] || idx %>
                <% is_used = ch["is_used"] != false %>
                <% gc_mat = ch["material"] || "PLA" %>
                <% gc_hex = ch["color_hex"] || "#FFFFFF" %>
                <% selected_gidx = Map.get(@dialog.assignments, paint_idx, -1) %>
                <% compatible = Enum.filter(@dialog.loaded_slots, &Protocol.materials_compatible?(gc_mat, &1["type"])) %>
                <% options_pool = if compatible != [], do: compatible, else: @dialog.loaded_slots %>
                <% selected_slot = Enum.find(@dialog.loaded_slots, &(&1["global_index"] == selected_gidx)) %>
                <% slot_hex = if selected_slot, do: Protocol.rgb_to_hex(selected_slot["color"]), else: "#64748b" %>
                <div class="flex items-center gap-2 rounded-xl border border-slate-800 bg-slate-950/70 px-3 py-2">
                  <span
                    class={"inline-flex h-7 w-7 shrink-0 items-center justify-center rounded-lg border border-white/20 text-xs font-bold shadow #{contrast_text_class(gc_hex)}"}
                    style={"background-color: #{gc_hex}"}
                    title={"G-code T#{paint_idx + 1}"}
                  >
                    <%= paint_idx + 1 %>
                  </span>
                  <div class="min-w-14 shrink-0">
                    <p class="text-xs font-medium text-slate-200"><%= gc_mat %></p>
                    <p class={"text-[10px] font-semibold #{if is_used, do: "text-emerald-400", else: "text-slate-500"}"}>
                      <%= if is_used, do: "Used", else: "Unused" %>
                    </p>
                  </div>
                  <span class="text-slate-500">→</span>
                  <span
                    class={"inline-flex h-6 w-6 shrink-0 items-center justify-center rounded-md border border-white/20 text-[11px] font-bold #{contrast_text_class(slot_hex)}"}
                    style={"background-color: #{slot_hex}"}
                  >
                    <%= if selected_slot, do: selected_slot["global_index"] + 1, else: "?" %>
                  </span>
                  <select
                    name={"slot[#{paint_idx}]"}
                    class="min-w-0 flex-1 rounded-lg border border-slate-700 bg-slate-900 px-2.5 py-1.5 text-xs text-white"
                  >
                    <option :if={compatible == []} value="-1" selected={selected_gidx < 0}>
                      ⚠ No matching <%= gc_mat %> slot
                    </option>
                    <option
                      :for={s <- options_pool}
                      value={s["global_index"]}
                      selected={s["global_index"] == selected_gidx}
                    >
                      Slot <%= s["global_index"] + 1 %> · <%= s["type"] || "PLA" %> (<%= Protocol.rgb_to_hex(s["color"]) %>)
                    </option>
                  </select>
                </div>
              <% end %>
            </div>
          </div>

          <div :if={gf.objects_skip_parts != []} class="space-y-2">
            <button
              type="button"
              phx-click="toggle_print_dialog_objects"
              class="flex w-full items-center justify-between rounded-xl border border-slate-800 bg-slate-950/70 px-3 py-2 text-xs text-slate-200 hover:border-slate-700 cursor-pointer"
            >
              <span>✂ Pre-Print Skip Objects</span>
              <span class="font-medium text-slate-400">
                <%= length(gf.objects_skip_parts) %> parts
                <%= if MapSet.size(@dialog.excluded_objects) > 0, do: "· #{MapSet.size(@dialog.excluded_objects)} skipped" %>
                <%= if @dialog.show_objects, do: "▲", else: "▼" %>
              </span>
            </button>

            <div :if={@dialog.show_objects} class="space-y-2 rounded-xl border border-slate-800 bg-slate-950/50 p-3">
              <% svg_uri = GcodeMeta.svg_data_uri(gf.svg_image) %>
              <img
                :if={svg_uri != ""}
                src={svg_uri}
                alt="Build plate layout"
                class="h-28 w-full rounded-lg border border-slate-800 bg-slate-950 object-contain p-1"
              />
              <div class="max-h-36 space-y-1.5 overflow-y-auto">
                <button
                  :for={obj <- gf.objects_skip_parts}
                  type="button"
                  phx-click="toggle_print_dialog_skip"
                  phx-value-name={obj}
                  class={"flex w-full items-center justify-between rounded-lg border px-2.5 py-1.5 text-left text-xs transition cursor-pointer #{if MapSet.member?(@dialog.excluded_objects, obj), do: "border-rose-500/40 bg-rose-950/30 text-rose-200 line-through", else: "border-slate-800 bg-slate-900 text-slate-200 hover:border-slate-700"}"}
                >
                  <span class="truncate"><%= short_object_label(obj) %></span>
                  <span class="ml-2 shrink-0 text-[10px]">
                    <%= if MapSet.member?(@dialog.excluded_objects, obj), do: "Skip", else: "Print" %>
                  </span>
                </button>
              </div>
            </div>
          </div>

          <div class="space-y-2 rounded-xl border border-slate-800 bg-slate-950/60 p-3">
            <span class="block text-[11px] font-semibold uppercase tracking-wider text-slate-400">
              Print Options
            </span>
            <div class="flex flex-wrap gap-4 text-xs text-slate-200">
              <label class="inline-flex items-center gap-2 cursor-pointer">
                <input type="hidden" name="auto_leveling" value="false" />
                <input type="checkbox" name="auto_leveling" value="true" checked={@dialog.auto_leveling} />
                Auto Leveling
              </label>
              <label class="inline-flex items-center gap-2 cursor-pointer">
                <input type="hidden" name="vibration_compensation" value="false" />
                <input type="checkbox" name="vibration_compensation" value="true" checked={@dialog.vibration_compensation} />
                Vibration Compensation
              </label>
            </div>
          </div>

          <div class="flex items-center justify-end gap-2 border-t border-slate-800 pt-4">
            <button
              type="button"
              phx-click="close_print_dialog"
              class="rounded-lg bg-slate-800 px-3.5 py-2 text-xs font-medium text-slate-300 hover:bg-slate-700 cursor-pointer"
            >
              Cancel
            </button>
            <button
              type="submit"
              class="rounded-lg bg-emerald-600 px-4 py-2 text-xs font-semibold text-white hover:bg-emerald-500 cursor-pointer"
            >
              ▶ Start Print
            </button>
          </div>
        </form>
      </div>
    </div>
    """
  end
end
