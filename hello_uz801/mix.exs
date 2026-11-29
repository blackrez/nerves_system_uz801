# SPDX-FileCopyrightText: 2026 Nabil Servais
#
# SPDX-License-Identifier: Apache-2.0

defmodule HelloUz801.MixProject do
  use Mix.Project

  @app :hello_uz801
  @version "0.1.0"
  @all_targets [:uz801]

  def project do
    [
      app: @app,
      version: @version,
      elixir: "~> 1.17",
      archives: [nerves_bootstrap: "~> 1.17"],
      listeners: listeners(Mix.target(), Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      package: [licenses: ["Apache-2.0"]],
      releases: [{@app, release()}]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :runtime_tools],
      mod: {HelloUz801.Application, []}
    ]
  end

  def cli do
    [preferred_targets: [run: :host, test: :host]]
  end

  defp deps do
    [
      # Dependencies for all targets
      {:nerves, "~> 1.15", runtime: false},
      {:shoehorn, "~> 0.9.1"},
      {:ring_logger, "~> 0.11.0"},
      {:logger_backends, "~> 1.0"},
      {:toolshed, "~> 0.5.0"},

      # Allow Nerves.Runtime on host to support development, testing and CI.
      {:nerves_runtime, "~> 0.13.12"},

      # Networking (usb0 + VintageNetDirect), ssh, mDNS, and time.
      {:nerves_pack, "~> 0.7.1", targets: @all_targets},

      # Wi-Fi (wcn36xx on the UZ801) driven from /root/wifi-station.conf.
      {:vintage_net_wifi, "~> 0.12", targets: @all_targets},

      # Remote file system service the modem (qcom_q6v5_mss) needs before it
      # probes: it exposes the modem partitions over QMI.
      {:ex_rmtfs, github: "mlainez/ex_rmtfs", targets: @all_targets},

      # Cellular data over QMI: brings up rmnet links on the modem that
      # uz801-bringup starts. Configured from /root/modem-apn.conf.
      # Vendored vintage_net_qmi: sets the modem's WDA data format to raw IP
      # before starting a bearer. The UZ801 firmware defaults to 802.3
      # (Ethernet), which the mainline bam-dmux netdev cannot use.
      {:vintage_net_qmi, path: "vendor/vintage_net_qmi", override: true, targets: @all_targets},

      # Vendored qmi fork: correct IPv6 current-settings TLVs (0x25-0x28) and
      # the legacy A2-mux data-port bind this modem needs. Overrides the qmi Hex
      # dependency that vintage_net_qmi pulls in.
      {:qmi, path: "vendor/qmi", override: true, targets: @all_targets},

      # The system, from the sibling checkout.
      # `nerves: [compile: true]` forces a local build: the system's mix.exs declares
      # artifact_sites (GitHub releases), so without this Nerves prefers to
      # download the prebuilt artifact and `mix deps.compile` refuses to build.
      {:nerves_system_uz801, path: "..", runtime: false, targets: :uz801, nerves: [compile: true]}
    ]
  end

  def release do
    [
      overwrite: true,
      cookie: "#{@app}_cookie",
      include_erts: &Nerves.Release.erts/0,
      steps: [&Nerves.Release.init/1, :assemble],
      strip_beams: Mix.env() == :prod or [keep: ["Docs"]]
    ]
  end

  defp listeners(_, _), do: []
end
