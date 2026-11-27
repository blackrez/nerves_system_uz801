# SPDX-FileCopyrightText: 2026 Nabil Servais
#
# SPDX-License-Identifier: Apache-2.0

defmodule HelloUz801.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      # Both run after the VintageNet applications are up (they are dependencies
      # of this release) and read their settings from files on the writable
      # root, so credentials never end up in the firmware image.
      #
      # wlan0 is configured from /root/wifi-station.conf; the modem data call
      # from /root/modem-apn.conf. Neither is fatal: a missing file just leaves
      # that interface unconfigured.
      #
      # The ids must be explicit: both children are `{Task, fun}` and would
      # otherwise share the auto-generated id `Task`, which makes the supervisor
      # reject the whole child list and the application never starts.
      Supervisor.child_spec({Task, fn -> HelloUz801.Wifi.configure_from_file() end},
        id: :wifi_from_file
      ),
      Supervisor.child_spec({Task, fn -> HelloUz801.Modem.configure_from_file() end},
        id: :modem_from_file
      ),

      # One line a minute on the writable root. A reboot nobody asked for is
      # otherwise untraceable on a headless unit: /root/health.log says whether
      # the VM was healthy right up to the reset (hard reset) or stalled first.
      HelloUz801.Health
    ]

    opts = [strategy: :one_for_one, name: HelloUz801.Supervisor]

    case Supervisor.start_link(children, opts) do
      {:ok, pid} ->
        # vm.args sets `-env HEART_INIT_TIMEOUT 600`, so nerves_heart reboots the
        # board unless the VM reports that it finished initializing within ten
        # minutes. Nothing in the release does that by itself, and this port
        # rebooted every ~10 minutes (22 boots in /root/boots.log, the last
        # heartbeat always at ~570 s) until this call was added.
        Nerves.Runtime.Heart.init_complete()

        # A/B bookkeeping: tell lk2nd this slot booted far enough to be trusted.
        # Without the successful bit, an updated slot's retry count would run
        # out and lk2nd would roll the device back to the previous slot.
        HelloUz801.Ab.mark_boot_successful()

        # lk2nd treats a disk with boot_a/boot_b as A/B and drops to fastboot
        # when no slot is active+bootable — which is the state right after any
        # `fastboot flash boot_a/boot_b`, because lk2nd clears the slot bits on
        # every boot* flash. Re-assert them for the slot we just booted from.
        HelloUz801.Gpt.keep_slot_active()

        {:ok, pid}

      error ->
        error
    end
  end
end
