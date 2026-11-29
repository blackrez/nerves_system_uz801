# hello_uz801

Minimal Nerves firmware for `nerves_system_uz801` (UZ801 / MSM8916).

The system is the sibling `nerves_system_uz801` path dependency.

## Build

```sh
export MIX_TARGET=uz801
mix deps.get
mix firmware.images      # -> boot_a.img, boot_b.img, rootfs.ext4 in this directory
```

`mix firmware.images` runs `mix firmware` and then
`../scripts/build-flash-images.sh`, which produces the A/B artifacts that
actually boot this device:

| Artifact | Contents | Target |
| --- | --- | --- |
| `boot_a.img` | 64 MiB ext2: `Image.gz`, DTB, flat `extlinux/extlinux.conf` from `boot/extlinux/extlinux-a.conf` | GPT `boot_a` (p13) |
| `boot_b.img` | 64 MiB ext2: same files, `root=/dev/mmcblk0p16` | GPT `boot_b` (p15) |
| `rootfs.ext4` | 192 MiB ext4: merged rootfs (system + release), used by both slots | GPT `rootfs_a` (p14) / `rootfs_b` (p16) |

Each fits lk2nd's 256 MiB `max-download-size`, so every flash is one transfer.
Checksums land in `flash-images.sha256`; note that every file gets a new hash on
every build (`mke2fs` stamps a fresh UUID) even when contents are identical.

## Flash

```sh
fastboot flash boot_a   boot_a.img
fastboot flash rootfs_a rootfs.ext4
fastboot flash boot_b   boot_b.img
fastboot flash rootfs_b rootfs.ext4
fastboot reboot
```

The kernel mounts the ext4 root of the slot lk2nd chose — no initramfs, no
nested MBR. **Do not re-enable `CONFIG_USB_ETH`**: `g_ether` binds the single
UDC at boot and the configfs gadget then fails to bind, which leaves the device
unreachable. See `../docs/STATUS.md` for the full record.

A disk with `boot_a`/`boot_b` is A/B to lk2nd: if no slot is active *and*
successful it goes to fastboot instead of booting, and flashing a `boot*`
partition clears those bits. The running system re-asserts them at boot
(`HelloUz801.Gpt.keep_slot_active/0`); if a flash leaves the node in fastboot,
`fastboot --set-active=a && fastboot reboot` clears it.

If a fastboot transfer wedges the USB endpoint, power-cycle the dongle. To force
fastboot from a running system: zero the first KiB of **both** boot partitions
(`dd if=/dev/zero of=/dev/mmcblk0p13 bs=1024 count=2`, same for
`/dev/mmcblk0p15`) and reboot — zeroing only `boot_a` makes lk2nd fall through
to `boot_b`.

## Access

`uz801-bringup` creates the configfs gadget (CDC-ECM) before Erlang starts, and
`VintageNetDirect` runs DHCP on `usb0`. The /30 is derived from the hostname, so
read the host's address and use its partner:

```sh
ip -br addr | grep -E 'usb|enx'   # e.g. 172.31.159.222/30 on the host
ssh nabil@172.31.159.221          # or nerves.local when mDNS resolves
```

Authorized keys come from `config/authorized_keys/*.pub` and the building host's
`~/.ssh/id_*.pub`; add your public key before building. `toolshed` is included,
so the login lands in IEx (`h(Toolshed)`).

## Runtime settings (lost on reflash)

Both files live on the writable rootfs and are wiped by a reflash. Only
`.example` templates ship in `/root`; copy them to the real names:

| File | Contents |
| --- | --- |
| `/root/wifi-station.conf` | `ssid=…` / `psk=…` for the Wi-Fi station, from `wifi-station.conf.example`. The radio is **2.4 GHz only** and SSIDs are case-sensitive. |
| `/root/modem-apn.conf` | `apn=…` for cellular data (`orange`, `slf`, `ebouygues`, `free`), plus optional `ip_family=4` (default) or `6` (IPv6 only), from `modem-apn.conf.example`. Needs a SIM. |

`HelloUz801.Wifi` and `HelloUz801.Modem` read them at boot, so credentials are
never compiled into the image. `uz801-bringup` logs
`missing: <file> (see <file>.example)` for whichever is absent.

## Diagnostics without a console

The board's only console is the UART on the test pads. Instead `uz801-bringup`
records everything to `/diag.log` on the writable root — its own trace, UDC and
remoteproc states, and `dmesg`:

```sh
fastboot fetch rootfs /tmp/fetched.img
debugfs -R "cat /diag.log" /tmp/fetched.img
# if the image is dirty/truncated, read it raw:
strings -a /tmp/fetched.img | sed -n '/=== diag/,/=== end/p'
```

It also signals progress on the RGB LEDs: 3 slow green blinks = bringup started,
solid blue = gadget bound to the UDC, 1/2/3 red blinks = configfs missing / no
UDC / bind failed.

Avoid calling `VintageNet.configure/2` from an SSH exec session: it races
VintageNet's supervision and can reboot the node. Write the config file and
reboot instead.

## Configuration

- `config/target.exs`: `usb0` = `VintageNetDirect`; Wi-Fi regulatory domain;
  mDNS; `nerves_ssh`; `ex_rmtfs` with `-P -r -s`; shoehorn starts
  `nerves_runtime` and `nerves_pack`.
- Wi-Fi and modem details: see `../docs/STATUS.md`.

## Update

A running device updates itself over the network — no cable and no fastboot:

```sh
# on the host, from the repo root
tool/uz801-ota.sh hello_uz801 nabil@<device addr>
```

`HelloUz801.Ota.install/3` verifies the images against `flash-images.sha256`,
writes the **inactive** slot (`boot_b` + `rootfs_b` when running from A), reads
the bytes back from flash and compares SHA-256, then:

- copies the current slot's boot files into the new rootfs at `/root/rollback`
  (with a `slot` file naming them),
- removes the current slot's `Image.gz`, so lk2nd's extlinux scan falls through
  to the new slot (lk2nd's extlinux path ignores the A/B slot attributes; the
  winning slot is the first boot partition that still has a kernel),
- reboots.

The new slot is on trial. `uz801-bringup` counts boots in `/root/boot-trials`
and, if the application never writes `/root/boot_ok` (it does that from
`HelloUz801.Ab.mark_boot_successful/0` once its supervision tree is up), it
restores the saved kernel into the other boot partition, retires itself and
reboots — the automatic rollback. `HelloUz801.Ab.status/0` shows the current
slot, both slots' bootability, the trial count and whether a rollback is staged.

`mix firmware` still emits the legacy nested `.fw`/`.img`, which the image
builder uses purely as a container for the merged rootfs; it is not flashable on
this device.
