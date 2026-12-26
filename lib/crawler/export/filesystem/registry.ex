defmodule Crawler.Export.Filesystem.Registry do
  @moduledoc false

  alias Crawler.Export.Filesystem.Policy

  @registry ".crawler-fs-claims"
  @registry_marker ".crawler-fs-owner"
  @registry_header "crawler-filesystem-v1:"

  # The claims of snapshots, in the claim directory of their top name. A managed
  # claim never has it.
  @shared ".crawler-fs-shared"
  # Another claim ended or began between two steps each time one is tried again.
  @publish_attempts 100

  def registry_path(root), do: Path.join(root, @registry)

  @doc """
  The directory of a claim. An archive claims its name. A snapshot shares the claim on
  the first name of its path, and claims the path there. Both are names of one
  directory entry, so the filesystem decides which spellings are the same.
  """
  def claim_path(root, name, nil), do: Path.join([root, @registry, name])

  def claim_path(root, name, file_path),
    do: root |> claim_path(name, nil) |> shared_path(file_path)

  defp shared_path(top, file_path),
    do: Path.join([top, @shared, String.replace(file_path, "/", "\\")])

  @doc """
  The directories to make for a claim under the private name `draft`, in order. The
  last one is the claim. `publish/4` gives them their names.
  """
  def draft_paths(draft, nil), do: [draft]

  def draft_paths(draft, file_path),
    do: [draft, Path.join(draft, @shared), shared_path(draft, file_path)]

  def draft_path(root, id), do: Path.join(registry_path(root), Policy.prefix() <> id)

  def fresh_destination(_, _, :standalone), do: :ok
  def fresh_destination(root, name, :managed), do: Policy.missing(Path.join(root, name))

  @doc """
  Gives a complete draft the name of its claim, or answers that another owner has it.

  A rename cannot replace a directory that has entries, and every claim has entries
  as long as it is held. So a claim is never seen without its record, and one of two
  that race fails.
  """
  def publish(draft, root, name, file_path),
    do: publish(draft, root, name, file_path, @publish_attempts)

  defp publish(_draft, _root, _name, _file_path, 0), do: {:error, :destination_owned}

  defp publish(draft, root, name, nil, attempts) do
    top = claim_path(root, name, nil)

    with :occupied <- take_name(draft, top),
         :ok <- vacate(top),
         do: publish(draft, root, name, nil, attempts - 1)
  end

  defp publish(draft, root, name, file_path, attempts) do
    top = claim_path(root, name, nil)

    case join(draft, top, file_path) do
      :no_shared_claim ->
        with :occupied <- take_name(draft, top),
             :ok <- unmanaged_claim(top),
             do: publish(draft, root, name, file_path, attempts - 1)

      result ->
        result
    end
  end

  defp join(draft, top, file_path) do
    joined =
      with :ok <- shared(top),
           do: take_name(shared_path(draft, file_path), shared_path(top, file_path))

    case joined do
      :ok ->
        _ = Policy.raw_del_dir(Path.join(draft, @shared))
        _ = Policy.raw_del_dir(draft)
        :ok

      :occupied ->
        {:error, :destination_owned}

      # macOS answers `:einval` while another process removes the directory.
      {:error, reason} when reason in [:enoent, :einval] ->
        :no_shared_claim

      error ->
        error
    end
  end

  defp take_name(from, to) do
    case Policy.raw_rename(from, to) do
      {:error, reason} when reason in [:eexist, :enotempty, :enotdir] -> :occupied
      result -> result
    end
  end

  defp unmanaged_claim(top) do
    case Policy.raw_info(Policy.header_path(top)) do
      {:error, :enoent} -> :ok
      {:ok, _info} -> {:error, :destination_owned}
      error -> error
    end
  end

  # A rename follows a symlink above its target, so what is above a claim is checked.
  defp shared(top) do
    with :ok <- directory(top), do: directory(Path.join(top, @shared))
  end

  defp directory(path) do
    case Policy.raw_info(path) do
      {:ok, info} when elem(info, 2) == :directory -> :ok
      {:ok, _info} -> {:error, :unsafe_path}
      error -> error
    end
  end

  # Removes a claim directory that nobody holds: one whose last snapshot ended.
  defp vacate(top) do
    if directory(top) == :ok do
      _ = Policy.raw_del_dir(Path.join(top, @shared))
      _ = Policy.raw_del_dir(top)
    end

    case Policy.raw_info(top) do
      {:error, :enoent} -> :ok
      {:ok, _info} -> {:error, :destination_owned}
      error -> error
    end
  end

  @doc """
  Takes the name from a claim in one step, so that no part of a claim is ever seen
  there. Returns the private name that the directory has now.
  """
  def release(receipt) do
    released = Path.join(registry_path(receipt.root), Policy.prefix() <> "ended-" <> receipt.id)

    with :ok <- Policy.raw_matches(receipt.claim, receipt.claim_id),
         :ok <- Policy.raw_rename(receipt.claim, released) do
      if receipt.mode == :standalone,
        do: vacate(claim_path(receipt.root, receipt.destination, nil))

      {:ok, released}
    end
  end

  @doc "Finds a claim directory to recover, with its identity."
  def locate(root, name, file_path, uid) do
    registry = registry_path(root)
    claim = claim_path(root, name, file_path)

    with :ok <- Policy.isolated(root, uid),
         {:ok, _info} <- Policy.raw_info(registry),
         :ok <- owned(registry, uid),
         {:ok, info} <- Policy.raw_info(claim),
         :ok <- Policy.private_info(info, uid),
         :ok <- if(is_nil(file_path), do: archive_claim(claim), else: :ok) do
      {:ok, claim, Policy.record_identity(info)}
    else
      {:error, reason} when reason in [:enoent, :enotdir] -> {:error, :not_found}
      error -> error
    end
  end

  # What only snapshots hold, or nobody, is not the claim of an archive.
  defp archive_claim(claim) do
    with :ok <- unmanaged_claim(claim) do
      case {vacate(claim), Policy.raw_info(Path.join(claim, @shared))} do
        {{:error, :destination_owned}, {:error, :enoent}} -> {:error, :incomplete_record}
        _ -> {:error, :not_found}
      end
    else
      {:error, :destination_owned} -> :ok
      error -> error
    end
  end

  def ensure(root, uid) do
    registry = registry_path(root)

    case Policy.raw_info(registry) do
      {:error, :enoent} -> publish(root, registry, uid)
      {:ok, _} -> owned(registry, uid)
      error -> error
    end
  end

  # Other exports check the registry at any time, so it appears complete: it is
  # made under a reserved name and then renamed into place.
  defp publish(root, registry, uid) do
    draft = Path.join(root, Policy.prefix() <> Policy.random())

    published =
      with :ok <- File.mkdir(draft),
           :ok <- File.chmod(draft, 0o700),
           :ok <-
             File.write(
               Path.join(draft, @registry_marker),
               @registry_header <> Policy.random(),
               [:exclusive]
             ),
           do: File.rename(draft, registry)

    case published do
      :ok ->
        :ok

      {:error, reason} ->
        File.rm_rf(draft)
        if reason in [:eexist, :enotempty], do: owned(registry, uid), else: published
    end
  end

  def owned(registry, uid) do
    marker = Path.join(registry, @registry_marker)

    with :ok <- Policy.private_raw(registry, uid),
         {:ok, info} when elem(info, 2) == :regular and elem(info, 8) == 1 <-
           Policy.raw_info(marker),
         {:ok, <<@registry_header, id::binary-size(32)>>} <- Policy.bounded_read(marker, 128),
         true <- String.match?(id, ~r/\A[A-Za-z0-9_-]+\z/) do
      :ok
    else
      _ -> {:error, :destination_owned}
    end
  end

  def claim_available(root, name, uid) do
    registry = registry_path(root)

    case Policy.raw_info(registry) do
      {:error, :enoent} ->
        :ok

      {:ok, info} when elem(info, 2) == :directory ->
        check_claim_entry(registry, root, name, uid)

      {:ok, _} ->
        {:error, :unsafe_path}

      error ->
        error
    end
  end

  defp check_claim_entry(registry, root, name, uid) do
    with :ok <- owned(registry, uid) do
      claim = claim_path(root, name, nil)

      case Policy.raw_info(claim) do
        {:error, :enoent} -> :ok
        {:ok, _} -> vacate(claim)
        error -> error
      end
    end
  end

  def unmanaged(path, uid) do
    Enum.reduce_while(Policy.ancestors(path), :ok, fn part, :ok ->
      case claim_available(Path.dirname(part), Path.basename(part), uid) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @doc """
  Checks that no other claim covers `path`, which a snapshot creates or replaces. The
  claim on its first name is shared.
  """
  def path_unowned(%{root: root, destination: name} = receipt, path) do
    case {Path.dirname(path), Path.basename(path)} do
      {^root, ^name} -> :ok
      {parent, name} -> claim_available(parent, name, receipt.uid)
    end
  end
end
