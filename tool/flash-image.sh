#!/bin/sh
# SPDX-FileCopyrightText: 2026 Nabil Servais
#
# SPDX-License-Identifier: Apache-2.0
# Flash the UZ801 through lk2nd fastboot (macOS host).
#
#   tool/flash-image.sh [boot_a.img] [boot_b.img] [rootfs.ext4]
#
# Flashes the A/B artifacts produced by scripts/build-flash-images.sh into both
# slots. lk2nd picks the slot to boot from the GPT attributes (priority /
# active / successful), so both slots get content and slot A is the one the
# migration marks active:
#
#   boot_a.img   -> GPT `boot_a`   (p13, 64 MiB ext2: Image.gz + DTB + extlinux)
#   boot_b.img   -> GPT `boot_b`   (p15, same, but root=/dev/mmcblk0p16)
#   rootfs.ext4  -> GPT `rootfs_a` (p14) and `rootfs_b` (p16), 192 MiB ext4
#
# The kernel mounts the ext4 root itself: no initramfs, no nested MBR. A/B
# state lives in the GPT, not in a `misc` partition — see docs/STATUS.md.
#
# Note: this host has trouble with the stick's USB link; docs/FLASH-FROM-LINUX.md
# describes flashing from a Pi instead, which is what this port was brought up
# with.
set -eu

FB=${FASTBOOT:-/opt/homebrew/bin/fastboot}
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
BOOT_A=${1:-$ROOT/hello_uz801/boot_a.img}
BOOT_B=${2:-$ROOT/hello_uz801/boot_b.img}
ROOTFS=${3:-$ROOT/hello_uz801/rootfs.ext4}
MAX=268435456
WAIT=${WAIT:-60}

for f in "$BOOT_A" "$BOOT_B" "$ROOTFS"; do
    [ -f "$f" ] || { echo "missing image: $f" >&2; exit 1; }
    size=$(wc -c < "$f" | tr -d ' ')
    [ "$size" -le "$MAX" ] || {
        echo "$f is $size bytes, above lk2nd's max-download-size $MAX" >&2
        exit 1
    }
done

if [ -f "$ROOT/hello_uz801/flash-images.sha256" ]; then
    echo "Verifying flash-images.sha256"
    ( cd "$ROOT/hello_uz801" && shasum -a 256 -c flash-images.sha256 )
fi

echo "Waiting up to ${WAIT}s for lk2nd fastboot"
echo "(hold the stick's reset button while plugging it in, then release)"
i=0
while [ "$i" -lt "$WAIT" ]; do
    if "$FB" devices 2>/dev/null | grep -q .; then
        break
    fi
    sleep 1
    i=$((i + 1))
done

if ! "$FB" devices 2>/dev/null | grep -q .; then
    echo "No fastboot device after ${WAIT}s - not flashing." >&2
    echo "See docs/FLASH-FROM-LINUX.md for what to check." >&2
    exit 1
fi

"$FB" devices
"$FB" flash boot_a   "$BOOT_A"
"$FB" flash rootfs_a "$ROOTFS"
"$FB" flash boot_b   "$BOOT_B"
"$FB" flash rootfs_b "$ROOTFS"
echo "Flash OK; rebooting"
"$FB" reboot
