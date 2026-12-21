defmodule ReviveKbridgeWeb.CoreComponents do
  @moduledoc """
  Shared UI components and formatting helpers for Revive KBridge LiveViews.
  """

  use Phoenix.Component

  attr :flash, :map, required: true

  def flash_group(assigns) do
    ~H"""
    <div class="fixed top-16 right-4 z-50 flex flex-col gap-2 max-w-sm">
      <div
        :if={msg = Phoenix.Flash.get(@flash, :info)}
        class="rounded-lg border border-emerald-500/40 bg-emerald-950/90 px-4 py-3 text-sm text-emerald-100 shadow-lg backdrop-blur"
      >
        <%= msg %>
      </div>
      <div
        :if={msg = Phoenix.Flash.get(@flash, :error)}
        class="rounded-lg border border-rose-500/40 bg-rose-950/90 px-4 py-3 text-sm text-rose-100 shadow-lg backdrop-blur"
      >
        <%= msg %>
      </div>
    </div>
    """
  end

  def status_badge_class(kobra_state, connected?) do
    cond do
      not connected? -> "bg-slate-800 text-slate-400 border-slate-700"
      kobra_state in ["printing", "resuming", "resumed"] -> "bg-emerald-500/15 text-emerald-300 border-emerald-500/40"
      kobra_state in ["paused", "pause", "pausing"] -> "bg-amber-500/15 text-amber-300 border-amber-500/40"
      kobra_state in ["failed", "error"] -> "bg-rose-500/15 text-rose-300 border-rose-500/40"
      kobra_state in ["free", "idle", "standby", "finished", "stoped", "stopped", "canceled", "cancelled", "stop"] ->
        "bg-sky-500/15 text-sky-300 border-sky-500/40"

      true -> "bg-violet-500/15 text-violet-300 border-violet-500/40"
    end
  end

  def status_label(kobra_state, connected?) do
    cond do
      not connected? -> "Offline"
      kobra_state in ["free", "idle", "standby"] -> "Idle"
      kobra_state in ["stop", "stoped", "stopped"] -> "Stopped"
      kobra_state in ["canceled", "cancelled"] -> "Cancelled"
      true -> kobra_state |> to_string() |> String.replace("_", " ") |> String.capitalize()
    end
  end

  def format_duration(secs) when is_integer(secs) and secs > 0 do
    h = div(secs, 3600)
    m = div(rem(secs, 3600), 60)

    if h > 0 do
      "#{h}h #{m}m"
    else
      "#{m}m"
    end
  end

  def format_duration(_), do: "--"

  def format_finish_clock(remain_sec) when is_integer(remain_sec) and remain_sec > 0 do
    dt =
      DateTime.utc_now()
      |> DateTime.add(remain_sec, :second)

    hh = dt.hour |> Integer.to_string() |> String.pad_leading(2, "0")
    mm = dt.minute |> Integer.to_string() |> String.pad_leading(2, "0")
    "~#{hh}:#{mm} UTC"
  end

  def format_finish_clock(_), do: nil

  def format_bytes(bytes) when is_integer(bytes) and bytes >= 1_048_576 do
    "#{Float.round(bytes / 1_048_576, 1)} MB"
  end

  def format_bytes(bytes) when is_integer(bytes) and bytes >= 1024 do
    "#{div(bytes, 1024)} KB"
  end

  def format_bytes(bytes) when is_integer(bytes), do: "#{bytes} B"
  def format_bytes(_), do: "0 B"

  def format_speed(bps) when is_number(bps) and bps >= 1_048_576 do
    "#{Float.round(bps / 1_048_576, 1)} MB/s"
  end

  def format_speed(bps) when is_number(bps) and bps >= 1024 do
    "#{div(trunc(bps), 1024)} KB/s"
  end

  def format_speed(bps) when is_number(bps) and bps > 0, do: "#{trunc(bps)} B/s"
  def format_speed(_), do: nil

  def upload_percent(%{phase: :processing}), do: 100

  def upload_percent(%{sent_bytes: sent, total_bytes: total}) when is_integer(total) and total > 0 do
    min(100, max(0, round((sent || 0) * 100 / total)))
  end

  def upload_percent(_), do: 0

  attr :progress, :map, required: true
  attr :printer_name, :string, required: true
  attr :id, :string, default: nil

  def upload_progress_banner(assigns) do
    p = assigns.progress
    total = max(0, p[:total_bytes] || 0)
    sent = max(0, min(total, p[:sent_bytes] || 0))
    phase = p[:phase] || :uploading
    pct = upload_percent(p)

    phase_label =
      case phase do
        :preparing -> "Preparing G-code…"
        :processing -> "Waiting for #{assigns.printer_name} to verify…"
        _ -> "Transferring to #{assigns.printer_name}…"
      end

    speed_text = format_speed(p[:speed_bps])

    assigns =
      assigns
      |> assign(:total, total)
      |> assign(:sent, sent)
      |> assign(:pct, pct)
      |> assign(:phase, phase)
      |> assign(:phase_label, phase_label)
      |> assign(:speed_text, speed_text)
      |> assign(:filename, p[:filename] || "upload.gcode")

    ~H"""
    <div
      id={@id}
      class="rounded-2xl border border-sky-500/40 bg-sky-950/30 p-4 space-y-2.5 shadow-sm"
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <div class="flex items-center gap-3 min-w-0">
          <svg
            class="h-5 w-5 shrink-0 animate-spin text-sky-400"
            xmlns="http://www.w3.org/2000/svg"
            fill="none"
            viewBox="0 0 24 24"
          >
            <circle class="opacity-25" cx="12" cy="12" r="10" stroke="currentColor" stroke-width="3"></circle>
            <path class="opacity-85" fill="currentColor" d="M4 12a8 8 0 018-8v3a5 5 0 00-5 5H4z"></path>
          </svg>
          <div class="min-w-0">
            <p class="text-xs font-semibold text-sky-300"><%= @phase_label %></p>
            <p class="truncate text-sm font-medium text-white" title={@filename}><%= @filename %></p>
          </div>
        </div>

        <div class="flex flex-wrap items-center gap-3 text-xs font-mono text-slate-300 shrink-0">
          <span :if={@total > 0}><%= format_bytes(@sent) %> / <%= format_bytes(@total) %></span>
          <span :if={@speed_text} class="text-sky-300"><%= @speed_text %></span>
          <span class="font-semibold text-white"><%= @pct %>%</span>
        </div>
      </div>

      <div class="h-2 w-full overflow-hidden rounded-full bg-slate-800">
        <div
          class={"h-full rounded-full bg-sky-500 transition-all duration-200 #{if @phase in [:preparing, :processing], do: "animate-pulse"}"}
          style={"width: #{if @phase == :preparing and @pct == 0, do: 100, else: @pct}%"}
        >
        </div>
      </div>
    </div>
    """
  end

  def slot_occupied?(%{"status" => 5}), do: true
  def slot_occupied?(_), do: false

  def filament_mode_label("toolhead"), do: "Toolhead Hub"
  def filament_mode_label("ace_direct"), do: "ACE"
  def filament_mode_label("ace_hub"), do: "Toolhead + ACE"
  def filament_mode_label(other), do: to_string(other)

  def slot_rgb_hex(%{"color" => [r, g, b | _]}) do
    hex =
      [r, g, b]
      |> Enum.map(fn v ->
        v |> trunc() |> max(0) |> min(255) |> Integer.to_string(16) |> String.pad_leading(2, "0")
      end)
      |> Enum.join()

    "#" <> hex
  end

  def slot_rgb_hex(_), do: "#64748b"

  attr :target, :map, default: nil
  attr :cancel_event, :string, default: "close_stop_print_modal"
  attr :confirm_event, :string, default: "confirm_stop_print"

  def stop_print_modal(assigns) do
    ~H"""
    <div
      :if={@target}
      id="stop-print-modal"
      phx-window-keydown={@cancel_event}
      phx-key="Escape"
      role="dialog"
      aria-modal="true"
      aria-labelledby="stop-print-modal-title"
      class="fixed inset-0 z-50 flex items-center justify-center bg-black/80 p-4 backdrop-blur-sm"
    >
      <% pct = min(100, max(0, round((@target.progress || 0) * 100))) %>
      <% filename = if (@target.filename || "") != "", do: @target.filename, else: "Active Print" %>
      <div class="w-full max-w-md rounded-2xl border border-rose-500/40 bg-slate-900 p-6 shadow-2xl space-y-4">
        <div class="flex items-start justify-between gap-3">
          <h2 id="stop-print-modal-title" class="text-base font-semibold text-white">
            Stop Active Print?
          </h2>
          <button
            type="button"
            phx-click={@cancel_event}
            class="rounded-lg px-2 py-1 text-sm text-slate-400 hover:bg-slate-800 hover:text-white cursor-pointer"
          >
            ✕
          </button>
        </div>

        <p class="text-xs leading-relaxed text-slate-300">
          Are you sure you want to stop the active print on <span class="font-semibold text-white"><%= @target.name %></span>? This cannot be undone and the print cannot be resumed.
        </p>

        <div class="rounded-xl border border-slate-800 bg-slate-950/70 p-3 space-y-1 text-xs">
          <p class="truncate font-medium text-white" title={filename}><%= filename %></p>
          <div class="flex flex-wrap items-center gap-3 text-slate-400">
            <span class="font-mono font-semibold text-rose-300"><%= pct %>%</span>
            <span :if={(@target.total_layers || 0) > 0}>
              Layer <%= @target.curr_layer %> / <%= @target.total_layers %>
            </span>
          </div>
        </div>

        <div class="flex items-center justify-end gap-2 border-t border-slate-800 pt-4">
          <button
            type="button"
            phx-click={@cancel_event}
            class="rounded-lg bg-slate-800 px-3.5 py-2 text-xs font-medium text-slate-200 hover:bg-slate-700 cursor-pointer"
          >
            Keep Printing
          </button>
          <button
            type="button"
            phx-click={@confirm_event}
            phx-value-id={@target.printer_id}
            class="rounded-lg bg-rose-600 px-4 py-2 text-xs font-semibold text-white hover:bg-rose-500 cursor-pointer"
          >
            ■ Yes, Stop Print
          </button>
        </div>
      </div>
    </div>
    """
  end
end
