# SPDX-FileCopyrightText: 2026 Nabil Servais
#
# SPDX-License-Identifier: Apache-2.0

import Config

# No console logger: config/runtime.exs adds RingLogger at boot.
config :logger, :default_handler, false

# Keep the tail of the log on the writable root. This node has no console and
# a reset wipes everything in RAM, so without this a reboot that nobody asked
# for leaves no application-side trace at all. RingLogger reloads the file when
# it starts, so after a reset `RingLogger.get()` still shows the previous boot.
config :logger, RingLogger, persist_path: "/root/ring.log", persist_seconds: 30

# Start nerves_runtime and nerves_pack (networking, ssh, mDNS) before the
# application, so a crash in the application still leaves ssh up.
config :shoehorn, init: [:nerves_runtime, :nerves_pack]

# lk2nd has no boot counter, so an unvalidated slot could not fall back
# anyway; fwup marks a slot valid when the upgrade completes. StartupGuard
# would only reboot into the same slot.
config :nerves_runtime, startup_guard_enabled: false

# The UZ801 has no battery-backed clock Linux can read; start no earlier
# than the build time.
config :nerves, :erlinit, update_clock: true

# Authorize the keys in config/authorized_keys/ plus the host's own ~/.ssh
# keys. No keys are checked in on purpose (a published system should not
# authorise the maintainer's key), so add yours there or keep one in
# ~/.ssh/id_*.pub — otherwise this raises below.
keys =
  (Path.wildcard(Path.join(__DIR__, "authorized_keys/*.pub")) ++
     Path.wildcard(Path.join(System.user_home!(), ".ssh/id_*.pub")))
  |> Enum.uniq()

if keys == [] do
  Mix.raise("""
  No SSH public keys found. Put one in config/authorized_keys/ or
  ~/.ssh/id_*.pub so the device can be reached after flashing.
  """)
end

config :nerves_ssh, authorized_keys: Enum.map(keys, &File.read!/1)

# usb0 is the CDC-ECM function of the configfs gadget that /usr/sbin/uz801-bringup
# creates before Erlang starts (erlinit --pre-run-exec). VintageNetDirect gives
# the device and the host a /30 derived from the hostname and runs a DHCP
# server, so `ssh nerves-XXXX.local` (or the address printed in the log) works
# over the cable.
config :vintage_net,
  regulatory_domain: "FR",
  config: [
    {"usb0", %{type: VintageNetDirect}}
  ]

config :mdns_lite,
  hosts: [:hostname, "nerves"],
  ttl: 120,
  services: [
    %{protocol: "ssh", transport: "tcp", port: 22},
    %{protocol: "sftp-ssh", transport: "tcp", port: 22},
    %{protocol: "epmd", transport: "tcp", port: 4369}
  ]

# The modem remoteproc (qcom_q6v5_mss) will not probe until rmtfs is serving
# the modem's EFS partitions over QRTR. ex_rmtfs starts udevd, triggers device
# enumeration (so /dev/disk/by-partlabel exists) and then runs /usr/bin/rmtfs,
# which package/rmtfs builds into this system.
#
#   -P  use the raw EFS partitions (modemst1/modemst2/fsg/fsc)
#   -r  never write to storage
#   -s  start/stop the modem remoteproc together with rmtfs
config :ex_rmtfs,
  rmtfs_args: "-P -r -s",
  udevd_settle_timeout: 30
