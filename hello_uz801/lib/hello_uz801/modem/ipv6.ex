# SPDX-FileCopyrightText: 2026 Nabil Servais
#
# SPDX-License-Identifier: Apache-2.0

defmodule HelloUz801.Modem.IPv6 do
  @moduledoc """
  Applies the modem's IPv6 data call to the host.

  The UZ801 firmware allows only one QMI data call at a time, so IPv6 is a
  mode rather than an addition. When `/root/modem-apn.conf` sets
  `ip_family=6`, the vendored `VintageNetQMI` starts the single bearer as
  IPv6 on 3GPP profile 3, and this module does the host half because
  VintageNet 0.13 has no IPv6 interface support:

    1. read the assigned address, prefix, gateway, MTU and DNS servers from
       WDS Get Current Settings (IPv6) on the client that owns the call,
    2. apply them to `wwan0` (`ip -6 addr replace`, a default route via the
       advertised gateway),
    3. add the DNS servers to the VM's resolver.

  Every step is idempotent (`addr replace` / `route replace`), so re-running
  this is safe. `stop/0` removes what `start/1` installed.

  In the default `ip_family=4` mode this module is not called: `wwan0` is
  configured through DHCP as usual. IPv4 and IPv6 cannot run at the same time
  on this firmware — the data path only serves the primary call. See
  `docs/STATUS.md`.
  """

  require Logger

  @ifname "wwan0"

  @doc """
  Read the IPv6 call's settings and apply them to the host.

  Options:

  * `:attempts` - attempts before giving up while the modem is not ready
    (default `24`)
  * `:delay` - milliseconds to wait between attempts (default `5_000`)
  """
  @spec start(keyword()) :: :ok | {:error, term()}
  def start(opts \\ []) do
    attempts = Keyword.get(opts, :attempts, 24)
    delay = Keyword.get(opts, :delay, 5_000)
    attempt(attempts, delay)
  end

  @doc """
  Remove the address and route installed by `start/1`.
  """
  @spec stop() :: :ok | {:error, term()}
  def stop() do
    uninstall()
  end

  @doc """
  The settings last applied to the host, or `nil` when the call never came up.
  """
  @spec last_settings() :: map() | nil
  def last_settings() do
    :persistent_term.get({__MODULE__, :settings}, nil)
  end

  defp attempt(attempts, delay) do
    case read_settings() do
      {:ok, settings} ->
        install(settings)

      {:error, reason} when attempts > 1 ->
        # VintageNetQMI starts the modem's QMI instance asynchronously after
        # `VintageNet.configure/2` returns, and the call takes a while to come
        # up, so the first attempts can land before there is anything to read.
        Logger.debug("modem: IPv6 settings not available yet (#{inspect(reason)}), retrying")
        Process.sleep(delay)
        attempt(attempts - 1, delay)

      {:error, reason} ->
        Logger.warning("modem: no IPv6 settings: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp read_settings() do
    # The QMI driver exits when the modem's QMI instance or its client-id
    # cache is not running (which is the normal state right after boot), so
    # turn that exit into a retryable error instead of taking the boot task
    # down with it.
    guarded(fn ->
      QMI.WirelessData.get_current_settings(qmi_name(), 6, timeout: 15_000)
      |> with_ipv6_address()
    end)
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
      reapply_dns(settings)

      Logger.info(
        "modem: IPv6 #{address}/#{prefix} on #{@ifname}" <>
          " (gateway #{inspect(settings[:ipv6_gateway])}, mtu #{inspect(settings[:ipv6_mtu])})"
      )

      :ok
    end
  end

  # VintageNet owns `/etc/resolv.conf` and rewrites the VM's resolver when the
  # interface settles shortly after the call comes up, which can drop the name
  # servers added here. Re-apply them a few times while that settles.
  defp reapply_dns(settings) do
    _ =
      Task.start(fn ->
        for _ <- 1..4 do
          Process.sleep(10_000)
          add_name_servers(settings)
        end
      end)

    :ok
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
  # added to the VM's own resolver instead. In IPv6 mode there is no IPv4
  # fallback, so this is what the application's DNS lookups use.
  defp add_name_servers(settings) do
    settings
    |> Map.take([:ipv6_primary_dns, :ipv6_secondary_dns])
    |> Map.values()
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.each(&add_name_server/1)
  end

  defp add_name_server(address) do
    with {:ok, ip} <- :inet.parse_address(String.to_charlist(address)) do
      # The resolver takes the bare address; a `{IP, port}` tuple makes
      # `:inet_db.add_ns/1` return `:error`.
      case :inet_db.add_ns(ip) do
        :ok ->
          :ok

        other ->
          Logger.warning(
            "modem: could not add IPv6 DNS #{address} to the resolver: #{inspect(other)}"
          )
      end
    end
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
