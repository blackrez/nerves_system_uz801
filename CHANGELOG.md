# Changelog

## 0.1.0 (2026-11-27)

Initial release of the Nerves system for the **Yiming UZ801 v3.0** 4G modem stick
(Qualcomm MSM8916, 4x Cortex-A53, 3.6 GB eMMC, ~317 MB RAM, no display).

### Boot

- lk2nd stays in the `aboot` partition and is never written by this system; it
  reads a flat `extlinux.conf` from the ext2 `boot` partition and hands the
  kernel an ext4 root on the `rootfs` partition. No U-Boot, no initramfs.
- Boot filesystem is 4096-byte-block ext2 and the kernel ships gzipped
  (`Image.gz`) — both are hard requirements of this lk2nd.
- pstore/ramoops region at `0x9a000000`, so a panic or an unexplained reset
  leaves `console-ramoops-0` / `dmesg-ramoops-0` / `pmsg-ramoops-0` behind.

### A/B updates

- `boot_a`/`boot_b` (64 MiB each) and `rootfs_a`/`rootfs_b` (~1.69 GiB each),
  with slot selection done in userspace: lk2nd's extlinux path boots the first
  boot partition that holds a kernel, so a switch retires the other slot's
  `Image.gz`.
- `HelloUz801.Ota` verifies images against `flash-images.sha256`, writes the
  inactive slot, re-reads the bytes from flash to compare SHA-256, stages the
  current slot's boot files at `/root/rollback`, and reboots.
- `uz801-bringup` runs a trial: a new slot must write `/root/boot_ok` within three
  boots, otherwise it restores the previous kernel, retires itself and reboots
  back. Verified on hardware in both directions.
- `tool/uz801-ota.sh` updates over the network; the device pulls the images with
  `:httpc` (nerves_ssh's exec session evaluates Elixir, so scp/stdin do not work).

### Networking

- USB CDC-ECM gadget built through configfs by `uz801-bringup` before Erlang
  starts; `VintageNetDirect` serves DHCP on `usb0` with a /30 from the hostname.
- Wi-Fi station via `wcn36xx` on the WCNSS remoteproc, 2.4 GHz only; firmware is
  staged from the device's own `modem`/`persist` partitions, so no vendor
  firmware is redistributed. Credentials come from `/root/wifi-station.conf`.
- Modem: `qcom_q6v5_mss` with `rmtfs` serving its EFS; QMI services enumerate,
  and the data path (`vintage_net_qmi`, APN from `/root/modem-apn.conf`) is
  wired. **Not verified: no SIM was available.** SMS is not implemented (the
  `qmi` library has no WMS module).

### System

- Kernel from `msm8916-mainline/linux` at `038b2c46`, configured from the tree's
  `msm8916_defconfig` plus `linux/linux-6.6.fragment`.
- The rootfs image is 192 MiB (it must stay under lk2nd's 256 MiB
  `max-download-size`); `uz801-bringup` grows it to fill its 1.65 GiB partition
  on first boot, so `/root` has room for logs and credentials.
- `nerves_heart` init handshake is completed by the application, without which
  the node rebooted every ten minutes.

### Known limitations

- Cellular data cannot be verified without a SIM; SMS unsupported.
- `fastboot reboot` leaves this lk2nd in fastboot — use `fastboot continue`.
- This host's USB link to the stick is unreliable for large transfers; flashing
  from a Linux host is documented in `docs/FLASH-FROM-LINUX.md`.
- No `mix upload`: there are no fwup A/B slots, updates go through
  `tool/uz801-ota.sh`.
