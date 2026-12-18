defmodule ReviveKbridge.Anycubic.Discovery do
  @moduledoc """
  LAN auto-discovery for Anycubic Kobra printers.

  Tries SSDP `M-SEARCH` on `239.255.255.250:1900` (`ST: ac:3dprinter:`, falling
  back to `ssdp:all`) bound per real LAN interface, then automatically falls back
  to a fast concurrent `/24` TCP `:18910` sweep so discovery works reliably
  behind stateful host firewalls (e.g. NixOS) that drop unicast UDP replies to
  multicast packets. Candidates are confirmed via `GET http://<ip>:18910/info`.
  """

  import Bitwise

  @ssdp_group {239, 255, 255, 250}
  @ssdp_port 1900
  @max_replies 64
  @max_candidates 4
  @skip_prefixes [
    "docker",
    "br-",
    "veth",
    "virbr",
    "podman",
    "cni",
    "tailscale",
    "wg",
    "tun",
    "tap",
    "zt"
  ]

  def search_packet(target) do
    "M-SEARCH * HTTP/1.1\r\n" <>
      "HOST: 239.255.255.250:1900\r\n" <>
      "MAN: \"ssdp:discover\"\r\n" <>
      "MX: 2\r\n" <>
      "ST: #{target}\r\n\r\n"
  end

  def lan_ipv4?({a, b, c, d})
      when a in 0..255 and b in 0..255 and c in 0..255 and d in 0..255 do
    cond do
      # Multicast / unspecified / broadcast
      a >= 224 or a == 0 or {a, b, c, d} == {255, 255, 255, 255} -> false
      # Loopback 127.0.0.0/8
      a == 127 -> true
      # RFC1918: 10/8, 172.16/12, 192.168/16
      a == 10 -> true
      a == 172 and b in 16..31 -> true
      a == 192 and b == 168 -> true
      # Link-local 169.254/16
      a == 169 and b == 254 -> true
      # CGNAT / Tailscale 100.64.0.0/10
      a == 100 and (b &&& 0xC0) == 64 -> true
      true -> false
    end
  end

  def lan_ipv4?(ip) when is_binary(ip) do
    case :inet.parse_ipv4_address(String.to_charlist(ip)) do
      {:ok, tuple} -> lan_ipv4?(tuple)
      _ -> false
    end
  end

  def lan_ipv4?(_), do: false

  def skip_interface?(name) do
    ifname = name |> to_string() |> String.downcase()
    ifname == "lo" or Enum.any?(@skip_prefixes, &String.starts_with?(ifname, &1))
  end

  def local_lan_ips do
    case :inet.getifaddrs() do
      {:ok, ifaddrs} ->
        ifaddrs
        |> Enum.flat_map(fn {name, opts} ->
          flags = Keyword.get(opts, :flags, [])

          if :up in flags and not skip_interface?(name) do
            opts
            |> Keyword.get_values(:addr)
            |> Enum.filter(fn
              {a, _b, _c, _d} = addr -> a != 127 and lan_ipv4?(addr)
              _ -> false
            end)
          else
            []
          end
        end)
        |> Enum.uniq()

      _ ->
        []
    end
  end

  def subnet_hosts({a, b, c, d}) do
    for host <- 1..254, host != d, do: {a, b, c, host}
  end

  def printer_reply?(<<>>), do: true

  def printer_reply?(reply) when is_binary(reply) do
    lower = String.downcase(reply)
    String.contains?(lower, "ac:3dprinter") or String.contains?(lower, ":18910/")
  end

  def printer_reply?(_), do: false

  def discover(opts \\ []) do
    ssdp_timeout = Keyword.get(opts, :ssdp_timeout_ms, 1_200)
    interfaces = Keyword.get_lazy(opts, :interfaces, &local_lan_ips/0)

    ssdp_candidates = discover_ssdp(ssdp_timeout, interfaces)

    candidates =
      if ssdp_candidates != [] do
        ssdp_candidates
      else
        scan_lan_subnets(ips: interfaces)
      end

    printers =
      candidates
      |> Enum.uniq()
      |> Task.async_stream(&probe_printer/1, max_concurrency: 4, timeout: 4_000, on_timeout: :kill_task)
      |> Enum.flat_map(fn
        {:ok, {:ok, info}} -> [info]
        _ -> []
      end)

    {:ok, printers}
  end

  def scan_lan_subnets(opts \\ []) do
    ips = opts |> Keyword.get_lazy(:ips, &local_lan_ips/0) |> Enum.take(2)
    port = Keyword.get(opts, :port, 18910)

    ips
    |> Enum.flat_map(&subnet_hosts/1)
    |> Enum.uniq()
    |> Task.async_stream(
      fn host ->
        case :gen_tcp.connect(host, port, [:binary, active: false], 350) do
          {:ok, sock} ->
            :gen_tcp.close(sock)
            to_string(:inet.ntoa(host))

          _ ->
            nil
        end
      end,
      max_concurrency: 64,
      timeout: 600,
      on_timeout: :kill_task
    )
    |> Enum.flat_map(fn
      {:ok, ip} when is_binary(ip) -> [ip]
      _ -> []
    end)
  end

  defp discover_ssdp(timeout_ms, interfaces) do
    case :gen_udp.open(0, [:binary, active: false, multicast_ttl: 2]) do
      {:ok, sock} ->
        try do
          case search_target(sock, "ac:3dprinter:", timeout_ms, interfaces) do
            [] -> search_target(sock, "ssdp:all", timeout_ms, interfaces)
            found -> found
          end
        after
          :gen_udp.close(sock)
        end

      {:error, _reason} ->
        []
    end
  end

  defp search_target(sock, target, timeout_ms, interfaces) do
    pkt = search_packet(target)
    send_msearch(sock, pkt, interfaces)
    Process.sleep(300)
    send_msearch(sock, pkt, interfaces)

    deadline = System.monotonic_time(:millisecond) + timeout_ms

    sock
    |> recv_candidates(deadline, MapSet.new(), 0)
    |> MapSet.to_list()
  end

  defp send_msearch(sock, pkt, []) do
    _ = :gen_udp.send(sock, @ssdp_group, @ssdp_port, pkt)
  end

  defp send_msearch(sock, pkt, interfaces) do
    Enum.each(interfaces, fn ip ->
      _ = :inet.setopts(sock, [{:multicast_if, ip}])
      _ = :gen_udp.send(sock, @ssdp_group, @ssdp_port, pkt)
    end)
  end

  defp recv_candidates(_sock, _deadline, seen, replies) when replies >= @max_replies do
    seen
  end

  defp recv_candidates(sock, deadline, seen, replies) do
    if MapSet.size(seen) >= @max_candidates do
      seen
    else
      left = deadline - System.monotonic_time(:millisecond)

      if left <= 0 do
        seen
      else
        case :gen_udp.recv(sock, 2048, left) do
          {:ok, {addr, _port, data}} ->
            seen =
              if lan_ipv4?(addr) and printer_reply?(data) do
                MapSet.put(seen, to_string(:inet.ntoa(addr)))
              else
                seen
              end

            recv_candidates(sock, deadline, seen, replies + 1)

          {:error, _} ->
            seen
        end
      end
    end
  end

  defp probe_printer(ip) do
    case Req.get("http://#{ip}:18910/info", receive_timeout: 3_000, connect_options: [timeout: 2_000]) do
      {:ok, %{status: 200, body: %{"token" => token} = body}} when is_binary(token) and token != "" ->
        {:ok,
         %{
           ip: ip,
           model: body["modelName"] || "Anycubic Kobra X",
           mode_id: to_string(body["modelId"] || "20030"),
           device_name: body["deviceName"] || body["modelName"] || "Anycubic Printer"
         }}

      _ ->
        {:error, :not_anycubic}
    end
  end
end
