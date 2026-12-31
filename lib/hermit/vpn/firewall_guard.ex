defmodule Hermit.Vpn.FirewallGuard do
  @moduledoc """
  Periodically reconciles host iptables/ip6tables rules on Linux so that
  Hermit interface ACCEPT rules stay positioned above Tailscale's `ts-input`
  and `ts-forward` jump chains even if host `tailscaled` reloads its firewall.
  """
  use GenServer
  require Logger

  @reconcile_interval_ms 60_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    if :os.type() == {:unix, :linux} and not Hermit.mock?() do
      schedule_reconcile()
    end

    {:ok, %{}}
  end

  @impl true
  def handle_info(:reconcile, state) do
    try do
      Hermit.Application.setup_iptables_host(false)
    rescue
      e ->
        Logger.warning("FirewallGuard: failed to reconcile host iptables: #{inspect(e)}")
    end

    schedule_reconcile()
    {:noreply, state}
  end

  defp schedule_reconcile do
    Process.send_after(self(), :reconcile, @reconcile_interval_ms)
  end
end
