defmodule ReviveKbridge.Anycubic.MqttCodec do
  @moduledoc """
  Minimal pure-Elixir MQTT 3.1.1 binary packet encoder and stream decoder.
  """

  import Bitwise

  @doc """
  Encodes an MQTT 3.1.1 CONNECT packet with clean session, username, and password.
  """
  def encode_connect(client_id, username, password, keepalive \\ 60) do
    proto = <<0, 4, "MQTT", 4>>
    flags = 0xC2
    ka = <<keepalive::unsigned-big-16>>

    payload =
      encode_str(client_id) <>
        encode_str(username) <>
        encode_str(password)

    body = proto <> <<flags>> <> ka <> payload
    <<0x10>> <> encode_remaining_length(byte_size(body)) <> body
  end

  @doc """
  Encodes an MQTT 3.1.1 SUBSCRIBE packet (QoS 0).
  """
  def encode_subscribe(packet_id, topic) do
    body = <<packet_id::unsigned-big-16>> <> encode_str(topic) <> <<0x00>>
    <<0x82>> <> encode_remaining_length(byte_size(body)) <> body
  end

  @doc """
  Encodes an MQTT 3.1.1 PUBLISH packet (QoS 0).
  """
  def encode_publish(topic, payload) when is_binary(topic) and is_binary(payload) do
    body = encode_str(topic) <> payload
    <<0x30>> <> encode_remaining_length(byte_size(body)) <> body
  end

  @doc """
  Encodes an MQTT 3.1.1 PINGREQ packet.
  """
  def encode_pingreq, do: <<0xC0, 0x00>>

  @doc """
  Decodes as many complete MQTT packets as available from `buffer`, returning
  `{packets, remaining_buffer}`.
  """
  def decode_packets(buffer), do: do_decode(buffer, [])

  defp do_decode(<<>>, acc), do: {Enum.reverse(acc), <<>>}

  defp do_decode(<<header, rest::binary>> = buf, acc) do
    case decode_remaining_length(rest) do
      {:ok, rem_len, after_len} when byte_size(after_len) >= rem_len ->
        <<body::binary-size(rem_len), tail::binary>> = after_len
        packet = parse_packet(header, body)
        do_decode(tail, [packet | acc])

      _ ->
        {Enum.reverse(acc), buf}
    end
  end

  defp parse_packet(0x20, <<_flags, rc, _::binary>>) do
    {:connack, rc}
  end

  defp parse_packet(0x90, <<packet_id::unsigned-big-16, codes::binary>>) do
    {:suback, packet_id, :binary.bin_to_list(codes)}
  end

  defp parse_packet(0xD0, _body), do: :pingresp

  defp parse_packet(header, body) when (header &&& 0xF0) == 0x30 do
    qos = header >>> 1 &&& 0x03

    case body do
      <<tlen::unsigned-big-16, topic::binary-size(tlen), rest::binary>> ->
        {packet_id, payload} =
          if qos > 0 and byte_size(rest) >= 2 do
            <<pid::unsigned-big-16, pl::binary>> = rest
            {pid, pl}
          else
            {nil, rest}
          end

        {:publish, topic, payload, qos, packet_id}

      _ ->
        {:unknown, header, body}
    end
  end

  defp parse_packet(header, body), do: {:unknown, header, body}

  defp encode_str(s) do
    b = to_string(s)
    <<byte_size(b)::unsigned-big-16, b::binary>>
  end

  defp encode_remaining_length(n) when n < 128, do: <<n>>

  defp encode_remaining_length(n) do
    d = rem(n, 128) ||| 0x80
    <<d>> <> encode_remaining_length(div(n, 128))
  end

  defp decode_remaining_length(bin), do: do_decode_len(bin, 0, 1, 0)

  defp do_decode_len(_bin, _acc, _mult, count) when count >= 4, do: :incomplete
  defp do_decode_len(<<>>, _acc, _mult, _count), do: :incomplete

  defp do_decode_len(<<byte, rest::binary>>, acc, mult, count) do
    val = acc + (byte &&& 0x7F) * mult

    if (byte &&& 0x80) == 0 do
      {:ok, val, rest}
    else
      do_decode_len(rest, val, mult * 128, count + 1)
    end
  end
end
