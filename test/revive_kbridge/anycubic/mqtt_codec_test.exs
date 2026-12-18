defmodule ReviveKbridge.Anycubic.MqttCodecTest do
  use ExUnit.Case, async: true

  alias ReviveKbridge.Anycubic.MqttCodec

  test "encodes CONNECT, SUBSCRIBE, PUBLISH, and PINGREQ packets" do
    conn = MqttCodec.encode_connect("kx_1", "user123", "pass456", 60)
    assert <<0x10, _rest::binary>> = conn
    assert String.contains?(conn, "MQTT")
    assert String.contains?(conn, "user123")

    sub = MqttCodec.encode_subscribe(7, "anycubic/+/+")
    assert <<0x82, _rem, 0, 7, _rest::binary>> = sub

    pub = MqttCodec.encode_publish("topic/a", ~s({"ok":true}))
    assert {[ {:publish, "topic/a", ~s({"ok":true}), 0, nil} ], <<>>} = MqttCodec.decode_packets(pub)

    assert MqttCodec.encode_pingreq() == <<0xC0, 0x00>>
  end

  test "decodes fragmented and multi-packet stream including QoS 1 PUBLISH and CONNACK" do
    connack = <<0x20, 0x02, 0x00, 0x00>>
    topic = "anycubic/report"
    payload = ~s({"state":"done"})
    qos1_body = <<byte_size(topic)::16, topic::binary, 42::16, payload::binary>>
    qos1_pkt = <<0x32, byte_size(qos1_body), qos1_body::binary>>
    pingresp = <<0xD0, 0x00>>

    full = connack <> qos1_pkt <> pingresp
    <<part1::binary-size(10), part2::binary>> = full

    {pkts1, rest1} = MqttCodec.decode_packets(part1)
    assert pkts1 == [{:connack, 0}]
    assert byte_size(rest1) > 0

    {pkts2, rest2} = MqttCodec.decode_packets(rest1 <> part2)
    assert pkts2 == [{:publish, topic, payload, 1, 42}, :pingresp]
    assert rest2 == <<>>
  end
end
