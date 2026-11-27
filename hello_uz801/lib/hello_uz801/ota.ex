# SPDX-FileCopyrightText: 2026 Nabil Servais
#
# SPDX-License-Identifier: Apache-2.0

defmodule HelloUz801.Ota do
  @moduledoc """
  Installs an A/B image set into the inactive slot and switches to it.

  The update runs on the device — no fastboot, no cable:

      # on the host
      tool/uz801-ota.sh hello_uz801           # scp + trigger over ssh

      # what it calls, for scripted use
      HelloUz801.Ota.install("/data/ota/boot_b.img", "/data/ota/rootfs.ext4")

  Sequence, all checked before anything irreversible happens:

    1. refuse to run if the target slot is the one we are running from;
    2. check both images fit their partitions (read from sysfs);
    3. check them against `flash-images.sha256` (a missing checksum file is an
       error, not a warning);
    4. write boot and rootfs into the *inactive* slot, `datasync`, drop the block
       device buffers (`blockdev --flushbufs`) and compare SHA-256 of the bytes
       read back from flash;
    5. stage the rollback: mount the new slot's rootfs and copy the *current*
       slot's boot files into it at `/root/rollback` (plus a `slot` file), and
       clear any stale `boot_ok`/`boot-trials`;
    6. retire the current slot by removing its `Image.gz`, so lk2nd's extlinux
       scan falls through to the new slot, then reboot.

  The new slot is on trial: `uz801-bringup` counts boots in `/root/boot-trials`
  and, if the application never writes `/root/boot_ok`, restores the previous
  slot's kernel, retires itself and reboots back into it.
  """

  require Logger

  alias HelloUz801.Ab

  @chunk 1_048_576

  @doc """
  Write `boot_img` and `rootfs_img` into the inactive slot and switch to it.

  Options:

    * `:slot` — force the target slot (`:a` or `:b`); defaults to the inactive one
    * `:sha256` — checksum file to verify against
      (defaults to `flash-images.sha256` next to `boot_img`)
    * `:reboot` — reboot after switching (default `true`)
  """
  @spec install(Path.t(), Path.t(), keyword()) :: {:ok, Ab.slot()} | {:error, term()}
  def install(boot_img, rootfs_img, opts \\ []) do
    current = Ab.current_slot()
    target = Keyword.get(opts, :slot) || Ab.other_slot(current)
    sha256 = Keyword.get(opts, :sha256, Path.join(Path.dirname(boot_img), "flash-images.sha256"))

    with :ok <- check_target(target, current),
         :ok <- check_file(boot_img),
         :ok <- check_file(rootfs_img),
         :ok <- check_fits(boot_img, Ab.devices(target).boot),
         :ok <- check_fits(rootfs_img, Ab.devices(target).rootfs),
         :ok <- verify_checksums(sha256, [boot_img, rootfs_img]),
         :ok <- write_and_verify(boot_img, Ab.devices(target).boot),
         :ok <- write_and_verify(rootfs_img, Ab.devices(target).rootfs),
         :ok <- stage_rollback(current, target),
         :ok <- Ab.retire(current) do
      Logger.info("ota: slot #{target} staged, slot #{current} retired; rebooting into #{target}")

      if Keyword.get(opts, :reboot, true) do
        Nerves.Runtime.reboot()
      end

      {:ok, target}
    end
  end

  @doc """
  Check an image directory without writing anything: checksums and sizes.
  """
  @spec check(String.t()) :: :ok | {:error, term()}
  def check(dir) do
    current = Ab.current_slot()
    target = Ab.other_slot(current)
    boot = Path.join(dir, "boot_#{target}.img")
    rootfs = Path.join(dir, "rootfs.ext4")

    with :ok <- check_file(boot),
         :ok <- check_file(rootfs),
         :ok <- check_fits(boot, Ab.devices(target).boot),
         :ok <- check_fits(rootfs, Ab.devices(target).rootfs) do
      verify_checksums(Path.join(dir, "flash-images.sha256"), [boot, rootfs])
    end
  end

  # --- checks ---------------------------------------------------------------

  defp check_target(target, current) do
    if target == current, do: {:error, {:target_is_active, target}}, else: :ok
  end

  defp check_file(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size > 0 -> :ok
      {:ok, %File.Stat{type: type}} -> {:error, {:not_a_file, path, type}}
      {:error, reason} -> {:error, {reason, path}}
    end
  end

  defp check_fits(path, device) do
    with {:ok, size} <- Ab.device_size(device) do
      file_size = File.stat!(path).size

      if file_size <= size do
        :ok
      else
        {:error, {:too_big, path, file_size, device, size}}
      end
    end
  end

  defp verify_checksums(sha256_path, files) do
    with {:ok, body} <- File.read(sha256_path) do
      sums = parse_sha256(body)

      Enum.reduce_while(files, :ok, fn file, :ok ->
        case Map.fetch(sums, Path.basename(file)) do
          {:ok, expected} ->
            if sha256_file(file) == expected do
              {:cont, :ok}
            else
              {:halt, {:error, {:checksum_mismatch, file}}}
            end

          :error ->
            {:halt, {:error, {:no_checksum_for, Path.basename(file), sha256_path}}}
        end
      end)
    else
      {:error, reason} -> {:error, {reason, sha256_path}}
    end
  end

  defp parse_sha256(body) do
    body
    |> String.split("\n", trim: true)
    |> Enum.reduce(%{}, fn line, acc ->
      case String.split(line, ~r/\s+\*?/, parts: 2) do
        [hash, name] -> Map.put(acc, String.trim(name), String.downcase(hash))
        _ -> acc
      end
    end)
  end

  @doc """
  Write an image into a block device from **stdin**, then verify it.

  This device's rootfs is 192 MiB with ~13 MiB free, so an image can never be
  staged locally; `tool/uz801-ota.sh` pipes it over the SSH channel instead.
  `size` and `expected_sha` come from the host (`sha256sum`), and the bytes read
  back from flash are hashed again after `blockdev --flushbufs`.
  """
  @spec receive(String.t(), non_neg_integer(), String.t()) :: :ok | {:error, term()}
  def receive(device, size, expected_sha) do
    {:ok, fd} = :file.open(device, [:write, :raw, :binary])

    result =
      try do
        receive_chunks(fd, 0, size, :crypto.hash_init(:sha256))
      after
        :file.datasync(fd)
        :file.close(fd)
      end

    with {:ok, digest} <- result,
         :ok <- check_digest(device, digest, expected_sha) do
      _ = System.cmd("blockdev", ["--flushbufs", device], stderr_to_stdout: true)

      if sha256_device(device, size) == expected_sha do
        Logger.info("ota: #{device} received and verified (#{size} bytes)")
        :ok
      else
        {:error, {:verify_failed, device}}
      end
    end
  end

  @doc """
  Make `slot` the one that boots next: stage the current slot's boot files into
  it (for the trial rollback), retire the current slot's kernel, and reboot.
  """
  @spec activate(Ab.slot()) :: :ok | {:error, term()}
  def activate(slot) do
    current = Ab.current_slot()

    with :ok <- check_target(slot, current),
         :ok <- stage_rollback(current, slot),
         :ok <- Ab.retire(current) do
      Logger.info("ota: slot #{slot} ready, slot #{current} retired; rebooting")
      Nerves.Runtime.reboot()
      :ok
    end
  end

  defp check_digest(_device, digest, expected) when digest == expected, do: :ok
  defp check_digest(device, digest, expected), do: {:error, {:checksum_mismatch, device, digest, expected}}

  defp receive_chunks(_fd, written, size, state) when written >= size do
    {:ok, state |> :crypto.hash_final() |> Base.encode16(case: :lower)}
  end

  defp receive_chunks(fd, written, size, state) do
    length = min(@chunk, size - written)

    case IO.binread(:stdio, length) do
      data when is_binary(data) and byte_size(data) > 0 ->
        :ok = :file.pwrite(fd, written, data)
        receive_chunks(fd, written + byte_size(data), size, :crypto.hash_update(state, data))

      _ ->
        {:error, {:short_read, written, size}}
    end
  end

  # --- staging --------------------------------------------------------------

  # The new slot must be able to put the previous slot back: keep its boot files
  # inside the new rootfs, together with the letter of the slot they belong to.
  defp stage_rollback(current, target) do
    Ab.with_rootfs(target, fn mountpoint ->
      root = Path.join(mountpoint, "root")
      File.mkdir_p!(root)
      File.rm(Path.join(root, "boot_ok"))
      File.rm(Path.join(root, "boot-trials"))
      rollback = Path.join(root, "rollback")
      File.rm_rf!(rollback)
      Ab.save_boot(current, rollback)
    end)

    Logger.info("ota: previous slot #{current} boot files staged in slot #{target}:/root/rollback")
    :ok
  end

  # --- I/O ------------------------------------------------------------------

  defp write_and_verify(src, device) do
    size = File.stat!(src).size
    :ok = copy_file_to_device(src, device)
    Logger.info("ota: wrote #{Path.basename(src)} (#{size} bytes) to #{device}")

    # Drop the block device's page cache so the read-back really comes from flash.
    _ = System.cmd("blockdev", ["--flushbufs", device], stderr_to_stdout: true)

    if sha256_file(src) == sha256_device(device, size) do
      Logger.info("ota: #{device} verified")
      :ok
    else
      {:error, {:verify_failed, device}}
    end
  end

  defp copy_file_to_device(src, device) do
    {:ok, from} = :file.open(src, [:read, :raw, :binary])
    {:ok, to} = :file.open(device, [:write, :raw, :binary])

    try do
      copy(from, to, 0)
      :file.datasync(to)
    after
      :file.close(from)
      :file.close(to)
    end
  end

  defp copy(from, to, offset) do
    case :file.read(from, @chunk) do
      {:ok, data} ->
        :ok = :file.pwrite(to, offset, data)
        copy(from, to, offset + byte_size(data))

      :eof ->
        :ok

      {:error, reason} ->
        raise "ota: read failed at #{offset}: #{inspect(reason)}"
    end
  end

  defp sha256_file(path) do
    path
    |> File.stream!([], @chunk)
    |> Enum.reduce(:crypto.hash_init(:sha256), fn chunk, state ->
      :crypto.hash_update(state, chunk)
    end)
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp sha256_device(device, size) do
    {:ok, fd} = :file.open(device, [:read, :raw, :binary])

    try do
      hash_device(fd, 0, size, :crypto.hash_init(:sha256))
    after
      :file.close(fd)
    end
  end

  defp hash_device(_fd, offset, size, state) when offset >= size do
    state |> :crypto.hash_final() |> Base.encode16(case: :lower)
  end

  defp hash_device(fd, offset, size, state) do
    length = min(@chunk, size - offset)
    {:ok, data} = :file.pread(fd, offset, length)
    hash_device(fd, offset + byte_size(data), size, :crypto.hash_update(state, data))
  end
end
