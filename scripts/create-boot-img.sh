#!/bin/sh
# SPDX-FileCopyrightText: 2026 Nabil Servais
#
# SPDX-License-Identifier: Apache-2.0
#
# create-boot-img.sh
#
# Builds the ext2 "boot" image that lk2nd reads from the active boot
# subpartition. Layout inside the image:
#
#   /Image                                kernel (arm64)
#   /msm8916-yiming-uz801v3.dtb           device tree
#   /initramfs.gz                         citronics initramfs (cpio.gz)
#   /extlinux/extlinux.conf               bootloader configuration
#
# Inputs (env, from Buildroot's post-image stage):
#   $BINARIES_DIR         buildroot output/images/
#   $NERVES_DEFCONFIG_DIR this nerves_system_uz801 source tree
#
# Output:
#   $BINARIES_DIR/boot.img                referenced from fwup.conf

set -e

KERNEL=Image
DTB=msm8916-yiming-uz801v3.dtb
STAGING="$BINARIES_DIR/boot"
rm -rf "$STAGING"
mkdir -p "$STAGING/extlinux"

fail() { echo "create-boot-img.sh: $*" >&2; exit 1; }

cp "$NERVES_DEFCONFIG_DIR/boot/extlinux/extlinux-a.conf" "$STAGING/extlinux/extlinux.conf"

[ -f "$BINARIES_DIR/$KERNEL" ] || fail "no $KERNEL in $BINARIES_DIR"
# lk2nd refuses this kernel when it is stored raw: a 16.9 MB `Image` leaves it
# in fastboot, while the same payload with a 7.5 MB `Image.gz` (referenced as
# `linux /Image.gz`) is loaded and decompressed normally. Control experiment:
# Debian's own /boot in p13 boots, our raw-Image /boot does not, our
# gzipped-Image /boot does. So store the compressed kernel.
gzip -9 -n -c "$BINARIES_DIR/$KERNEL" > "$STAGING/$KERNEL.gz"

[ -f "$BINARIES_DIR/$DTB" ] || fail "no $DTB in $BINARIES_DIR"
cp "$BINARIES_DIR/$DTB" "$STAGING/$DTB"

# No initramfs: this system boots the kernel straight into the ext4 rootfs on
# the `rootfs` GPT partition (rootfstype=ext4 on the cmdline), so there is no
# initrd to load and nothing for lk2nd to hand over.

# lk2nd loads the kernel, initramfs and DTB into a 50 MiB window
# (LK2ND_BOOT_MEM_SIZE). Past that the device may stop in the lk2nd menu.
BOOT_BYTES=$(du -sb "$STAGING" | cut -f1)
BOOT_LIMIT=$((47 * 1024 * 1024))
if [ "$BOOT_BYTES" -gt "$BOOT_LIMIT" ]; then
    fail "boot payload is $((BOOT_BYTES / 1024 / 1024)) MiB; lk2nd gives kernel + initramfs + DTB 50 MiB"
fi

# lk2nd's ext2 driver (lib/fs/ext2) is a simple one, and it rejects the image
# genext2fs produced here: a 1024-byte-block filesystem. The Debian /boot on
# this very device, which lk2nd did boot, is a 64 MiB ext2 with 4096-byte
# blocks, 256-byte inodes and exactly the feature set below. With anything
# else lk2nd reports "Unable to find any bootable slot" and drops to fastboot,
# so the kernel never runs at all.
#
# 16384 blocks * 4096 B = 64 MiB; must stay <= BOOT_A_PART_COUNT
# (131072 blocks of 512 B) in fwup-common.conf.
mke2fs -q -F -t ext2 -b 4096 -I 256 \
    -O ext_attr,resize_inode,dir_index,filetype,sparse_super,large_file \
    -L nerves-boot -d "$STAGING" "$BINARIES_DIR/boot.img" 16384
