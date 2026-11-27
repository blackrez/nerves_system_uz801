# SPDX-FileCopyrightText: 2026 Nabil Servais
#
# SPDX-License-Identifier: Apache-2.0

defmodule Mix.Tasks.Firmware.Images do
  @shortdoc "Builds the A/B boot and rootfs images for the UZ801"

  @moduledoc """
  Builds the artifacts this device actually boots from.

      mix firmware.images

  This runs `mix firmware` and then packs the result into an A/B set:

    * `boot_a.img` — 64 MiB ext2 for the GPT `boot_a` partition (p13):
      `Image.gz`, the device tree and a flat `extlinux.conf` whose `root=` is
      `/dev/mmcblk0p14` (`rootfs_a`)
    * `boot_b.img` — same, but `root=/dev/mmcblk0p16` (`rootfs_b`)
    * `rootfs.ext4` — 192 MiB ext4, identical for both slots, mounted directly
      by the kernel (no initramfs, no nested MBR)

  Each is below lk2nd's 256 MiB `max-download-size`, so every transfer is one
  shot:

      fastboot flash boot_a   boot_a.img
      fastboot flash rootfs_a rootfs.ext4
      fastboot flash boot_b   boot_b.img
      fastboot flash rootfs_b rootfs.ext4
      fastboot reboot

  Updating a device that is already on the A/B layout goes through the
  on-device updater instead (`HelloUz801.Ota`), which writes the inactive slot
  and flips lk2nd's GPT slot attributes.

  The packing itself is done by `scripts/build-flash-images.sh`, which uses the
  Nerves build container when `mke2fs`/`unsquashfs` are not available locally
  (as on macOS). The checksums are written to `flash-images.sha256`; note that
  every file gets a new hash on every build because `mke2fs` stamps a fresh
  UUID, so compare contents rather than hashes across rebuilds.
  """
  use Mix.Task

  @impl true
  def run(args) do
    Mix.Task.run("firmware", args)

    system = Nerves.Env.system()
    images = Path.join(Nerves.Artifact.dir(system), "images")
    script = Path.expand("../scripts/build-flash-images.sh", File.cwd!())

    unless File.dir?(images) do
      Mix.raise("system images not found at #{images}: build the system first")
    end

    unless File.regular?(script) do
      Mix.raise("missing #{script}")
    end

    {_, 0} =
      System.cmd("sh", [script, File.cwd!(), images],
        into: IO.stream(:stdio, :line),
        stderr_to_stdout: true
      )

    :ok
  end
end
