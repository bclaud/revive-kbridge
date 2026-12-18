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
      kobra_state in ["free", "finished", "stoped", "canceled"] -> "bg-sky-500/15 text-sky-300 border-sky-500/40"
      true -> "bg-violet-500/15 text-violet-300 border-violet-500/40"
    end
  end

  def status_label(kobra_state, connected?) do
    cond do
      not connected? -> "Offline"
      kobra_state == "free" -> "Idle"
      kobra_state == "stoped" -> "Stopped"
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
end
