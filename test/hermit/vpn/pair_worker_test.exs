defmodule Hermit.Vpn.PairWorkerTest do
  use ExUnit.Case, async: false
  alias Hermit.Vpn.PairWorker

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Hermit.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Hermit.Repo, {:shared, self()})

    original_config = Application.get_env(:hermit, :docker)

    Application.put_env(
      :hermit,
      :docker,
      original_config
      |> Keyword.put(:mock_error, :daemon_unresponsive)
    )

    # Cleanup storage directory after tests
    storage_dir = Path.expand("storage/test_pair", File.cwd!())
    File.rm_rf!(storage_dir)

    on_exit(fn ->
      Application.put_env(:hermit, :docker, original_config)
      File.rm_rf!(storage_dir)
    end)

    :ok
  end

  test "worker initialization and bootstrap failure when daemon is down" do
    args = %{
      id: "test_pair",
      wg_config: "[Interface]\nPrivateKey = wgpkey\n",
      ts_auth_key: "tskey-12345"
    }

    # Start the worker
    {:ok, pid} = PairWorker.start_link(args)

    # Wait for async bootstrap to run
    Process.sleep(200)

    state = GenServer.call(pid, :get_state)
    assert state.id == "test_pair"
    assert state.status == :error
    assert state.error_reason =~ "WireGuard creation failed: :daemon_unresponsive"

    # Verify sandbox files were created
    assert File.exists?(state.wg_config_path)
    assert File.read!(state.wg_config_path) =~ "PrivateKey = wgpkey"

    # Clean up the process
    GenServer.stop(pid)
  end

  test "resolves Endpoint hostname to IP address in WireGuard configuration" do
    args = %{
      id: "test_pair",
      wg_config: """
      [Interface]
      PrivateKey = wgpkey

      [Peer]
      PublicKey = peerpubkey
      Endpoint = localhost:51820
      """,
      ts_auth_key: "tskey-12345"
    }

    # Start the worker
    {:ok, pid} = PairWorker.start_link(args)

    # Wait for async bootstrap to run
    Process.sleep(200)

    state = GenServer.call(pid, :get_state)

    # Verify configuration file exists and contains resolved IP (127.0.0.1 or ::1) instead of localhost
    assert File.exists?(state.wg_config_path)
    content = File.read!(state.wg_config_path)
    assert content =~ ~r/Endpoint = (127\.0\.0\.1|\[::1\]):51820/

    # Clean up the process
    GenServer.stop(pid)
  end

  test "falls back gracefully when Endpoint hostname fails to resolve" do
    args = %{
      id: "test_pair",
      wg_config: """
      [Interface]
      PrivateKey = wgpkey

      [Peer]
      PublicKey = peerpubkey
      Endpoint = non-existent-domain-xyz-123.com:51820
      """,
      ts_auth_key: "tskey-12345"
    }

    # Start the worker
    {:ok, pid} = PairWorker.start_link(args)

    # Wait for async bootstrap to run
    Process.sleep(200)

    state = GenServer.call(pid, :get_state)

    # Verify configuration file exists and still contains the original Endpoint domain
    assert File.exists?(state.wg_config_path)
    content = File.read!(state.wg_config_path)
    assert content =~ "Endpoint = non-existent-domain-xyz-123.com:51820"

    # Clean up the process
    GenServer.stop(pid)
  end

  test "pausing and resuming worker process" do
    args = %{
      id: "test_pair",
      wg_config: "[Interface]\nPrivateKey = wgpkey\n",
      ts_auth_key: "tskey-12345"
    }

    {:ok, pid} = PairWorker.start_link(args)
    Process.sleep(200)

    # State should be error due to daemon down
    state = GenServer.call(pid, :get_state)
    assert state.status == :error

    # Pause it
    {:ok, state} = GenServer.call(pid, :pause)
    assert state.status == :stopped

    # Resume it (will try to bootstrap again)
    {:ok, state} = GenServer.call(pid, :resume)
    assert state.status == :starting_wg

    GenServer.stop(pid)
  end

  test "automatically attempts to recover Tailscale when port exits unexpectedly" do
    original_config = Application.get_env(:hermit, :docker)

    Application.put_env(
      :hermit,
      :docker,
      original_config
      |> Keyword.put(:mock_error, nil)
    )

    on_exit(fn ->
      Application.put_env(:hermit, :docker, original_config)
      File.rm_rf!(Path.expand("storage/test_pair_ts_recovery", File.cwd!()))
    end)

    args = %{
      id: "test_pair_ts_recovery",
      wg_config: "[Interface]\nPrivateKey = wgpkey\n",
      ts_auth_key: "tskey-12345"
    }

    # Persist the pair in Ecto so get_state can query it during recovery
    {:ok, inbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.InboundProfile{
        name: "test_inbound_ts",
        type: "tailscale",
        config: %{"ts_auth_key" => args.ts_auth_key}
      })

    {:ok, outbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.OutboundProfile{
        name: "test_outbound_wg",
        type: "wireguard",
        config: %{"wg_config" => args.wg_config}
      })

    vpn_pair = %Hermit.Vpn.VpnPair{
      pair_id: args.id,
      inbound_profile_id: inbound_profile.id,
      outbound_profile_id: outbound_profile.id,
      status: "running",
      wg_status: "starting",
      ts_status: "starting"
    }

    _ = Hermit.Repo.insert!(vpn_pair, on_conflict: :replace_all, conflict_target: :pair_id)

    {:ok, pid} = PairWorker.start_link(args)
    # Wait for bootstrap to complete and transition to running
    wait_until_status(pid, :running)

    state = GenServer.call(pid, :get_state)
    assert state.status == :running
    assert state.wg_status == :running
    assert state.ts_status == :running
    assert is_port(state.ts_port)

    # Simulate TS port exit
    send(pid, {:EXIT, state.ts_port, :killed})
    Process.sleep(100)

    # State should now be error for ts, with overall status as error
    state = GenServer.call(pid, :get_state)
    assert state.status == :error
    assert state.ts_status == :error
    assert state.ts_error_reason =~ "Tailscale daemon exited unexpectedly"

    # Wait for recovery (5 seconds cooldown + some buffer)
    wait_until_status(pid, :running, 300)

    # State should be running again!
    state = GenServer.call(pid, :get_state)
    assert state.status == :running
    assert state.wg_status == :running
    assert state.ts_status == :running

    GenServer.stop(pid)
  end

  test "automatically attempts to recover WireGuard when namespace goes down" do
    original_config = Application.get_env(:hermit, :docker)

    Application.put_env(
      :hermit,
      :docker,
      original_config
      |> Keyword.put(:mock_error, nil)
    )

    on_exit(fn ->
      Application.put_env(:hermit, :docker, original_config)
      File.rm_rf!(Path.expand("storage/test_pair_wg_recovery", File.cwd!()))
    end)

    args = %{
      id: "test_pair_wg_recovery",
      wg_config: "[Interface]\nPrivateKey = wgpkey\n",
      ts_auth_key: "tskey-12345"
    }

    # Persist the pair in Ecto so get_state can query it during recovery
    {:ok, inbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.InboundProfile{
        name: "test_inbound_ts2",
        type: "tailscale",
        config: %{"ts_auth_key" => args.ts_auth_key}
      })

    {:ok, outbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.OutboundProfile{
        name: "test_outbound_wg2",
        type: "wireguard",
        config: %{"wg_config" => args.wg_config}
      })

    vpn_pair = %Hermit.Vpn.VpnPair{
      pair_id: args.id,
      inbound_profile_id: inbound_profile.id,
      outbound_profile_id: outbound_profile.id,
      status: "running",
      wg_status: "starting",
      ts_status: "starting"
    }

    _ = Hermit.Repo.insert!(vpn_pair, on_conflict: :replace_all, conflict_target: :pair_id)

    {:ok, pid} = PairWorker.start_link(args)
    wait_until_status(pid, :running)

    state = GenServer.call(pid, :get_state)
    assert state.status == :running

    # Delete storage directory to simulate WireGuard namespace disappearing (mock logic checks File.exists?)
    File.rm_rf!(state.storage_dir)

    # Force a metrics poll
    send(pid, :poll_metrics)
    Process.sleep(100)

    # State should now transition to error for wg, overall status as error
    state = GenServer.call(pid, :get_state)
    assert state.status == :error
    assert state.wg_status == :error
    assert state.wg_error_reason =~ "WireGuard namespace went down unexpectedly"

    # Wait for recovery (5 seconds cooldown + some buffer)
    wait_until_status(pid, :running, 300)

    # State should be running again!
    state = GenServer.call(pid, :get_state)
    assert state.status == :running
    assert state.wg_status == :running

    GenServer.stop(pid)
  end

  test "updates WireGuard configuration dynamically and saves to database" do
    args = %{
      id: "test_pair",
      wg_config: "[Interface]\nPrivateKey = wgpkey\n",
      ts_auth_key: "tskey-12345"
    }

    {:ok, inbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.InboundProfile{
        name: "test_inbound_ts",
        type: "tailscale",
        config: %{"ts_auth_key" => args.ts_auth_key}
      })

    {:ok, outbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.OutboundProfile{
        name: "test_outbound_wg",
        type: "wireguard",
        config: %{"wg_config" => args.wg_config}
      })

    vpn_pair = %Hermit.Vpn.VpnPair{
      pair_id: args.id,
      inbound_profile_id: inbound_profile.id,
      outbound_profile_id: outbound_profile.id,
      status: "running",
      wg_status: "stopped",
      ts_status: "stopped"
    }

    _ = Hermit.Repo.insert!(vpn_pair, on_conflict: :replace_all, conflict_target: :pair_id)

    {:ok, pid} = PairWorker.start_link(args)
    Process.sleep(200)

    # 1. Update when offline / GenServer not running - wait, GenServer is running here.
    new_config = "[Interface]\nPrivateKey = newpkey\nAddress = 10.0.0.3/24\n"
    assert {:ok, _} = PairWorker.update_wg_config("test_pair", new_config)

    # Check database was updated
    updated_pair = Hermit.Repo.get!(Hermit.Vpn.VpnPair, "test_pair")
    assert updated_pair.outbound_config["wg_config"] == new_config

    # Check memory state of running worker
    state = GenServer.call(pid, :get_state)
    assert state.wg_config_content == new_config

    # Check file on disk was updated
    assert File.read!(state.wg_config_path) =~ "PrivateKey = newpkey"

    GenServer.stop(pid)
  end

  test "updates WireGuard configuration dynamically when running and restarts both components" do
    original_config = Application.get_env(:hermit, :docker)

    Application.put_env(
      :hermit,
      :docker,
      original_config
      |> Keyword.put(:mock_error, nil)
    )

    on_exit(fn ->
      Application.put_env(:hermit, :docker, original_config)
    end)

    args = %{
      id: "test_pair_dynamic_run",
      wg_config: "[Interface]\nPrivateKey = wgpkey\n",
      ts_auth_key: "tskey-12345"
    }

    {:ok, inbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.InboundProfile{
        name: "test_inbound_ts",
        type: "tailscale",
        config: %{"ts_auth_key" => args.ts_auth_key}
      })

    {:ok, outbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.OutboundProfile{
        name: "test_outbound_wg",
        type: "wireguard",
        config: %{"wg_config" => args.wg_config}
      })

    vpn_pair = %Hermit.Vpn.VpnPair{
      pair_id: args.id,
      inbound_profile_id: inbound_profile.id,
      outbound_profile_id: outbound_profile.id,
      status: "running",
      wg_status: "starting",
      ts_status: "starting"
    }

    _ = Hermit.Repo.insert!(vpn_pair, on_conflict: :replace_all, conflict_target: :pair_id)

    {:ok, pid} = PairWorker.start_link(args)
    # Wait for bootstrap to complete and transition to running
    wait_until_status(pid, :running)

    state = GenServer.call(pid, :get_state)
    assert state.status == :running
    assert state.wg_status == :running
    assert state.ts_status == :running
    assert is_port(state.ts_port)

    # Now update WG config
    new_config = "[Interface]\nPrivateKey = newpkey\nAddress = 10.0.0.3/24\n"

    assert {:ok, restarted_state} =
             PairWorker.update_wg_config("test_pair_dynamic_run", new_config)

    # Check status transitioned to starting during restart
    assert restarted_state.wg_status == :starting
    assert restarted_state.ts_status == :starting
    assert is_nil(restarted_state.ts_port)

    # Wait for both to bootstrap and run again
    wait_until_status(pid, :running)

    state = GenServer.call(pid, :get_state)
    assert state.status == :running
    assert state.wg_status == :running
    assert state.ts_status == :running
    assert is_port(state.ts_port)

    GenServer.stop(pid)
  end

  test "updates Tailscale inbound configuration dynamically and saves to database" do
    args = %{
      id: "test_pair",
      wg_config: "[Interface]\nPrivateKey = wgpkey\n",
      ts_auth_key: "tskey-12345"
    }

    {:ok, inbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.InboundProfile{
        name: "test_inbound_ts",
        type: "tailscale",
        config: %{"ts_auth_key" => args.ts_auth_key}
      })

    {:ok, outbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.OutboundProfile{
        name: "test_outbound_wg",
        type: "wireguard",
        config: %{"wg_config" => args.wg_config}
      })

    vpn_pair = %Hermit.Vpn.VpnPair{
      pair_id: args.id,
      inbound_profile_id: inbound_profile.id,
      outbound_profile_id: outbound_profile.id,
      status: "running",
      wg_status: "stopped",
      ts_status: "stopped"
    }

    _ = Hermit.Repo.insert!(vpn_pair, on_conflict: :replace_all, conflict_target: :pair_id)

    {:ok, pid} = PairWorker.start_link(args)
    Process.sleep(200)

    # Update Tailscale inbound configuration
    new_inbound_config = %{
      "ts_auth_key" => "tskey-new",
      "advertise_exit_node" => false,
      "advertise_tags" => "tag:custom",
      "advertise_routes" => "192.168.1.0/24"
    }

    assert {:ok, _} = PairWorker.update_inbound_config("test_pair", new_inbound_config)

    # Check database was updated
    updated_pair = Hermit.Repo.get!(Hermit.Vpn.VpnPair, "test_pair")
    assert updated_pair.inbound_config["ts_auth_key"] == "tskey-new"
    assert updated_pair.inbound_config["advertise_exit_node"] == false
    assert updated_pair.inbound_config["advertise_tags"] == "tag:custom"
    assert updated_pair.inbound_config["advertise_routes"] == "192.168.1.0/24"

    # Check memory state of running worker
    state = GenServer.call(pid, :get_state)
    assert state.inbound_config["ts_auth_key"] == "tskey-new"
    assert state.inbound_config["advertise_exit_node"] == false
    assert state.inbound_config["advertise_tags"] == "tag:custom"
    assert state.inbound_config["advertise_routes"] == "192.168.1.0/24"

    GenServer.stop(pid)
  end

  test "initializes inbound and outbound configurations with custom login server" do
    args = %{
      id: "test_pair",
      wg_config: "[Interface]\nPrivateKey = wgpkey\n",
      ts_auth_key: "tskey-12345",
      login_server: "https://my-headscale.com"
    }

    {:ok, inbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.InboundProfile{
        name: "test_inbound_ts",
        type: "tailscale",
        config: %{"ts_auth_key" => args.ts_auth_key, "login_server" => args.login_server}
      })

    {:ok, outbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.OutboundProfile{
        name: "test_outbound_wg",
        type: "wireguard",
        config: %{"wg_config" => args.wg_config}
      })

    vpn_pair = %Hermit.Vpn.VpnPair{
      pair_id: args.id,
      inbound_profile_id: inbound_profile.id,
      outbound_profile_id: outbound_profile.id,
      status: "running",
      wg_status: "stopped",
      ts_status: "stopped"
    }

    _ = Hermit.Repo.insert!(vpn_pair, on_conflict: :replace_all, conflict_target: :pair_id)

    {:ok, pid} = PairWorker.start_link(args)
    Process.sleep(200)

    state = GenServer.call(pid, :get_state)
    assert state.inbound_config["login_server"] == "https://my-headscale.com"
    assert state.inbound_config["ts_auth_key"] == "tskey-12345"

    GenServer.stop(pid)
  end

  test "stop_wg stops inbound (Tailscale) and resets metrics to default keys" do
    original_config = Application.get_env(:hermit, :docker)

    Application.put_env(
      :hermit,
      :docker,
      original_config
      |> Keyword.put(:mock_error, nil)
    )

    on_exit(fn ->
      Application.put_env(:hermit, :docker, original_config)
      File.rm_rf!(Path.expand("storage/test_pair_stop_wg", File.cwd!()))
    end)

    args = %{
      id: "test_pair_stop_wg",
      wg_config: "[Interface]\nPrivateKey = wgpkey\n",
      ts_auth_key: "tskey-12345"
    }

    {:ok, inbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.InboundProfile{
        name: "test_inbound_ts3",
        type: "tailscale",
        config: %{"ts_auth_key" => args.ts_auth_key}
      })

    {:ok, outbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.OutboundProfile{
        name: "test_outbound_wg3",
        type: "wireguard",
        config: %{"wg_config" => args.wg_config}
      })

    vpn_pair = %Hermit.Vpn.VpnPair{
      pair_id: args.id,
      inbound_profile_id: inbound_profile.id,
      outbound_profile_id: outbound_profile.id,
      status: "running",
      wg_status: "starting",
      ts_status: "starting"
    }

    _ = Hermit.Repo.insert!(vpn_pair, on_conflict: :replace_all, conflict_target: :pair_id)

    {:ok, pid} = PairWorker.start_link(args)
    # Wait for bootstrap to complete and transition to running
    Process.sleep(300)

    # Confirm it is running and ts_port is active
    state = GenServer.call(pid, :get_state)
    assert state.wg_status == :running
    assert state.ts_status == :running
    assert is_port(state.ts_port)

    # Perform stop_wg
    {:ok, state} = GenServer.call(pid, {:stop_wg})

    # Assert both wg and ts are stopped
    assert state.wg_status == :stopped
    assert state.ts_status == :stopped
    assert is_nil(state.ts_port)

    # Assert metrics have default keys and values (e.g. ts_backend_state is "Offline")
    assert state.metrics.ts_backend_state == "Offline"
    assert state.metrics.ts_user == "Unknown"
    assert state.metrics.ts_ips == []

    GenServer.stop(pid)
  end

  test "bootstrap fails if outbound profile is already in use by another active tunnel" do
    wg_config = "[Interface]\nPrivateKey = wgpkey\n"
    ts_auth_key = "tskey-12345"

    {:ok, inbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.InboundProfile{
        name: "test_inbound_conflict",
        type: "tailscale",
        config: %{"ts_auth_key" => ts_auth_key}
      })

    {:ok, outbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.OutboundProfile{
        name: "test_outbound_conflict",
        type: "wireguard",
        config: %{"wg_config" => wg_config}
      })

    # Create active pair_a in the database using the same profile
    pair_a = %Hermit.Vpn.VpnPair{
      pair_id: "pair_a",
      inbound_profile_id: inbound_profile.id,
      outbound_profile_id: outbound_profile.id,
      status: "running",
      wg_status: "running",
      ts_status: "running"
    }

    _ = Hermit.Repo.insert!(pair_a)

    # Create pair_b in the database that will try to start
    pair_b = %Hermit.Vpn.VpnPair{
      pair_id: "pair_b",
      inbound_profile_id: inbound_profile.id,
      outbound_profile_id: outbound_profile.id,
      status: "running",
      wg_status: "starting",
      ts_status: "starting"
    }

    _ = Hermit.Repo.insert!(pair_b)

    args = %{
      id: "pair_b",
      wg_config: wg_config,
      ts_auth_key: ts_auth_key
    }

    # Start the worker for pair_b
    {:ok, pid} = PairWorker.start_link(args)
    # Wait for bootstrap
    Process.sleep(250)

    # Verify that the worker failed to bootstrap because the profile is in use by pair_a
    state = GenServer.call(pid, :get_state)
    assert state.wg_status == :error

    assert state.wg_error_reason ==
             "Outbound profile is already in use by active tunnel 'pair_a'."

    GenServer.stop(pid)
  end

  test "starting WireGuard alone starts the metrics timer and schedules poll" do
    original_config = Application.get_env(:hermit, :docker)

    Application.put_env(
      :hermit,
      :docker,
      original_config
      |> Keyword.put(:mock_error, nil)
    )

    on_exit(fn ->
      Application.put_env(:hermit, :docker, original_config)
      File.rm_rf!(Path.expand("storage/test_pair_start_wg_alone", File.cwd!()))
    end)

    args = %{
      id: "test_pair_start_wg_alone",
      wg_config: "[Interface]\nPrivateKey = wgpkey\n",
      ts_auth_key: "tskey-12345"
    }

    # Persist the pair with wg_status = stopped and ts_status = stopped
    {:ok, inbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.InboundProfile{
        name: "test_inbound_ts_alone",
        type: "tailscale",
        config: %{"ts_auth_key" => args.ts_auth_key}
      })

    {:ok, outbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.OutboundProfile{
        name: "test_outbound_wg_alone",
        type: "wireguard",
        config: %{"wg_config" => args.wg_config}
      })

    vpn_pair = %Hermit.Vpn.VpnPair{
      pair_id: args.id,
      inbound_profile_id: inbound_profile.id,
      outbound_profile_id: outbound_profile.id,
      status: "stopped",
      wg_status: "stopped",
      ts_status: "stopped"
    }

    _ = Hermit.Repo.insert!(vpn_pair, on_conflict: :replace_all, conflict_target: :pair_id)

    {:ok, pid} = PairWorker.start_link(args)
    Process.sleep(200)

    # Initial state should be stopped for both
    state = GenServer.call(pid, :get_state)
    assert state.wg_status == :stopped
    assert state.ts_status == :stopped
    assert is_nil(state.metrics_timer)

    # Start WireGuard
    {:ok, _updated_state} = GenServer.call(pid, {:start_wg})
    # Wait for bootstrap_wg continue to run
    Process.sleep(300)

    state = GenServer.call(pid, :get_state)
    assert state.wg_status == :running
    assert state.ts_status == :stopped
    # The metrics timer should be active
    assert is_reference(state.metrics_timer)

    # Stop WireGuard
    {:ok, state} = GenServer.call(pid, {:stop_wg})
    assert state.wg_status == :stopped
    # The metrics timer should be cancelled (nil)
    assert is_nil(state.metrics_timer)

    GenServer.stop(pid)
  end

  test "starting with local outbound starts both successfully" do
    original_config = Application.get_env(:hermit, :docker)

    Application.put_env(
      :hermit,
      :docker,
      original_config
      |> Keyword.put(:mock_error, nil)
    )

    on_exit(fn ->
      Application.put_env(:hermit, :docker, original_config)
      File.rm_rf!(Path.expand("storage/test_pair_local", File.cwd!()))
    end)

    args = %{
      id: "test_pair_local",
      ts_auth_key: "tskey-12345"
    }

    # Persist local outbound and tailscale inbound profiles
    {:ok, inbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.InboundProfile{
        name: "test_inbound_ts_local",
        type: "tailscale",
        config: %{"ts_auth_key" => args.ts_auth_key}
      })

    {:ok, outbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.OutboundProfile{
        name: "test_outbound_local_profile",
        type: "local",
        config: %{}
      })

    vpn_pair = %Hermit.Vpn.VpnPair{
      pair_id: args.id,
      inbound_profile_id: inbound_profile.id,
      outbound_profile_id: outbound_profile.id,
      status: "running",
      wg_status: "starting",
      ts_status: "starting"
    }

    _ = Hermit.Repo.insert!(vpn_pair, on_conflict: :replace_all, conflict_target: :pair_id)

    {:ok, pid} = PairWorker.start_link(args)
    # Wait for bootstrap_wg and bootstrap_ts to complete
    Process.sleep(300)

    state = GenServer.call(pid, :get_state)
    assert state.wg_status == :running
    assert state.ts_status == :running
    assert state.outbound_module == Hermit.Vpn.Outbound.Local
    assert state.outbound_if == "eth0"

    GenServer.stop(pid)
  end

  test "starting and stopping worker with proxy inbound" do
    storage_dir = Path.expand("storage/test_pair_proxy", File.cwd!())
    File.rm_rf!(storage_dir)

    on_exit(fn ->
      File.rm_rf!(storage_dir)
    end)

    args = %{
      id: "test_pair_proxy",
      inbound_type: "proxy",
      inbound_config: %{"port" => 1080},
      outbound_type: "local",
      outbound_config: %{}
    }

    {:ok, inbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.InboundProfile{
        name: "test_inbound_proxy",
        type: "proxy",
        config: %{"port" => 1080}
      })

    {:ok, outbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.OutboundProfile{
        name: "test_outbound_local_proxy",
        type: "local",
        config: %{}
      })

    vpn_pair = %Hermit.Vpn.VpnPair{
      pair_id: args.id,
      inbound_profile_id: inbound_profile.id,
      outbound_profile_id: outbound_profile.id,
      status: "running",
      wg_status: "starting",
      ts_status: "starting"
    }

    _ = Hermit.Repo.insert!(vpn_pair, on_conflict: :replace_all, conflict_target: :pair_id)

    {:ok, pid} = PairWorker.start_link(args)
    Process.sleep(300)

    state = GenServer.call(pid, :get_state)
    assert state.inbound_type == "proxy"
    assert is_pid(state.ts_port)

    assert GenServer.stop(pid) == :ok
  end

  test "measures latency periodically during metrics poll" do
    original_config = Application.get_env(:hermit, :docker)

    Application.put_env(
      :hermit,
      :docker,
      original_config
      |> Keyword.put(:mock_error, nil)
    )

    on_exit(fn ->
      Application.put_env(:hermit, :docker, original_config)
    end)

    args = %{
      id: "test_pair",
      wg_config: "[Interface]\nPrivateKey = wgpkey\n",
      ts_auth_key: "tskey-12345"
    }

    {:ok, pid} = PairWorker.start_link(args)
    # Register a mock UI session so the ping measurement is activated
    Registry.register(Hermit.Vpn.Registry, "ui_session:test", :active)
    # Wait for bootstrap to complete and transition to running
    wait_until_status(pid, :running)

    # Force a metrics poll
    send(pid, :poll_metrics)

    # Wait for the async task to spawn and send result
    Process.sleep(100)

    state = GenServer.call(pid, :get_state)
    assert is_integer(state.metrics.latency)
    assert state.metrics.latency >= 20 and state.metrics.latency <= 80

    GenServer.stop(pid)
  end

  test "gracefully handles closed port during bootstrap without crashing" do
    original_config = Application.get_env(:hermit, :docker)

    Application.put_env(
      :hermit,
      :docker,
      original_config
      |> Keyword.put(:mock_error, nil)
    )

    on_exit(fn ->
      Application.put_env(:hermit, :docker, original_config)
      File.rm_rf!(Path.expand("storage/test_pair_closed_port", File.cwd!()))
    end)

    args = %{
      id: "test_pair_closed_port",
      wg_config: "[Interface]\nPrivateKey = wgpkey\n",
      ts_auth_key: "tskey-12345"
    }

    # Start the worker
    {:ok, pid} = PairWorker.start_link(args)

    # Use sys to replace the inbound module with ClosedPortInbound
    :sys.replace_state(pid, fn state ->
      %{state | inbound_module: ClosedPortInbound}
    end)

    # Set state back to :starting for Tailscale and clear bootstrap_task to trigger a new bootstrap
    :sys.replace_state(pid, fn state ->
      %{state | wg_status: :running, ts_status: :starting, bootstrap_task: nil}
    end)

    # Trigger health check/bootstrap
    send(pid, {:check_wg_health, 10})

    # Wait for the Task to start, execute, and complete
    Process.sleep(200)

    # Check that ts_status transitioned to :error instead of crashing the process
    state = GenServer.call(pid, :get_state)
    assert state.ts_status == :error
    assert state.ts_error_reason =~ "Tailscale failed: :port_closed"

    GenServer.stop(pid)
  end

  test "diagnose_wg_handshake_failure handles missing ping without crashing process" do
    args = %{
      id: "test_pair_diag",
      wg_config: """
      [Interface]
      PrivateKey = wgpkey123
      [Peer]
      PublicKey = peerkey123
      Endpoint = 1.2.3.4:51820
      """,
      ts_auth_key: "tskey-12345"
    }

    {:ok, pid} = PairWorker.start_link(args)
    send(pid, {:check_wg_health, 0})
    Process.sleep(100)

    state = GenServer.call(pid, :get_state)
    assert state.wg_status == :error

    assert state.wg_error_reason =~ "Endpoint Unreachable" or
             state.wg_error_reason =~ "Handshake Refused"

    GenServer.stop(pid)
  end

  test "starting and stopping worker with Cloudflare WARP NAT64 outbound" do
    original_config = Application.get_env(:hermit, :docker)

    Application.put_env(
      :hermit,
      :docker,
      original_config
      |> Keyword.put(:mock_error, nil)
    )

    storage_dir = Path.expand("storage/test_pair_warp_us", File.cwd!())
    File.rm_rf!(storage_dir)

    on_exit(fn ->
      Application.put_env(:hermit, :docker, original_config)
      Hermit.Vpn.Outbound.WarpBridge.release_bridge("test_pair_warp_us")
      File.rm_rf!(storage_dir)
    end)

    args = %{
      id: "test_pair_warp_us",
      ts_auth_key: "tskey-warp-test",
      outbound_type: "warp",
      outbound_config: %{"region" => "us_fremont"}
    }

    {:ok, inbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.InboundProfile{
        name: "test_inbound_ts_warp",
        type: "tailscale",
        config: %{"ts_auth_key" => args.ts_auth_key}
      })

    {:ok, outbound_profile} =
      Hermit.Repo.insert(%Hermit.Vpn.OutboundProfile{
        name: "test_outbound_warp_us",
        type: "warp",
        config: %{"region" => "us_fremont"}
      })

    vpn_pair = %Hermit.Vpn.VpnPair{
      pair_id: args.id,
      inbound_profile_id: inbound_profile.id,
      outbound_profile_id: outbound_profile.id,
      outbound_type: "warp",
      outbound_config: %{"region" => "us_fremont"},
      status: "running",
      wg_status: "starting",
      ts_status: "starting"
    }

    _ = Hermit.Repo.insert!(vpn_pair, on_conflict: :replace_all, conflict_target: :pair_id)

    {:ok, pid} = PairWorker.start_link(args)
    :ok = wait_until_status(pid, :running)

    state = GenServer.call(pid, :get_state)
    assert state.wg_status == :running
    assert state.ts_status == :running
    assert state.outbound_module == Hermit.Vpn.Outbound.Warp
    assert state.outbound_if == "wg0"

    wg_conf = File.read!(Path.join(storage_dir, "wg0.conf"))
    assert wg_conf =~ "Endpoint = [2602:fc59:b0:64::a29f:c001]:2408"
    assert wg_conf =~ "MTU = 1280"
    assert MapSet.member?(Hermit.Vpn.Outbound.WarpBridge.active_pairs(), "test_pair_warp_us")

    GenServer.stop(pid)
    refute MapSet.member?(Hermit.Vpn.Outbound.WarpBridge.active_pairs(), "test_pair_warp_us")
  end

  test "recovery_backoff_ms/1 backs off exponentially from 5s and caps at 60s" do
    assert PairWorker.recovery_backoff_ms(0) == 5_000
    assert PairWorker.recovery_backoff_ms(1) == 10_000
    assert PairWorker.recovery_backoff_ms(2) == 20_000
    assert PairWorker.recovery_backoff_ms(3) == 40_000
    assert PairWorker.recovery_backoff_ms(4) == 60_000
    assert PairWorker.recovery_backoff_ms(9) == 60_000
  end

  test "PairMetrics.should_poll_inbound?/1 throttles offline inbound polls to 30s and healthy polls to 300s" do
    alias Hermit.Vpn.PairMetrics
    now = System.system_time(:second)

    offline_recent = %{
      inbound_module: Hermit.Vpn.Inbound.Tailscale,
      metrics: %{ts_ips: [], ts_backend_state: "Offline", inbound_fetched_at: now - 10}
    }

    offline_due = %{
      inbound_module: Hermit.Vpn.Inbound.Tailscale,
      metrics: %{ts_ips: [], ts_backend_state: "Offline", inbound_fetched_at: now - 31}
    }

    healthy_recent = %{
      inbound_module: Hermit.Vpn.Inbound.Tailscale,
      metrics: %{
        ts_ips: ["100.64.0.1"],
        ts_backend_state: "Running",
        inbound_fetched_at: now - 60
      }
    }

    healthy_due = %{
      inbound_module: Hermit.Vpn.Inbound.Tailscale,
      metrics: %{
        ts_ips: ["100.64.0.1"],
        ts_backend_state: "Running",
        inbound_fetched_at: now - 301
      }
    }

    refute PairMetrics.should_poll_inbound?(offline_recent)
    assert PairMetrics.should_poll_inbound?(offline_due)
    refute PairMetrics.should_poll_inbound?(healthy_recent)
    assert PairMetrics.should_poll_inbound?(healthy_due)
  end

  test "resets wg_retry_count independently of ts_status after 60s stability and preserves counts before 60s" do
    original_config = Application.get_env(:hermit, :docker)
    Application.put_env(:hermit, :docker, Keyword.put(original_config, :mock_error, nil))

    storage_dir = Path.expand("storage/test_pair_retry_reset", File.cwd!())
    File.mkdir_p!(storage_dir)

    on_exit(fn ->
      Application.put_env(:hermit, :docker, original_config)
      File.rm_rf!(storage_dir)
    end)

    now = System.system_time(:second)

    base_state = %PairWorker{
      id: "test_pair_retry_reset",
      wg_container_name: "hermit_wg_test_pair_retry_reset",
      storage_dir: storage_dir,
      status: :running,
      wg_status: :running,
      ts_status: :stopped,
      started_at: nil,
      wg_started_at: now - 10,
      wg_retry_count: 3,
      ts_retry_count: 4,
      metrics: %{inbound_fetched_at: now},
      inbound_module: Hermit.Vpn.Inbound.Tailscale,
      outbound_module: Hermit.Vpn.Outbound.Local
    }

    # Before 60s stability: wg_retry_count must stay intact
    {:noreply, after_short_wg} = PairWorker.handle_info(:poll_metrics, base_state)
    Process.cancel_timer(after_short_wg.metrics_timer)
    assert after_short_wg.wg_retry_count == 3
    assert after_short_wg.ts_retry_count == 4

    # After 60s WG stability with TS still stopped (started_at: nil): wg_retry_count resets
    stable_wg_state = %{base_state | wg_started_at: now - 61}
    {:noreply, after_stable_wg} = PairWorker.handle_info(:poll_metrics, stable_wg_state)
    Process.cancel_timer(after_stable_wg.metrics_timer)
    assert after_stable_wg.wg_retry_count == 0
    assert after_stable_wg.ts_retry_count == 4

    # TS running < 60s keeps ts_retry_count; TS running >= 60s resets ts_retry_count
    short_ts_state = %{base_state | ts_status: :running, started_at: now - 10}
    {:noreply, after_short_ts} = PairWorker.handle_info(:poll_metrics, short_ts_state)
    Process.cancel_timer(after_short_ts.metrics_timer)
    assert after_short_ts.ts_retry_count == 4

    stable_ts_state = %{base_state | ts_status: :running, started_at: now - 61}
    {:noreply, after_stable_ts} = PairWorker.handle_info(:poll_metrics, stable_ts_state)
    Process.cancel_timer(after_stable_ts.metrics_timer)
    assert after_stable_ts.ts_retry_count == 0
  end

  defp wait_until_status(pid, target_status, attempts \\ 300)

  defp wait_until_status(_pid, target_status, 0) do
    flunk("Timed out waiting for status #{inspect(target_status)}")
  end

  defp wait_until_status(pid, target_status, attempts) do
    state = GenServer.call(pid, :get_state)

    if state.status == target_status do
      :ok
    else
      Process.sleep(20)
      wait_until_status(pid, target_status, attempts - 1)
    end
  end
end

defmodule ClosedPortInbound do
  @behaviour Hermit.Vpn.Inbound

  @impl true
  def bootstrap(_id, _outbound_if, _storage_dir, _config) do
    # Open a dummy port and close it to simulate a closed port
    port = Port.open({:spawn, "true"}, [:binary])
    Port.close(port)
    {:ok, port}
  end

  @impl true
  def cleanup(_id, _storage_dir), do: :ok

  @impl true
  def get_status(_id, _storage_dir), do: :stopped

  @impl true
  def get_network_info(_id, _storage_dir), do: %{}

  @impl true
  def approve_exit_node(_id), do: :ok

  @impl true
  def update_settings(_id, _config), do: {:ok, :updated}
end
