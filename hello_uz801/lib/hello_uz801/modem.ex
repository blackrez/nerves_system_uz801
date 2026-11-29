# SPDX-FileCopyrightText: 2026 Nabil Servais
#
# SPDX-License-Identifier: Apache-2.0

defmodule HelloUz801.Modem do
  @moduledoc """
  Brings up cellular data over QMI.

  `/usr/sbin/uz801-bringup` stages the firmware and probes `qcom_q6v5_mss` and
  `rmnet`, but the modem remoteproc is started by `rmtfs` (ex_rmtfs), which
  runs from this application. So the radio sequence belongs here, after
  ex_rmtfs, not in the boot script:

    1. wait for the modem's AT channel (`/dev/wwan0at0`),
    2. write the APN into profiles 1 and 3 and enable the radio (`AT+CFUN=1`),
    3. wait for the network to register the SIM,
    4. expose `/dev/cdc-wdm0`, the path VintageNetQMI derives from `wwan0`,
    5. start the IPv4 data call through VintageNetQMI,
    6. start the IPv6 call on the modem's default profile 3 and install the
       address, route and DNS on the host (`HelloUz801.Modem.IPv6`).

  The stock firmware always boots with `CFUN=0` and a Three Hong Kong default
  profile (`mobile.three.com.hk`), so steps 2 and 3 are required on every boot.

  The APN is read at runtime so nothing is baked into the image:

      /root/modem-apn.conf

          apn=orange

  Like `/root/wifi-station.conf`, this file lives on the writable rootfs, so a
  reflash removes it — copy it back from `/root/modem-apn.conf.example` and set
  the APN again afterwards. Without the file the modem still boots; it just
  starts no data call.
  """

  require Logger

  @path "/root/modem-apn.conf"
  @at "/dev/wwan0at0"
  @qmi "/dev/wwan0qmi0"
  @cdc_wdm "/dev/cdc-wdm0"
  @ifname "wwan0"

  @doc """
  Brings up the modem radio and starts a QMI data call using the APN in
  #{@path}, if that file exists.
  """
  @spec configure_from_file(Path.t()) :: :ok
  def configure_from_file(path \\ @path) do
    case read_apn(path) do
      {:ok, %{apn: apn, ip_family: ip_family}} ->
        Logger.info("modem: configuring radio with APN #{inspect(apn)} (IPv#{ip_family})")

        with :ok <- wait_for_at_port(90),
             :ok <- set_radio(apn),
             :ok <- wait_for_registration(40),
             :ok <- link_qmi_device() do
          wait_for_wwan(30)
          start_data_call(apn, ip_family)
        else
          {:error, reason} ->
            Logger.warning(
              "modem: radio setup failed (#{inspect(reason)}); trying VintageNet anyway"
            )

            wait_for_wwan(30)
            start_data_call(apn, ip_family)
        end

      :missing ->
        Logger.info("#{path} not found; leaving the modem without a data call")
        :ok

      {:error, reason} ->
        Logger.warning("ignoring #{path}: #{inspect(reason)}")
        :ok
    end
  end

  defp read_apn(path) do
    case File.read(path) do
      {:ok, body} ->
        lines =
          body
          |> String.split("\n")
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))

        case read_apn_value(lines) do
          nil -> :missing
          apn -> {:ok, %{apn: apn, ip_family: read_ip_family(lines)}}
        end

      {:error, :enoent} ->
        :missing

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_apn_value(lines) do
    Enum.find_value(lines, fn line ->
      case String.split(line, "=", parts: 2) do
        ["apn", value] -> String.trim(value)
        _ -> nil
      end
    end)
  end

  # `ip_family=6` selects the IPv6-only data call; anything else (or a missing
  # line) keeps the default IPv4 call.
  defp read_ip_family(lines) do
    value =
      Enum.find_value(lines, "4", fn line ->
        case String.split(line, "=", parts: 2) do
          ["ip_family", value] -> String.trim(value)
          _ -> nil
        end
      end)

    case value do
      "6" ->
        6

      "4" ->
        4

      other ->
        Logger.warning("modem: ignoring ip_family=#{inspect(other)} (expected 4 or 6)")
        4
    end
  end

  # The remoteproc is started by ex_rmtfs, which runs concurrently with this
  # task; the AT channel appears a few seconds after that.
  defp wait_for_at_port(attempts) when attempts > 0 do
    if File.exists?(@at) do
      :ok
    else
      Process.sleep(1000)
      wait_for_at_port(attempts - 1)
    end
  end

  defp wait_for_at_port(_), do: {:error, :no_at_port}

  # APN is interpolated into a shell command, so keep it to a plain token.
  defp set_radio(apn) do
    if String.match?(apn, ~r/^[A-Za-z0-9._-]+$/) do
      script = """
      ( printf 'AT+CGDCONT=1,"IPV4V6","#{apn}"\\r'; sleep 1; \
        printf 'AT+CGDCONT=3,"IPV4V6","#{apn}"\\r'; sleep 1; \
        printf 'AT+CFUN=1\\r'; sleep 1; \
        printf 'AT+COPS=0\\r'; sleep 1 ) > #{@at} 2>/dev/null
      """

      case System.cmd("sh", ["-c", script], stderr_to_stdout: true) do
        {_, 0} -> :ok
        {out, status} -> {:error, {:at_setup, status, out}}
      end
    else
      {:error, :invalid_apn}
    end
  end

  defp wait_for_registration(attempts) when attempts > 0 do
    if registered?() do
      Logger.info("modem: registered")
      :ok
    else
      Process.sleep(3000)
      wait_for_registration(attempts - 1)
    end
  end

  defp wait_for_registration(_), do: {:error, :not_registered}

  defp registered?() do
    script = """
    rm -f /tmp/uz801-at.out
    ( printf 'AT+CEREG?\\r'; sleep 1 ) > #{@at} 2>/dev/null &
    cat #{@at} > /tmp/uz801-at.out 2>/dev/null &
    p=$!
    sleep 2
    kill $p 2>/dev/null
    grep -q '+CEREG: 0,1' /tmp/uz801-at.out 2>/dev/null || \
      grep -q '+CEREG: 0,5' /tmp/uz801-at.out 2>/dev/null
    """

    match?({_, 0}, System.cmd("sh", ["-c", script], stderr_to_stdout: true))
  end

  # VintageNetQMI derives its QMI control device as /dev/cdc-wdm<index> from
  # the interface name. This modem exposes the same QMI service on a WWAN
  # character device, so give it the name VintageNet looks for.
  defp link_qmi_device() do
    if File.exists?(@qmi) do
      _ = File.rm(@cdc_wdm)

      case File.ln_s(@qmi, @cdc_wdm) do
        :ok ->
          Logger.info("modem: #{@cdc_wdm} -> #{@qmi}")
          :ok

        {:error, reason} ->
          {:error, {:qmi_link, reason}}
      end
    else
      {:error, :no_qmi_port}
    end
  end

  defp wait_for_wwan(attempts) when attempts > 0 do
    # VintageNet.get/1 raises when the property does not exist yet, which is
    # exactly the "modem has not registered wwan0" case.
    present =
      try do
        VintageNet.get(["interface", "wwan0", "present"]) == true
      rescue
        _ -> false
      end

    if present do
      :ok
    else
      Process.sleep(1000)
      wait_for_wwan(attempts - 1)
    end
  end

  defp wait_for_wwan(_), do: :ok

  defp start_data_call(apn, ip_family) do
    Logger.info("starting modem data call with APN #{inspect(apn)} (IPv#{ip_family})")

    configure_vintage_net(apn, ip_family)

    # VintageNet 0.13 has no IPv6 interface support: in IPv6 mode the address,
    # route and DNS come from WDS Get Current Settings and are applied to the
    # interface here. In IPv4 mode DHCP does it.
    if ip_family == 6 do
      _ = HelloUz801.Modem.IPv6.start()
    end

    :ok
  rescue
    e ->
      Logger.warning("modem data call failed: #{Exception.message(e)}")
      :ok
  end

  # The UZ801 firmware allows only one data call at a time, so `ip_family`
  # picks what that call is instead of adding a second one.
  defp configure_vintage_net(apn, ip_family) do
    config = %{
      type: VintageNetQMI,
      vintage_net_qmi: %{
        service_providers: [%{apn: apn}],
        ip_family: ip_family
      }
    }

    case VintageNet.configure(@ifname, config) do
      :ok ->
        :ok

      other ->
        Logger.warning("VintageNet.configure/2 returned #{inspect(other)}")
        :ok
    end
  end
end
