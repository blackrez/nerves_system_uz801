# SPDX-FileCopyrightText: 2026 Nabil Servais
#
# SPDX-License-Identifier: Apache-2.0

defmodule HelloUz801.Wifi do
  @moduledoc """
  Brings up `wlan0` as a Wi-Fi station.

  The UZ801's radio is `wcn36xx` on the WCNSS remoteproc, which
  `/usr/sbin/uz801-bringup` starts and feeds the stock firmware from the
  `modem`/`persist` partitions. This module only decides *which* network to
  join, and it reads that from a file on the (writable) root so credentials are
  not baked into the firmware image:

      /root/wifi-station.conf

          ssid=MyNetwork
          psk=mysecret

  Omit `psk` for an open network. If the file is missing or unparsable, wlan0
  is left unconfigured and the rest of the system boots normally.
  """

  require Logger

  @path "/root/wifi-station.conf"

  @doc """
  Configures `wlan0` from #{@path} if that file exists.

  Returns `:ok` whether or not a network was configured — a missing file is a
  normal state, not an error.
  """
  @spec configure_from_file(Path.t()) :: :ok
  def configure_from_file(path \\ @path) do
    case read_credentials(path) do
      {:ok, ssid, psk} ->
        apply_config(ssid, psk)

      :error ->
        Logger.info("#{path} not found; leaving wlan0 unconfigured")
        :ok

      {:error, reason} ->
        Logger.warning("ignoring #{path}: #{inspect(reason)}")
        :ok
    end
  end

  defp read_credentials(path) do
    case File.read(path) do
      {:ok, body} ->
        values =
          body
          |> String.split("\n")
          |> Enum.reduce(%{}, &parse_line/2)

        case Map.get(values, "ssid") do
          ssid when is_binary(ssid) and ssid != "" ->
            {:ok, ssid, Map.get(values, "psk")}

          _ ->
            {:error, :missing_ssid}
        end

      {:error, :enoent} ->
        :error

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_line(line, acc) do
    line = String.trim(line)

    cond do
      line == "" -> acc
      String.starts_with?(line, "#") -> acc
      true -> put_pair(line, acc)
    end
  end

  defp put_pair(line, acc) do
    case String.split(line, "=", parts: 2) do
      [key, value] -> Map.put(acc, String.trim(key), String.trim(value))
      _ -> acc
    end
  end

  defp apply_config(ssid, psk) do
    network =
      if is_binary(psk) and psk != "" do
        %{ssid: ssid, psk: psk, key_mgmt: :wpa_psk}
      else
        %{ssid: ssid, key_mgmt: :none}
      end

    Logger.info("configuring wlan0 for SSID #{inspect(ssid)}")

    VintageNet.configure("wlan0", %{
      type: VintageNetWiFi,
      ipv4: %{method: :dhcp},
      vintage_net_wifi: %{networks: [network]}
    })

    :ok
  end
end
