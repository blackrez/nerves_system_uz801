#!/bin/sh
# SPDX-FileCopyrightText: 2026 Nabil Servais
#
# SPDX-License-Identifier: Apache-2.0
#
# build-flash-images.sh
#
# Produces the flashable artifacts for the A/B ext4-root layout, from an app
# that has already been built with `mix firmware`:
#
#   boot_a.img     ext2 64 MiB   Image.gz + DTB + extlinux.conf, root=p14
#                                -> fastboot flash boot_a   (GPT `boot_a`, p13)
#   boot_b.img     ext2 64 MiB   same, but root=/dev/mmcblk0p16
#                                -> fastboot flash boot_b   (GPT `boot_b`, p15)
#   rootfs.ext4    ext4 192 MiB  merged rootfs (system + app release), identical
#                                for both slots
#                                -> fastboot flash rootfs_a (p14) / rootfs_b (p16)
#
# This system has no initramfs and no nested MBR: the kernel mounts the ext4
# rootfs directly, and A/B lives in the two boot partitions plus lk2nd's slot
# attributes in the GPT. See docs/STATUS.md.
#
# Requirements: mke2fs, unsquashfs, python3. On the Mac these live in the
# nerves_system_br container, so the caller runs this script there.
#
# Usage:
#   scripts/build-flash-images.sh [app-dir] [system-images-dir]
#
# Defaults:
#   app-dir            ./hello_uz801
#   system-images-dir  $XDG_DATA_HOME/nerves/artifacts/nerves_system_uz801-portable-0.1.0/images
#
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
APP=${1:-$ROOT/hello_uz801}
SYSIMAGES=${2:-${XDG_DATA_HOME:-$HOME/.local/share}/nerves/artifacts/nerves_system_uz801-portable-0.1.0/images}

FW="$APP/_build/uz801_dev/nerves/images/hello_uz801.fw"
IMG="$APP/hello_uz801.img"

fail() { echo "build-flash-images: $*" >&2; exit 1; }

# On macOS the filesystem tools live in the Nerves build container, so re-run
# this script there with the repo and the system images mounted at the same
# paths. Set UZ801_CONTAINER_CLI / UZ801_BUILD_IMAGE to override.
if [ -z "${UZ801_IN_CONTAINER:-}" ] &&
   { ! command -v mke2fs >/dev/null 2>&1 || ! command -v unsquashfs >/dev/null 2>&1; }; then
    CLI=${UZ801_CONTAINER_CLI:-container}
    IMAGE=${UZ801_BUILD_IMAGE:-ghcr.io/nerves-project/nerves_system_br:1.35.4}
    command -v "$CLI" >/dev/null 2>&1 || fail "mke2fs/unsquashfs not found and no '$CLI' to run them in"
    echo "Running the image build in $IMAGE (no local mke2fs/unsquashfs)"
    exec "$CLI" run --rm --progress none --network none \
        --mount "type=bind,source=$ROOT,target=$ROOT" \
        --mount "type=bind,source=$SYSIMAGES,target=$SYSIMAGES,readonly" \
        --env UZ801_IN_CONTAINER=1 \
        "$IMAGE" /bin/sh "$0" "$APP" "$SYSIMAGES"
fi

[ -d "$APP" ] || fail "no app dir: $APP"
[ -d "$SYSIMAGES" ] || fail "no system images dir: $SYSIMAGES"
[ -f "$SYSIMAGES/Image" ] || fail "no Image in $SYSIMAGES"
[ -f "$SYSIMAGES/msm8916-yiming-uz801v3.dtb" ] || fail "no DTB in $SYSIMAGES"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/uz801-images.XXXXXX")
trap 'rm -rf "$WORK"' EXIT INT TERM
echo "Work dir: $WORK"

# --- boot_a.img / boot_b.img ---------------------------------------------
# One kernel and DTB, two boot images: A/B lives in the *root* line, because
# lk2nd boots the active slot's `boot_x` partition and the kernel then mounts
# the matching `rootfs_x`. `rootfs_a` is p14 and `rootfs_b` is p16 (see
# docs/STATUS.md for the table); these numbers must not move, since lk2nd
# swaps slot type GUIDs when it switches and PARTUUID/LABEL would drift.
gzip -9 -n -c "$SYSIMAGES/Image" > "$WORK/Image.gz"

build_boot() {
    _suffix=$1      # _a or _b
    _root=$2        # /dev/mmcblk0p14 or /dev/mmcblk0p16
    _out=$3

    mkdir -p "$WORK/boot$_suffix/extlinux"
    cp "$WORK/Image.gz" "$WORK/boot$_suffix/Image.gz"
    cp "$SYSIMAGES/msm8916-yiming-uz801v3.dtb" "$WORK/boot$_suffix/"
    _conf="$ROOT/boot/extlinux/extlinux-${_suffix#_}.conf"
    [ -f "$_conf" ] || fail "missing $_conf"
    grep -q "root=$_root" "$_conf" || fail "$_conf does not boot $_root"
    cp "$_conf" "$WORK/boot$_suffix/extlinux/extlinux.conf"

    # 16384 * 4096 B = 64 MiB, the exact size of a GPT `boot_x` partition.
    # lk2nd's ext2 reader only accepts this geometry (it rejects the 1024-byte
    # blocks genext2fs used to write).
    mke2fs -q -F -t ext2 -b 4096 -I 256 \
        -O ext_attr,resize_inode,dir_index,filetype,sparse_super,large_file \
        -L "nerves-boot$_suffix" -d "$WORK/boot$_suffix" "$_out" 16384
}

build_boot _a /dev/mmcblk0p14 "$APP/boot_a.img"
build_boot _b /dev/mmcblk0p16 "$APP/boot_b.img"

# --- rootfs.ext4 ----------------------------------------------------------
# The merged rootfs only exists inside the firmware built by Nerves, so pull
# the squashfs out of it by magic and repack it as ext4.
[ -f "$FW" ] || [ -f "$IMG" ] || fail "build the app first: no .fw or .img in $APP"
SRC="$IMG"; [ -f "$SRC" ] || SRC="$FW"

python3 - "$SRC" "$WORK/rootfs.squashfs" <<'PY'
import struct, sys, zipfile

src, dst = sys.argv[1], sys.argv[2]
MAGIC = b'hsqs'
BUF = 1 << 24


def extract(stream):
    """Copy the squashfs out of a byte stream, using its superblock bytes_used."""
    off, tail = 0, b''
    while True:
        chunk = stream.read(BUF)
        if not chunk:
            return False
        data = tail + chunk
        i = data.find(MAGIC)
        if i >= 0:
            start = off - len(tail) + i
            stream.seek(start)
            used = struct.unpack('<Q', stream.read(96)[40:48])[0]
            stream.seek(start)
            with open(dst, 'wb') as o:
                left = used
                while left:
                    b = stream.read(min(left, BUF))
                    if not b:
                        break
                    o.write(b)
                    left -= len(b)
            print(f"squashfs at offset {start}, {used} bytes")
            return True
        tail = data[-3:]
        off += len(chunk)


# `mix firmware` writes a zip archive; the raw `mix firmware.image` output is a
# plain image. Handle both so either artifact can feed the build.
if zipfile.is_zipfile(src):
    with zipfile.ZipFile(src) as z:
        for info in z.infolist():
            if info.file_size < (1 << 16):
                continue
            with z.open(info) as member:
                if extract(member):
                    print(f"  (from {info.filename})")
                    sys.exit(0)
    sys.exit("no squashfs image found in the firmware archive")
else:
    with open(src, 'rb') as f:
        if not extract(f):
            sys.exit("no squashfs image found")
PY

rm -rf "$WORK/root"
unsquashfs -q -d "$WORK/root" "$WORK/rootfs.squashfs" >/dev/null

# 49152 * 4096 B = 192 MiB, comfortably inside lk2nd's 256 MiB
# max-download-size so it flashes in one transfer.
mke2fs -q -F -t ext4 -b 4096 -L nerves \
    -d "$WORK/root" "$APP/rootfs.ext4" 49152

# --- checksums ------------------------------------------------------------
( cd "$APP" && sha256sum boot_a.img boot_b.img rootfs.ext4 > flash-images.sha256 )

echo
echo "Built:"
ls -l "$APP/boot_a.img" "$APP/boot_b.img" "$APP/rootfs.ext4"
echo
echo "Flash (lk2nd fastboot, stick in fastboot mode):"
echo "  fastboot flash boot_a   $APP/boot_a.img"
echo "  fastboot flash rootfs_a $APP/rootfs.ext4"
echo "  fastboot flash boot_b   $APP/boot_b.img"
echo "  fastboot flash rootfs_b $APP/rootfs.ext4"
echo "  fastboot reboot"
echo
echo "Updates after the A/B migration use the on-device updater instead"
echo "(HelloUz801.Ota / tool/uz801-ota.sh), not fastboot."
