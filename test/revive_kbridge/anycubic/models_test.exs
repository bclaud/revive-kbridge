defmodule ReviveKbridge.Anycubic.ModelsTest do
  use ExUnit.Case, async: true

  alias ReviveKbridge.Anycubic.Models

  test "clamps nozzle and bed temperatures according to printer model limits" do
    assert Models.limits_for("20030").max_nozzle == 320
    assert Models.limits_for("20026").max_bed == 90
    assert Models.limits_for("20029").max_nozzle == 350

    assert {320, 90} == Models.clamp_temps("20030", 400, 90)
    assert {300, 90} == Models.clamp_temps("20026", 315, 115)
    assert {nil, 0} == Models.clamp_temps("20030", nil, -10)
  end
end
