defmodule Crawler.Export.Filesystem.Policy do
  @moduledoc false

  import Bitwise

  @prefix ".crawler-fs-"
  @areas [:archive, :source, :metadata]
  @defaults %{
    max_bytes: 256 * 1024 * 1024,
    max_file_bytes: 32 * 1024 * 1024,
    max_metadata_bytes: 1024 * 1024,
    max_files: 10_000,
    max_entries: 40_000,
    max_journal_bytes: 8 * 1024 * 1024
  }

  def prefix, do: @prefix
  def areas, do: @areas
  def defaults, do: @defaults

  def area_path(receipt, :root), do: receipt.root
  def area_path(receipt, :stage), do: receipt.stage
  def area_path(receipt, area), do: Path.join(receipt.stage, Atom.to_string(area))
  def destination(receipt), do: Path.join(receipt.root, receipt.destination)
  def journal_path(receipt), do: Path.join(receipt.claim, "journal")

  def random, do: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

  def lstat(path) do
    with {:ok, info} <- raw_info(path),
         do: {:ok, File.Stat.from_record(info)}
  end

  def raw_info(path), do: :file.read_link_info(path, [:raw])

  def record_identity(info), do: {elem(info, 2), elem(info, 9), elem(info, 10), elem(info, 11)}
  def stat_identity(stat), do: {stat.type, stat.major_device, stat.minor_device, stat.inode}

  def raw_identity(path) do
    with {:ok, info} <- raw_info(path), do: {:ok, record_identity(info)}
  end

  def raw_matches(path, expected) do
    with {:ok, id} <- raw_identity(path) do
      if id == expected, do: :ok, else: {:error, :ownership_changed}
    end
  end

  def server_matches(path, expected) do
    with {:ok, stat} <- File.lstat(path) do
      if stat_identity(stat) == expected, do: :ok, else: {:error, :ownership_changed}
    end
  end

  def server_private(path, uid) do
    case File.lstat(path) do
      {:ok, stat} -> private_stat(stat, uid)
      error -> error
    end
  end

  def directory_matches(path, id) do
    case raw_info(path) do
      {:ok, info} when elem(info, 2) == :directory ->
        if record_identity(info) == id, do: :ok, else: {:error, :ownership_changed}

      {:ok, _} ->
        {:error, :unsafe_path}

      error ->
        error
    end
  end

  def raw_delete(path), do: :prim_file.delete(path)
  def raw_del_dir(path), do: :prim_file.del_dir(path)

  def missing(path) do
    case raw_info(path) do
      {:error, :enoent} -> :ok
      {:ok, _} -> {:error, :destination_exists}
      error -> error
    end
  end

  def regular_or_missing(path) do
    case raw_info(path) do
      {:error, :enoent} -> :ok
      {:ok, info} when elem(info, 2) == :regular and elem(info, 8) == 1 -> :ok
      {:ok, _} -> {:error, :unsafe_path}
      error -> error
    end
  end

  def expected_target(path) do
    case raw_identity(path) do
      {:ok, id} -> {:ok, id}
      {:error, :enoent} -> {:ok, :missing}
      error -> error
    end
  end

  def target_matches(path, :missing) do
    case raw_identity(path) do
      {:error, :enoent} -> :ok
      {:ok, _} -> {:error, :destination_exists}
      error -> error
    end
  end

  def target_matches(path, id), do: raw_matches(path, id)

  def stage_or_missing(receipt) do
    case raw_info(receipt.stage) do
      {:error, :enoent} -> :ok
      {:ok, info} -> match_info_id(info, receipt.stage_id)
      error -> error
    end
  end

  defp match_info_id(info, expected) do
    if record_identity(info) == expected, do: :ok, else: {:error, :ownership_changed}
  end

  def isolated(root, uid, root_id \\ nil) do
    with {:ok, infos} <- directory_infos(ancestors(root), []),
         :ok <- Enum.reduce_while(infos, :ok, fn info, :ok -> isolated_ancestor(info, uid) end) do
      isolated_root(List.last(infos), uid, root_id)
    end
  end

  defp directory_infos([], infos), do: {:ok, Enum.reverse(infos)}

  defp directory_infos([path | rest], infos) do
    case raw_info(path) do
      {:ok, info} when elem(info, 2) == :directory -> directory_infos(rest, [info | infos])
      {:ok, _} -> {:error, :unsafe_path}
      error -> error
    end
  end

  defp isolated_root(info, uid, root_id) do
    with :ok <- safe_parent_info(info, uid),
         true <-
           is_nil(root_id) or record_identity(info) == root_id or {:error, :ownership_changed},
         do: :ok
  end

  defp isolated_ancestor(info, uid) do
    mode = elem(info, 7)
    trusted_owner = elem(info, 12) in [0, uid]
    shared = (mode &&& 0o022) != 0
    sticky = (mode &&& 0o1000) != 0

    if trusted_owner and (not shared or sticky),
      do: {:cont, :ok},
      else: {:halt, {:error, :unsafe_root}}
  end

  def safe_parent_info(info, uid) when elem(info, 2) == :directory and elem(info, 12) == uid do
    mode = elem(info, 7)

    if (mode &&& 0o022) == 0 and (mode &&& 0o700) == 0o700,
      do: :ok,
      else: {:error, :unsafe_root}
  end

  def safe_parent_info(_info, _uid), do: {:error, :unsafe_root}

  def private_raw(path, uid) do
    case raw_info(path) do
      {:ok, info} -> private_info(info, uid)
      error -> error
    end
  end

  def private_info(info, uid) when elem(info, 2) == :directory and elem(info, 12) == uid do
    if (elem(info, 7) &&& 0o777) == 0o700, do: :ok, else: {:error, :unsafe_root}
  end

  def private_info(_info, _uid), do: {:error, :unsafe_root}

  defp private_stat(%{type: :directory, uid: uid} = stat, uid) do
    if (stat.mode &&& 0o777) == 0o700, do: :ok, else: {:error, :unsafe_root}
  end

  defp private_stat(_stat, _uid), do: {:error, :unsafe_root}

  def parent_policy_info(info, :root, uid), do: safe_parent_info(info, uid)
  def parent_policy_info(info, _area, uid), do: private_info(info, uid)

  def ancestry(path) do
    Enum.reduce_while(ancestors(path), :ok, fn part, :ok ->
      case raw_info(part) do
        {:ok, info} when elem(info, 2) == :directory -> {:cont, :ok}
        {:ok, _} -> {:halt, {:error, :unsafe_path}}
        error -> {:halt, error}
      end
    end)
  end

  def ancestry_cached(path, verified) do
    if MapSet.member?(verified, path) do
      {:ok, verified}
    else
      check_unverified(unverified_ancestors(path, verified, []), verified)
    end
  end

  defp unverified_ancestors(path, verified, acc) do
    if MapSet.member?(verified, path) do
      acc
    else
      parent = Path.dirname(path)

      if parent == path,
        do: [path | acc],
        else: unverified_ancestors(parent, verified, [path | acc])
    end
  end

  defp check_unverified([], verified), do: {:ok, verified}

  defp check_unverified([part | rest], verified) do
    case raw_info(part) do
      {:ok, info} when elem(info, 2) == :directory ->
        check_unverified(rest, MapSet.put(verified, part))

      {:ok, _} ->
        {:error, :unsafe_path}

      error ->
        error
    end
  end

  def ancestors(path) do
    path |> Path.split() |> Enum.scan(&Path.join(&2, &1))
  end

  def directory_boundaries(base, parts) do
    parts
    |> Enum.scan(base, &Path.join(&2, &1))
    |> Enum.reduce_while({:ok, []}, fn dir, {:ok, acc} ->
      case raw_identity(dir) do
        {:ok, {:directory, _, _, _} = id} -> {:cont, {:ok, [{dir, id} | acc]}}
        {:ok, _} -> {:halt, {:error, :unsafe_path}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  def bounded_read(path, limit) do
    with {:ok, file} <- :file.open(path, [:read, :binary, :raw]) do
      try do
        read_bounded(file, limit)
      after
        :file.close(file)
      end
    end
  end

  defp read_bounded(file, limit) do
    case :file.read(file, limit + 1) do
      :eof -> {:ok, ""}
      {:ok, bytes} when byte_size(bytes) <= limit -> {:ok, bytes}
      {:ok, _} -> {:error, :metadata_limit}
      error -> error
    end
  end

  def relative(path) when is_binary(path) and byte_size(path) <= 1024 do
    parts = String.split(path, "/")

    if length(parts) <= 16 and Enum.all?(parts, &(name(&1) == :ok)),
      do: :ok,
      else: {:error, :invalid_path}
  end

  def relative(_), do: {:error, :invalid_path}

  def name(name) when is_binary(name) do
    if byte_size(name) in 1..255 and String.valid?(name) and name not in [".", ".."] and
         not String.starts_with?(String.downcase(name), @prefix) and
         not String.contains?(name, ["/", "\\", <<0>>]),
       do: :ok,
       else: {:error, :invalid_path}
  end

  def name(_), do: {:error, :invalid_path}

  def options(opts) do
    if is_list(opts) and Keyword.keyword?(opts) do
      {owner, limits_opts} = Keyword.pop(opts, :owner, self())

      with true <-
             (is_pid(owner) and node(owner) == node() and Process.alive?(owner)) or
               {:error, :invalid_owner},
           {:ok, limits} <- limits(limits_opts) do
        {:ok, owner, limits}
      end
    else
      {:error, :invalid_limits}
    end
  end

  def limits(opts) do
    if Enum.all?(opts, fn {key, value} ->
         Map.has_key?(@defaults, key) and is_integer(value) and value > 0
       end) do
      {:ok, Map.merge(@defaults, Map.new(opts))}
    else
      {:error, :invalid_limits}
    end
  end
end
