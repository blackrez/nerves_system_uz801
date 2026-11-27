# SPDX-FileCopyrightText: 2026 Nabil Servais
#
# SPDX-License-Identifier: Apache-2.0

defmodule HelloUz801.Ab do
  @moduledoc """
  A/B slot handling for the UZ801, built on how lk2nd really boots this device.

  lk2nd's extlinux path does not use the Android slot attributes: it scans every
  ext2 partition in block-device order and boots the *first* one whose
  `extlinux/extlinux.conf` parses and whose kernel/DTB files exist
  (`lk2nd_scan_devices` → `lk2nd_try_extlinux`). So the winning slot is the
  earliest partition that is *bootable*, and a slot is made unbootable simply by
  removing its `Image.gz`.

  Layout (see docs/STATUS.md):

  | slot | boot            | rootfs          |
  | ---- | --------------- | --------------- |
  | a    | /dev/mmcblk0p13 | /dev/mmcblk0p14 |
  | b    | /dev/mmcblk0p15 | /dev/mmcblk0p16 |

  Because slot A is scanned first, an update to B retires A's kernel — after
  copying A's boot files into B's rootfs at `/root/rollback` — and reboots.
  Slot B's `uz801-bringup` then runs a trial: it counts boots in
  `/root/boot-trials`, and if the slot never writes `/root/boot_ok`, it puts the
  saved kernel back into the other slot, retires itself and reboots back. That
  is the automatic rollback, with no bootloader support required.
  """

  require Logger

  @slots %{
    a: %{boot: "/dev/mmcblk0p13", rootfs: "/dev/mmcblk0p14", letter: "a"},
    b: %{boot: "/dev/mmcblk0p15", rootfs: "/dev/mmcblk0p16", letter: "b"}
  }
  @rootfs_roots %{"/dev/mmcblk0p14" => :a, "/dev/mmcblk0p16" => :b}
  @trials "/root/boot-trials"
  @ok "/root/boot_ok"
  @rollback "/root/rollback"
  @max_trials 3

  @type slot :: :a | :b

  # --- slot identity --------------------------------------------------------

  @doc """
  The slot this VM booted from, derived from the ext4 root the kernel mounted.

  Each slot's `extlinux.conf` sets `root=` to its own rootfs, and lk2nd passes
  that line through untouched (it does not add `androidboot.slot_suffix`), so
  `root=` is the authoritative answer.
  """
  @spec current_slot() :: slot()
  def current_slot do
    with {:ok, cmdline} <- File.read("/proc/cmdline"),
         [_, device] <- Regex.run(~r/\broot=(\S+)/, cmdline),
         {:ok, slot} <- Map.fetch(@rootfs_roots, device) do
      slot
    else
      _ -> :a
    end
  end

  @doc "The slot that is not the given one."
  @spec other_slot(slot()) :: slot()
  def other_slot(:a), do: :b
  def other_slot(:b), do: :a

  @doc "Boot and rootfs device nodes for a slot."
  @spec devices(slot()) :: %{boot: String.t(), rootfs: String.t(), letter: String.t()}
  def devices(slot), do: Map.fetch!(@slots, slot)

  @doc "Directory inside a slot's rootfs holding the previous slot's boot files."
  @spec rollback_dir() :: String.t()
  def rollback_dir, do: @rollback

  @doc "File the application writes once it considers this boot good."
  @spec ok_marker() :: String.t()
  def ok_marker, do: @ok

  @doc "Boot counter `uz801-bringup` uses while a slot is on trial."
  @spec trials_file() :: String.t()
  def trials_file, do: @trials

  @doc "Number of boots a new slot gets to reach the ok marker before rollback."
  @spec max_trials() :: pos_integer()
  def max_trials, do: @max_trials

  @doc "Current slot, per-slot bootability and this slot's trial state."
  @spec status() :: map()
  def status do
    %{
      current: current_slot(),
      bootable: %{a: bootable?(:a), b: bootable?(:b)},
      confirmed: File.exists?(@ok),
      trials: read_trials(),
      max_trials: @max_trials,
      rollback_staged: File.exists?(Path.join(@rollback, "Image.gz"))
    }
  end

  # --- bootability ----------------------------------------------------------

  @doc """
  Whether lk2nd can boot this slot: its boot partition needs both a kernel and
  an `extlinux/extlinux.conf`.
  """
  @spec bootable?(slot()) :: boolean()
  def bootable?(slot) do
    with_mount(devices(slot).boot, fn _ ->
      File.exists?("Image.gz") and File.exists?("extlinux/extlinux.conf")
    end)
  rescue
    error ->
      Logger.warning("ab: cannot inspect slot #{slot}: #{Exception.message(error)}")
      false
  end

  @doc """
  Copy a slot's boot files (`Image.gz`, `extlinux/extlinux.conf`) into `dest`,
  plus a `slot` file naming it. The copy lands in the *new* slot's rootfs so
  `uz801-bringup` can restore it when the update never confirms.
  """
  @spec save_boot(slot(), Path.t()) :: :ok
  def save_boot(slot, dest) do
    File.mkdir_p!(Path.join(dest, "extlinux"))

    with_mount(devices(slot).boot, fn _ ->
      File.cp!("Image.gz", Path.join(dest, "Image.gz"))
      File.cp!("extlinux/extlinux.conf", Path.join(dest, "extlinux/extlinux.conf"))
    end)

    File.write!(Path.join(dest, "slot"), devices(slot).letter)
    :ok
  end

  @doc "Make a slot unbootable for lk2nd by removing its kernel from the boot partition."
  @spec retire(slot()) :: :ok
  def retire(slot) do
    with_mount(devices(slot).boot, fn _ -> File.rm("Image.gz") end)
    Logger.info("ab: slot #{slot} retired (kernel removed from #{devices(slot).boot})")
    :ok
  end

  @doc """
  Mark this boot as successful: write `/root/boot_ok`, clear the trial count.

  Called from the application once the supervision tree is up. Each slot has its
  own `/root`, so this is per-slot state and survives the next update untouched.
  """
  @spec mark_boot_successful() :: :ok | :error
  def mark_boot_successful do
    File.write!(@ok, "#{DateTime.utc_now() |> DateTime.to_iso8601()} slot=#{current_slot()}\n")
    File.rm(@trials)
    :ok
  rescue
    error ->
      Logger.warning("ab: cannot mark this boot successful: #{Exception.message(error)}")
      :error
  end

  @doc "Size in bytes of a block device, from sysfs."
  @spec device_size(String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def device_size(device) do
    name = Path.basename(device)

    with {:ok, body} <- File.read("/sys/class/block/#{name}/size"),
         {sectors, _} <- Integer.parse(String.trim(body)) do
      {:ok, sectors * 512}
    else
      _ -> {:error, {:no_size, device}}
    end
  end

  @doc "Mount a slot's rootfs read-write and run `fun` with the mountpoint."
  @spec with_rootfs(slot(), (Path.t() -> any())) :: any()
  def with_rootfs(slot, fun), do: mount(devices(slot).rootfs, "ext4", fun, [])

  # --- helpers --------------------------------------------------------------

  defp read_trials do
    with {:ok, body} <- File.read(@trials),
         {n, _} <- Integer.parse(String.trim(body)) do
      n
    else
      _ -> 0
    end
  end

  # Mount a boot partition and run `fun` with it as the working directory.
  defp with_mount(device, fun), do: mount(device, "ext2", fun, cd: true)

  defp mount(device, type, fun, opts) do
    mountpoint = Path.join("/root", ".mnt-" <> Path.basename(device))
    File.mkdir_p!(mountpoint)

    case System.cmd("mount", ["-t", type, device, mountpoint], stderr_to_stdout: true) do
      {_, 0} ->
        try do
          if Keyword.get(opts, :cd, false) do
            File.cd!(mountpoint, fn -> fun.(mountpoint) end)
          else
            fun.(mountpoint)
          end
        after
          _ = System.cmd("umount", [mountpoint], stderr_to_stdout: true)
        end

      {output, status} ->
        raise "mount #{device} failed (#{status}): #{String.trim(output)}"
    end
  end
end
