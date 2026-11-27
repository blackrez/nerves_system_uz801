# Contributing

Bug reports and pull requests are welcome. This is a Nerves system for one
specific board (the Yiming UZ801 v3.0 / MSM8916 modem stick), so please keep
changes to what that hardware needs.

## Building

```sh
cd hello_uz801
export MIX_TARGET=uz801
mix deps.get
mix firmware.images      # -> boot_a.img, boot_b.img, rootfs.ext4
```

The system itself is built through Buildroot:

```sh
cd hello_uz801 && MIX_TARGET=uz801 mix deps.compile nerves_system_uz801 --force
```

On macOS the filesystem tools run in the Nerves build container; `fwup`, `gstat`
(coreutils) and `mksquashfs` must be on `PATH`.

## Before you open a pull request

- `mix format --check-formatted` (config, mix.exs) and `mix hex.build`.
- `sh -n` the scripts you touched (`scripts/*.sh`, `tool/*.sh`,
  `rootfs_overlay/usr/sbin/uz801-bringup`).
- Say which hardware you tested on. Anything touching boot, USB or the radio has
  to be verified on the stick — the host-side tests cannot see those.

## Documentation

`docs/STATUS.md` is the port record: root causes, rules that must not be
broken, and the A/B update workflow. Add your finding there rather than in a
commit message nobody will read.
