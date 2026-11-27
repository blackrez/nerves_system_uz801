# SPDX-FileCopyrightText: 2026 Nabil Servais
#
# SPDX-License-Identifier: Apache-2.0

defmodule HelloUz801.Gpt do
  @moduledoc """
  Minimal GPT editor for the slot attributes lk2nd keeps on the `boot_a` /
  `boot_b` entries.

  Slot *selection* on this port is done by `HelloUz801.Ab` (which boot partition
  still holds a kernel), but lk2nd has a second, independent rule: when it finds
  `boot_a`/`boot_b` partitions it treats the disk as A/B and, if no slot is
  active and bootable, it drops to fastboot instead of booting anything. That is
  also what happens right after `fastboot flash boot_a`, because lk2nd clears the
  slot bits on every `boot*` flash.

  So the running system re-asserts them at boot: the slot it booted from is
  marked priority 3, active, retry 7, successful, and the other slot simply
  loses its active bit (keeping its own success bit as a fallback hint).

  The bits are lk2nd's (`platform/msm_shared/include/partition_parser.h`):

  | bits  | field       |
  | ----- | ----------- |
  | 48-49 | priority    |
  | 50    | active      |
  | 51-53 | retry count |
  | 54    | successful  |
  | 55    | unbootable  |
  """

  import Bitwise

  require Logger

  @disk "/dev/mmcblk0"
  @sector 512
  @priority 3
  @retry 7
  @boot_names %{a: "boot_a", b: "boot_b"}

  @doc """
  Mark `slot`'s `boot_x` entry active + successful and clear the other's active
  bit. Writes both the primary and the backup GPT. Returns `:ok` even when
  nothing changed.
  """
  @spec keep_slot_active(:a | :b) :: :ok | :error
  def keep_slot_active(slot \\ HelloUz801.Ab.current_slot()) do
    try do
      do_keep_slot_active(slot)
    rescue
      error ->
        Logger.warning("gpt: cannot update slot bits: #{Exception.message(error)}")
        :error
    end
  end

  defp do_keep_slot_active(slot) do
    header = read_header()
    entries = read_entries(header)

    case {find(entries, boot_name(slot)), find(entries, boot_name(other(slot)))} do
      {nil, _} ->
        :ok

      {_, nil} ->
        :ok

      {mine, theirs} ->
        if mine.attributes == desired(active: true) and theirs.attributes == desired(active: false) do
          :ok
        else
          entries =
            entries
            |> put_attributes(mine.index, desired(active: true))
            |> put_attributes(theirs.index, desired(active: false))

          write_entries(header, entries)
          Logger.info("gpt: slot #{slot} marked active+successful for lk2nd")
          :ok
        end
    end
  end

  defp boot_name(slot), do: Map.fetch!(@boot_names, slot)
  defp other(:a), do: :b
  defp other(:b), do: :a

  defp desired(active: active) do
    (@priority <<< 48) ||| (b2i(active) <<< 50) ||| (@retry <<< 51) ||| (1 <<< 54)
  end

  defp b2i(true), do: 1
  defp b2i(false), do: 0

  defp find(entries, name), do: Enum.find(entries, &(&1.name == name))

  defp put_attributes(entries, index, attributes) do
    List.update_at(entries, index, &%{&1 | attributes: attributes})
  end

  # --- GPT I/O --------------------------------------------------------------

  defp read_header do
    case read_at(@sector, @sector) do
      <<"EFI PART", _rev::little-32, hsize::little-32, _crc::little-32, _zero::little-32,
        my_lba::little-64, alt_lba::little-64, _first::little-64, _last::little-64,
        _disk_guid::binary-16, entries_lba::little-64, num::little-32, esize::little-32,
        _ecrc::little-32, _::binary>> ->
        %{
          raw: read_at(@sector, @sector),
          header_size: hsize,
          my_lba: my_lba,
          alt_lba: alt_lba,
          entries_lba: entries_lba,
          num: num,
          entry_size: esize
        }

      _ ->
        raise "#{@disk} has no EFI PART header"
    end
  end

  defp read_entries(header) do
    blob = read_at(header.entries_lba * @sector, header.num * header.entry_size)

    for index <- 0..(header.num - 1) do
      raw = binary_part(blob, index * header.entry_size, header.entry_size)

      <<_type::binary-16, _unique::binary-16, _first::little-64, _last::little-64,
        attributes::little-64, name::binary-72, _::binary>> = raw

      %{index: index, attributes: attributes, name: decode_name(name), raw: raw}
    end
  end

  defp write_entries(header, entries) do
    blob =
      entries
      |> Enum.map(fn %{raw: raw, attributes: attributes} ->
        <<head::binary-48, _old::little-64, tail::binary>> = raw
        <<head::binary, attributes::little-64, tail::binary>>
      end)
      |> IO.iodata_to_binary()

    entry_crc = :erlang.crc32(blob)
    backup_lba = header.alt_lba - div(byte_size(blob), @sector)

    write_at(header.entries_lba * @sector, blob)

    write_header(header, %{
      my_lba: header.my_lba,
      alt_lba: header.alt_lba,
      entries_lba: header.entries_lba,
      entry_crc: entry_crc
    })

    write_at(backup_lba * @sector, blob)

    write_header(header, %{
      my_lba: header.alt_lba,
      alt_lba: header.my_lba,
      entries_lba: backup_lba,
      entry_crc: entry_crc
    })

    sync()
  end

  defp write_header(header, fields) do
    block =
      header.raw
      |> patch64(24, fields.my_lba)
      |> patch64(32, fields.alt_lba)
      |> patch64(72, fields.entries_lba)
      |> patch32(88, fields.entry_crc)
      |> patch32(16, 0)

    crc = :erlang.crc32(binary_part(block, 0, header.header_size))
    write_at(fields.my_lba * @sector, patch32(block, 16, crc))
  end

  defp patch32(bin, offset, value) do
    <<head::binary-size(^offset), _::binary-4, tail::binary>> = bin
    <<head::binary, value::little-32, tail::binary>>
  end

  defp patch64(bin, offset, value) do
    <<head::binary-size(^offset), _::binary-8, tail::binary>> = bin
    <<head::binary, value::little-64, tail::binary>>
  end

  defp decode_name(name) do
    case :unicode.characters_to_binary(name, {:utf16, :little}, :utf8) do
      converted when is_binary(converted) -> String.trim_trailing(converted, <<0>>)
      _ -> ""
    end
  end

  defp read_at(offset, length) do
    with_file([:read, :raw, :binary], fn fd ->
      case :file.pread(fd, offset, length) do
        {:ok, data} when byte_size(data) == length -> data
        {:ok, data} -> raise "short read at #{offset}: #{byte_size(data)}/#{length} bytes"
        {:error, reason} -> raise "read at #{offset} failed: #{inspect(reason)}"
      end
    end)
  end

  defp write_at(offset, data) do
    with_file([:write, :raw, :binary], fn fd ->
      case :file.pwrite(fd, offset, data) do
        :ok -> :ok
        {:error, reason} -> raise "write at #{offset} failed: #{inspect(reason)}"
      end
    end)
  end

  defp sync do
    with_file([:write, :raw, :binary], fn fd -> :file.datasync(fd) end)
  end

  defp with_file(modes, fun) do
    {:ok, fd} = :file.open(@disk, modes)

    try do
      fun.(fd)
    after
      :file.close(fd)
    end
  end
end
