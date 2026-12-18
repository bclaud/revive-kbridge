defmodule ReviveKbridge.Anycubic.Models do
  @moduledoc """
  Model registry and thermal safety limits by Anycubic `mode_id`.
  """

  @models %{
    "20030" => %{name: "Anycubic Kobra X", max_nozzle: 320, max_bed: 120, max_chamber: 0},
    "20024" => %{name: "Anycubic Kobra 3", max_nozzle: 300, max_bed: 110, max_chamber: 0},
    "20027" => %{name: "Anycubic Kobra 3 V2", max_nozzle: 300, max_bed: 110, max_chamber: 0},
    "20026" => %{name: "Anycubic Kobra 3 Max", max_nozzle: 300, max_bed: 90, max_chamber: 0},
    "20025" => %{name: "Anycubic Kobra S1", max_nozzle: 320, max_bed: 120, max_chamber: 0},
    "20029" => %{name: "Anycubic Kobra S1 Max", max_nozzle: 350, max_bed: 120, max_chamber: 65},
    "20028" => %{name: "Anycubic Kobra 4", max_nozzle: 300, max_bed: 100, max_chamber: 0}
  }

  @default_limits %{max_nozzle: 300, max_bed: 100, max_chamber: 0}

  def lookup(mode_id) do
    Map.get(@models, to_string(mode_id || ""))
  end

  def limits_for(mode_id) do
    case lookup(mode_id) do
      nil -> @default_limits
      entry -> Map.take(entry, [:max_nozzle, :max_bed, :max_chamber])
    end
  end

  def clamp_temps(mode_id, nozzle, bed) do
    %{max_nozzle: max_n, max_bed: max_b} = limits_for(mode_id)
    {clamp_val(nozzle, max_n), clamp_val(bed, max_b)}
  end

  defp clamp_val(nil, _max), do: nil
  defp clamp_val(val, max_v), do: val |> trunc() |> max(0) |> min(max_v)
end
