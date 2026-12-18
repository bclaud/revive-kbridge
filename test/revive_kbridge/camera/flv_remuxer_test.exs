defmodule ReviveKbridge.Camera.FlvRemuxerTest do
  use ExUnit.Case, async: true

  alias ReviveKbridge.Camera.FlvRemuxer

  defp flv_tag(kind, ts, body) do
    size = byte_size(body)
    ts_low = Bitwise.band(ts, 0xFFFFFF)
    ts_high = Bitwise.band(Bitwise.bsr(ts, 24), 0xFF)
    tag = <<kind::8, size::24, ts_low::24, ts_high::8, 0::24, body::binary>>
    tag <> <<byte_size(tag)::32>>
  end

  # Minimal valid Baseline profile SPS for 640x480 (40x30 macroblocks)
  # profile=66, constraints=0, level=30, sps_id=0 (1), log2_max_frame=0 (1),
  # poc=0 (1), max_poc_lsb=0 (1), max_num_ref=1 (010), gaps=0,
  # w_mbs-1=39 (ue: 00000101000 -> 40-1=39? Wait: 39+1=40 -> 40 in ue is 00000101000),
  # Let's construct an exact SPS bitstring for 16x16 (w_mbs-1=0 -> 1, h_units-1=0 -> 1)
  # or 640x368 using bitstring!
  defp sample_sps(w_mbs, h_mbs) do
    w_bits = ue_bits(w_mbs - 1)
    h_bits = ue_bits(h_mbs - 1)

    rbsp =
      <<66::8, 0::8, 30::8>> <>
        pad_bits(<<
          # seq_parameter_set_id = 0 -> 1
          1::1,
          # log2_max_frame_num_minus4 = 0 -> 1
          1::1,
          # pic_order_cnt_type = 0 -> 1
          1::1,
          # log2_max_pic_order_cnt_lsb_minus4 = 0 -> 1
          1::1,
          # max_num_ref_frames = 1 -> 010
          0::1,
          1::1,
          0::1,
          # gaps_in_frame_num_value_allowed_flag = 0
          0::1,
          w_bits::bitstring,
          h_bits::bitstring,
          # frame_mbs_only_flag = 1
          1::1,
          # direct_8x8_inference_flag = 1
          1::1,
          # frame_cropping_flag = 0
          0::1,
          # rbsp_stop_one_bit
          1::1
        >>)

    <<0x67, rbsp::binary>>
  end

  defp ue_bits(0), do: <<1::1>>

  defp ue_bits(n) do
    val = n + 1
    len = floor(:math.log2(val))
    <<0::size(len), val::size(len + 1)>>
  end

  defp pad_bits(bitstring) do
    rem_bits = rem(bit_size(bitstring), 8)
    pad = if rem_bits == 0, do: 0, else: 8 - rem_bits
    <<bitstring::bitstring, 0::size(pad)>>
  end

  test "remuxes FLV H.264 stream into fMP4 init and media segments" do
    sps = sample_sps(40, 30)
    pps = <<0x68, 0xCE, 0x3C, 0x80>>
    avcc = <<1, 66, 0, 30, 0xFF, 0xE1, byte_size(sps)::16, sps::binary, 1, byte_size(pps)::16, pps::binary>>

    flv_header = <<"FLV", 1, 1, 9::32, 0::32>>
    config_tag = flv_tag(9, 0, <<0x17, 0, 0::24, avcc::binary>>)
    key_tag = flv_tag(9, 100, <<0x17, 1, 0::24, 0, 0, 0, 4, 0x65, 1, 2, 3>>)
    inter_tag = flv_tag(9, 140, <<0x27, 1, 0::24, 0, 0, 0, 4, 0x41, 4, 5, 6>>)
    next_tag = flv_tag(9, 180, <<0x27, 1, 0::24, 0, 0, 0, 4, 0x41, 7, 8, 9>>)

    stream = flv_header <> config_tag <> key_tag <> inter_tag <> next_tag
    remuxer = FlvRemuxer.new()

    assert {:ok, events, _remuxer} = FlvRemuxer.feed(remuxer, stream)
    assert [{:init, "avc1.42001e", init_seg}, {:media, m1, true}, {:media, m2, false}] = events

    assert String.contains?(init_seg, "ftyp")
    assert String.contains?(init_seg, "moov")
    assert String.contains?(init_seg, "avcC")
    assert String.contains?(m1, "moof")
    assert String.contains?(m1, "mdat")
    assert String.contains?(m2, "moof")
  end

  test "returns :unsupported for non-FLV or non-H.264 stream" do
    assert {:error, :unsupported} = FlvRemuxer.feed(FlvRemuxer.new(), "RTSP/1.0 200 OK")

    flv_header = <<"FLV", 1, 1, 9::32, 0::32>>
    vp6_tag = flv_tag(9, 0, <<0x14, 0, 0::24, 1, 2, 3>>)
    assert {:error, :unsupported} = FlvRemuxer.feed(FlvRemuxer.new(), flv_header <> vp6_tag)
  end
end
