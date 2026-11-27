#!/bin/sh
# SPDX-FileCopyrightText: 2026 Nabil Servais
#
# SPDX-License-Identifier: Apache-2.0
# Update a running UZ801 over the network.
#
#   tool/uz801-ota.sh [app-dir] [host]
#
#   app-dir   directory with boot_a.img, boot_b.img, rootfs.ext4 and
#             flash-images.sha256 (default ./hello_uz801)
#   host      ssh target of the device (default nabil@172.31.159.221)
#
# nerves_ssh's exec session evaluates the command it is given as *Elixir*, so
# neither scp (the `scp -d -t ...` helper is fed to the compiler) nor piping a
# stream over stdin works. Instead this starts a static server on the host's
# usb0 address and lets the device pull the images itself with :httpc, then runs
# `HelloUz801.Ota.install/3`: verify against flash-images.sha256, write the
# inactive slot, re-read the bytes from flash to compare SHA-256, stage the
# current slot's boot files into the new rootfs at /root/rollback, retire the
# current kernel and reboot.
#
# Overrides: UZ801_HOST_ADDR (default 172.31.159.222), UZ801_HTTP_PORT (8000),
#            UZ801_SSH_OPTS (e.g. '-i ~/.ssh/id_ed25519').
#
# Rollback: the new slot gets three boots to write /root/boot_ok; if it never
# does, `uz801-bringup` restores the previous slot's kernel, retires itself and
# reboots back into the slot that was working.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
APP=${1:-$ROOT/hello_uz801}
HOST=${2:-nabil@172.31.159.221}
HOST_ADDR=${UZ801_HOST_ADDR:-172.31.159.222}
PORT=${UZ801_HTTP_PORT:-8000}
REMOTE=/root/ota
SSH="ssh -o StrictHostKeyChecking=no -o ConnectTimeout=10 ${UZ801_SSH_OPTS:-}"

fail() { echo "uz801-ota: $*" >&2; exit 1; }

for f in boot_a.img boot_b.img rootfs.ext4 flash-images.sha256; do
    [ -f "$APP/$f" ] || fail "missing $APP/$f (run \`mix firmware.images\` first)"
done

echo "Reading the current slot"
current=$($SSH "$HOST" 'HelloUz801.Ab.current_slot() |> IO.puts()' | tr -d '\r')
case "$current" in
    *a*) target=b ;;
    *b*) target=a ;;
    *) fail "unexpected current slot: $current" ;;
esac
echo "Updating slot $target; the running slot is left untouched"

echo "Serving $APP on http://$HOST_ADDR:$PORT for the device to pull"
( cd "$APP" && exec python3 -m http.server "$PORT" --bind "$HOST_ADDR" ) >/dev/null 2>&1 &
server=$!
trap 'kill $server 2>/dev/null || true' EXIT INT TERM
sleep 2

echo "Pulling the images into $HOST:$REMOTE"
$SSH "$HOST" "
  File.mkdir_p!(\"$REMOTE\")
  for f <- [\"boot_$target.img\", \"rootfs.ext4\", \"flash-images.sha256\"] do
    path = Path.join(\"$REMOTE\", f)
    File.rm(path)
    {:ok, :saved_to_file} =
      :httpc.request(:get, {String.to_charlist(\"http://$HOST_ADDR:$PORT/\" <> f), []}, [],
        stream: String.to_charlist(path))
  end
  File.ls!(\"$REMOTE\") |> IO.inspect(label: \"pulled\")
" || fail "pull failed"

echo "Installing slot $target (verify, switch, reboot)"
$SSH "$HOST" "IO.inspect(HelloUz801.Ota.install(\"$REMOTE/boot_$target.img\", \"$REMOTE/rootfs.ext4\"), label: \"install\")" \
    || fail "install failed"

echo
echo "The new slot is on trial: it marks itself good by writing /root/boot_ok,"
echo "otherwise lk2nd is pointed back at the previous slot after 3 boots."
echo "Check with:  ssh $HOST 'HelloUz801.Ab.status() |> IO.inspect()'"
