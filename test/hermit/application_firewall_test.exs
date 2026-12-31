defmodule Hermit.ApplicationFirewallTest do
  use ExUnit.Case, async: true

  describe "iptables_rule_needs_reposition?/3" do
    test "detects rules displaced below ts-input and duplicated rules" do
      displaced_input = """
      -P INPUT ACCEPT
      -A INPUT -j YJ-FIREWALL-INPUT
      -A INPUT -j ts-input
      -A INPUT -i wg+ -j ACCEPT
      -A INPUT -i wg+ -j ACCEPT
      -A INPUT -i vh+ -j ACCEPT
      -A INPUT -i loc+ -j ACCEPT
      -A INPUT -i dns_h+ -j ACCEPT
      """

      assert Hermit.Application.iptables_rule_needs_reposition?(
               displaced_input,
               "-A INPUT -i dns_h+ -j ACCEPT",
               "-A INPUT -j ts-input"
             )

      assert Hermit.Application.iptables_rule_needs_reposition?(
               displaced_input,
               "-A INPUT -i wg+ -j ACCEPT",
               "-A INPUT -j ts-input"
             )
    end

    test "returns false when rule appears once above ts-input" do
      clean_input = """
      -P INPUT ACCEPT
      -A INPUT -i dns_h+ -j ACCEPT
      -A INPUT -i loc+ -j ACCEPT
      -A INPUT -i vh+ -j ACCEPT
      -A INPUT -i wg+ -j ACCEPT
      -A INPUT -j YJ-FIREWALL-INPUT
      -A INPUT -j ts-input
      """

      refute Hermit.Application.iptables_rule_needs_reposition?(
               clean_input,
               "-A INPUT -i dns_h+ -j ACCEPT",
               "-A INPUT -j ts-input"
             )

      refute Hermit.Application.iptables_rule_needs_reposition?(
               clean_input,
               "-A INPUT -i wg+ -j ACCEPT",
               "-A INPUT -j ts-input"
             )
    end

    test "returns true when rule is missing" do
      chain_output = """
      -P INPUT ACCEPT
      -A INPUT -j ts-input
      """

      assert Hermit.Application.iptables_rule_needs_reposition?(
               chain_output,
               "-A INPUT -i dns_h+ -j ACCEPT",
               "-A INPUT -j ts-input"
             )
    end

    test "handles FORWARD chain barrier ts-forward cleanly" do
      clean_forward = """
      -P FORWARD ACCEPT
      -A FORWARD -i dns_h+ -j ACCEPT
      -A FORWARD -o dns_h+ -j ACCEPT
      -A FORWARD -j ts-forward
      """

      displaced_forward = """
      -P FORWARD ACCEPT
      -A FORWARD -j ts-forward
      -A FORWARD -o dns_h+ -j ACCEPT
      -A FORWARD -i dns_h+ -j ACCEPT
      """

      refute Hermit.Application.iptables_rule_needs_reposition?(
               clean_forward,
               "-A FORWARD -i dns_h+ -j ACCEPT",
               "-A FORWARD -j ts-forward"
             )

      assert Hermit.Application.iptables_rule_needs_reposition?(
               displaced_forward,
               "-A FORWARD -i dns_h+ -j ACCEPT",
               "-A FORWARD -j ts-forward"
             )
    end

    test "when barrier jump is absent, keeps single rule and flags duplicates" do
      single = """
      -P INPUT ACCEPT
      -A INPUT -i dns_h+ -j ACCEPT
      """

      duplicated = """
      -P INPUT ACCEPT
      -A INPUT -i dns_h+ -j ACCEPT
      -A INPUT -i dns_h+ -j ACCEPT
      """

      refute Hermit.Application.iptables_rule_needs_reposition?(
               single,
               "-A INPUT -i dns_h+ -j ACCEPT",
               "-A INPUT -j ts-input"
             )

      assert Hermit.Application.iptables_rule_needs_reposition?(
               duplicated,
               "-A INPUT -i dns_h+ -j ACCEPT",
               "-A INPUT -j ts-input"
             )
    end
  end

  describe "hermit_daemon_cmdline?/2" do
    test "matches Hermit netns tailscaled and 3proxy processes" do
      dns_cmd =
        "tailscaled\0--socket=/run/tailscaled.dns_1.socket\0--state=/var/lib/hermit/dns_1/tailscaled.state"

      pair_cmd =
        "tailscaled\0--socket=/run/tailscaled.sg_cf_1.socket\0--state=/var/lib/hermit/sg_cf_1/tailscale/tailscaled.state"

      proxy_cmd = "/opt/hermit/bin/3proxy\0/var/lib/hermit/sg_cf_1/3proxy.cfg"

      assert Hermit.Application.hermit_daemon_cmdline?(dns_cmd, "/var/lib/hermit")
      assert Hermit.Application.hermit_daemon_cmdline?(pair_cmd, "/var/lib/hermit")
      assert Hermit.Application.hermit_daemon_cmdline?(proxy_cmd, "/var/lib/hermit")
    end

    test "rejects host tailscaled and unrelated processes" do
      host_ts_cmd =
        "/usr/sbin/tailscaled\0--state=/var/lib/tailscale/tailscaled.state\0--socket=/run/tailscale/tailscaled.sock\0--port=41641"

      other_cmd = "/usr/bin/python3\0/opt/app/server.py"

      refute Hermit.Application.hermit_daemon_cmdline?(host_ts_cmd, "/var/lib/hermit")
      refute Hermit.Application.hermit_daemon_cmdline?(other_cmd, "/var/lib/hermit")
      refute Hermit.Application.hermit_daemon_cmdline?(nil, "/var/lib/hermit")
    end
  end
end
