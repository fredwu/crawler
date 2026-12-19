defmodule Crawler.Export.Filesystem.Registry do
  @moduledoc false

  alias Crawler.Export.Filesystem.Policy

  @registry ".crawler-fs-claims"
  @registry_marker ".crawler-fs-owner"
  @registry_header "crawler-filesystem-v1:"

  def registry_path(root), do: Path.join(root, @registry)
  def claim_path(root, name), do: Path.join([root, @registry, name])

  def fresh_destination(_, _, :standalone), do: :ok
  def fresh_destination(root, name, :managed), do: Policy.missing(Path.join(root, name))

  def claim(path) do
    case File.mkdir(path) do
      :ok ->
        case File.chmod(path, 0o700) do
          :ok -> :ok
          {:error, reason} -> {:error, {:incomplete_claim, reason}}
        end

      {:error, :eexist} ->
        {:error, :destination_owned}

      error ->
        error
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
      case Policy.raw_info(claim_path(root, name)) do
        {:error, :enoent} -> :ok
        {:ok, _} -> {:error, :destination_owned}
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

  def path_unowned(receipt, :root, path) do
    claim = claim_path(Path.dirname(path), Path.basename(path))

    if claim == receipt.claim do
      :ok
    else
      claim_available(Path.dirname(path), Path.basename(path), receipt.uid)
    end
  end

  def path_unowned(_, _, _), do: :ok
end
