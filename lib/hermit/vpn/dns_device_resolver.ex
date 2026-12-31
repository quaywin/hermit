defmodule Hermit.Vpn.DnsDeviceResolver do
  use GenServer
  require Logger

  @table :dns_device_cache

  # --- Client API ---

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @not_found_ttl_seconds 300
  @profile_ttl_seconds 600

  def resolve_device(nil, _client_ip), do: nil
  def resolve_device(_profile_id, client_ip) when client_ip in [nil, ""], do: nil

  def resolve_device(profile_id, client_ip) do
    if :ets.whereis(@table) != :undefined do
      try do
        now = System.system_time(:second)

        case :ets.lookup(@table, {profile_id, client_ip}) do
          [{_, :not_found, inserted_at}] when now - inserted_at < @not_found_ttl_seconds ->
            nil

          [{_, name, _inserted_at}] when name != :not_found ->
            name

          _ ->
            case :ets.lookup(@table, {:is_tailscale, profile_id}) do
              [{_, false, inserted_at}] when now - inserted_at < @profile_ttl_seconds ->
                nil

              _ ->
                # Not in cache or is tailscale: mark :not_found temporarily to avoid duplicate casts,
                # and trigger async resolution in background
                :ets.insert(@table, {{profile_id, client_ip}, :not_found, now})
                GenServer.cast(__MODULE__, {:trigger_update, profile_id})
                nil
            end
        end
      rescue
        _ -> nil
      catch
        _, _ -> nil
      end
    else
      nil
    end
  end

  defp tailscale_profile?(profile_id, now) do
    if mock?() do
      true
    else
      case :ets.lookup(@table, {:is_tailscale, profile_id}) do
        [{_, is_ts, inserted_at}] when now - inserted_at < @profile_ttl_seconds ->
          is_ts

        _ ->
          is_ts =
            try do
              case Hermit.Repo.get(Hermit.Vpn.DnsEndpoint, profile_id) do
                %Hermit.Vpn.DnsEndpoint{inbound_profile_id: inbound_id}
                when not is_nil(inbound_id) ->
                  case Hermit.Repo.get(Hermit.Vpn.InboundProfile, inbound_id) do
                    %Hermit.Vpn.InboundProfile{type: "tailscale"} -> true
                    _ -> false
                  end

                %Hermit.Vpn.DnsEndpoint{} ->
                  false

                nil ->
                  case Hermit.Repo.get(Hermit.Vpn.InboundProfile, profile_id) do
                    %Hermit.Vpn.InboundProfile{type: "tailscale"} -> true
                    _ -> false
                  end
              end
            rescue
              _ -> false
            end

          :ets.insert(@table, {{:is_tailscale, profile_id}, is_ts, now})
          is_ts
      end
    end
  end

  # --- GenServer Callbacks ---

  @impl true
  def init(_opts) do
    :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
    # Pre-populate and set periodic update timer (wait 10s for Tailscale sockets to initialize)
    Process.send_after(self(), :periodic_update, 10_000)
    {:ok, %{updating_profiles: MapSet.new()}}
  end

  @impl true
  def handle_info(:periodic_update, state) do
    active_endpoint_ids =
      try do
        import Ecto.Query

        Hermit.Repo.all(
          from(e in Hermit.Vpn.DnsEndpoint,
            join: i in Hermit.Vpn.InboundProfile,
            on: e.inbound_profile_id == i.id,
            where: i.type == "tailscale",
            select: e.id
          )
        )
      rescue
        _ -> []
      end

    Enum.each(active_endpoint_ids, fn endpoint_id ->
      trigger_update(endpoint_id)
    end)

    # Schedule next update in 5 minutes (300,000 ms)
    Process.send_after(self(), :periodic_update, 300_000)
    {:noreply, state}
  end

  @impl true
  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @impl true
  def handle_cast({:trigger_update, profile_id}, state) do
    if MapSet.member?(state.updating_profiles, profile_id) do
      {:noreply, state}
    else
      new_updating = MapSet.put(state.updating_profiles, profile_id)

      parent = self()

      Task.start(fn ->
        try do
          perform_update(profile_id)
        rescue
          e -> Logger.warning("DnsDeviceResolver: perform_update failed: #{inspect(e)}")
        after
          GenServer.cast(parent, {:update_complete, profile_id})
        end
      end)

      {:noreply, %{state | updating_profiles: new_updating}}
    end
  end

  @impl true
  def handle_cast({:update_complete, profile_id}, state) do
    new_updating = MapSet.delete(state.updating_profiles, profile_id)
    {:noreply, %{state | updating_profiles: new_updating}}
  end

  # --- Helper functions ---

  defp trigger_update(profile_id) do
    GenServer.cast(__MODULE__, {:trigger_update, profile_id})
  end

  @doc false
  def candidate_sockets_for_endpoint(endpoint_id) do
    import Ecto.Query

    dns_socket = "/run/tailscaled.dns_#{endpoint_id}.socket"

    inbound_profile_id =
      try do
        case Hermit.Repo.get(Hermit.Vpn.DnsEndpoint, endpoint_id) do
          %Hermit.Vpn.DnsEndpoint{inbound_profile_id: inbound_id} when not is_nil(inbound_id) ->
            inbound_id

          _ ->
            endpoint_id
        end
      rescue
        _ -> endpoint_id
      end

    pair_sockets =
      try do
        Hermit.Repo.all(
          from(p in Hermit.Vpn.VpnPair, where: p.inbound_profile_id == ^inbound_profile_id)
        )
        |> Enum.map(fn pair -> "/run/tailscaled.#{pair.pair_id}.socket" end)
      rescue
        _ -> []
      end

    [dns_socket | pair_sockets]
  end

  defp perform_update(profile_id) do
    now = System.system_time(:second)

    if mock?() do
      Process.sleep(10)

      :ets.insert(@table, [
        {{profile_id, "127.0.0.1"}, "localhost", now},
        {{profile_id, "100.64.0.5"}, "mock-client", now}
      ])
    else
      if tailscale_profile?(profile_id, now) do
        candidate_sockets = candidate_sockets_for_endpoint(profile_id)
        # Always insert local mappings
        :ets.insert(@table, [
          {{profile_id, "127.0.0.1"}, "localhost", now}
        ])

        # Try candidate sockets sequentially until one succeeds
        result =
          Enum.find_value(candidate_sockets, fn socket ->
            if File.exists?(socket) do
              case query_tailscale_status(socket) do
                {:ok, data} -> {:ok, socket, data}
                _ -> nil
              end
            else
              nil
            end
          end)

        case result do
          {:ok, _socket, data} ->
            nodes = extract_nodes(data)

            entries =
              Enum.flat_map(nodes, fn node ->
                dns_name = Map.get(node, "DNSName")
                hostname = Map.get(node, "HostName")
                ips = Map.get(node, "TailscaleIPs") || []
                device_name = get_device_name(dns_name, hostname)

                if device_name do
                  Enum.map(ips, fn ip ->
                    {{profile_id, ip}, device_name, now}
                  end)
                else
                  []
                end
              end)

            if length(entries) > 0 do
              :ets.insert(@table, entries)
            end

          _ ->
            Logger.debug(
              "DnsDeviceResolver: Candidate sockets for profile #{profile_id} not ready yet."
            )
        end
      end
    end
  end

  defp query_tailscale_status(socket_path) do
    case System.cmd("tailscale", ["--socket=#{socket_path}", "status", "--json"],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        case Jason.decode(output) do
          {:ok, data} -> {:ok, data}
          {:error, reason} -> {:error, {:json_decode_failed, reason}}
        end

      {output, code} ->
        {:error, {:command_failed, code, output}}
    end
  rescue
    e -> {:error, e}
  end

  defp extract_nodes(data) do
    self_node = Map.get(data, "Self")
    peers = Map.get(data, "Peer") || %{}
    peer_nodes = Map.values(peers)

    if self_node do
      [self_node | peer_nodes]
    else
      peer_nodes
    end
  end

  defp get_device_name(dns_name, hostname) do
    cond do
      dns_name && dns_name != "" ->
        dns_name
        |> String.split(".")
        |> List.first()

      hostname && hostname != "" ->
        hostname

      true ->
        nil
    end
  end

  defp mock?, do: Hermit.mock?()
end
