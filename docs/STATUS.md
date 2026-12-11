# nerves_system_uz801 — port record

Target: **Yiming UZ801 v3.0** 4G modem stick — Qualcomm MSM8916 (4× Cortex-A53),
3.6 GB eMMC, ~317 MB RAM, no display. Base: OpenStick Debian 13, replaced by
Nerves.

This file records what was learned the hard way so it is not re-learned. Most
root causes below cost at least one hardware flash cycle.

## Status

| Feature | State |
| --- | --- |
| Boot | working — lk2nd boots the first bootable ext2 partition; the kernel mounts that slot's ext4 root |
| A/B slots | layout migrated (`boot_a`/`rootfs_a`, `boot_b`/`rootfs_b`); switching/rollback via `HelloUz801.Ota` + `uz801-bringup` — see "A/B updates (OTA)" |
| USB gadget | working — device image: host sees `1d6b:0104`, `cdc_ether` binds, CDC-ACM on `ttyGS0`; host-mode image: `dr_mode = "host"`, no gadget, management over `wlan0` |
| SSH / IEx | working — `ssh nabil@<device addr>`, keys in `hello_uz801/config/authorized_keys/` |
| Wi-Fi | working — station, 2.4 GHz only |
| Modem | running — remoteproc up, `rmtfs` serving it, QMI services visible |
| Cellular data | wired, **unverified — no SIM in the device** |
| SMS | not implemented (see below) |
| Firmware update | A/B OTA over the network (`HelloUz801.Ota`), automatic rollback; fastboot still works as the recovery path |

## Partition layout (current GPT, A/B)

```
p1 fsc        p2 fsg        p3 modem 64M     p4/p5 modemst1/2
p6 persist 32M              p7 sec           p8 hyp  p9 rpm  p10 sbl1
p11 tz        p12 aboot 1M (lk2nd — never written by this port)
p13 boot_a   64M  (ext2: Image.gz, DTB, extlinux.conf with root=/dev/mmcblk0p14)
p14 rootfs_a 1690M (ext4, 192 MiB image at offset 0)
p15 boot_b   64M  (same files, root=/dev/mmcblk0p16)
p16 rootfs_b 1691M (ext4, same image)
```

lk2nd reads `/extlinux/extlinux.conf` from the *first* ext2 partition it can
mount and whose kernel/DTB exist, then boots `Image.gz` with the DTB. There is no
U-Boot and no initramfs. `boot_a`/`rootfs_a` start exactly where the old
`boot`/`rootfs` did, so the migration moved no data; the per-slot `root=` is a
fixed device node on purpose, because lk2nd swaps the slot partitions' type GUIDs
when it switches and a PARTUUID/LABEL would drift.

## Build

```sh
cd hello_uz801
export MIX_TARGET=uz801
mix deps.get
mix firmware.images      # runs mix firmware, then scripts/build-flash-images.sh
```

The builder produces an A/B set: `boot_a.img` and `boot_b.img` (64 MiB ext2
each — same kernel/DTB, only the `root=` differs) plus `rootfs.ext4` (192 MiB
ext4, used by both slots). It locates the merged rootfs by squashfs magic inside
the firmware archive, so it does not depend on the legacy nested layout's
offsets; on macOS it re-runs itself in the Nerves build container
(`UZ801_BUILD_IMAGE` overrides the image). Every file gets a fresh UUID — and
therefore a fresh hash — on every build.

Kernel: `msm8916-mainline/linux` commit `038b2c46…`, configured from the tree's
own `arch/arm64/configs/msm8916_defconfig` plus `linux/linux-6.6.fragment`;
`linux/0001-…force-usb-host.patch` pins the USB role for the image (the device
image keeps `peripheral`, the host variant sets `host`) and
`linux/0002-…reserve-ramoops.patch` adds the pstore region.

### Rootfs size (and why `df` looked tiny)

The flashable rootfs is a **192 MiB** ext4 image (`mke2fs … 49152` blocks) — it
has to stay under lk2nd's 256 MiB `max-download-size` so it flashes in one
transfer — but each slot's partition is **1.65 GiB** (p14: 1,729,536 KiB, p16:
1,730,812 KiB). Nothing used to grow the filesystem inside the partition, so `df`
reported the image, not the partition: 163.8M total, 137.1M used by ERTS + apps +
kernel modules, **13 MB free** — no room for logs or credentials, and far too
little to stage an update image.

`uz801-bringup` now grows the running slot's filesystem once, marked by
`/root/.fs-grown` (which lives on the filesystem, so a reflash re-triggers it),
using `resize2fs` from `BR2_PACKAGE_E2FSPROGS_RESIZE2FS=y` — note e2fsprogs
installs it as `/sbin/resize2fs`, not `/usr/sbin`. Verified: `df` now reports
`/dev/root 1.6G 137.1M 1.4G 9%`, and the trace is in `/diag.log`
(`uz801-bringup: fs: growing /dev/mmcblk0p14 …`).

Two traps met while adding it: Buildroot reuses an existing `build/e2fsprogs-*`
directory, so the new `--enable-resizer` never applies until that directory is
deleted; and `mix firmware` merges a cached system/release from `_build`, so a
stale `_build` (or a leftover `hello_uz801.img`, which
`scripts/build-flash-images.sh` prefers over the `.fw`) silently ships an old
rootfs. Verify with
`debugfs -R "ls /sbin" hello_uz801/rootfs.ext4 | grep resize2fs` before flashing.

## Flash

```sh
fastboot flash boot_a   boot_a.img
fastboot flash rootfs_a rootfs.ext4
fastboot flash boot_b   boot_b.img
fastboot flash rootfs_b rootfs.ext4
fastboot reboot
```

Each artifact fits lk2nd's 256 MiB `max-download-size`, so every transfer is one
shot. `tool/flash-image.sh` (macOS) and `tool/flash-on-linux.sh` wrap this with
checksum verification.

**Caveat:** lk2nd treats a disk with `boot_a`/`boot_b` as A/B and, when no slot
is *active + bootable*, drops to fastboot instead of booting anything. Flashing
any `boot*` partition makes lk2nd clear those slot bits, so the first boot after
a fastboot flash relies on the extlinux scan finding a complete image; the
running system then re-asserts the bits itself (`HelloUz801.Gpt.keep_slot_active/0`
at application start). If the device lands in fastboot anyway, from a Linux host:

```sh
fastboot --set-active=a && fastboot reboot   # lk2nd implements set_active
```

**Leave fastboot with `fastboot continue`, not `fastboot reboot`.** Once this
lk2nd is in fastboot, `fastboot reboot` returns to fastboot (observed repeatedly
after flashing: the node re-enumerated as `Android@…` with no kernel traffic),
while `fastboot continue` runs `aboot_init` normally and boots the first bootable
extlinux partition. If a transfer wedges the endpoint, power-cycle the stick.

To force fastboot from a running system, zero the first KiB of *both* boot
partitions (`dd if=/dev/zero of=/dev/mmcblk0p13 bs=1024 count=2` and the same for
`/dev/mmcblk0p15`) and reboot — zeroing only `boot_a` makes lk2nd fall through to
`boot_b`.

## A/B updates (OTA)

Verified on hardware in both directions: slot A → B, then a denied trial rolling
back to A.

`tool/uz801-ota.sh` serves `hello_uz801/` on the host's usb0 address and the
device pulls the images itself with `:httpc`, then `HelloUz801.Ota.install/3`
runs on the device:

```sh
tool/uz801-ota.sh hello_uz801 nabil@<device addr>
```

**Why the device pulls:** `nerves_ssh`'s exec session evaluates whatever it is
given as *Elixir*, so `scp` cannot work (`scp -d -t /root/ota/` is handed to the
compiler → `TokenMissingError`) and stdin streaming cannot either
(`IO.binread/2` returns nothing), which is why `Ota.receive/3` exists but is
unused. `:httpc.request(:get, …, stream: ~c"<path>")` does work; note that
`stream:` *appends*, so the target file must be removed first. The grown rootfs
(1.4 GiB free) has room for the images, so no streaming to the block device is
needed.

`install/3` then: refuses the active slot; checks both images fit their
partitions (sizes from sysfs); verifies them against `flash-images.sha256`; writes
boot and rootfs into the *inactive* slot; `datasync`s, drops the block cache with
`blockdev --flushbufs` and compares SHA-256 of the bytes read back from flash;
copies the current slot's boot files into the new rootfs at `/root/rollback`
(plus a `slot` file naming them); removes the current slot's `Image.gz` so
lk2nd's scan falls through to the new slot; reboots.

Boot selection is **userspace**, because lk2nd's extlinux path ignores slots: the
winning slot is the earliest boot partition that still has a kernel.

Rollback is a trial. `uz801-bringup` runs before Erlang and:

- does nothing if `/root/boot_ok` exists (the application writes it once its
  supervision tree is up, via `HelloUz801.Ab.mark_boot_successful/0`);
- otherwise counts the boot in `/root/boot-trials`;
- past `AB_MAX_TRIALS` (3) it restores `/root/rollback` into the *other* boot
  partition, removes its own kernel and reboots — lk2nd then boots the slot that
  was working. It refuses to do this when `/root/rollback/slot` names the slot it
  is running from (that would retire both kernels).

Each slot has its own `/root`, so the markers and the rollback copy are per-slot
and survive later updates. `HelloUz801.Ab.status/0` reports the current slot,
whether each slot is bootable, the trial count and whether a rollback is staged.

Observed on hardware: updating from A put the node on `root=/dev/mmcblk0p16` with
`ab: trial boot 1/3 on /dev/mmcblk0p15`, `/root/boot_ok` written and
`bootable: %{a: false, b: true}`; denying confirmation (`rm /root/boot_ok;
echo 3 > /root/boot-trials; reboot`) restored A's kernel into p13, retired B and
brought the node back on `root=/dev/mmcblk0p14` with `ab: slot confirmed (… slot=a)`.

Before repartitioning, back up the stock partitions with OpenStick (see
"Backing up and restoring the stock firmware" below): the migration rewrites the
GPT, and that backup is the way back to the shipped Debian.

## Access and runtime settings

`uz801-bringup` creates the configfs gadget (CDC-ECM plus CDC-ACM on
`ttyGS0`) through erlinit's `--pre-run-exec`, and `VintageNetDirect` serves
DHCP on `usb0` with a /30 derived from the hostname — read the host's own
address and use its partner.

On a **host image** (`dr_mode = "host"` in the DTS), `uz801-bringup` skips the
gadget: the single port is a USB host, `usb0` does not exist, and management
must run over `wlan0`. The port is powered through an OTG adapter or powered
hub, and the downstream Ethernet adapter must be CDC-ECM; the userspace OT
driver selects the ASIX AX88179B. A vendor-specific adapter needs a new driver.
`uz801-bringup` also unbinds any kernel network driver that claimed the adapter
(`cdc_ncm`, `cdc_ether`, `rndis_host`, `asix`, `ax88179_178a`, `r8152`,
`cdc_subset`) before erlinit starts the BEAM: the agent claims the device from
userspace through `usbfs`, and a bound `cdc_ncm` takes the configuration the
claim needs (ADR 0019).

Settings live on the writable rootfs and are **lost on every reflash**. Only
templates ship in the image; copy them to the real names and fill them in:

| File | Purpose |
| --- | --- |
| `/root/wifi-station.conf` | `ssid=` / `psk=` for the Wi-Fi station (from `wifi-station.conf.example`) |
| `/root/modem-apn.conf` | `apn=` for cellular data (from `modem-apn.conf.example`) |

`HelloUz801.Wifi` and `HelloUz801.Modem` read them at boot; `uz801-bringup` logs
`missing: <file> (see <file>.example)` for whichever is absent. Credentials are never compiled into the image.

Console-free diagnostics: `uz801-bringup` writes its trace, the UDC and
remoteproc states and `dmesg` to `/diag.log`; read it with
`fastboot fetch rootfs /tmp/f.img` then `debugfs -R "cat /diag.log" /tmp/f.img`
(or `strings … | sed -n '/=== diag/,/=== end/p'` if the image is dirty). It also
signals on the RGB LEDs: 3 slow green blinks = bringup started, solid blue =
gadget bound, 1/2/3 red blinks = configfs missing / no UDC / bind failed.

`/diag.log` only covers bringup. If it looks clean but `wlan0` stays `DOWN` and
`VintageNet.info()` shows the interface with `state: nil`, the *application*
never started: ask the logger on the node
(`RingLogger.get() |> Enum.take(-10)`) for an `Application hello_uz801 exited`
line. The boot this port was verified on failed exactly that way — two
`{Task, fun}` children sharing the auto-generated child id `Task` — and the
only visible symptom over USB was an unconfigured `wlan0`.

## Root causes fixed

| # | Symptom | Cause and fix |
| --- | --- | --- |
| 1 | lk2nd falls back to fastboot instead of booting | Its extlinux parser knows only `linux devicetree fdt fdtdir fdtoverlays initrd append` — **no `label`/`default`**. Use the flat form. |
| 2 | `Failed to read Superblock`, then `Unable to find any bootable slot` | The boot ext2 must be **4096-byte blocks / 256-byte inodes** (as Debian's `/boot` was); the `genext2fs -B 1024` image was rejected. |
| 3 | Kernel never runs | A raw 16.9 MB `Image` is refused; ship `Image.gz` and reference `linux /Image.gz`. |
| 4 | initramfs never executed | The nested-MBR + initramfs design never booted. The kernel now mounts ext4 on p14; `kpartx`, the initramfs and `/dev/nerves-*` are gone. |
| 5 | configfs gadget fails to bind | `CONFIG_USB_ETH=y` (g_ether) took the single UDC. **It must stay disabled.** |
| 6 | Gadget binds but `state=not attached` | The DTS patch had dropped `extcon` (VBUS detection). Keep `extcon` on `usb@78d9000` and the PHY, and pin `dr_mode` per image: `peripheral` for the gadget, `host` for an Ethernet adapter. |
| 7 | Wi-Fi associates, gets DHCP, then deauthenticates | `RTNETLINK answers: Operation not supported` in VintageNet's RouteManager: `CONFIG_IP_ADVANCED_ROUTER` was unset, so `wlan0`'s route could not be installed beside `usb0`. Enable it plus `IP_MULTIPLE_TABLES` and `IP_ROUTE_MULTIPATH`. |
| 8 | `cfg80211: failed to load regulatory.db` | Three separate faults: no `wireless-regdb` (`BR2_PACKAGE_WIRELESS_REGDB`); cfg80211/mac80211 built in and asking at 0.9 s before the root existed (made `=m`, loaded from bringup); and the db's signature being newer than kernel 6.6's keyring (`CONFIG_EXPERT` + `CFG80211_CERTIFICATION_ONUS` unlock the prompt, then `# CONFIG_CFG80211_REQUIRE_SIGNED_REGDB is not set`). `iw reg get` now shows `country FR: DFS-ETSI`. |
| 9 | Reboots every ~10 min on its own, with no crash dump and a clean WDT status | `nerves_heart` is installed as ERTS's heart and `vm.args` sets `-env HEART_INIT_TIMEOUT 600`; it reboots unless the *application* sends the `init_handshake` command, which nothing did. `nerves_heart: init handshake never happened -> not receaved in 600 seconds` in `console-ramoops-0`, 22 boots in `/root/boots.log`, last heartbeat of every boot ~570 s. Fixed by calling `Nerves.Runtime.Heart.init_complete()` at the end of `HelloUz801.Application.start/2`; `Nerves.Runtime.Heart.status()` then shows `init_handshake_happened: true`. |

## Rules that must not be broken

- `CONFIG_USB_ETH` stays off — it steals the UDC from the configfs gadget.
- `CONFIG_USB_CONFIGFS_ACM` stays on — the serial gadget function is what
  creates `/dev/ttyGS0`.
- `extlinux.conf` stays flat — no `label`, no `default`.
- The boot filesystem stays 4096-byte-block ext2; the kernel stays gzipped.
- The rootfs stays ext4 mounted by the kernel; do not bring back an initramfs.
- Keep `extcon` in the USB node on both images. The role is a deliberate
  per-image choice: `peripheral` for the ECM + ACM gadget, `host` for a USB
  Ethernet adapter. A host image has no `usb0`, needs VBUS from a powered OTG
  adapter/hub, and keeps management on `wlan0`.
- A host image's Ethernet adapter must be CDC-ECM; the userspace OT driver
  selects the ASIX AX88179B. A vendor-specific adapter needs a new driver.
- Do not call `VintageNet.configure/2` from an SSH exec session — it races
  VintageNet's supervision and reboots the node; write the config file and
  reboot instead.
- The release **must** call `Nerves.Runtime.Heart.init_complete/0` once its
  supervision tree is up. `vm.args` sets `-env HEART_INIT_TIMEOUT 600`, and
  without that handshake `nerves_heart` reboots the board every ten minutes
  (root cause #9). It lives at the end of `HelloUz801.Application.start/2`.
- Slot selection is **userspace**: lk2nd's extlinux path ignores A/B slots and
  boots the first boot partition whose kernel exists. Do not assume
  `androidboot.slot_suffix` is on the cmdline — it is only produced by lk2nd's
  *Android boot image* path, which this port does not use.
- Keep one slot's GPT bits `active + successful` at all times
  (`HelloUz801.Gpt.keep_slot_active/0`, called at application start). A disk with
  `boot_a`/`boot_b` and no bootable slot sends lk2nd straight to fastboot, and
  `fastboot flash boot*` clears those bits.
- The per-slot `root=` values are fixed device nodes (`/dev/mmcblk0p14` for A,
  `/dev/mmcblk0p16` for B). lk2nd swaps the slot partitions' type GUIDs when it
  switches, so PARTUUID/LABEL would move under the kernel.
- Never write the *active* slot's rootfs: `HelloUz801.Ota` refuses to. The run
  comes from the filesystem it would overwrite.
- This Mac's USB link to the stick is unreliable (`SET_ADDRESS` failures); flash
  from a Linux host (`docs/FLASH-FROM-LINUX.md`). It does work here sometimes:
  the verification flash of 2026-11-24 went through lk2nd twice without a retry
  (`boot` 8 s, `rootfs` 25 s), so try the Mac first and keep the Pi as fallback.

## Diagnostics that survive a reset

A reset on this board used to leave nothing behind: no console, no RTC to date a
boot, and `dmesg` that only ever describes the running boot. Three things now
carry evidence across a reboot:

| Where | What it holds |
| --- | --- |
| `/sys/fs/pstore/console-ramoops-0` | the kernel console's tail from the **previous** boot, including any oops/panic |
| `/sys/fs/pstore/dmesg-ramoops-0` | the panic/oops record itself (only after a panic) |
| `/sys/fs/pstore/pmsg-ramoops-0` | erlinit's messages: launch, intentional-exit, shutdown timing, `Calling reboot(…)` |
| `/root/boots.log` | one block per boot: UTC time, kernel `btime`, uptime, `watchdog0/bootstatus`, the pstore listing, and the size/last line of `ring.log`/`health.log` from the boot before |
| `/root/health.log` | `uptime=…s beam=…MiB avail=…kB` once a minute, from `HelloUz801.Health` (rotated to `.1` at 64 KiB) |
| `/root/ring.log` | RingLogger's log, flushed every 30 s and reloaded at start, so the tail of the last boot is still in the buffer |

The store itself is a 1 MiB `ramoops` region at `0x9a000000`, added by
`linux/0002-arm64-dts-qcom-msm8916-uz801-reserve-ramoops.patch`
(1 MiB is inside RAM, above the firmware carve-outs ending at `0x8c8fffff`, and
below the block lk2nd reserves from `0x9a4c0000`). `extlinux.conf` also carries
`printk.always_kmsg_dump=1`, so an orderly reboot is captured as well. Boots as
`OF: reserved mem: … ramoops@9a000000`, `pstore: Registered ramoops as
persistent store backend` and `ramoops: using 0x100000@0x9a000000`.

Reading it back (no console needed):

```sh
ssh nabil@<device> 'System.cmd("sh", ["-c", "cat /root/boots.log; tail -c 4000 /sys/fs/pstore/console-ramoops-0"])'
```

How to read an unexplained reboot:

- `console-ramoops-0` ends in a panic/oops trace → the kernel faulted; the trace
  names the subsystem (there is a panic handler in `qcom_q6v5_mss`, so a modem
  subsystem failure is a candidate).
- `console-ramoops-0` just stops mid-run with `health.log` healthy right up to
  the last beat → a warm reset that produced no panic (watchdog bite), or
- pstore is **empty** while `boots.log` shows a new boot → DRAM did not survive,
  i.e. the board lost power (VBUS dropped) rather than resetting in software.
- `pmsg-ramoops-0` ends with `Calling reboot(0x1234567)` → something asked for
  the reboot; erlinit logs `Intentional exit from Erlang: yes` there too.

## Wi-Fi

`wcn36xx` on the WCNSS remoteproc. `uz801-bringup` stages `wcnss.mdt`/`wcnss.b*`
from `/mnt/modem/image` and `WCNSS_qcom_wlan_nv.bin` from `/mnt/persist` into
`/lib/firmware`, modprobes `qcom_wcnss_pil` + `wcn36xx`, then sets
`power_save off` (wcn36xx power save drops the link). Verified:

```
iw dev wlan0 link   Connected …  SSID: Livebox-06FC  freq: 2412.0
ip -br addr wlan0   UP  192.168.1.47/24 + IPv6
```

The radio is **2.4 GHz only** (`iw phy phy0 info` lists a single band) and SSIDs
are case-sensitive — the router is `Livebox-06FC` (capital L, digit zero).

## Modem

`qcom_q6v5_mss` boots with `rmtfs` running (ex_rmtfs, `rmtfs -P -r -s`, from
`package/rmtfs` + `package/libqrtr`); `-s` gives rmtfs ownership of the
remoteproc start/stop ordering, because the modem cannot read its filesystem
before rmtfs answers. `uz801-bringup` stages `modem.*` and `mba.mbn`, then
modprobes `qcom_q6v5_mss` and `rmnet`, logging every remoteproc state:

```
qcom-q6v5-mss 4080000.remoteproc: MBA booted without debug policy, loading mpss
remoteproc remoteproc1: remote processor 4080000.remoteproc is now up
remoteproc1:smd-edge.IPCRTR   (plus DATA4 / DATA16_CNTL / DATA25_CNTL / DATA40_CNTL)
qrtr-lookup → Subsystem control, Time, Location (PDS v2), Data system
              determination, QMI DFS, Remote file system service
```

Only SIM-independent services appear when no card is inserted. With a SIM in
the slot the modem registers on LTE and the data path works:

* `/root/modem-apn.conf` names the APN (`apn=orange` for Orange France);
  `HelloUz801.Modem` waits for the AT port and registration, writes the APN
  into profiles 1 and 3, then configures `wwan0` through `VintageNetQMI`.
* **Data format.** The stock modem firmware leaves its data path in 802.3
  (Ethernet) framing, while the mainline `bam-dmux` netdev is raw IP: every
  frame the host sent was dropped and DHCP never got an answer. The vendored
  `vintage_net_qmi` sets WDA `Set Data Format` to raw IP (endpoint
  `BAM_DMUX`, 0) in `Connection.try_to_connect/1` just before starting the
  bearer, like ModemManager. It has to happen there: the modem only accepts
  the change while no call is active on that QMI client, and the setting is
  bound to the client, so reconfiguring VintageNet (which restarts the QMI
  process) loses it.
* **IPv4** is verified on the device: VintageNet's DHCP client leases
  `10.x/30` from the modem, DNS resolves through `192.168.10.110`, and TCP
  to `1.1.1.1:80` connects. `VintageNet` reports `:lan` (address
  configured); the app does not depend on `:internet`.
* **IPv6 is a mode, not an addition**: the firmware allows only one data
  call. `/root/modem-apn.conf` accepts `ip_family=6` to make that call IPv6
  (3GPP profile 3, `ip_family: 6`); `HelloUz801.Modem.IPv6` then applies the
  address/prefix, default route and DNS from WDS Get Current Settings
  (VintageNet 0.13 has no IPv6 interface support). Verified on the device:
  DNS over IPv6 works against the network resolver and
  `2001:4860:4860::8888`. IPv4 is unavailable in this mode.
  Simultaneous IPv4+IPv6 is not possible: binding a second call to a
  different data port (A2_MUX_RMNET1, SIO `0x0E05`) does lift the modem's
  `policy_mismatch` and the IPv6 call comes up next to the IPv4 one with its
  own settings, but the firmware does not bridge the second call's data path
  (WDS Tx packets stay 0 and no reply arrives on any of the eight BAM-DMUX
  channels), so only the primary call carries traffic.

`/root/modem-apn.conf` lives on the writable rootfs, so every OTA or flash
removes it; write it again afterwards (the `.example` ships next to it).

**SMS** is not available: the `qmi` library implements control, device
management, NAS, UIM and WDS but has no WMS module, and no WMS service appears
in the modem's service list. To add it later, either write a WMS client on
top of `qmi` or package libqmi's `qmicli`.

Build note: the container's HTTP proxy was down during bring-up, so package
tarballs had to be pre-seeded in `$NERVES_DL_DIR` named after the **package**
(`libqrtr-<sha>.tar.gz`), not the repository — Buildroot names downloads that
way.

## Obsolete designs (do not follow)

- **Nested MBR inside p14** (`fwup.conf`, `fwup_include/fwup-common.conf`): A/B
  slots in a DOS MBR with an initramfs mapping them. It never booted on this
  device. Both files are kept only because `mix firmware` still uses them to
  package the rootfs the image builder repacks; they do not describe how the
  device boots. **A/B upgrades and `mix upload` are gone** by design.
- **`packages/citronics-initramfs`**: removed — no initramfs is used.
- An earlier "rescue" pair (`rescue-boot.img`, `rescue-rootfs.ext4`) first
  booted the system but is superseded by `boot.img`/`rootfs.ext4`.

## Backing up and restoring the stock firmware

The stick ships OpenStick Debian, and the only dependable way back is a copy you
take yourself — this system ships no device images. Back the device up **before**
the first flash, with the OpenStick tooling: its installer talks to the stick over
EDL, and the `edl` utility it uses can read the whole eMMC or single partitions
from the stick in EDL mode:

```sh
edl rl openstick-dump/          # every partition
edl r p12 p12-aboot.img         # or one at a time: lk2nd/bootloader
edl r p13 p13-boot.img          #   stock boot
edl r p14 p14-rootfs.img        #   stock Debian rootfs
```

Restore the same way, writing a partition back from your dump
(`edl w p13 p13-boot.img`). Keep the dump **outside this repository**: those
images carry Qualcomm modem/WCNSS firmware, the `persist` calibration and the
Wi-Fi/BT MAC addresses, so they are neither published nor tracked here.

`p14` is 3.4 GB, far beyond lk2nd's 256 MiB fastboot `max-download-size`, so EDL
(not fastboot) is the path back to the stock rootfs.

## Publishing

The repo is prepared for release. In place: Apache-2.0 `LICENSE`, `NOTICE`, a
`CHANGELOG.md` up to 0.2.0, `package_files/0` in `mix.exs` listing only files that
exist, a `.gitignore` that keeps device dumps, stock firmware and build output
out of the history, and no personal SSH keys in
`hello_uz801/config/authorized_keys/`.

A release is **two** artifacts:

1. the Hex package `nerves_system_uz801` — source only; and
2. the build artifact `nerves_system_uz801-portable-0.2.0-<hash>.tar.gz`
   (~168 MB, produced by `mix deps.compile nerves_system_uz801`), uploaded as a
   **GitHub release asset**.

`mix.exs` already points the artifact site at that release tag, so Nerves fetches
`<prefix>/<artifact filename>`:

```elixir
artifact_sites: [
  {:prefix, "https://github.com/blackrez/nerves_system_uz801/releases/download/v0.2.0"}
]
```

`links` points at the repository, and the tag must be `v` + the contents of
`VERSION`. The steps that need credentials are the maintainer's:

```sh
mix nerves.system.linter                        # needs the Nerves container

# The system is built from the *app* project, not from this repo: here the
# system is the project itself, so `mix deps.compile nerves_system_uz801` says
# "Unknown dependency". hello_uz801/ depends on it with `nerves: [compile: true]`
# so Nerves builds it locally instead of downloading an artifact.
( cd hello_uz801 && MIX_TARGET=uz801 mix deps.compile nerves_system_uz801 --force )
find ~/.nerves -name 'nerves_system_uz801-portable-*.tar.gz'   # where it landed

mix hex.user auth                               # once per machine
git tag v0.2.0 && git push origin main --tags
gh release create v0.2.0 --repo blackrez/nerves_system_uz801 \
   --title v0.2.0 --notes-file CHANGELOG.md \
   nerves_system_uz801-portable-0.2.0-*.tar.gz
mix hex.publish                                 # only once the asset is reachable
```

Publish the asset **before** the Hex package: a consumer that resolves the
package first and cannot fetch the artifact falls back to building the system
from source (Buildroot, hours).

Nothing device-specific is tracked: partition dumps, full eMMC images and copies
of the partition table stay on the machine that made them (gitignored), because
they contain Qualcomm modem/WCNSS firmware, the `persist` calibration and the
Wi-Fi/BT MAC addresses. "Backing up and restoring the stock firmware" above
describes how to make — and restore — such a backup with OpenStick.

Release notes should repeat the caveats from `CHANGELOG.md`: the firmware
allows only one data call, so cellular data is IPv4 (default) or IPv6
(`ip_family=6`) but not both; SMS is unimplemented; and this lk2nd needs
`fastboot continue` rather than `fastboot reboot` to leave fastboot.

## Acknowledgements

- **Marc Lainez** for
  [nerves_system_s3ve3g](https://github.com/mlainez/nerves_system_s3ve3g): this
  port started from that system's structure (`mix.exs`, `nerves_defconfig`,
  `fwup.conf`, custom Buildroot packages, `NOTICE`), and it uses his `ex_rmtfs`
  to serve the modem's EFS.
- **The OpenStick project** ([openstick/OpenStick](https://github.com/openstick/OpenStick))
  and its authors and contributors, for the Debian port, installer and
  documentation that make the UZ801 family usable. This system replaces their
  Debian image, but depends on what it ships: lk2nd in `aboot` and the
  `modem`/`persist` partitions carrying the modem and WCNSS firmware.
