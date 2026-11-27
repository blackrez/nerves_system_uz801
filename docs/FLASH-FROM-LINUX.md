# Flashing the UZ801 from a Linux host (e.g. a Raspberry Pi)

This host is used because macOS on this machine handles the UZ801's USB link
badly (the stick fails `SET_ADDRESS` and never enumerates). A plain Linux USB
host works, and gives you `dmesg`.

## What you need

The A/B artifacts, produced by `scripts/build-flash-images.sh` after
`mix firmware`:

```
boot_a.img       64 MiB ext2   -> GPT `boot_a`   (p13)  root=/dev/mmcblk0p14
boot_b.img       64 MiB ext2   -> GPT `boot_b`   (p15)  root=/dev/mmcblk0p16
rootfs.ext4     192 MiB ext4   -> GPT `rootfs_a` (p14) / `rootfs_b` (p16)
flash-images.sha256
```

Each is inside lk2nd's 256 MiB `max-download-size`, so every transfer is a single
shot. The device boots them with no initramfs: the kernel mounts the ext4 root of
whichever slot lk2nd picked.

## Prerequisites on the Linux host

```sh
sudo apt update
sudo apt install -y fastboot android-sdk-platform-tools-common
```

## Flash

```sh
scp hello_uz801/boot_a.img hello_uz801/boot_b.img hello_uz801/rootfs.ext4 \
    hello_uz801/flash-images.sha256 pi@raspberrypi.local:/tmp/

# on the Pi
cd ~/uz801/hello_uz801 && cp /tmp/boot_a.img /tmp/boot_b.img /tmp/rootfs.ext4 /tmp/flash-images.sha256 .
sha256sum -c flash-images.sha256

# put the stick in lk2nd fastboot: hold its reset button while plugging it in
fastboot devices                                   # expect 34d9c816 / 18d1:d00d

fastboot flash boot_a   boot_a.img
fastboot flash rootfs_a rootfs.ext4
fastboot flash boot_b   boot_b.img
fastboot flash rootfs_b rootfs.ext4
fastboot reboot
```

Or just run `tool/flash-on-linux.sh`, which verifies the checksums, waits for
the fastboot device and flashes both slots.

A disk with `boot_a`/`boot_b` is A/B to lk2nd: if no slot is active *and*
successful it goes to fastboot instead of booting, and flashing a `boot*`
partition clears those bits. The running system re-asserts them at boot; if the
node comes back into fastboot after a flash, leave fastboot with `continue`
(`fastboot reboot` returns to fastboot on this lk2nd), or clear the slot state:

```sh
fastboot --set-active=a && fastboot continue
```

## Verify

```sh
dmesg | grep -iE '1d6b|cdc_ether|rndis'   # 1d6b:0104 Multifunction Composite Gadget
ip -br addr | grep -E 'usb|enx'           # e.g. 172.31.159.222/30 on the host
ssh nabil@172.31.159.221                  # the other address of that /30
```

`VintageNetDirect` derives the /30 from the device hostname, so the addresses
differ per unit — always take the host's own address from `ip -br addr` and use
its partner for the device. `ssh nabil@nerves.local` works when mDNS resolves.

## When it does not come up

The board's console is the UART on the test pads, so use the two alternatives
that need no console:

1. **LED codes** from `uz801-bringup`: 3 slow green blinks = bringup started;
   solid blue = gadget bound; 1/2/3 red blinks = configfs missing / no UDC /
   bind failed.
2. **`/diag.log`** on the writable root — `uz801-bringup` writes its own trace,
   the UDC state list, the gadget tree and `dmesg` there:

   ```sh
   fastboot fetch rootfs /tmp/fetched.img        # lk2nd advertises max-fetch-size
   debugfs -R "cat /diag.log" /tmp/fetched.img
   # if the image is dirty or short, read it raw:
   strings -a /tmp/fetched.img | sed -n '/=== diag/,/=== end/p'
   ```

Common causes, all seen during bring-up (details in `docs/STATUS.md`):

- `state=not attached` in `/diag.log` → the DTB lost `extcon`; keep
  `dr_mode = "peripheral"` **and** the `extcon` properties.
- gadget fails to bind (3 red blinks) → `CONFIG_USB_ETH` is enabled; `g_ether`
  owns the UDC, so it must stay off.
- lk2nd drops back to fastboot instead of booting → the boot ext2 geometry or
  the extlinux format is wrong (4096-byte blocks; flat `linux`/`fdt`/`append`,
  no `label`/`default`), or the kernel is not gzipped.

## Back up before you flash

Take a copy of the stock partitions first — this system ships none, and the
device images are yours alone (they contain Qualcomm modem/WCNSS firmware, the
`persist` calibration and the MAC addresses). Use the OpenStick tooling over EDL,
which is also the only way back for `p14` (3.4 GB, far beyond lk2nd's 256 MiB
fastboot limit):

```sh
edl rl openstick-dump/          # everything, or
edl r p13 p13-boot.img          # individual partitions
```

Restore with `edl w <partition> <file>`. See "Backing up and restoring the stock
firmware" in `STATUS.md` for the full procedure.
