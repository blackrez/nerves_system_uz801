# SPDX-FileCopyrightText: 2026 Nabil Servais
#
# SPDX-License-Identifier: Apache-2.0

defmodule HelloUz801 do
  @moduledoc """
  Minimal firmware for testing `nerves_system_uz801` on a UZ801 / MSM8916
  4G modem stick.
  """

  @doc """
  The firmware slot the bootloader will start next, with its version.
  """
  @spec slot() :: %{active: String.t() | nil, version: String.t() | nil}
  def slot do
    active = Nerves.Runtime.KV.get("nerves_fw_active")
    %{active: active, version: Nerves.Runtime.KV.get("#{active}.nerves_fw_version")}
  end
end
