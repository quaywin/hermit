defmodule Hermit.Vpn.Outbound.WireGuard do
  @behaviour Hermit.Vpn.Outbound
  require Logger

  @impl true
  def bootstrap(pair_id, storage_dir, config) do
    wg_name = "hermit_wg_#{pair_id}"
    config_path = Path.join(storage_dir, "wg0.conf")

    config_content =
      if File.exists?(config_path) do
        File.read!(config_path)
      else
        Map.get(config, :wg_config) || Map.get(config, "wg_config") || ""
      end

    endpoint_host =
      case Regex.run(~r/^\s*Endpoint\s*=\s*(\[[^\]]+\]|[^:\s]+)\s*:\s*\d+/mi, config_content) do
        [_, host] -> host
        _ -> nil
      end

    {endpoint_ip, config_content} =
      if endpoint_host != nil and not ip_address?(endpoint_host) do
        case resolve_host(endpoint_host) do
          {:ok, ip_str} ->
            resolved =
              Regex.replace(
                ~r/^\s*Endpoint\s*=\s*(\[[^\]]+\]|[^:\s]+)\s*:\s*(\d+)/mi,
                config_content,
                "Endpoint = #{ip_str}:\\2"
              )

            {ip_str, resolved}

          _ ->
            {nil, config_content}
        end
      else
        {endpoint_host, config_content}
      end

    cond do
      err = get_mock_error() ->
        {:error, err}

      mock?() ->
        Logger.info("Mock: Creating WireGuard tunnel #{wg_name} with storage #{storage_dir}")
        {:ok, "wg0"}

      endpoint_host != nil and endpoint_ip == nil ->
        {:error, "Temporary failure in name resolution: #{endpoint_host}"}

      true ->
        Logger.info("Creating local netns: #{wg_name}")

        # Parse Address, DNS, and MTU from the config file
        addresses = parse_addresses(config_content)
        dns_servers = parse_dns_servers(config_content, config)
        mtu = parse_mtu(config_content)

        block_ipv6 = Map.get(config, "block_ipv6") in [true, "true"]
        create_in_netns = Map.get(config, "create_in_netns") || Map.get(config, :create_in_netns)

        # Create unique interface names on the host (max 15 chars)
        unique_suffix =
          :crypto.hash(:md5, pair_id) |> Base.encode16(case: :lower) |> String.slice(0, 11)

        host_if_name = "wg_" <> unique_suffix

        # Create a stripped configuration for wg setconf
        stripped_content = strip_config(config_content)

        stripped_config_path = Path.join(storage_dir, "wg_stripped.conf")
        File.write!(stripped_config_path, stripped_content)

        # Build netns DNS directory configuration
        netns_dns_dir = "/etc/netns/#{wg_name}"

        # Execute network setup steps sequentially
        result =
          with {:ok, _info} <- Hermit.Vpn.Namespace.create_pair_namespace(pair_id),
               {:ok, _} <- add_wireguard_link(host_if_name, create_in_netns),
               {:ok, _} <- move_link_to_netns(host_if_name, wg_name, create_in_netns),
               {:ok, _} <-
                 run_cmd("ip", [
                   "netns",
                   "exec",
                   wg_name,
                   "ip",
                   "link",
                   "set",
                   "dev",
                   host_if_name,
                   "name",
                   "wg0"
                 ]),
               {:ok, _} <-
                 run_cmd("ip", [
                   "netns",
                   "exec",
                   wg_name,
                   "ip",
                   "link",
                   "set",
                   "mtu",
                   mtu,
                   "dev",
                   "wg0"
                 ]),
               {:addresses, :ok} <- {:addresses, add_addresses(wg_name, addresses)},
               {:ok, _} <-
                 run_cmd("timeout", [
                   "5",
                   "ip",
                   "netns",
                   "exec",
                   wg_name,
                   "wg",
                   "setconf",
                   "wg0",
                   stripped_config_path
                 ]),
               {:ok, _} <-
                 run_cmd("ip", ["netns", "exec", wg_name, "ip", "link", "set", "lo", "up"]),
               {:ok, _} <-
                 run_cmd("ip", [
                   "netns",
                   "exec",
                   wg_name,
                   "sysctl",
                   "-w",
                   "net.ipv4.ip_forward=1",
                   "net.ipv6.conf.all.forwarding=#{if block_ipv6, do: 0, else: 1}",
                   "net.ipv4.udp_rmem_min=8192",
                   "net.ipv4.udp_wmem_min=8192"
                 ]),
               {:ok, _} <-
                 run_cmd("ip", ["netns", "exec", wg_name, "ip", "link", "set", "wg0", "up"]),
               {:routes, :ok} <-
                 {:routes, setup_default_routes(wg_name, addresses, block_ipv6)},
               {:ok, _} <-
                 setup_wireguard_nftables(wg_name, block_ipv6, storage_dir) do
            # Setup network namespace specific DNS (guarantee isolated public fallback to prevent host resolv.conf inheritance)
            dns_to_write = if dns_servers != [], do: dns_servers, else: ["1.1.1.1", "8.8.8.8"]
            File.mkdir_p!(netns_dns_dir)
            dns_lines = dns_to_write |> Enum.map(&"nameserver #{&1}") |> Enum.join("\n")
            File.write!(Path.join(netns_dns_dir, "resolv.conf"), dns_lines)

            # Apply UDP GRO forwarding optimizations (gracefully)
            case run_cmd("ip", [
                   "netns",
                   "exec",
                   wg_name,
                   "ethtool",
                   "-K",
                   "wg0",
                   "rx-udp-gro-forwarding",
                   "on",
                   "rx-gro-list",
                   "off"
                 ]) do
              {:ok, _} ->
                Logger.info(
                  "Successfully enabled UDP GRO forwarding on wg0 in namespace #{wg_name}"
                )

              {:error, reason} ->
                Logger.warning(
                  "Could not enable UDP GRO forwarding on wg0 in namespace #{wg_name}: #{inspect(reason)}. Continuing without GRO optimization."
                )
            end

            apply_tcp_optimizations(wg_name)

            {:ok, "wg0"}
          else
            {:error, reason} ->
              {:error, reason}

            {:addresses, {:error, reason}} ->
              {:error, reason}
          end

        # Rollback/cleanup on error
        case result do
          {:ok, _} ->
            {:ok, "wg0"}

          {:error, reason} ->
            cleanup_temp_link(host_if_name, create_in_netns)

            Hermit.Vpn.Namespace.destroy_pair_namespace(pair_id)
            {:error, reason}
        end
    end
  end

  @impl true
  def cleanup(pair_id, _storage_dir) do
    wg_name = "hermit_wg_#{pair_id}"
    Logger.info("Stopping WireGuard netns: #{wg_name}")

    if mock?() do
      :ok
    else
      unique_suffix =
        :crypto.hash(:md5, pair_id) |> Base.encode16(case: :lower) |> String.slice(0, 11)

      host_if_name = "wg_" <> unique_suffix

      try do
        case System.cmd("ip", ["link", "show", host_if_name], stderr_to_stdout: true) do
          {_, 0} -> System.cmd("ip", ["link", "delete", host_if_name])
          _ -> :ok
        end
      rescue
        _ -> :ok
      end

      Hermit.Vpn.Namespace.destroy_pair_namespace(pair_id)
    end
  end

  @impl true
  def get_status(pair_id, _storage_dir) do
    wg_name = "hermit_wg_#{pair_id}"

    cond do
      err = get_mock_error() ->
        {:error, err}

      mock?() ->
        # For mock, check if directory exists
        storage_dir = Path.join(get_storage_base_path(), pair_id)

        if File.exists?(storage_dir) do
          :running
        else
          :stopped
        end

      true ->
        if netns_exists?(wg_name) do
          :running
        else
          :stopped
        end
    end
  end

  @impl true
  def get_metrics(pair_id, storage_dir) do
    wg_name = "hermit_wg_#{pair_id}"

    cond do
      err = get_mock_error() ->
        {:error, err}

      mock?() ->
        if File.exists?(storage_dir) do
          {:ok, %{bytes_received: 1024, bytes_sent: 2048}}
        else
          {:error, :not_found}
        end

      true ->
        # We need a process PID running inside the netns to read /proc/<pid>/net/dev.
        # We check possible PID files written by Inbound modules.
        pid =
          ["tailscale/tailscaled.pid", "3proxy.pid", "microsocks.pid", "tinyproxy.pid"]
          |> Enum.find_value(fn rel_path ->
            path = Path.join(storage_dir, rel_path)

            case File.read(path) do
              {:ok, content} ->
                cleaned = String.trim(content)

                if cleaned != "" and cleaned != "#{System.pid()}" do
                  cleaned
                else
                  nil
                end

              _ ->
                nil
            end
          end)

        metrics =
          if pid do
            with {:ok, content} <- File.read("/proc/#{pid}/net/dev"),
                 interfaces = parse_net_dev(content),
                 extracted = extract_metrics(interfaces) do
              {:ok, extracted}
            else
              _ -> :error
            end
          else
            :error
          end

        case metrics do
          {:ok, data} ->
            # Read wg port from the netns too
            wg_port = get_wg_listen_port(wg_name)
            {:ok, Map.put(data, :wg_port, wg_port)}

          :error ->
            # Fallback to system command (more expensive but always works on Linux with netns)
            # Try reading /proc/net/dev from netns first so we can parse tailscale0 if present
            case System.cmd("ip", ["netns", "exec", wg_name, "cat", "/proc/net/dev"],
                   stderr_to_stdout: true
                 ) do
              {output, 0} ->
                interfaces = parse_net_dev(output)
                data = extract_metrics(interfaces)
                wg_port = get_wg_listen_port(wg_name)
                {:ok, Map.put(data, :wg_port, wg_port)}

              _ ->
                # Last resort fallback to wg show transfer
                case System.cmd("ip", ["netns", "exec", wg_name, "wg", "show", "wg0", "transfer"],
                       stderr_to_stdout: true
                     ) do
                  {output, 0} ->
                    data = parse_wg_transfer(output)
                    wg_port = get_wg_listen_port(wg_name)
                    {:ok, Map.put(data, :wg_port, wg_port)}

                  _ ->
                    :error
                end
            end
        end
    end
  end

  # --- Internal Helpers ---

  defp parse_net_dev(content) when is_binary(content) do
    content
    |> String.split("\n")
    |> Enum.reduce(%{}, fn line, acc ->
      line = String.trim(line)

      if String.contains?(line, ":") do
        [iface, stats_str] = String.split(line, ":", parts: 2)
        iface = String.trim(iface)

        case String.split(stats_str, " ", trim: true) do
          [rx_bytes, _, _, _, _, _, _, _, tx_bytes | _] ->
            case {Integer.parse(rx_bytes), Integer.parse(tx_bytes)} do
              {{rx, ""}, {tx, ""}} ->
                Map.put(acc, iface, %{rx: rx, tx: tx})

              _ ->
                acc
            end

          _ ->
            acc
        end
      else
        acc
      end
    end)
  end

  defp parse_net_dev(_), do: %{}

  defp extract_metrics(interfaces) when is_map(interfaces) do
    # For WireGuard outbound, wg0 is the actual tunnel interface to the internet.
    # It accounts for all outbound traffic (Tailscale exit node, Smart DNS SNI Proxy, and SOCKS5 proxy).
    case Map.get(interfaces, "wg0") do
      %{rx: rx, tx: tx} ->
        %{bytes_received: rx, bytes_sent: tx}

      nil ->
        tailscale_iface =
          Enum.find(Map.keys(interfaces), fn name ->
            String.starts_with?(name, "tailscale")
          end)

        if tailscale_iface do
          stats = Map.get(interfaces, tailscale_iface)
          # For tailscale inbound interface:
          # Bytes Received (Download) = Tx (sent to client)
          # Bytes Sent (Upload) = Rx (received from client)
          %{bytes_received: stats.tx, bytes_sent: stats.rx}
        else
          %{bytes_received: 0, bytes_sent: 0}
        end
    end
  end

  defp parse_wg_transfer(output) when is_binary(output) do
    case String.split(output) do
      [_interface, rx, tx | _] ->
        {rx_int, ""} = Integer.parse(rx)
        {tx_int, ""} = Integer.parse(tx)
        %{bytes_received: rx_int, bytes_sent: tx_int}

      _ ->
        %{bytes_received: 0, bytes_sent: 0}
    end
  rescue
    _ -> %{bytes_received: 0, bytes_sent: 0}
  end

  defp parse_wg_transfer(_), do: %{bytes_received: 0, bytes_sent: 0}

  defp get_wg_listen_port(wg_name) do
    cache_key = {:wg_listen_port, wg_name}
    now = System.monotonic_time(:second)

    case Process.get(cache_key) do
      port when is_integer(port) ->
        port

      {:missing, checked_at} when now - checked_at < 60 ->
        nil

      _ ->
        case fetch_wg_listen_port(wg_name) do
          port when is_integer(port) ->
            Process.put(cache_key, port)
            port

          nil ->
            Process.put(cache_key, {:missing, now})
            nil
        end
    end
  end

  defp fetch_wg_listen_port(wg_name) do
    case System.cmd("ip", ["netns", "exec", wg_name, "wg", "show", "wg0", "listen-port"],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        case Integer.parse(String.trim(output)) do
          {port, ""} -> port
          _ -> nil
        end

      _ ->
        nil
    end
  end

  def strip_config(config_content) when is_binary(config_content) do
    config_content
    |> String.split("\n")
    |> Enum.reject(fn line ->
      trimmed = String.trim(line) |> String.downcase()

      String.starts_with?(trimmed, "address") or
        String.starts_with?(trimmed, "dns") or
        String.starts_with?(trimmed, "mtu") or
        String.starts_with?(trimmed, "listenport")
    end)
    |> Enum.join("\n")
  end

  @doc false
  def build_nftables_script(block_ipv6) do
    ipv6_rule =
      if block_ipv6 do
        "add rule inet hermit_ns forward meta nfproto ipv6 reject with icmpv6 type port-unreachable\n"
      else
        ""
      end

    """
    add table inet hermit_ns
    flush table inet hermit_ns
    add chain inet hermit_ns forward { type filter hook forward priority filter ; }
    add chain inet hermit_ns postrouting { type nat hook postrouting priority srcnat ; }
    add rule inet hermit_ns forward tcp flags syn tcp option maxseg size set rt mtu
    #{ipv6_rule}add rule inet hermit_ns forward accept
    add rule inet hermit_ns postrouting oifname wg0 masquerade
    """
  end

  defp setup_wireguard_nftables(wg_name, block_ipv6, storage_dir) do
    script = build_nftables_script(block_ipv6)

    nft_path = Path.join(storage_dir, "nftables.conf")

    try do
      File.write!(nft_path, script)

      case run_cmd("ip", ["netns", "exec", wg_name, "nft", "-f", nft_path]) do
        {:ok, out} ->
          {:ok, out}

        {:error, _} ->
          fallback_wireguard_nftables(wg_name, block_ipv6)
      end
    rescue
      _ ->
        fallback_wireguard_nftables(wg_name, block_ipv6)
    end
  end

  defp fallback_wireguard_nftables(wg_name, block_ipv6) do
    with {:ok, _} <-
           run_cmd("ip", ["netns", "exec", wg_name, "nft", "add", "table", "inet", "hermit_ns"]),
         {:ok, _} <-
           run_cmd("ip", [
             "netns",
             "exec",
             wg_name,
             "nft",
             "add",
             "chain",
             "inet",
             "hermit_ns",
             "forward",
             "{ type filter hook forward priority filter ; }"
           ]),
         {:ok, _} <-
           run_cmd("ip", [
             "netns",
             "exec",
             wg_name,
             "nft",
             "add",
             "chain",
             "inet",
             "hermit_ns",
             "postrouting",
             "{ type nat hook postrouting priority srcnat ; }"
           ]),
         {:ok, _} <-
           run_cmd("ip", [
             "netns",
             "exec",
             wg_name,
             "nft",
             "add",
             "rule",
             "inet",
             "hermit_ns",
             "forward",
             "tcp",
             "flags",
             "syn",
             "tcp",
             "option",
             "maxseg",
             "size",
             "set",
             "rt",
             "mtu"
           ]),
         {:ok, _} <-
           (if block_ipv6 do
              run_cmd("ip", [
                "netns",
                "exec",
                wg_name,
                "nft",
                "add",
                "rule",
                "inet",
                "hermit_ns",
                "forward",
                "meta",
                "nfproto",
                "ipv6",
                "reject",
                "with",
                "icmpv6",
                "type",
                "port-unreachable"
              ])
            else
              {:ok, :skipped}
            end),
         {:ok, _} <-
           run_cmd("ip", [
             "netns",
             "exec",
             wg_name,
             "nft",
             "add",
             "rule",
             "inet",
             "hermit_ns",
             "forward",
             "accept"
           ]) do
      run_cmd("ip", [
        "netns",
        "exec",
        wg_name,
        "nft",
        "add",
        "rule",
        "inet",
        "hermit_ns",
        "postrouting",
        "oifname",
        "wg0",
        "masquerade"
      ])
    end
  end

  defp apply_tcp_optimizations(wg_name) do
    _ =
      System.cmd(
        "ip",
        [
          "netns",
          "exec",
          wg_name,
          "sysctl",
          "-w",
          "net.ipv4.tcp_slow_start_after_idle=0",
          "net.ipv4.tcp_mtu_probing=1"
        ],
        stderr_to_stdout: true
      )

    _ =
      System.cmd(
        "ip",
        [
          "netns",
          "exec",
          wg_name,
          "sysctl",
          "-w",
          "net.ipv4.tcp_congestion_control=bbr"
        ],
        stderr_to_stdout: true
      )

    :ok
  rescue
    _ -> :ok
  end

  defp add_wireguard_link(host_if_name, nil) do
    run_cmd("ip", ["link", "add", host_if_name, "type", "wireguard"])
  end

  defp add_wireguard_link(host_if_name, source_ns) when is_binary(source_ns) do
    run_cmd("ip", [
      "netns",
      "exec",
      source_ns,
      "ip",
      "link",
      "add",
      host_if_name,
      "type",
      "wireguard"
    ])
  end

  defp move_link_to_netns(host_if_name, wg_name, nil) do
    run_cmd("ip", ["link", "set", host_if_name, "netns", wg_name])
  end

  defp move_link_to_netns(host_if_name, wg_name, source_ns) when is_binary(source_ns) do
    run_cmd("ip", [
      "netns",
      "exec",
      source_ns,
      "ip",
      "link",
      "set",
      host_if_name,
      "netns",
      wg_name
    ])
  end

  defp cleanup_temp_link(host_if_name, nil) do
    case System.cmd("ip", ["link", "show", host_if_name], stderr_to_stdout: true) do
      {_, 0} -> System.cmd("ip", ["link", "delete", host_if_name])
      _ -> :ok
    end
  end

  defp cleanup_temp_link(host_if_name, source_ns) when is_binary(source_ns) do
    case System.cmd("ip", ["netns", "exec", source_ns, "ip", "link", "show", host_if_name],
           stderr_to_stdout: true
         ) do
      {_, 0} ->
        System.cmd("ip", ["netns", "exec", source_ns, "ip", "link", "delete", host_if_name])

      _ ->
        :ok
    end
  end

  defp run_cmd(cmd, args) do
    flat_args = List.flatten(args)
    Logger.debug("Running: #{cmd} #{Enum.join(flat_args, " ")}")

    case System.cmd(cmd, flat_args, stderr_to_stdout: true) do
      {output, 0} ->
        {:ok, String.trim(output)}

      {output, code} ->
        Logger.error(
          "Command failed: #{cmd} #{Enum.join(flat_args, " ")} (exit code #{code}): #{output}"
        )

        {:error, {code, String.trim(output)}}
    end
  end

  defp add_addresses(wg_name, addresses) do
    Enum.reduce_while(addresses, :ok, fn addr, :ok ->
      case run_cmd("ip", ["netns", "exec", wg_name, "ip", "address", "add", addr, "dev", "wg0"]) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp netns_exists?(ns_name) do
    case System.cmd("ip", ["netns", "list"], stderr_to_stdout: true) do
      {output, 0} ->
        output
        |> String.split("\n")
        |> Enum.any?(fn line ->
          String.starts_with?(line, ns_name)
        end)

      _ ->
        false
    end
  end

  defp resolve_host(host) do
    clean_host =
      host
      |> String.trim_leading("[")
      |> String.trim_trailing("]")

    charlist_host = String.to_charlist(clean_host)

    case :inet.getaddr(charlist_host, :inet) do
      {:ok, ip_tuple} ->
        {:ok, ip_tuple_to_string(ip_tuple)}

      _ ->
        case :inet.getaddr(charlist_host, :inet6) do
          {:ok, ip_tuple} -> {:ok, ip_tuple_to_string(ip_tuple)}
          error -> error
        end
    end
  end

  defp ip_tuple_to_string(ip_tuple) when tuple_size(ip_tuple) == 8 do
    ip_str = ip_tuple |> :inet.ntoa() |> List.to_string()
    "[#{ip_str}]"
  end

  defp ip_tuple_to_string(ip_tuple) do
    ip_tuple |> :inet.ntoa() |> List.to_string()
  end

  defp ip_address?(host) do
    clean_host =
      host
      |> String.trim_leading("[")
      |> String.trim_trailing("]")
      |> String.to_charlist()

    case :inet.parse_address(clean_host) do
      {:ok, _} -> true
      _ -> false
    end
  end

  @doc """
  Parses all IPv4 and IPv6 addresses defined in `Address` lines of a WireGuard config.
  Handles multiple addresses separated by commas (with or without spaces) and multiple Address lines.
  """
  def parse_addresses(config_content) when is_binary(config_content) do
    Regex.scan(~r/^\s*Address\s*=\s*([^#\n\r]+)/mi, config_content)
    |> Enum.flat_map(fn [_, addrs] -> String.split(addrs, ",") end)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  @doc """
  Parses DNS servers defined in `DNS` lines of a WireGuard config or falls back to Tailscale DNS.
  """
  def parse_dns_servers(config_content, config \\ %{}) when is_binary(config_content) do
    use_tailscale_dns =
      Map.get(config, "use_tailscale_dns") == true or
        Map.get(config, "use_tailscale_dns") == "true" or
        Map.get(config, :use_tailscale_dns) == true

    cond do
      use_tailscale_dns ->
        ["100.100.100.100"]

      true ->
        Regex.scan(~r/^\s*DNS\s*=\s*([^#\n\r]+)/mi, config_content)
        |> Enum.flat_map(fn [_, dns] -> String.split(dns, ",") end)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
    end
  end

  @doc """
  Parses MTU value defined in a WireGuard config, defaulting to 1360.
  """
  def parse_mtu(config_content) when is_binary(config_content) do
    case Regex.run(~r/^\s*MTU\s*=\s*(\d+)/mi, config_content) do
      [_, mtu_val] -> mtu_val
      _ -> "1360"
    end
  end

  defp setup_default_routes(wg_name, addresses, block_ipv6) do
    has_ipv4? = Enum.any?(addresses, &(not String.contains?(&1, ":"))) or addresses == []
    has_ipv6? = Enum.any?(addresses, &String.contains?(&1, ":"))

    with :ok <-
           (if has_ipv4? do
              case run_cmd("ip", [
                     "netns",
                     "exec",
                     wg_name,
                     "ip",
                     "route",
                     "add",
                     "default",
                     "dev",
                     "wg0"
                   ]) do
                {:ok, _} ->
                  :ok

                {:error, {code, output}} ->
                  if is_binary(output) and String.contains?(output, "File exists"),
                    do: :ok,
                    else: {:error, {code, output}}
              end
            else
              :ok
            end),
         :ok <-
           (if has_ipv6? and not block_ipv6 do
              case run_cmd("ip", [
                     "netns",
                     "exec",
                     wg_name,
                     "ip",
                     "-6",
                     "route",
                     "add",
                     "default",
                     "dev",
                     "wg0"
                   ]) do
                {:ok, _} ->
                  :ok

                {:error, {code, output}} ->
                  if is_binary(output) and String.contains?(output, "File exists"),
                    do: :ok,
                    else: {:error, {code, output}}
              end
            else
              :ok
            end) do
      :ok
    end
  end

  defp mock? do
    config = Application.get_env(:hermit, :docker, [])
    Keyword.get(config, :mock, false)
  end

  defp get_mock_error do
    config = Application.get_env(:hermit, :docker, [])
    Keyword.get(config, :mock_error)
  end

  defp get_storage_base_path do
    config = Application.get_env(:hermit, :storage, [])
    Keyword.get(config, :base_path, "/app/storage")
  end
end
