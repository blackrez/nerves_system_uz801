# Authorized SSH keys

Drop your own `*.pub` file in this directory before building — `mix firmware`
refuses to build with no keys, because the device would be unreachable. The
building host's `~/.ssh/id_*.pub` files are added automatically as well.

No keys are checked in on purpose: a published system should not authorise the
maintainer's key on every device built from it.
