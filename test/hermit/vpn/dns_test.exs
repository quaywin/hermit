defmodule Hermit.Vpn.DnsTest do
  use ExUnit.Case, async: false

  setup do
    # Clear ETS logs before each test to prevent cross-test state leak
    if :ets.info(:dns_query_logs) != :undefined do
      :ets.match_delete(:dns_query_logs, {:_, :_})
    end

    if :ets.info(:dns_hourly_metrics) != :undefined do
      :ets.match_delete(:dns_hourly_metrics, {:_, :_})
    end

    :ok
  end

  test "Telemetry handler captures event, writes to ETS and broadcasts over PubSub" do
    profile_id = 999
    config_id = 999
    topic = "dns_logs:#{profile_id}"
    Phoenix.PubSub.subscribe(Hermit.PubSub, topic)

    # 1. Trigger telemetry query event
    :telemetry.execute(
      [:hermit, :dns, :query],
      %{duration: 25},
      %{
        profile_id: profile_id,
        config_id: config_id,
        client_ip: {127, 0, 0, 1},
        domain: "google.com",
        qtype: :A,
        status: "resolved",
        answer: "142.250.190.46",
        resolver: "Test",
        enable_query_logging: true
      }
    )

    # Force flush batch buffer
    send(Hermit.Dns.Telemetry, :flush_logs)

    # Assert PubSub broadcast
    assert_receive {:dns_logs_batch, [received_log | _]}, 1000
    assert received_log["pair_id"] == to_string(profile_id)
    assert received_log["domain"] == "google.com"
    assert received_log["status"] == "resolved"
    assert received_log["client_ip"] == "127.0.0.1"

    # Wait for ETS insert
    Process.sleep(100)

    # Assert it was cached in ETS :dns_query_logs
    pattern = {{to_string(profile_id), :_}, :"$1"}
    cached = :ets.select(:dns_query_logs, [{pattern, [], [:"$1"]}])
    assert length(cached) == 1
    assert hd(cached)["domain"] == "google.com"
  end

  test "Telemetry prunes old raw logs when they exceed the limit" do
    profile_id = "test_prune_profile"

    # 1. Insert 205 log entries directly into ETS to exceed the @max_raw_logs limit (200)
    entries =
      Enum.map(1..205, fn i ->
        counter = System.unique_integer([:monotonic])

        log_data = %{
          "pair_id" => profile_id,
          "domain" => "domain#{i}.com",
          "timestamp" => System.system_time(:second)
        }

        {{profile_id, counter}, log_data}
      end)

    :ets.insert(:dns_query_logs, entries)

    # Verify we successfully inserted 205 entries
    pattern = {{profile_id, :_}, :"$1"}
    cached_before = :ets.select(:dns_query_logs, [{pattern, [], [:"$1"]}])
    assert length(cached_before) == 205

    # 2. Trigger periodic prune manually
    send(Hermit.Dns.Telemetry, :periodic_prune)

    # Wait for the async GenServer to finish processing :periodic_prune
    Process.sleep(100)

    # 3. Assert the logs have been pruned down to the limit (@max_raw_logs = 200)
    cached_after = :ets.select(:dns_query_logs, [{pattern, [], [:"$1"]}])
    assert length(cached_after) == 200
  end

  test "Telemetry handler enriches logs with client_name from DnsDeviceResolver" do
    profile_id = 888
    config_id = 888
    topic = "dns_logs:#{profile_id}"
    Phoenix.PubSub.subscribe(Hermit.PubSub, topic)

    # Trigger cache update manually since resolve_device is a pure cache lookup now
    GenServer.cast(Hermit.Vpn.DnsDeviceResolver, {:trigger_update, profile_id})
    Process.sleep(150)

    # 1. Trigger with mock IP {127, 0, 0, 1} first time (triggers cache update in DnsDeviceResolver)
    :telemetry.execute(
      [:hermit, :dns, :query],
      %{duration: 15},
      %{
        profile_id: profile_id,
        config_id: config_id,
        client_ip: {127, 0, 0, 1},
        domain: "github.com",
        qtype: :A,
        status: "resolved",
        answer: "140.82.121.4",
        resolver: "Test",
        enable_query_logging: true
      }
    )

    send(Hermit.Dns.Telemetry, :flush_logs)

    assert_receive {:dns_logs_batch, [received_log1 | _]}, 1000
    assert received_log1["client_ip"] == "127.0.0.1"

    # Wait briefly for DnsDeviceResolver to populate cache asynchronously
    Process.sleep(100)

    # Trigger second time -> should resolve to "localhost" from cache
    :telemetry.execute(
      [:hermit, :dns, :query],
      %{duration: 15},
      %{
        profile_id: profile_id,
        config_id: config_id,
        client_ip: {127, 0, 0, 1},
        domain: "github.com",
        qtype: :A,
        status: "resolved",
        answer: "140.82.121.4",
        resolver: "Test",
        enable_query_logging: true
      }
    )

    send(Hermit.Dns.Telemetry, :flush_logs)

    assert_receive {:dns_logs_batch, [received_log1_cached | _]}, 1000
    assert received_log1_cached["client_name"] == "localhost"

    # 2. Trigger with mock-client IP "100.64.0.5" first time (triggers cache update)
    :telemetry.execute(
      [:hermit, :dns, :query],
      %{duration: 25},
      %{
        profile_id: profile_id,
        config_id: config_id,
        client_ip: "100.64.0.5",
        domain: "google.com",
        qtype: :A,
        status: "resolved",
        answer: "142.250.190.46",
        resolver: "Test",
        enable_query_logging: true
      }
    )

    send(Hermit.Dns.Telemetry, :flush_logs)

    assert_receive {:dns_logs_batch, [received_log2 | _]}, 1000
    assert received_log2["client_ip"] == "100.64.0.5"

    # Wait briefly for cache update
    Process.sleep(100)

    # Trigger again to use cached device name
    :telemetry.execute(
      [:hermit, :dns, :query],
      %{duration: 25},
      %{
        profile_id: profile_id,
        config_id: config_id,
        client_ip: "100.64.0.5",
        domain: "google.com",
        qtype: :A,
        status: "resolved",
        answer: "142.250.190.46",
        resolver: "Test",
        enable_query_logging: true
      }
    )

    send(Hermit.Dns.Telemetry, :flush_logs)

    assert_receive {:dns_logs_batch, [received_log2_cached | _]}, 1000
    assert received_log2_cached["client_name"] == "mock-client"
  end

  test "changeset for proxy inbound profile" do
    attrs = %{
      name: "Proxy Inbound Test",
      type: "proxy",
      config: %{"port" => 1080}
    }

    changeset = Hermit.Vpn.InboundProfile.changeset(%Hermit.Vpn.InboundProfile{}, attrs)
    assert changeset.valid?
  end

  test "DnsDeviceResolver.candidate_sockets_for_endpoint/1 resolves endpoint socket and linked inbound profile pairs" do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Hermit.Repo)

    {:ok, dns_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.DnsConfig{
        name: "Resolver Socket Test Profile",
        upstream_dns: "1.1.1.1",
        custom_rules: []
      })

    {:ok, inbound_1} =
      Hermit.Repo.insert(%Hermit.Vpn.InboundProfile{
        name: "TS Inbound 1",
        type: "tailscale",
        config: %{"ts_auth_key" => "k1"}
      })

    {:ok, inbound_2} =
      Hermit.Repo.insert(%Hermit.Vpn.InboundProfile{
        name: "TS Inbound 2",
        type: "tailscale",
        config: %{"ts_auth_key" => "k2"}
      })

    {:ok, _ep_1} =
      %Hermit.Vpn.DnsEndpoint{}
      |> Hermit.Vpn.DnsEndpoint.changeset(%{
        name: "Endpoint 1",
        dns_profile_id: dns_profile.id,
        inbound_profile_id: inbound_2.id
      })
      |> Hermit.Repo.insert()

    {:ok, ep_2} =
      %Hermit.Vpn.DnsEndpoint{}
      |> Hermit.Vpn.DnsEndpoint.changeset(%{
        name: "Endpoint 2",
        dns_profile_id: dns_profile.id,
        inbound_profile_id: inbound_1.id
      })
      |> Hermit.Repo.insert()

    assert ep_2.id != inbound_1.id

    {:ok, pair_1} =
      Hermit.Repo.insert(%Hermit.Vpn.VpnPair{
        pair_id: "pair_inbound_1",
        inbound_profile_id: inbound_1.id,
        wg_config:
          "[Interface]\nPrivateKey = a\nAddress = 10.0.0.2/32\n[Peer]\nPublicKey = b\nEndpoint = 1.2.3.4:51820\nAllowedIPs = 0.0.0.0/0",
        status: "running"
      })

    {:ok, pair_2} =
      Hermit.Repo.insert(%Hermit.Vpn.VpnPair{
        pair_id: "pair_inbound_2",
        inbound_profile_id: inbound_2.id,
        wg_config:
          "[Interface]\nPrivateKey = a\nAddress = 10.0.0.3/32\n[Peer]\nPublicKey = b\nEndpoint = 1.2.3.4:51820\nAllowedIPs = 0.0.0.0/0",
        status: "running"
      })

    sockets = Hermit.Vpn.DnsDeviceResolver.candidate_sockets_for_endpoint(ep_2.id)

    assert "/run/tailscaled.dns_#{ep_2.id}.socket" in sockets
    assert "/run/tailscaled.#{pair_1.pair_id}.socket" in sockets
    refute "/run/tailscaled.#{pair_2.pair_id}.socket" in sockets
  end
end
