defmodule Crawler.Export.Filesystem.Journal do
  @moduledoc false

  alias Crawler.Export.Filesystem.Policy

  @areas [:archive, :source, :metadata]

  @enforce_keys [:path, :id, :fd, :bytes, :count, :max_bytes, :max_entries]
  defstruct @enforce_keys

  def open(receipt) do
    path = Policy.journal_path(receipt)

    with {:ok, fd} <- :file.open(path, [:append, :binary, :raw]) do
      {:ok,
       %__MODULE__{
         path: path,
         id: receipt.journal_id,
         fd: fd,
         bytes: 0,
         count: 0,
         max_bytes: receipt.limits.max_journal_bytes,
         max_entries: receipt.limits.max_entries
       }}
    end
  end

  def close(%__MODULE__{fd: nil} = journal), do: journal

  def close(%__MODULE__{fd: fd} = journal) do
    _ = :file.close(fd)
    %{journal | fd: nil}
  end

  def close(nil), do: nil

  def check_room(%__MODULE__{fd: nil}), do: {:error, :closed}

  def check_room(%__MODULE__{} = journal) do
    with {:ok, info} <- Policy.raw_info(journal.path),
         true <- Policy.record_identity(info) == journal.id or {:error, :ownership_changed},
         size = max(elem(info, 1), journal.bytes),
         true <- size + 4096 <= journal.max_bytes or {:error, :journal_limit},
         true <- journal.count < journal.max_entries or {:error, :entry_limit} do
      :ok
    end
  end

  # Call only after `check_room/1` in the same operation.
  def append(%__MODULE__{fd: fd} = journal, entry) when not is_nil(fd) do
    bytes = :erlang.term_to_binary(entry)
    frame = <<byte_size(bytes)::32, bytes::binary>>

    with :ok <- :file.write(fd, frame) do
      {:ok, %{journal | bytes: journal.bytes + byte_size(frame), count: journal.count + 1}}
    end
  end

  def read(receipt) do
    path = Policy.journal_path(receipt)

    with :ok <- Policy.raw_matches(path, receipt.journal_id),
         {:ok, bytes} <- Policy.bounded_read(path, receipt.limits.max_journal_bytes) do
      decode(bytes, [], receipt.limits.max_entries)
    end
  end

  def source_identity(receipt, path, entries) do
    archive_path = Path.join(Policy.area_path(receipt, :archive), path)

    with {:entry, :archive, ^path, id} <-
           Enum.find(entries, &match?({:entry, :archive, ^path, _}, &1)),
         :ok <- Policy.ancestry(Path.dirname(archive_path)) do
      Policy.raw_matches(archive_path, id)
    else
      nil -> {:error, :invalid_journal}
      error -> error
    end
  end

  def cleanup(receipt, entries) do
    verified = MapSet.new()

    with {:ok, outcome} <- promotion_outcome(receipt, entries),
         {:ok, verified} <- remove_entries(receipt, entries, outcome, verified),
         {:ok, verified} <- remove_matching(receipt.stage, receipt.stage_id, verified) do
      finish_cleanup(receipt, outcome, verified)
    end
  end

  def remove_matching(path, id) do
    with {:ok, _verified} <- remove_matching(path, id, MapSet.new()), do: :ok
  end

  defp finish_cleanup(%{mode: :managed}, :promoted, _verified), do: {:ok, :promoted}

  defp finish_cleanup(receipt, outcome, verified) do
    with {:ok, verified} <-
           remove_matching(Policy.journal_path(receipt), receipt.journal_id, verified),
         {:ok, verified} <-
           remove_matching(Path.join(receipt.claim, "owner"), receipt.header_id, verified),
         {:ok, _verified} <- remove_matching(receipt.claim, receipt.claim_id, verified) do
      {:ok, outcome}
    end
  end

  defp decode(<<>>, entries, _), do: {:ok, Enum.reverse(entries)}
  defp decode(<<_size::32, 131, 80, _::binary>>, _, _), do: {:error, :invalid_journal}

  defp decode(<<size::32, entry::binary-size(size), tail::binary>>, entries, count)
       when size <= 4096 and count > 0 do
    with {:ok, value} <- decode_entry(entry) do
      decode(tail, [value | entries], count - 1)
    end
  end

  defp decode(_, _, _), do: {:error, :invalid_journal}

  defp decode_entry(entry) do
    case :erlang.binary_to_term(entry, [:safe]) do
      {:entry, area, path, {type, major, minor, inode}} = value
      when area in [:stage, :root | @areas] and type in [:regular, :directory] and
             is_integer(major) and major >= 0 and is_integer(minor) and minor >= 0 and
             is_integer(inode) and inode > 0 ->
        if Policy.relative(path) == :ok, do: {:ok, value}, else: {:error, :invalid_journal}

      {:promoting, :archive} = value ->
        {:ok, value}

      {:promoting, path} = value when is_binary(path) ->
        if Policy.relative(path) == :ok, do: {:ok, value}, else: {:error, :invalid_journal}

      _ ->
        {:error, :invalid_journal}
    end
  rescue
    ArgumentError -> {:error, :invalid_journal}
  end

  defp promotion_outcome(receipt, entries) do
    case Enum.find(Enum.reverse(entries), &match?({:promoting, _}, &1)) do
      nil -> {:ok, :aborted}
      {:promoting, path} -> resolve_promotion(receipt, entries, path)
    end
  end

  defp resolve_promotion(receipt, entries, path) do
    {area, source, target} =
      if path == :archive,
        do: {:stage, "archive", Policy.destination(receipt)},
        else: {:archive, path, Path.join(receipt.root, path)}

    case Enum.find(entries, &match?({:entry, ^area, ^source, _}, &1)) do
      {:entry, _, _, id} ->
        classify_promotion(target, Path.join(Policy.area_path(receipt, area), source), id)

      nil ->
        {:error, :invalid_journal}
    end
  end

  defp classify_promotion(target, staged, id) do
    case {Policy.raw_matches(target, id), Policy.raw_info(staged)} do
      {:ok, {:error, :enoent}} -> {:ok, :promoted}
      {_, {:ok, _}} -> {:ok, :aborted}
      _ -> {:error, :promotion_uncertain}
    end
  end

  defp remove_entries(receipt, entries, outcome, verified) do
    entries
    |> Enum.reverse()
    |> Enum.reduce_while({:ok, verified}, fn entry, {:ok, verified} ->
      remove_entry(receipt, entry, outcome, verified)
    end)
  end

  defp remove_entry(receipt, {:entry, area, path, id}, outcome, verified) do
    skip = outcome == :promoted and (area == :root or promoted_entry?(receipt, area, path))

    if skip do
      {:cont, {:ok, verified}}
    else
      full = Path.join(Policy.area_path(receipt, area), path)

      case remove_matching(full, id, verified) do
        {:ok, verified} -> {:cont, {:ok, verified}}
        error -> {:halt, error}
      end
    end
  end

  defp remove_entry(_receipt, _entry, _outcome, verified), do: {:cont, {:ok, verified}}

  defp promoted_entry?(%{mode: :managed}, area, path),
    do: area == :archive or (area == :stage and path == "archive")

  defp promoted_entry?(_, _, _), do: false

  defp remove_matching(path, id, verified) do
    case Policy.raw_info(path) do
      {:error, :enoent} ->
        {:ok, verified}

      {:ok, info} ->
        delete_verified(path, info, id, verified)

      error ->
        error
    end
  end

  defp delete_verified(path, info, id, verified) do
    with {:ok, verified} <- Policy.ancestry_cached(Path.dirname(path), verified),
         true <- Policy.record_identity(info) == id or {:error, :ownership_changed},
         :ok <- unlink_entry(path, elem(info, 2)) do
      {:ok, MapSet.delete(verified, path)}
    end
  end

  defp unlink_entry(path, :directory), do: Policy.raw_del_dir(path)
  defp unlink_entry(path, _type), do: Policy.raw_delete(path)
end
