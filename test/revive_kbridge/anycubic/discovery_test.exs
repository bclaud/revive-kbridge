defmodule ReviveKbridge.Anycubic.DiscoveryTest do
  use ExUnit.Case, async: true

  alias ReviveKbridge.Anycubic.Discovery

  test "builds SSDP M-SEARCH packet and validates LAN IPv4 addresses" do
    pkt = Discovery.search_packet("ac:3dprinter:")
    assert String.contains?(pkt, "ST: ac:3dprinter:")
    assert String.contains?(pkt, "239.255.255.250:1900")

    assert Discovery.lan_ipv4?({192, 168, 178, 94})
    assert Discovery.lan_ipv4?({10, 0, 0, 15})
    assert Discovery.lan_ipv4?({172, 16, 5, 2})
    assert Discovery.lan_ipv4?({100, 64, 0, 12})
    refute Discovery.lan_ipv4?({8, 8, 8, 8})
    refute Discovery.lan_ipv4?({239, 255, 255, 250})
  end

  test "recognizes empty Kobra X datagram and text markers" do
    assert Discovery.printer_reply?(<<>>)
    assert Discovery.printer_reply?("HTTP/1.1 200 OK\r\nST: ac:3dprinter:20030\r\n")
    assert Discovery.printer_reply?("LOCATION: http://192.168.1.50:18910/info")
    refute Discovery.printer_reply?("HTTP/1.1 200 OK\r\nSERVER: Synology-Router\r\n")
  end

  test "skips virtual/container interfaces and builds /24 subnet host list" do
    assert Discovery.skip_interface?("lo")
    assert Discovery.skip_interface?("docker0")
    assert Discovery.skip_interface?("br-12345")
    assert Discovery.skip_interface?("virbr0")
    assert Discovery.skip_interface?("tailscale0")
    refute Discovery.skip_interface?("enp4s0")
    refute Discovery.skip_interface?("wlan0")

    hosts = Discovery.subnet_hosts({192, 168, 178, 10})
    assert length(hosts) == 253
    assert {192, 168, 178, 1} in hosts
    assert {192, 168, 178, 254} in hosts
    refute {192, 168, 178, 10} in hosts
  end
end
