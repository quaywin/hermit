defmodule Hermit.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application
  require Logger

  @impl true
  def start(_type, _args) do
    enable_host_ip_forwarding()
    clean_stale_netns()

    run_migrations()

    dns_supervisor = %{
      id: Hermit.Dns.Supervisor,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [
           [
             {Task.Supervisor, name: Hermit.Dns.TaskSupervisor},
             {Finch,
              name: Hermit.Dns.Finch,
              pools: %{
                default: [protocols: [:http2], count: 2, http2: [ping_interval: 25_000]]
              }},
             {Finch,
              name: Hermit.Dns.FinchHttp1,
              pools: %{
                default: [protocols: [:http1], size: 32, count: 2]
              }},
             {Hermit.Dns.Cache, []},
             {Hermit.Dns.Telemetry, []},
             {Hermit.Vpn.DnsDeviceResolver, []}
           ],
           [strategy: :one_for_one, name: Hermit.Dns.Supervisor]
         ]}
    }

    vpn_supervisor = %{
      id: Hermit.Vpn.Supervisor,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [
           [
             {Registry, keys: :unique, name: Hermit.Vpn.Registry},
             {Hermit.Vpn.SubnetPool, []},
             {Hermit.Vpn.PortAllocator, []},
             {Hermit.Vpn.Outbound.WarpBridge, []},
             {Hermit.Vpn.DynamicSupervisor, []},
             {Hermit.Vpn.DnsSupervisor, []},
             {Hermit.Vpn.FirewallGuard, []},
             {Task.Supervisor, name: Hermit.Vpn.SniProxy.TaskSupervisor},
             {Hermit.Vpn.SniProxy.Server, []}
           ],
           [strategy: :rest_for_one, name: Hermit.Vpn.Supervisor]
         ]}
    }

    children = [
      Hermit.Repo,
      {Phoenix.PubSub, name: Hermit.PubSub},
      {Task.Supervisor, name: Hermit.BootTaskSupervisor},
      dns_supervisor,
      vpn_supervisor,
      {Hermit.Updater, []},
      HermitWeb.Endpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Hermit.Supervisor]

    case Supervisor.start_link(children, opts) do
      {:ok, pid} ->
        Hermit.Dns.Telemetry.restore_metrics()
        seed_default_local_profile()
        Hermit.Vpn.SniProxy.sync_all_routes()
        boot_vpn_pairs()
        boot_dns_nodes()
        {:ok, pid}

      other ->
        other
    end
  end

  defp run_migrations do
    path = Application.app_dir(:hermit, "priv/repo/migrations")

    case Ecto.Migrator.with_repo(Hermit.Repo, &Ecto.Migrator.run(&1, path, :up, all: true)) do
      {:ok, _, _} ->
        :ok

      {:error, reason} ->
        Logger.error("Failed to run SQLite migrations on startup: #{inspect(reason)}")
    end
  rescue
    e ->
      Logger.error("Failed to run SQLite migrations on startup: #{inspect(e)}")
  end

  defp seed_default_local_profile do
    case Hermit.Repo.get_by(Hermit.Vpn.OutboundProfile, type: "local") do
      nil ->
        %Hermit.Vpn.OutboundProfile{}
        |> Hermit.Vpn.OutboundProfile.changeset(%{
          name: "Host Local Network",
          type: "local",
          config: %{}
        })
        |> Hermit.Repo.insert()

      _ ->
        :ok
    end
  rescue
    e ->
      Logger.warning("Failed to seed default local outbound profile: #{inspect(e)}")
  end

  defp boot_dns_nodes do
    if Application.get_env(:hermit, :boot_persisted_pairs, true) do
      Task.Supervisor.start_child(Hermit.BootTaskSupervisor, fn ->
        try do
          endpoints = Hermit.Repo.all(Hermit.Vpn.DnsEndpoint)

          Enum.each(endpoints, fn endpoint ->
            if endpoint.enabled and not is_nil(endpoint.inbound_profile_id) do
              case Hermit.Vpn.DnsSupervisor.start_dns(endpoint.id, endpoint.inbound_profile_id) do
                {:ok, _} ->
                  :ok

                error ->
                  Logger.warning(
                    "Failed to boot DNS endpoint #{endpoint.id} on startup: #{inspect(error)}"
                  )

                  try do
                    endpoint
                    |> Ecto.Changeset.change(%{enabled: false})
                    |> Hermit.Repo.update()
                  rescue
                    _ -> :ok
                  end
              end

              # Stagger startup of multiple pairs by 500ms to avoid CPU spike and API throttling
              Process.sleep(500)
            end
          end)
        rescue
          e ->
            Logger.error("Error booting persisted DNS endpoints: #{inspect(e)}")
        end
      end)
    else
      :ok
    end
  end

  defp boot_vpn_pairs do
    if Application.get_env(:hermit, :boot_persisted_pairs, true) do
      Task.Supervisor.start_child(Hermit.BootTaskSupervisor, fn ->
        try do
          pairs = Hermit.Repo.all(Hermit.Vpn.VpnPair)

          Enum.each(pairs, fn pair ->
            if pair.status != "stopped" do
              case Hermit.Vpn.DynamicSupervisor.start_pair(%{
                     id: pair.pair_id,
                     inbound_profile_id: pair.inbound_profile_id,
                     outbound_profile_id: pair.outbound_profile_id
                   }) do
                {:ok, _pid} ->
                  :ok

                error ->
                  Logger.warning(
                    "Failed to boot VPN pair #{pair.pair_id} on startup: #{inspect(error)}"
                  )

                  try do
                    pair
                    |> Ecto.Changeset.change(%{status: "error"})
                    |> Hermit.Repo.update()
                  rescue
                    _ -> :ok
                  end
              end

              # Stagger startup of multiple pairs by 500ms to avoid CPU spike and API throttling
              Process.sleep(500)
            end
          end)

          # Re-sync SNI Proxy routes once persisted VPN pairs have started
          Hermit.Vpn.SniProxy.sync_all_routes()
        rescue
          e ->
            Logger.error("Error booting persisted VPN pairs: #{inspect(e)}")
        end
      end)
    else
      :ok
    end
  end

  # Tell the endpoint to update the configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    HermitWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  defp enable_host_ip_forwarding do
    if :os.type() == {:unix, :linux} and not mock?() do
      Logger.info("Ensuring IP forwarding is enabled on the host...")

      try do
        System.cmd("sysctl", ["-w", "net.ipv4.ip_forward=1"])
        preserve_ipv6_default_ra()
        System.cmd("sysctl", ["-w", "net.ipv6.conf.all.forwarding=1"], stderr_to_stdout: true)
        optimize_host_networking()

        # Setup host network rules using nftables (fallback to iptables only if nftables fails)
        case setup_nftables_host() do
          :ok ->
            :ok

          _ ->
            setup_iptables_host(true)
        end
      rescue
        e ->
          Logger.warning(
            "Failed to enable host IP forwarding (ensure container has privileged/host permissions): #{inspect(e)}"
          )
      end
    end
  end

  defp sni_host_redirect_enabled? do
    System.get_env("SNI_PROXY_HOST_REDIRECT") == "true"
  end

  defp setup_nftables_host do
    http_port = Hermit.Vpn.SniProxy.Server.http_port()
    https_port = Hermit.Vpn.SniProxy.Server.https_port()

    redirect_rules =
      if sni_host_redirect_enabled?() do
        """
        add rule inet hermit_host prerouting ip daddr 100.64.0.0/10 tcp dport 80 redirect to :#{http_port}
        add rule inet hermit_host prerouting ip daddr 100.64.0.0/10 tcp dport 443 redirect to :#{https_port}
        """
      else
        ""
      end

    try do
      script = """
      add table inet hermit_host
      flush table inet hermit_host
      add chain inet hermit_host prerouting { type nat hook prerouting priority dstnat ; }
      add chain inet hermit_host input { type filter hook input priority filter ; }
      add chain inet hermit_host forward { type filter hook forward priority filter ; }
      add chain inet hermit_host postrouting { type nat hook postrouting priority srcnat ; }
      #{redirect_rules}
      add rule inet hermit_host input iifname "dns_h*" accept
      add rule inet hermit_host input iifname "loc*" accept
      add rule inet hermit_host input iifname "vh*" accept
      add rule inet hermit_host forward iifname { "dns_h*", "loc*", "vh*" } ip saddr 100.64.0.0/10 accept
      add rule inet hermit_host forward oifname { "dns_h*", "loc*", "vh*" } ip daddr 100.64.0.0/10 accept
      add rule inet hermit_host forward tcp flags syn tcp option maxseg size set rt mtu
      add rule inet hermit_host postrouting iifname { "dns_h*", "loc*", "vh*" } ip saddr 100.64.0.0/10 masquerade
      """

      tmp_path =
        Path.join(
          System.tmp_dir!(),
          "hermit_host_#{System.unique_integer([:positive])}.conf"
        )

      try do
        File.write!(tmp_path, script)

        case System.cmd("nft", ["-f", tmp_path], stderr_to_stdout: true) do
          {_, 0} ->
            :ok

          {error_output, code} ->
            Logger.warning(
              "nft -f batch failed (#{code}), falling back to sequential: #{error_output}"
            )

            fallback_nftables_host()
        end
      after
        File.rm(tmp_path)
      end
    rescue
      e ->
        Logger.warning("Failed to setup nftables host rules: #{inspect(e)}")
        {:error, e}
    end
  end

  defp fallback_nftables_host do
    http_port = Hermit.Vpn.SniProxy.Server.http_port()
    https_port = Hermit.Vpn.SniProxy.Server.https_port()

    with {:ok, _} <- run_nft(["add", "table", "inet", "hermit_host"]),
         {:ok, _} <- run_nft(["flush", "table", "inet", "hermit_host"]),
         {:ok, _} <-
           run_nft([
             "add",
             "chain",
             "inet",
             "hermit_host",
             "prerouting",
             "{ type nat hook prerouting priority dstnat ; }"
           ]),
         {:ok, _} <- maybe_add_nft_host_redirect(http_port, https_port),
         {:ok, _} <-
           run_nft([
             "add",
             "chain",
             "inet",
             "hermit_host",
             "input",
             "{ type filter hook input priority filter ; }"
           ]),
         {:ok, _} <-
           run_nft([
             "add",
             "chain",
             "inet",
             "hermit_host",
             "forward",
             "{ type filter hook forward priority filter ; }"
           ]),
         {:ok, _} <-
           run_nft([
             "add",
             "chain",
             "inet",
             "hermit_host",
             "postrouting",
             "{ type nat hook postrouting priority srcnat ; }"
           ]),
         {:ok, _} <-
           run_nft(["add", "rule", "inet", "hermit_host", "input", "iifname", "dns_h*", "accept"]),
         {:ok, _} <-
           run_nft(["add", "rule", "inet", "hermit_host", "input", "iifname", "loc*", "accept"]),
         {:ok, _} <-
           run_nft(["add", "rule", "inet", "hermit_host", "input", "iifname", "vh*", "accept"]),
         {:ok, _} <-
           run_nft([
             "add",
             "rule",
             "inet",
             "hermit_host",
             "forward",
             "ip",
             "saddr",
             "100.64.0.0/10",
             "accept"
           ]),
         {:ok, _} <-
           run_nft([
             "add",
             "rule",
             "inet",
             "hermit_host",
             "forward",
             "ip",
             "daddr",
             "100.64.0.0/10",
             "accept"
           ]),
         {:ok, _} <-
           run_nft([
             "add",
             "rule",
             "inet",
             "hermit_host",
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
           run_nft([
             "add",
             "rule",
             "inet",
             "hermit_host",
             "postrouting",
             "ip",
             "saddr",
             "100.64.0.0/10",
             "masquerade"
           ]) do
      :ok
    end
  end

  defp maybe_add_nft_host_redirect(http_port, https_port) do
    if sni_host_redirect_enabled?() do
      with {:ok, _} <-
             run_nft([
               "add",
               "rule",
               "inet",
               "hermit_host",
               "prerouting",
               "ip",
               "daddr",
               "100.64.0.0/10",
               "tcp",
               "dport",
               "80",
               "redirect",
               "to",
               ":#{http_port}"
             ]),
           {:ok, _} <-
             run_nft([
               "add",
               "rule",
               "inet",
               "hermit_host",
               "prerouting",
               "ip",
               "daddr",
               "100.64.0.0/10",
               "tcp",
               "dport",
               "443",
               "redirect",
               "to",
               ":#{https_port}"
             ]) do
        {:ok, :redirect_enabled}
      end
    else
      {:ok, :skipped}
    end
  end

  defp run_nft(args) do
    case System.cmd("nft", args) do
      {output, 0} -> {:ok, output}
      {output, code} -> {:error, {code, output}}
    end
  end

  def setup_iptables_host(force \\ false) do
    :global.trans({__MODULE__, :setup_iptables_host}, fn ->
      do_setup_iptables_host(force)
    end)
  end

  defp do_setup_iptables_host(force) do
    # Insert dns_h+ last with `-I ... 1` so it ends up at the very top of INPUT/FORWARD
    interfaces = ["wg+", "vh+", "loc+", "dns_h+"]
    http_port = Hermit.Vpn.SniProxy.Server.http_port()
    https_port = Hermit.Vpn.SniProxy.Server.https_port()

    if System.find_executable("iptables") && (force or has_ts_input_chain?("iptables")) do
      try do
        reconcile_iptables_interfaces("iptables", interfaces)

        if sni_host_redirect_enabled?() do
          ensure_iptables_nat_rule("iptables", [
            "PREROUTING",
            "-d",
            "100.64.0.0/10",
            "-p",
            "tcp",
            "--dport",
            "80",
            "-j",
            "REDIRECT",
            "--to-ports",
            to_string(http_port)
          ])

          ensure_iptables_nat_rule("iptables", [
            "PREROUTING",
            "-d",
            "100.64.0.0/10",
            "-p",
            "tcp",
            "--dport",
            "443",
            "-j",
            "REDIRECT",
            "--to-ports",
            to_string(https_port)
          ])
        end
      rescue
        e ->
          Logger.warning("Failed to setup iptables host rules: #{inspect(e)}")
      end
    end

    if System.find_executable("ip6tables") && (force or has_ts_input_chain?("ip6tables")) do
      try do
        reconcile_iptables_interfaces("ip6tables", interfaces)
      rescue
        _ -> :ok
      end
    end

    :ok
  end

  defp reconcile_iptables_interfaces(binary, interfaces) do
    input_rules = read_iptables_chain(binary, "INPUT")

    Enum.each(interfaces, fn iface ->
      ensure_iptables_rule_above(
        binary,
        input_rules,
        "INPUT",
        ["-i", iface, "-j", "ACCEPT"],
        "-A INPUT -j ts-input"
      )
    end)

    forward_rules = read_iptables_chain(binary, "FORWARD")

    Enum.each(interfaces, fn iface ->
      ensure_iptables_rule_above(
        binary,
        forward_rules,
        "FORWARD",
        ["-o", iface, "-j", "ACCEPT"],
        "-A FORWARD -j ts-forward"
      )

      ensure_iptables_rule_above(
        binary,
        forward_rules,
        "FORWARD",
        ["-i", iface, "-j", "ACCEPT"],
        "-A FORWARD -j ts-forward"
      )
    end)
  end

  defp iptables_cmd(binary, args) do
    System.cmd(binary, ["-w", "5" | args], stderr_to_stdout: true)
  end

  defp read_iptables_chain(binary, chain) do
    case iptables_cmd(binary, ["-S", chain]) do
      {output, 0} -> output
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc false
  def iptables_rule_needs_reposition?(chain_output, expected_rule, barrier_jump)
      when is_binary(chain_output) and is_binary(expected_rule) do
    lines = String.split(chain_output, "\n", trim: true)

    rule_indices =
      lines
      |> Enum.with_index()
      |> Enum.filter(fn {line, _idx} -> line == expected_rule end)
      |> Enum.map(&elem(&1, 1))

    barrier_idx =
      if is_binary(barrier_jump) do
        Enum.find_index(lines, &(&1 == barrier_jump))
      else
        nil
      end

    case rule_indices do
      [] -> true
      [idx] -> not is_nil(barrier_idx) and idx > barrier_idx
      _multiple -> true
    end
  end

  defp ensure_iptables_rule_above(binary, nil, chain, rest, _barrier_jump) do
    ensure_iptables_rule(binary, [chain | rest])
  end

  defp ensure_iptables_rule_above(binary, chain_output, chain, rest, barrier_jump) do
    expected_rule = Enum.join(["-A", chain | rest], " ")

    if iptables_rule_needs_reposition?(chain_output, expected_rule, barrier_jump) do
      deleted_count = delete_all_iptables_rules(binary, chain, rest, 20)

      case iptables_cmd(binary, ["-I", chain, "1" | rest]) do
        {_, 0} ->
          if deleted_count > 0 do
            Logger.warning(
              "Repositioned #{binary} rule '#{expected_rule}' above '#{barrier_jump}' (removed #{deleted_count} misplaced/duplicate copy(ies))"
            )
          end

        {err, _code} ->
          Logger.warning(
            "Failed to insert #{binary} rule '#{expected_rule}': #{String.trim(err)}"
          )
      end
    end

    :ok
  end

  defp delete_all_iptables_rules(_binary, _chain, _rest, 0), do: 0

  defp delete_all_iptables_rules(binary, chain, rest, max_attempts) do
    case iptables_cmd(binary, ["-D", chain | rest]) do
      {_, 0} -> 1 + delete_all_iptables_rules(binary, chain, rest, max_attempts - 1)
      _ -> 0
    end
  end

  defp has_ts_input_chain?(binary) do
    case iptables_cmd(binary, ["-L", "ts-input", "-n"]) do
      {_, 0} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp preserve_ipv6_default_ra do
    case System.cmd("ip", ["-6", "route", "show", "default"], stderr_to_stdout: true) do
      {out, 0} ->
        case Regex.run(~r/\bdev\s+(\S+)/, out) do
          [_, iface] ->
            System.cmd("sysctl", ["-w", "net.ipv6.conf.#{iface}.accept_ra=2"],
              stderr_to_stdout: true
            )

          _ ->
            :ok
        end

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end

  defp optimize_host_networking do
    _ = System.cmd("modprobe", ["tcp_bbr"], stderr_to_stdout: true)

    _ =
      System.cmd(
        "sysctl",
        [
          "-w",
          "net.ipv4.tcp_slow_start_after_idle=0",
          "net.ipv4.tcp_mtu_probing=1"
        ],
        stderr_to_stdout: true
      )

    _ =
      System.cmd(
        "sysctl",
        [
          "-w",
          "net.core.default_qdisc=fq",
          "net.ipv4.tcp_congestion_control=bbr"
        ],
        stderr_to_stdout: true
      )

    case System.cmd("ip", ["-o", "route", "get", "8.8.8.8"], stderr_to_stdout: true) do
      {out, 0} ->
        case Regex.run(~r/\bdev\s+(\S+)/, out) do
          [_, iface] ->
            _ =
              System.cmd(
                "ethtool",
                ["-K", iface, "rx-udp-gro-forwarding", "on", "rx-gro-list", "off"],
                stderr_to_stdout: true
              )

            :ok

          _ ->
            :ok
        end

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end

  defp ensure_iptables_nat_rule(binary, [chain | rest]) do
    case iptables_cmd(binary, ["-t", "nat", "-C", chain | rest]) do
      {_, 0} ->
        :ok

      _ ->
        iptables_cmd(binary, ["-t", "nat", "-I", chain, "1" | rest])
        :ok
    end
  end

  defp ensure_iptables_rule(binary, [chain | rest]) do
    case iptables_cmd(binary, ["-C", chain | rest]) do
      {_, 0} ->
        :ok

      _ ->
        iptables_cmd(binary, ["-I", chain, "1" | rest])
        :ok
    end
  end

  defp mock?, do: Hermit.mock?()

  @doc false
  def hermit_daemon_cmdline?(cmdline, storage_base) when is_binary(cmdline) do
    cmd = String.replace(cmdline, "\0", " ")

    (String.contains?(cmd, "tailscaled") and String.contains?(cmd, "/run/tailscaled.")) or
      (String.contains?(cmd, "3proxy") and is_binary(storage_base) and storage_base != "" and
         String.contains?(cmd, storage_base))
  end

  def hermit_daemon_cmdline?(_, _), do: false

  defp stop_orphaned_hermit_daemons do
    storage_base =
      Application.get_env(:hermit, :storage, [])
      |> Keyword.get(:base_path, "/var/lib/hermit")

    pid_files =
      Path.wildcard(Path.join([storage_base, "dns_*", "tailscaled.pid"])) ++
        Path.wildcard(Path.join([storage_base, "*", "tailscale", "tailscaled.pid"])) ++
        Path.wildcard(Path.join([storage_base, "*", "3proxy.pid"]))

    Enum.each(pid_files, fn pid_file ->
      with {:ok, pid_raw} <- File.read(pid_file),
           pid when pid != "" <- String.trim(pid_raw),
           true <- Regex.match?(~r/^\d+$/, pid),
           {:ok, cmdline} <- File.read("/proc/#{pid}/cmdline"),
           true <- hermit_daemon_cmdline?(cmdline, storage_base) do
        Logger.info("Stopping orphaned Hermit daemon (PID #{pid}) before netns cleanup")
        _ = System.cmd("kill", [pid], stderr_to_stdout: true)
        Process.sleep(100)

        case System.cmd("kill", ["-0", pid], stderr_to_stdout: true) do
          {_, 0} -> _ = System.cmd("kill", ["-9", pid], stderr_to_stdout: true)
          _ -> :ok
        end
      else
        _ -> :ok
      end
    end)

    Path.wildcard("/run/tailscaled.*.socket")
    |> Enum.each(&File.rm/1)
  rescue
    e ->
      Logger.warning("Failed to stop orphaned Hermit daemons: #{inspect(e)}")
  end

  defp clean_stale_netns do
    if :os.type() == {:unix, :linux} and not mock?() do
      Logger.info("Cleaning up stale network namespaces...")
      stop_orphaned_hermit_daemons()
      netns_dir = "/var/run/netns"

      if File.exists?(netns_dir) do
        case File.ls(netns_dir) do
          {:ok, files} ->
            Enum.each(files, fn file ->
              if String.starts_with?(file, "hermit_") do
                _ = System.cmd("ip", ["netns", "del", file], stderr_to_stdout: true)
                _ = File.rm(Path.join(netns_dir, file))
              end
            end)

          _ ->
            :ok
        end
      end
    end
  end
end
