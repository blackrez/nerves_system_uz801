# nerves_system_uz801

Nerves system for the **Yiming UZ801 v3.0** 4G modem stick: Qualcomm MSM8916
(4× Cortex-A53), 3.6 GB eMMC, ~317 MB RAM, no display.

The board ships OpenStick Debian; this replaces it with Nerves.

## Boot chain

lk2nd lives in the `aboot` partition (p12) and is never written by this system.
It reads `/extlinux/extlinux.conf` from the ext2 `boot` partition (p13), loads
`Image.gz` plus the device tree, and the kernel mounts the **ext2/ext4 rootfs
on the `rootfs` partition (p14) directly**. There is no U-Boot, no initramfs and
no nested partition table.

## Status

| Feature | State |
| --- | --- |
| Boot | working — kernel mounts the ext4 root on p14 |
| USB gadget | working — device image: CDC-ECM, host sees `1d6b:0104`, `cdc_ether`; host variant: `dr_mode = "host"`, no gadget |
| SSH / IEx | working — `ssh nabil@<device>` (keys in the app's `config/authorized_keys/`) |
| Wi-Fi | working — station on 2.4 GHz only (`wcn36xx` on the WCNSS remoteproc) |
| Modem | running — remoteproc up, `rmtfs` serving it, QMI services enumerable |
| Cellular data | working — IPv4 (DHCP) by default; opt-in IPv6-only mode (`ip_family=6`); see `docs/STATUS.md` |
| Firmware updates | A/B OTA over the network (`tool/uz801-ota.sh` → `HelloUz801.Ota`), automatic rollback; fastboot remains the recovery path |

## Build

The system builds with the standard Nerves toolchain; the example app in
`hello_uz801/` is the sibling checkout that exercises it.

```sh
cd hello_uz801
export MIX_TARGET=uz801
mix deps.get
mix firmware.images      # -> boot_a.img, boot_b.img, rootfs.ext4 in hello_uz801/
```

`mix firmware.images` runs `mix firmware` and then
`scripts/build-flash-images.sh`, which packs:

| Artifact | Size | Target |
| --- | --- | --- |
| `boot_a.img` | 64 MiB | GPT `boot_a` (p13): `Image.gz`, DTB, flat `extlinux.conf` with `root=/dev/mmcblk0p14` |
| `boot_b.img` | 64 MiB | GPT `boot_b` (p15): same, `root=/dev/mmcblk0p16` |
| `rootfs.ext4` | 192 MiB | GPT `rootfs_a` (p14) and `rootfs_b` (p16): mounted by the kernel |

On macOS the filesystem tools are unavailable, so the script re-runs itself in
the Nerves build container (`UZ801_BUILD_IMAGE` overrides the image).

## Flash

Put the stick in lk2nd fastboot (hold its reset button while plugging it in),
then:

```sh
fastboot flash boot_a   boot_a.img
fastboot flash rootfs_a rootfs.ext4
fastboot flash boot_b   boot_b.img
fastboot flash rootfs_b rootfs.ext4
fastboot reboot
```

Each artifact fits lk2nd's 256 MiB `max-download-size`. `tool/flash-image.sh`
(macOS) and `tool/flash-on-linux.sh` wrap this, including checksum verification
and a wait for the fastboot device.

If the node comes back into fastboot instead of booting, lk2nd has no
active+successful slot (flashing a `boot*` partition clears those bits):

```sh
fastboot --set-active=a && fastboot reboot
```

The running system re-asserts the bits at boot, so this is only needed right
after a fastboot flash.

## Update (OTA)

A running device updates itself over the network — no cable, no fastboot:

```sh
tool/uz801-ota.sh hello_uz801 nabil@<device addr>
```

`HelloUz801.Ota` verifies the images against `flash-images.sha256`, writes the
*inactive* slot, reads the bytes back from flash to compare SHA-256, saves the
current slot's boot files into the new rootfs at `/root/rollback`, retires the
old kernel and reboots. The new slot is on trial: `uz801-bringup` gives it three
boots to write `/root/boot_ok`, otherwise it restores the saved kernel, retires
itself and reboots the node back into the slot that was working.

## Access

`uz801-bringup` creates the configfs USB gadget (CDC-ECM) before Erlang starts,
and `VintageNetDirect` serves DHCP on `usb0` with a /30 derived from the
hostname — take the host's own address from `ip -br addr` and use its partner:

```sh
ssh nabil@<other address of the /30>     # or nerves.local when mDNS resolves
```

On a **host image** (`dr_mode = "host"`), `uz801-bringup` skips the gadget: the
single port is a USB host, `usb0` does not exist, and management runs over
Wi-Fi. The port must be powered through an OTG adapter or powered hub, and the
Ethernet adapter must be CDC-ECM. The device image keeps the ECM + ACM gadget.
In host mode `uz801-bringup` also unbinds any kernel network driver that
claimed the adapter (`cdc_ncm`, `asix`, `r8152`, …), because the sandboxed OT
agent claims it from userspace through `usbfs` (ADR 0019); leaving `cdc_ncm`
bound would hide the device from the agent.

Runtime settings live on the writable rootfs, so they are **lost on every
reflash**; templates ship next to them:

- `/root/wifi-station.conf` — Wi-Fi station (`ssid=`, `psk=`); see the
  `.example` file. The radio is 2.4 GHz only.
- `/root/modem-apn.conf` — cellular data APN (`apn=`) and, optionally,
  `ip_family=4` (default, IPv4 over DHCP) or `ip_family=6` (IPv6 only); see the
  `.example` file.

Diagnostics without a console: `uz801-bringup` writes its trace, the UDC state,
the remoteproc states and `dmesg` to `/diag.log`, readable with
`fastboot fetch rootfs` + `debugfs` (see `docs/STATUS.md`).

## Documentation

- [`docs/STATUS.md`](docs/STATUS.md) — the bring-up record: partition layout,
  every root cause found (with the error strings), what must not be changed,
  and the Wi-Fi/modem status.
- [`docs/FLASH-FROM-LINUX.md`](docs/FLASH-FROM-LINUX.md) — flashing from a Linux
  host (this host's USB link is unreliable for the stick).
- [`hello_uz801/README.md`](hello_uz801/README.md) — the example firmware.

## Special thanks

- **[nerves_system_s3ve3g](https://github.com/mlainez/nerves_system_s3ve3g)** by
  **Marc Lainez** — the Nerves system this port grew out of. Its `mix.exs`,
  `nerves_defconfig`, `fwup.conf`/`fwup_include`, custom-package recipes and
  `NOTICE` layout were the starting point, and its `ex_rmtfs` is what serves the
  modem's filesystem on this board.
- **[OpenStick](https://github.com/openstick/OpenStick)** and its authors and
  contributors — the Debian images, installer and documentation that make these
  MSM8916 sticks usable at all. The UZ801 shipped OpenStick Debian, and this port
  only works because of what OpenStick left on the device: lk2nd in `aboot`, and
  the `modem`/`persist` partitions that hold the modem firmware, the WCNSS
  Wi-Fi/Bluetooth firmware and the calibration it reads at boot.

Thank you both.

## License

See `LICENSE`. The device's stock firmware (modem, WCNSS, persist) is **not**
redistributed here; it is read from the device's own partitions at runtime.
