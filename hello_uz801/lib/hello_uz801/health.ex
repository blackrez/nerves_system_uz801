# SPDX-FileCopyrightText: 2026 Nabil Servais
#
# SPDX-License-Identifier: Apache-2.0

defmodule HelloUz801.Health do
  @moduledoc """
  Appends a heartbeat line to `/root/health.log` once a minute.

  The node is headless and a reset destroys everything in RAM, so without a
  file on the writable root there is no way to tell afterwards *when* the last
  boot died or whether the VM was healthy at the time. Each line carries the
  kernel's uptime, the BEAM's total memory and the system's MemAvailable:

      uptime=1834s beam=45MiB avail=211532kB

  Reading it after an unexpected reboot separates the cases:

    * lines stop while the VM was healthy => hard reset (watchdog, panic or
      power), and `/sys/fs/pstore` (see the ramoops region in the system DTS)
      has the kernel's own last words
    * a long gap after the last line => the VM stalled, so `nerves_heart`
      stopped petting the watchdog
    * the log ends with shutdown messages => something asked the node to stop

  The file is capped at 64 KiB and rotated to `health.log.1`, so the tail of a
  long boot survives even on a device that has been up for days.
  """

  use GenServer

  require Logger

  @path "/root/health.log"
  @max_bytes 65_536
  @interval :timer.minutes(1)

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    write_beat()
    schedule()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:beat, state) do
    write_beat()
    schedule()
    {:noreply, state}
  end

  defp schedule, do: Process.send_after(self(), :beat, @interval)

  defp write_beat do
    rotate()

    case File.write(@path, beat_line(), [:append]) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("health: cannot write #{@path}: #{inspect(reason)}")
    end
  end

  defp beat_line do
    "uptime=#{uptime_seconds()}s beam=#{beam_mib()}MiB avail=#{available_kb()}kB\n"
  end

  defp rotate do
    case File.stat(@path) do
      {:ok, %File.Stat{size: size}} when size > @max_bytes -> File.rename(@path, @path <> ".1")
      _ -> :ok
    end
  end

  defp uptime_seconds do
    with {:ok, body} <- File.read("/proc/uptime"),
         [first | _] <- String.split(body),
         {seconds, _} <- Float.parse(first) do
      trunc(seconds)
    else
      _ -> 0
    end
  end

  defp beam_mib, do: div(:erlang.memory(:total), 1024 * 1024)

  defp available_kb do
    with {:ok, body} <- File.read("/proc/meminfo"),
         [_, kb] <- Regex.run(~r/^MemAvailable:\s+(\d+) kB/m, body) do
      String.to_integer(kb)
    else
      _ -> 0
    end
  end
end
