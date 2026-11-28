# SPDX-FileCopyrightText: 2026 Nabil Servais
#
# SPDX-License-Identifier: Apache-2.0

defmodule HelloUz801.Modem.IPv6 do
  @moduledoc """
  Brings up the IPv6 half of the modem data call and applies it to the host.

  VintageNet 0.13 has no IPv6 interface support, so `VintageNetQMI` only ever
  starts an IPv4 call: 3GPP profile 1 with `ip_family: 4`. The UZ801's modem
  reports `IPV4V6` on profile 3 (the default context, which both the stock
  firmware and `HelloUz801.Modem`'s `AT+CGDCONT` setup leave in place), so the
  IPv6 call can be started over QMI without disturbing the IPv4 call that
  VintageNet owns:

    1. start the call on profile 3 with `ip_family: 6`, binding the legacy
       A2_MUX_RMNET0 data port the BAM-DMUX firmware expects first,
    2. read the assigned address, prefix, gateway, MTU and DNS servers from
       WDS Get Current Settings (IPv6),
    3. apply them to `wwan0` (`ip -6 addr replace`, a default route via the
       advertised gateway) and add the DNS servers to the VM's resolver.

  Every step is idempotent (`addr replace` / `route replace`), so re-running
  this on a reconnect is safe. `stop/0` tears the call down again, which is
  what a switch back to IPv4-only would need.

  ## The stock firmware's auto-activated context

  The UZ801's stock modem firmware brings its default `IPV4V6` PDP context up
  by itself as soon as it attaches (`AT+CGACT?` reports context 3 active, and
  `AT+CGPADDR=3` an IPv6 address). A QMI Start Network Interface on profile 3
  then answers `:no_effect`, and WDS Get Current Settings on the same QMI
  client reports the VintageNet IPv4 call instead — with or without a packet
  data handle. When that happens this module returns `:no_ipv6_settings` and
  leaves the host alone, because the only handle on that IPv6 address is the
  AT channel; the address/route/DNS pair only becomes available over QMI when
  the modem lets the start through (observed after the context was
  deactivated). The data path is a separate problem anyway: nothing reaches
  `wwan0` until BAM-DMUX/A2-mux forwarding and DHCP work.
  """

  require Logger

  @ifname "wwan0"

  # The modem's default 3GPP profile. It is the one that answers with
  # `IPV4V6`, and the one whose IPv6 call the firmware accepts while profile 1
  # is already in use for VintageNet's IPv4 call (which returns `:no_effect`
  # on profile 1 for that reason).
  @profile 3

  # A2_MUX_RMNET0: the SIO port the UZ801's BAM-DMUX firmware expects on the
  # legacy Bind Data Port request before a call starts.
  @data_port 0x0E04

  @doc """
  Start the IPv6 call and apply the result to the host.

  Options:

  * `:attempts` - attempts before giving up while the modem is not ready
    (default `6`)
  * `:delay` - milliseconds to wait between attempts (default `5_000`)
  """
  @spec start(keyword()) :: :ok | {:error, term()}
  def start(opts \\ []) do
    attempts = Keyword.get(opts, :attempts, 24)
    delay = Keyword.get(opts, :delay, 5_000)
    attempt(attempts, delay)
  end

  @doc """
  Stop the IPv6 call and remove the address and route installed by `start/1`.

  Returns `:ok` when there was no IPv6 call to stop.
  """
  @spec stop(keyword()) :: :ok | {:error, term()}
  def stop(opts \\ []) do
    case :persistent_term.get({__MODULE__, :packet_data_handle}, nil) do
      nil ->
        :ok

      handle ->
        :persistent_term.erase({__MODULE__, :packet_data_handle})
        _ = uninstall()
        QMI.WirelessData.stop_network_interface(qmi_name(), handle, call_opts(opts))
    end
  end

  @doc """
  The settings last applied to the host, or `nil` when the call never came up.
  """
  @spec last_settings() :: map() | nil
  def last_settings() do
    :persistent_term.get({__MODULE__, :settings}, nil)
  end

  defp attempt(attempts, delay) do
    case start_call() do
      {:ok, settings} ->
        install(settings)

      {:error, reason} when attempts > 1 ->
        # VintageNetQMI starts the modem's QMI instance asynchronously after
        # `VintageNet.configure/2` returns, so the first attempts can land
        # before there is anything to call.
        Logger.debug("modem: IPv6 call not up yet (#{inspect(reason)}), retrying")
        Process.sleep(delay)
        attempt(attempts - 1, delay)

      {:error, reason} ->
        Logger.warning("modem: IPv6 call failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp start_call() do
    # The QMI driver exits when the modem's QMI instance or its client-id
    # cache is not running (which is the normal state right after boot), so
    # turn that exit into a retryable error instead of taking the boot task
    # down with it.
    guarded(fn -> start_and_read(qmi_name()) end)
  end

  defp start_and_read(qmi) do
    case start_result(qmi) do
      {:ok, handle} -> read_settings(qmi, handle)
      other -> other
    end
  end

  defp start_result(qmi) do
    case QMI.WirelessData.start_network_interface(qmi,
           profile_3gpp_index: @profile,
           ip_family: 6,
           data_port: @data_port,
           timeout: 30_000
         ) do
      {:ok, %{packet_data_handle: handle}} ->
        :persistent_term.put({__MODULE__, :packet_data_handle}, handle)
        {:ok, handle}

      # The modem answers `:no_effect` when it has already activated this
      # context by itself; the call is up, so the current settings are worth a
      # read. (On the stock UZ801 firmware this is what happens on every boot
      # and the settings then describe the IPv4 call; see the moduledoc.)
      {:error, :no_effect} ->
        {:ok, nil}

      other ->
        other
    end
  end

  defp read_settings(qmi, nil) do
    QMI.WirelessData.get_current_settings(qmi, 6, timeout: 15_000)
    |> with_ipv6_address()
  end

  defp read_settings(qmi, handle) do
    QMI.WirelessData.get_current_settings(qmi, 6,
      packet_data_handle: handle,
      timeout: 15_000
    )
    |> with_ipv6_address()
  end

  defp with_ipv6_address({:ok, settings}) do
    if is_binary(settings[:ipv6_address]) and settings[:ipv6_address] != "" do
      {:ok, settings}
    else
      {:error, :no_ipv6_settings}
    end
  end

  defp with_ipv6_address(other), do: other

  defp guarded(fun) do
    fun.()
  catch
    :exit, reason -> {:error, {:qmi_exit, reason}}
  end

  defp install(settings) do
    with {:ok, address, prefix} <- address(settings),
         :ok <- ip6(["addr", "replace", "#{address}/#{prefix}", "dev", @ifname]),
         :ok <- ip(["link", "set", "dev", @ifname, "up"]),
         :ok <- route(settings) do
      :persistent_term.put({__MODULE__, :settings}, settings)
      add_name_servers(settings)

      Logger.info(
        "modem: IPv6 #{address}/#{prefix} on #{@ifname}" <>
          " (gateway #{inspect(settings[:ipv6_gateway])}, mtu #{inspect(settings[:ipv6_mtu])})"
      )

      :ok
    end
  end

  defp uninstall() do
    settings = :persistent_term.get({__MODULE__, :settings}, %{})
    :persistent_term.erase({__MODULE__, :settings})

    case address(settings) do
      {:ok, address, prefix} ->
        _ = ip6(["addr", "del", "#{address}/#{prefix}", "dev", @ifname])
        _ = ip6(["route", "del", "default", "dev", @ifname])
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The address and the prefix length arrive in separate TLVs; without both of
  # them there is nothing sensible to put on the interface.
  defp address(settings) do
    with address when is_binary(address) and address != "" <- settings[:ipv6_address],
         prefix when is_integer(prefix) <- settings[:ipv6_prefix_length] do
      {:ok, address, prefix}
    else
      _ -> {:error, {:incomplete_settings, settings}}
    end
  end

  defp route(%{ipv6_gateway: gateway}) when is_binary(gateway) and gateway != "" do
    ip6(["route", "replace", "default", "via", gateway, "dev", @ifname])
  end

  defp route(_settings) do
    Logger.warning("modem: no IPv6 gateway advertised; leaving the route alone")
    :ok
  end

  # `/etc/resolv.conf` belongs to VintageNet (it rewrites the file from the
  # interface configurations it knows about), so the IPv6 name servers are
  # added to the VM's own resolver instead. IPv4 name servers keep resolving
  # everything even when this does not take.
  defp add_name_servers(settings) do
    settings
    |> Map.take([:ipv6_primary_dns, :ipv6_secondary_dns])
    |> Map.values()
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.each(&add_name_server/1)
  end

  defp add_name_server(address) do
    with {:ok, ip} <- :inet.parse_address(String.to_charlist(address)) do
      # OTP's nameserver entries are `{IP, Port}`; only IPv4 had a lookup
      # short-cut for this, so an IPv6 tuple has to be passed explicitly.
      case :inet_db.add_ns(ip) do
        :ok ->
          :ok

        other ->
          Logger.debug(
            "modem: could not add IPv6 DNS #{address} to the resolver: #{inspect(other)}"
          )
      end
    end
  end

  defp call_opts(opts) do
    opts
    |> Keyword.take([:timeout])
    |> Keyword.put_new(:timeout, 10_000)
  end

  defp qmi_name(), do: VintageNetQMI.qmi_name(@ifname)

  defp ip6(args), do: ip(["-6" | args])

  defp ip(args) do
    with {:ok, executable} <- ip_executable() do
      case System.cmd(executable, args, stderr_to_stdout: true) do
        {_, 0} ->
          :ok

        {output, status} ->
          {:error, {:ip, args, status, String.trim(output)}}
      end
    end
  end

  # iproute2 is in the system (BR2_PACKAGE_IPROUTE2), but erlinit does not
  # guarantee a PATH for every stage, so look the binary up once.
  defp ip_executable() do
    case :persistent_term.get({__MODULE__, :ip}, nil) do
      nil ->
        case System.find_executable("ip") do
          nil ->
            Logger.warning("modem: no iproute2 `ip` binary; skipping the IPv6 host setup")
            {:error, :no_ip_binary}

          path ->
            :persistent_term.put({__MODULE__, :ip}, path)
            {:ok, path}
        end

      path ->
        {:ok, path}
    end
  end
end
