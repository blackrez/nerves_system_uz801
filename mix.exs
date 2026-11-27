# SPDX-FileCopyrightText: 2026 Nabil Servais
#
# SPDX-License-Identifier: Apache-2.0

defmodule NervesSystemUZ801.MixProject do
  use Mix.Project

  @github_organization "blackrez"
  @app :nerves_system_uz801
  @source_url "https://github.com/#{@github_organization}/#{@app}"
  @version Path.join(__DIR__, "VERSION")
           |> File.read!()
           |> String.trim()

  def project do
    [
      app: @app,
      version: @version,
      elixir: "~> 1.17",
      compilers: Mix.compilers() ++ [:nerves_package],
      nerves_package: nerves_package(),
      description: description(),
      package: package(),
      deps: deps(),
      aliases: [loadconfig: [&bootstrap/1]]
    ]
  end

  def application, do: []

  defp bootstrap(args) do
    set_target()
    Application.start(:nerves_bootstrap)
    Mix.Task.run("loadconfig", args)
  end

  defp nerves_package do
    [
      type: :system,
      platform: Nerves.System.BR,
      platform_config: [
        defconfig: "nerves_defconfig"
      ],
      # Everything here feeds the Nerves artifact checksum, so a change to
      # any of these files never silently reuses a stale artifact.
      checksum: package_files(),
      # The release artifact (~168 MB, the Buildroot output) is uploaded as a
      # GitHub release asset; Nerves fetches `<prefix>/<artifact filename>`.
      # The tag must exist and be `v#{@version}`.
      artifact_sites: [
        {:prefix, "#{@source_url}/releases/download/v#{@version}"}
      ]
    ]
  end

  defp deps do
    [
      {:nerves, "~> 1.15", runtime: false},
      {:nerves_system_br, "~> 1.35.4", runtime: false},
      {:nerves_toolchain_aarch64_nerves_linux_gnu, "~> 15.3.1", runtime: false},
      {:nerves_system_linter, "~> 0.4", only: [:dev, :test], runtime: false}
    ]
  end

  defp description do
    """
    Nerves System - UZ801 (Yiming UZ801 v3.0, Qualcomm MSM8916) 4G modem stick
    """
  end

  defp package do
    [
      files: package_files(),
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => @source_url}
    ]
  end

  defp package_files do
    [
      "rootfs_overlay",
      "boot",
      "linux",
      "busybox",
      "package",
      "config",
      "scripts",
      "tool",
      "docs",
      "CONTRIBUTING.md",
      ".formatter.exs",
      "fwup_include",
      "fwup-ops.conf",
      "fwup.conf",
      "Config.in",
      "external.mk",
      "mix.exs",
      "nerves_defconfig",
      "post-build.sh",
      "post-createfs.sh",
      "README.md",
      "CHANGELOG.md",
      "LICENSE",
      "NOTICE",
      "VERSION"
    ]
  end

  defp set_target() do
    if function_exported?(Mix, :target, 1) do
      apply(Mix, :target, [:target])
    else
      System.put_env("MIX_TARGET", "target")
    end
  end
end
