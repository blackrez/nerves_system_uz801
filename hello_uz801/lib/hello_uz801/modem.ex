# SPDX-FileCopyrightText: 2026 Nabil Servais
#
# SPDX-License-Identifier: Apache-2.0

defmodule HelloUz801.Modem do
  @moduledoc """
  Brings up cellular data over QMI.

  The modem hardware is started by `/usr/sbin/uz801-bringup`, which loads
  `qcom_q6v5_mss` and `rmnet`; `rmtfs` (ex_rmtfs) serves the modem's EFS
  partitions so the remoteproc can boot. This module only starts the *data
  call*, and it reads the APN at runtime so nothing is baked into the image:

      /root/modem-apn.conf

          apn=orange

  Like `/root/wifi-station.conf`, this file lives on the writable rootfs, so a
  reflash removes it — copy it back from `/root/modem-apn.conf.example` and set
  the APN again afterwards. Without the file the modem still boots; it just
  starts no data call.
  """

  require Logger

  @path "/root/modem-apn.conf"

  @doc """
  Starts a QMI data call using the APN in #{@path}, if that file exists.
  """
  @spec configure_from_file(Path.t()) :: :ok
  def configure_from_file(path \\ @path) do
    case read_apn(path) do
      {:ok, apn} ->
        # The WWAN interface appears once rmnet is loaded and the modem has
        # booted; give VintageNet a moment before starting the data call.
        wait_for_wwan(30)
        start_data_call(apn)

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
        body
        |> String.split("\n")
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
        |> Enum.find_value(:missing, fn line ->
          case String.split(line, "=", parts: 2) do
            ["apn", value] -> {:ok, String.trim(value)}
            _ -> nil
          end
        end)

      {:error, :enoent} ->
        :missing

      {:error, reason} ->
        {:error, reason}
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

  defp start_data_call(apn) do
    Logger.info("starting modem data call with APN #{inspect(apn)}")

    case VintageNetQMI.quick_configure(apn) do
      :ok ->
        :ok

      other ->
        Logger.warning("VintageNetQMI.quick_configure/1 returned #{inspect(other)}")
        :ok
    end
  rescue
    e ->
      Logger.warning("modem data call failed: #{Exception.message(e)}")
      :ok
  end
end
