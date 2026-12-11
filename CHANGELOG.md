# Changelog

## Unreleased

### USB

- Add a host-mode system variant: `dr_mode = "host"` in the DTS, the chipidea
  host controller enabled, and `uz801-bringup` skips the configfs gadget when
  the DTS says host. The device image keeps the ECM + ACM gadget; the host
  image has no `usb0`, runs management over `wlan0`, and is for a CDC-ECM USB
  Ethernet adapter on an isolated OT segment. The port must be powered through
  an OTG adapter or powered hub.
- `uz801-bringup` unbinds any kernel network driver that claimed the host port's
  adapter (`cdc_ncm`, `cdc_ether`, `rndis_host`, `asix`, `ax88179_178a`,
  `r8152`, `cdc_subset`) before erlinit starts the BEAM. The sandboxed OT agent
  claims the adapter from userspace through `usbfs` (ADR 0019), and a bound
  `cdc_ncm` takes the configuration the claim needs: on the bench the AX88179B
  came up under `cdc_ncm` as `eth0` and the agent could not touch it.
- `uz801-bringup` composes a CDC-ACM function (`ttyGS0`) with the CDC-ECM
  function, and the kernel fragment enables `CONFIG_USB_CONFIGFS_ACM`. This
  gives the USB link a serial port alongside the network interface, so an
  application can bridge a serial segment without a USB host controller. Not
  yet verified on hardware: the bench still reaches the board over `usb0`, so
  there is no peer on the other side of the tty.

## 0.2.0 (2026-11-29)

Cellular data is verified end to end on the device, and IPv6 is available as an
opt-in mode.

### Modem and cellular data

- The stock modem firmware leaves its data path in 802.3 (Ethernet) framing
  while the mainline `bam-dmux` netdev is raw IP, so every frame was dropped and
  DHCP never answered. The vendored `vintage_net_qmi` now sends WDA
  `Set Data Format` (raw IP, `BAM-DMUX` endpoint) from
  `Connection.try_to_connect/1` just before starting the bearer, like
  ModemManager. Verified: DHCP lease `10.x/30`, DNS `192.168.10.110`, TCP to
  `1.1.1.1:80`.
- `HelloUz801.Modem` drives the radio and QMI setup: it waits for the AT port,
  writes the APN into profiles 1 and 3, enables the radio, waits for
  registration, then links the WWAN QMI device to the `/dev/cdc-wdm0` name
  VintageNetQMI expects.
- The vendored `qmi` fork adds the IPv6 current-settings TLVs and a legacy
  A2-mux data-port bind.

### IPv6-only mode

- `/root/modem-apn.conf` accepts `ip_family=6`. The vendored
  `vintage_net_qmi` then starts the single bearer on 3GPP profile 3 with the
  IP-family TLV and disables the IPv4 DHCP client; `HelloUz801.Modem.IPv6`
  applies the address, prefix, default route and DNS from WDS Get Current
  Settings to `wwan0`. Verified: global address and default route,
  DNS-over-IPv6 replies, and AAAA resolution at boot.
- The firmware allows only one data call, so IPv4 and IPv6 cannot run at the
  same time. Binding a second call to another data port lifts the modem's
  `policy_mismatch`, but the second call's data path is not bridged by the
  firmware (WDS Tx packets stay 0 on all eight BAM-DMUX channels). The details
  are in `docs/STATUS.md`.

### Known limitations

- One data call: IPv4 (default) or IPv6 (`ip_family=6`), not both.
- SMS is not implemented: the `qmi` library has no WMS module.
- `fastboot reboot` leaves this lk2nd in fastboot — use `fastboot continue`.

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
