defmodule ReviveKbridge.Camera.FlvRemuxer do
  @moduledoc """
  Pure-Elixir HTTP-FLV (H.264/AVC) to fragmented MP4 (fMP4 / ISO BMFF) remuxer
  for native browser MSE `<video>` playback without spawning `ffmpeg`.
  """

  import Bitwise

  @max_tag 4 * 1024 * 1024
  @timescale 1000
  @default_duration 100
  @sync_flag 0x02000000
  @non_sync_flag 0x01010000
  @high_profiles MapSet.new([100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135])
  @matrix <<0x10000::32, 0::32, 0::32, 0::32, 0x10000::32, 0::32, 0::32, 0::32, 0x40000000::32>>

  defstruct buf: <<>>,
            header_done: false,
            avcc: nil,
            pending: nil,
            next_dts: nil,
            seq: 0

  def new, do: %__MODULE__{}

  @doc """
  Feeds a raw FLV chunk into the remuxer.
  Returns `{:ok, events, next_remuxer}` where events are
  `{:init, codec_string, bytes}` or `{:media, bytes, keyframe?}`,
  or `{:error, :unsupported | {:flv_error, reason}}`.
  """
  def feed(%__MODULE__{} = state, chunk) when is_binary(chunk) do
    buf = state.buf <> chunk

    with {:ok, tags, state} <- read_flv_tags(%{state | buf: buf}) do
      process_tags(tags, state, [])
    end
  end

  defp read_flv_tags(%{header_done: false, buf: buf} = state) do
    cond do
      byte_size(buf) < 9 ->
        {:ok, [], state}

      not match?(<<"FLV", _::binary>>, buf) ->
        {:error, :unsupported}

      true ->
        <<_sig::binary-size(5), offset::unsigned-big-32, _::binary>> = buf

        if offset < 9 or offset > 1024 do
          {:error, {:flv_error, "bad FLV header"}}
        else
          skip = offset + 4

          if byte_size(buf) < skip do
            {:ok, [], state}
          else
            rest = binary_part(buf, skip, byte_size(buf) - skip)
            read_tags_loop(rest, %{state | buf: rest, header_done: true}, [])
          end
        end
    end
  end

  defp read_flv_tags(%{header_done: true, buf: buf} = state) do
    read_tags_loop(buf, state, [])
  end

  defp read_tags_loop(buf, state, acc) when byte_size(buf) < 11 do
    {:ok, Enum.reverse(acc), %{state | buf: buf}}
  end

  defp read_tags_loop(
         <<flags::8, size::unsigned-big-24, ts_low::unsigned-big-24, ts_high::8,
           _stream_id::unsigned-big-24, rest::binary>> = buf,
         state,
         acc
       ) do
    cond do
      size > @max_tag ->
        {:error, {:flv_error, "FLV tag too large"}}

      byte_size(rest) < size + 4 ->
        {:ok, Enum.reverse(acc), %{state | buf: buf}}

      true ->
        <<body::binary-size(size), _prev_size::unsigned-big-32, tail::binary>> = rest
        kind = flags &&& 0x1F
        ts = ts_low ||| ts_high <<< 24
        read_tags_loop(tail, state, [{kind, ts, body} | acc])
    end
  end

  defp process_tags([], state, events), do: {:ok, Enum.reverse(events), state}

  defp process_tags([{9, ts, <<frame_codec::8, packet::8, cts::signed-big-24, payload::binary>>} | rest], state, events) do
    if (frame_codec &&& 0x80) != 0 or (frame_codec &&& 0x0F) != 7 do
      {:error, :unsupported}
    else
      case packet do
        0 ->
          case handle_config(payload, state, events) do
            {:ok, next_state, next_events} -> process_tags(rest, next_state, next_events)
            {:error, _} = err -> err
          end

        1 when state.avcc != nil and frame_codec >>> 4 != 5 ->
          key? = frame_codec >>> 4 == 1

          if state.pending == nil and state.next_dts == nil and not key? do
            process_tags(rest, state, events)
          else
            {next_state, next_events} = handle_frame({ts, cts, key?, payload}, state, events)
            process_tags(rest, next_state, next_events)
          end

        _ ->
          process_tags(rest, state, events)
      end
    end
  end

  defp process_tags([_other | rest], state, events), do: process_tags(rest, state, events)

  defp handle_config(avcc, %{avcc: avcc} = state, events), do: {:ok, state, events}

  defp handle_config(avcc, state, events) do
    with true <- byte_size(avcc) >= 8,
         <<1, p1, p2, p3, _, num_sps_byte, sps_len::unsigned-big-16, sps_rest::binary>> <- avcc,
         true <- (num_sps_byte &&& 0x1F) >= 1,
         true <- byte_size(sps_rest) >= sps_len,
         sps = binary_part(sps_rest, 0, sps_len),
         {:ok, {width, height}} <- sps_size(sps),
         true <- width in 16..8192 and height in 16..8192 do
      codec =
        "avc1." <> Base.encode16(<<p1, p2, p3>>, case: :lower)

      init_seg = init_segment(avcc, width, height)
      next_state = %{state | avcc: avcc, pending: nil, next_dts: nil}
      {:ok, next_state, [{:init, codec, init_seg} | events]}
    else
      false -> {:error, {:flv_error, "bad AVC configuration"}}
      {:error, _} = err -> err
      _ -> {:error, {:flv_error, "bad AVC configuration"}}
    end
  end

  defp handle_frame({ts_cur, _cts_cur, _key_cur, _data_cur} = frame, state, events) do
    case state.pending do
      nil ->
        {%{state | pending: frame}, events}

      {ts_prev, cts_prev, key_prev, data_prev} ->
        gap = ts_cur - ts_prev
        duration = if gap > 0 and gap <= 5000, do: gap, else: @default_duration
        dts = state.next_dts || 0
        seq = state.seq + 1
        seg = media_segment(seq, dts, duration, cts_prev, key_prev, data_prev)

        next_state = %{
          state
          | pending: frame,
            next_dts: dts + duration,
            seq: seq
        }

        {next_state, [{:media, seg, key_prev} | events]}
    end
  end

  # ---------------------------------------------------------------------------
  # ISO BMFF (fMP4) Box Builders
  # ---------------------------------------------------------------------------

  defp box(kind, payload) when is_binary(payload) do
    <<8 + byte_size(payload)::unsigned-big-32, kind::binary-size(4), payload::binary>>
  end

  defp full(kind, version, flags, payload) do
    box(kind, <<version::8, flags::unsigned-big-24, payload::binary>>)
  end

  defp init_segment(avcc, width, height) do
    zero = <<0::32>>

    avc1 =
      box(
        "avc1",
        <<0::48, 1::16, 0::128, width::16, height::16, 0x480000::32, 0x480000::32, 0::32, 1::16,
          0::256, 0x18::16, -1::signed-16>> <> box("avcC", avcc)
      )

    stbl =
      box(
        "stbl",
        full("stsd", 0, 0, <<1::32>> <> avc1) <>
          full("stts", 0, 0, zero) <>
          full("stsc", 0, 0, zero) <>
          full("stsz", 0, 0, zero <> zero) <>
          full("stco", 0, 0, zero)
      )

    minf =
      box(
        "minf",
        full("vmhd", 0, 1, <<0::64>>) <>
          box("dinf", full("dref", 0, 0, <<1::32>> <> full("url ", 0, 1, <<>>))) <>
          stbl
      )

    mdia =
      box(
        "mdia",
        full("mdhd", 0, 0, <<0::32, 0::32, @timescale::32, 0::32, 0x55C4::16, 0::16>>) <>
          full("hdlr", 0, 0, zero <> "vide" <> <<0::96>> <> "VideoHandler\0") <>
          minf
      )

    tkhd =
      full(
        "tkhd",
        0,
        3,
        <<0::32, 0::32, 1::32, 0::32, 0::32, 0::64, 0::16, 0::16, 0::16, 0::16>> <>
          @matrix <> <<width <<< 16::32, height <<< 16::32>>
      )

    mvhd =
      full(
        "mvhd",
        0,
        0,
        <<0::32, 0::32, @timescale::32, 0::32, 0x10000::32, 0x100::16, 0::80>> <>
          @matrix <> <<0::192, 2::32>>
      )

    mvex = box("mvex", full("trex", 0, 0, <<1::32, 1::32, 0::32, 0::32, 0::32>>))
    ftyp = box("ftyp", "isom" <> <<0x200::32>> <> "isomiso6avc1mp41")

    ftyp <> box("moov", mvhd <> box("trak", tkhd <> mdia) <> mvex)
  end

  defp media_segment(seq, dts, duration, cts, key?, data) do
    flags = if key?, do: @sync_flag, else: @non_sync_flag

    moof_with_offset = fn offset ->
      trun =
        full(
          "trun",
          1,
          0xF01,
          <<1::32, offset::signed-32, duration::32, byte_size(data)::32, flags::32, cts::signed-32>>
        )

      traf =
        box(
          "traf",
          full("tfhd", 0, 0x20000, <<1::32>>) <>
            full("tfdt", 1, 0, <<dts::unsigned-big-64>>) <>
            trun
        )

      box("moof", full("mfhd", 0, 0, <<seq::32>>) <> traf)
    end

    head_len = byte_size(moof_with_offset.(0))
    head = moof_with_offset.(head_len + 8)
    head <> box("mdat", data)
  end

  # ---------------------------------------------------------------------------
  # H.264 SPS Dimension Parser (ITU-T H.264 7.3.2.1.1)
  # ---------------------------------------------------------------------------

  @doc false
  def sps_size(<<_nal_hdr, rest::binary>>) do
    rbsp = :binary.replace(rest, <<0, 0, 3>>, <<0, 0>>, [:global])
    r = {rbsp, 0}

    {profile, r} = read_u(r, 8)
    {_constraints_level, r} = read_u(r, 16)
    {_sps_id, r} = read_ue(r)

    {chroma, r} =
      if MapSet.member?(@high_profiles, profile) do
        {c, r} = read_ue(r)

        r =
          if c == 3 do
            {_, r} = read_u(r, 1)
            r
          else
            r
          end

        {_, r} = read_ue(r)
        {_, r} = read_ue(r)
        {_, r} = read_u(r, 1)
        {scaling_present, r} = read_u(r, 1)

        r =
          if scaling_present == 1 do
            count = if c == 3, do: 12, else: 8
            skip_scaling_lists(r, 0, count)
          else
            r
          end

        {c, r}
      else
        {1, r}
      end

    {_log2_max_frame, r} = read_ue(r)
    {poc, r} = read_ue(r)

    r =
      case poc do
        0 ->
          {_, r} = read_ue(r)
          r

        1 ->
          {_, r} = read_u(r, 1)
          {_, r} = read_se(r)
          {_, r} = read_se(r)
          {num_ref, r} = read_ue(r)

          Enum.reduce(1..max(1, num_ref), r, fn idx, acc ->
            if num_ref == 0 and idx == 1 do
              acc
            else
              {_, next_r} = read_se(acc)
              next_r
            end
          end)

        _ ->
          r
      end

    {_max_num_ref_frames, r} = read_ue(r)
    {_gaps, r} = read_u(r, 1)
    {w_mbs_minus1, r} = read_ue(r)
    {h_units_minus1, r} = read_ue(r)
    {frame_mbs_only, r} = read_u(r, 1)

    r =
      if frame_mbs_only == 0 do
        {_, r} = read_u(r, 1)
        r
      else
        r
      end

    {_direct_8x8, r} = read_u(r, 1)

    width = (w_mbs_minus1 + 1) * 16
    height = (2 - frame_mbs_only) * (h_units_minus1 + 1) * 16

    {cropping, r} = read_u(r, 1)

    {width, height} =
      if cropping == 1 do
        {left, r} = read_ue(r)
        {right, r} = read_ue(r)
        {top, r} = read_ue(r)
        {bottom, _r} = read_ue(r)
        cx = if chroma in [0, 3], do: 1, else: 2
        cy = (2 - frame_mbs_only) * if(chroma == 1, do: 2, else: 1)
        {width - (left + right) * cx, height - (top + bottom) * cy}
      else
        {width, height}
      end

    {:ok, {width, height}}
  rescue
    e -> {:error, {:flv_error, Exception.message(e)}}
  catch
    {:flv_error, msg} -> {:error, {:flv_error, msg}}
  end

  def sps_size(_), do: {:error, {:flv_error, "empty SPS"}}

  defp skip_scaling_lists(r, idx, total) when idx >= total, do: r

  defp skip_scaling_lists(r, idx, total) do
    {present, r} = read_u(r, 1)

    r =
      if present == 1 do
        size = if idx < 6, do: 16, else: 64

        {_, _, next_r} =
          Enum.reduce(1..size, {8, 8, r}, fn _, {last, nxt, acc_r} ->
            if nxt != 0 do
              {delta, acc_r} = read_se(acc_r)
              next_val = rem(last + delta + 256, 256)
              last_val = if next_val != 0, do: next_val, else: last
              {last_val, next_val, acc_r}
            else
              {last, nxt, acc_r}
            end
          end)

        next_r
      else
        r
      end

    skip_scaling_lists(r, idx + 1, total)
  end

  defp read_u({data, pos}, 0), do: {0, {data, pos}}

  defp read_u({data, pos}, n) do
    {val, next_pos} =
      Enum.reduce(1..n, {0, pos}, fn _, {acc, p} ->
        byte_idx = p >>> 3

        byte =
          if byte_idx < byte_size(data) do
            :binary.at(data, byte_idx)
          else
            0
          end

        bit = byte >>> (7 - (p &&& 7)) &&& 1
        {acc <<< 1 ||| bit, p + 1}
      end)

    {val, {data, next_pos}}
  end

  defp read_ue(r), do: read_ue_zeros(r, 0)

  defp read_ue_zeros(_r, zeros) when zeros > 31, do: throw({:flv_error, "bad SPS"})

  defp read_ue_zeros(r, zeros) do
    {bit, r} = read_u(r, 1)

    if bit == 0 do
      read_ue_zeros(r, zeros + 1)
    else
      {suffix, r} = read_u(r, zeros)
      {(1 <<< zeros) - 1 + suffix, r}
    end
  end

  defp read_se(r) do
    {v, r} = read_ue(r)
    val = if (v &&& 1) == 1, do: div(v + 1, 2), else: -div(v, 2)
    {val, r}
  end
end
