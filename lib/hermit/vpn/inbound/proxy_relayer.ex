defmodule Hermit.Vpn.Inbound.Proxy.Relayer do
  use GenServer
  require Logger

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    pair_id = opts[:pair_id]
    storage_dir = opts[:storage_dir]
    wg_name = "hermit_wg_#{pair_id}"
    proxy_port = opts[:port] || 0
    {:ok, subnet_info} = Hermit.Vpn.SubnetPool.get_or_allocate_subnet(pair_id)

    unique_suffix =
      :crypto.hash(:md5, pair_id) |> Base.encode16(case: :lower) |> String.slice(0, 10)

    vh_name = "vh_#{unique_suffix}"
    vn_name = "vn_#{unique_suffix}"

    host_ip = subnet_info.proxy_host_ip
    ns_ip = subnet_info.proxy_ns_ip

    socks_port = 1080
    http_port = 8080

    mock? = mock?()

    result =
      if mock? do
        {:ok, :mocked}
      else
        with :ok <- setup_veth(wg_name, vh_name, vn_name, host_ip, ns_ip),
             :ok <- write_3proxy_config(storage_dir, ns_ip, socks_port, http_port),
             {:ok, proxy_port_proc} <- start_3proxy(wg_name, storage_dir) do
          # Write proxy pid to file so cleanup and metrics can access it
          write_pid_file(storage_dir, "3proxy.pid", proxy_port_proc)
          {:ok, proxy_port_proc}
        else
          {:error, reason} -> {:error, reason}
        end
      end

    case result do
      {:ok, procs} ->
        # Determine host ports to listen on
        parsed_port =
          case proxy_port do
            "" -> 0
            p when is_binary(p) -> String.to_integer(p)
            p when is_integer(p) -> p
          end

        ports_result =
          if parsed_port == 0 do
            Hermit.Vpn.PortAllocator.allocate_free_ports()
          else
            {:ok, parsed_port, parsed_port + 1}
          end

        case ports_result do
          {:ok, socks_listen_port, http_listen_port} ->
            listen_opts = [
              :binary,
              packet: :raw,
              active: false,
              reuseaddr: true,
              nodelay: true,
              recbuf: 65_536,
              sndbuf: 65_536,
              buffer: 65_536,
              backlog: 1024
            ]

            listeners_result =
              case :gen_tcp.listen(socks_listen_port, listen_opts) do
                {:ok, socks_socket} ->
                  case :gen_tcp.listen(http_listen_port, listen_opts) do
                    {:ok, http_socket} ->
                      {:ok, socks_socket, http_socket}

                    {:error, reason} ->
                      :gen_tcp.close(socks_socket)
                      {:error, {:http_listen_failed, reason}}
                  end

                {:error, reason} ->
                  {:error, {:socks_listen_failed, reason}}
              end

            case listeners_result do
              {:ok, socks_listen_socket, http_listen_socket} ->
                {:ok, actual_socks_port} = :inet.port(socks_listen_socket)
                {:ok, actual_http_port} = :inet.port(http_listen_socket)

                Logger.info("Host SOCKS5 Proxy listening on port #{actual_socks_port}")
                Logger.info("Host HTTP Proxy listening on port #{actual_http_port}")

                # Register directly into ETS tables for instant zero-disk lookups
                direct_target =
                  if mock? do
                    {{127, 0, 0, 1}, actual_socks_port}
                  else
                    parsed_ns_ip =
                      case :inet.parse_address(String.to_charlist(ns_ip)) do
                        {:ok, ip_tuple} -> ip_tuple
                        _ -> String.to_charlist(ns_ip)
                      end

                    {parsed_ns_ip, socks_port}
                  end

                direct_dns_targets =
                  if mock? do
                    {"127.0.0.1", actual_http_port, actual_socks_port}
                  else
                    {ns_ip, http_port, socks_port}
                  end

                if :ets.info(:hermit_smart_routes) != :undefined do
                  :ets.insert(:hermit_smart_routes, {{:ports, pair_id}, actual_socks_port})
                  :ets.insert(:hermit_smart_routes, {{:direct_target, pair_id}, direct_target})
                end

                if :ets.info(:dns_proxy_cache) != :undefined do
                  :ets.insert(
                    :dns_proxy_cache,
                    {{:ports, pair_id}, {actual_http_port, actual_socks_port}}
                  )

                  :ets.insert(
                    :dns_proxy_cache,
                    {{:direct_targets, pair_id}, direct_dns_targets}
                  )
                end

                # Write proxy connection info to JSON file
                info = %{
                  "socks5_port" => actual_socks_port,
                  "http_port" => actual_http_port,
                  "socks5_url" => "socks5://127.0.0.1:#{actual_socks_port}",
                  "http_url" => "http://127.0.0.1:#{actual_http_port}",
                  "status" => "Running"
                }

                File.write!(Path.join(storage_dir, "proxy_info.json"), Jason.encode!(info))
                # Also write main pid file for get_status
                File.write!(Path.join(storage_dir, "proxy.pid"), "#{System.pid()}")

                state = %{
                  pair_id: pair_id,
                  storage_dir: storage_dir,
                  vh_name: vh_name,
                  socks_listen_socket: socks_listen_socket,
                  http_listen_socket: http_listen_socket,
                  proxy_port_proc: if(procs == :mocked, do: nil, else: procs),
                  ns_ip: ns_ip,
                  socks_port: socks_port,
                  http_port: http_port,
                  actual_socks_port: actual_socks_port,
                  actual_http_port: actual_http_port,
                  mock?: mock?
                }

                # Spawn acceptor loops
                spawn_link(fn -> accept_loop(socks_listen_socket, :socks, state) end)
                spawn_link(fn -> accept_loop(http_listen_socket, :http, state) end)

                {:ok, state}

              {:error, reason} ->
                unless mock?, do: cleanup_veth(vh_name)
                {:stop, {:listen_failed, reason}}
            end

          {:error, reason} ->
            if procs != :mocked do
              kill_port_process(procs)
            end

            unless mock?, do: cleanup_veth(vh_name)
            {:stop, reason}
        end

      {:error, reason} ->
        {:stop, reason}
    end
  end

  # Acceptor Loop
  defp accept_loop(listen_socket, type, state) do
    case :gen_tcp.accept(listen_socket) do
      {:ok, client_socket} ->
        task_fn = fn ->
          Process.flag(:max_heap_size, %{size: 2_621_440, kill: true, error_logger: true})

          # Apply standard socket options to client socket
          :inet.setopts(client_socket, [
            :binary,
            packet: :raw,
            active: false,
            nodelay: true,
            recbuf: 65_536,
            sndbuf: 65_536,
            buffer: 65_536,
            send_timeout: 5000,
            send_timeout_close: true
          ])

          handle_connection(client_socket, type, state)
        end

        if Process.whereis(Hermit.Vpn.SniProxy.TaskSupervisor) do
          Task.Supervisor.start_child(Hermit.Vpn.SniProxy.TaskSupervisor, task_fn)
        else
          spawn(task_fn)
        end

        accept_loop(listen_socket, type, state)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        Logger.error("TCP Accept error for #{type}: #{inspect(reason)}")
        # Continue accepting despite individual socket accept errors
        accept_loop(listen_socket, type, state)
    end
  end

  # Monitor child port
  @impl true
  def handle_info({:EXIT, port, reason}, state) when is_port(port) do
    if port == state.proxy_port_proc do
      Logger.error("3proxy daemon exited: #{inspect(reason)}")
      {:stop, {:threeproxy_exited, reason}, state}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @impl true
  def terminate(reason, state) do
    Logger.info("Stopping Proxy Relayer for #{state.pair_id}: #{inspect(reason)}")

    if state.socks_listen_socket do
      :gen_tcp.close(state.socks_listen_socket)
    end

    if state.http_listen_socket do
      :gen_tcp.close(state.http_listen_socket)
    end

    ports = Enum.filter([state[:actual_socks_port], state[:actual_http_port]], &is_integer/1)
    if ports != [], do: Hermit.Vpn.PortAllocator.release_ports(ports)

    # Kill 3proxy inside the netns
    unless state.mock? do
      kill_port_process(state.proxy_port_proc)
      cleanup_veth(state.vh_name)
    end

    # Delete local files
    File.rm(Path.join(state.storage_dir, "proxy_info.json"))
    File.rm(Path.join(state.storage_dir, "proxy.pid"))
    File.rm(Path.join(state.storage_dir, "3proxy.pid"))
    File.rm(Path.join(state.storage_dir, "3proxy.cfg"))
    File.rm(Path.join(state.storage_dir, "microsocks.pid"))
    File.rm(Path.join(state.storage_dir, "tinyproxy.pid"))
    File.rm(Path.join(state.storage_dir, "tinyproxy.conf"))

    # Clean up ETS route and proxy cache
    if :ets.info(:hermit_smart_routes) != :undefined do
      :ets.delete(:hermit_smart_routes, {:ports, state.pair_id})
      :ets.delete(:hermit_smart_routes, {:direct_target, state.pair_id})
    end

    if :ets.info(:dns_proxy_cache) != :undefined do
      :ets.delete(:dns_proxy_cache, {:ports, state.pair_id})
      :ets.delete(:dns_proxy_cache, {:direct_targets, state.pair_id})
      :ets.delete(:dns_proxy_cache, {:client, state.ns_ip, state.http_port})
      :ets.delete(:dns_proxy_cache, {:client, "127.0.0.1", state.actual_http_port})
    end

    :ok
  end

  # --- Connection Relaying Logic ---

  defp handle_connection(client_socket, :socks, state) do
    if state.mock? do
      case :gen_tcp.recv(client_socket, 0, 15000) do
        {:ok, <<0x05, _num_methods, _methods::binary>>} ->
          :gen_tcp.send(client_socket, <<0x05, 0x00>>)

          case :gen_tcp.recv(client_socket, 0, 5000) do
            {:ok, _req} ->
              # Success response
              :gen_tcp.send(client_socket, <<0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0>>)
              mock_echo_loop(client_socket)

            _ ->
              :gen_tcp.close(client_socket)
          end

        _ ->
          :gen_tcp.close(client_socket)
      end
    else
      # Real connection to microsocks
      case :gen_tcp.connect(String.to_charlist(state.ns_ip), state.socks_port, [
             :binary,
             packet: :raw,
             active: false,
             nodelay: true,
             recbuf: 65_536,
             sndbuf: 65_536,
             buffer: 65_536,
             send_timeout: 5000,
             send_timeout_close: true
           ]) do
        {:ok, dest_socket} ->
          start_active_relay(client_socket, dest_socket)

        {:error, reason} ->
          Logger.error(
            "Proxy Relayer failed to connect to namespace SOCKS5 daemon on port #{state.socks_port}: #{inspect(reason)}"
          )

          :gen_tcp.close(client_socket)
      end
    end
  end

  defp handle_connection(client_socket, :http, state) do
    if state.mock? do
      case :gen_tcp.recv(client_socket, 0, 15000) do
        {:ok, _packet} ->
          :gen_tcp.send(
            client_socket,
            "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nMock Proxy"
          )

          :gen_tcp.close(client_socket)

        _ ->
          :gen_tcp.close(client_socket)
      end
    else
      # Real connection to tinyproxy
      case :gen_tcp.connect(String.to_charlist(state.ns_ip), state.http_port, [
             :binary,
             packet: :raw,
             active: false,
             nodelay: true,
             recbuf: 65_536,
             sndbuf: 65_536,
             buffer: 65_536,
             send_timeout: 5000,
             send_timeout_close: true
           ]) do
        {:ok, dest_socket} ->
          start_active_relay(client_socket, dest_socket)

        {:error, reason} ->
          Logger.error(
            "Proxy Relayer failed to connect to namespace HTTP daemon on port #{state.http_port}: #{inspect(reason)}"
          )

          :gen_tcp.close(client_socket)
      end
    end
  end

  defp start_active_relay(client, target) do
    :inet.setopts(client, [
      :binary,
      packet: :raw,
      nodelay: true,
      recbuf: 65_536,
      sndbuf: 65_536,
      buffer: 65_536,
      send_timeout: 10_000,
      send_timeout_close: true,
      active: 32
    ])

    :inet.setopts(target, [
      :binary,
      packet: :raw,
      nodelay: true,
      recbuf: 65_536,
      sndbuf: 65_536,
      buffer: 65_536,
      send_timeout: 10_000,
      send_timeout_close: true,
      active: 32
    ])

    relay_loop(client, target)
  end

  defp relay_loop(client, target) do
    receive do
      {:tcp, ^client, data} ->
        case :gen_tcp.send(target, data) do
          :ok -> relay_loop(client, target)
          {:error, _} -> cleanup_sockets(client, target)
        end

      {:tcp, ^target, data} ->
        case :gen_tcp.send(client, data) do
          :ok -> relay_loop(client, target)
          {:error, _} -> cleanup_sockets(client, target)
        end

      {:tcp_passive, ^client} ->
        :inet.setopts(client, active: 32)
        relay_loop(client, target)

      {:tcp_passive, ^target} ->
        :inet.setopts(target, active: 32)
        relay_loop(client, target)

      {:tcp_closed, _} ->
        cleanup_sockets(client, target)

      {:tcp_error, _, _} ->
        cleanup_sockets(client, target)

      _other ->
        relay_loop(client, target)
    after
      60_000 ->
        cleanup_sockets(client, target)
    end
  end

  defp cleanup_sockets(client, target) do
    :gen_tcp.close(client)
    :gen_tcp.close(target)
    :ok
  end

  defp mock_echo_loop(socket) do
    case :gen_tcp.recv(socket, 0, 10000) do
      {:ok, data} ->
        case :gen_tcp.send(socket, data) do
          :ok -> mock_echo_loop(socket)
          {:error, _} -> :ok
        end

      {:error, _} ->
        :ok
    end
  end

  # --- Linux Networking and Daemons Setup ---

  defp setup_veth(wg_name, vh_name, vn_name, host_ip, ns_ip) do
    Logger.info("Setting up veth interfaces: #{vh_name} <-> #{vn_name} for #{wg_name}")

    with {:ok, _} <-
           run_cmd("ip", ["link", "add", vh_name, "type", "veth", "peer", "name", vn_name]),
         {:ok, _} <- run_cmd("ip", ["link", "set", vn_name, "netns", wg_name]),
         {:ok, _} <- run_cmd("ip", ["addr", "add", "#{host_ip}/30", "dev", vh_name]),
         {:ok, _} <- run_cmd("ip", ["link", "set", vh_name, "up"]),
         {:ok, _} <- run_cmd("sysctl", ["-w", "net.ipv4.conf.#{vh_name}.rp_filter=2"]),
         {:ok, _} <-
           run_cmd("ip", [
             "netns",
             "exec",
             wg_name,
             "ip",
             "addr",
             "add",
             "#{ns_ip}/30",
             "dev",
             vn_name
           ]),
         {:ok, _} <-
           run_cmd("ip", ["netns", "exec", wg_name, "ip", "link", "set", vn_name, "up"]) do
      ensure_netns_dns(wg_name)
      :ok
    else
      {:error, reason} -> {:error, {:veth_setup_failed, reason}}
    end
  end

  defp ensure_netns_dns(wg_name) do
    netns_dns_dir = "/etc/netns/#{wg_name}"
    resolv_file = Path.join(netns_dns_dir, "resolv.conf")

    unless File.exists?(resolv_file) do
      File.mkdir_p!(netns_dns_dir)
      File.write!(resolv_file, "nameserver 1.1.1.1\nnameserver 8.8.8.8\n")
    end

    :ok
  rescue
    _ -> :ok
  end

  defp cleanup_veth(vh_name) do
    Logger.info("Cleaning up veth interface: #{vh_name}")
    System.cmd("ip", ["link", "delete", vh_name])
    :ok
  end

  @doc false
  def build_3proxy_config(storage_dir, listen_ip, socks_port, http_port) do
    nserver_lines =
      storage_dir
      |> resolve_3proxy_nservers()
      |> Enum.map(&"nserver #{&1}")
      |> Enum.join("\n")

    """
    #{nserver_lines}
    nscache 65536
    timeouts 1 5 30 60 180 1800 15 60
    auth none
    socks -p#{socks_port} -i#{listen_ip}
    proxy -n -p#{http_port} -i#{listen_ip}
    """
  end

  @doc false
  def resolve_3proxy_nservers(storage_dir) do
    wg_conf_path = Path.join(storage_dir, "wg0.conf")

    configured =
      case File.read(wg_conf_path) do
        {:ok, content} ->
          content
          |> Hermit.Vpn.Outbound.WireGuard.parse_dns_servers()
          |> Enum.filter(&valid_3proxy_nserver?/1)
          |> Enum.uniq()

        _ ->
          []
      end

    if configured != [], do: configured, else: ["1.1.1.1", "8.8.8.8"]
  end

  defp valid_3proxy_nserver?(ip_str) when is_binary(ip_str) do
    trimmed = String.trim(ip_str)

    case :inet.parse_ipv4_address(String.to_charlist(trimmed)) do
      {:ok, {100, 100, 100, 100}} -> false
      {:ok, {127, _, _, _}} -> false
      {:ok, {0, _, _, _}} -> false
      {:ok, _} -> true
      _ -> false
    end
  end

  defp valid_3proxy_nserver?(_), do: false

  defp write_3proxy_config(storage_dir, listen_ip, socks_port, http_port) do
    conf_path = Path.join(storage_dir, "3proxy.cfg")
    content = build_3proxy_config(storage_dir, listen_ip, socks_port, http_port)
    File.write!(conf_path, content)
    :ok
  end

  defp start_3proxy(wg_name, storage_dir) do
    conf_path = Path.join(storage_dir, "3proxy.cfg")
    threeproxy_bin = System.find_executable("3proxy") || "/opt/hermit/bin/3proxy"
    Logger.info("Starting 3proxy inside netns #{wg_name} using config #{conf_path}")

    port_args = [
      "netns",
      "exec",
      wg_name,
      threeproxy_bin,
      conf_path
    ]

    ip_bin = System.find_executable("ip") || "/usr/bin/ip"

    try do
      p = Port.open({:spawn_executable, ip_bin}, [:binary, args: port_args])
      {:ok, p}
    rescue
      e -> {:error, {:threeproxy_spawn_failed, e}}
    end
  end

  defp write_pid_file(storage_dir, filename, port) do
    path = Path.join(storage_dir, filename)

    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} ->
        File.write!(path, "#{os_pid}")

      _ ->
        :ok
    end
  end

  defp kill_port_process(nil), do: :ok

  defp kill_port_process(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} ->
        Logger.info("Killing process #{os_pid}")
        System.cmd("kill", ["#{os_pid}"])
        Process.sleep(100)
        System.cmd("kill", ["-9", "#{os_pid}"])

        try do
          Port.close(port)
        rescue
          _ -> :ok
        end

      _ ->
        :ok
    end
  end

  # --- General Helpers ---

  defp run_cmd(cmd, args) do
    case System.cmd(cmd, args, stderr_to_stdout: true) do
      {_output, 0} -> {:ok, :ok}
      {output, code} -> {:error, {code, String.trim(output)}}
    end
  end

  defp mock?, do: Hermit.mock?()
end
