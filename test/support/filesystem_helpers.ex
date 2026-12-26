defmodule Crawler.FilesystemHelpers do
  @moduledoc false

  # Drives `Crawler.Export.Filesystem` through the operations its owners use.

  alias Crawler.Export.Filesystem, as: FS

  def acquire(root, destination, opts \\ []) do
    nonce = make_ref()

    with {:ok, filesystem, monitor} <- FS.spawn_acquisition(root, destination, nonce, opts) do
      send(filesystem, {:crawler_filesystem_activate, nonce, self()})

      receive do
        {:crawler_filesystem_acquired, ^nonce, ^filesystem, {:ok, receipt}} ->
          Process.demonitor(monitor, [:flush])
          {:ok, filesystem, receipt}

        {:crawler_filesystem_acquired, ^nonce, ^filesystem, {:error, reason}} ->
          Process.demonitor(monitor, [:flush])
          {:error, reason}
      after
        5000 -> ExUnit.Assertions.flunk("acquisition did not report")
      end
    end
  end

  def write_new(filesystem, area, path, bytes) do
    with {:ok, ticket} <- FS.reserve(filesystem, area, path, byte_size(bytes)),
         do: FS.write(filesystem, ticket, bytes)
  end

  def publish_file(root, path, bytes, opts \\ []) do
    with {:ok, filesystem, receipt} <- FS.acquire_file(root, path, opts) do
      result =
        with :ok <- write_new(filesystem, :archive, path, bytes),
             {:ok, prepared} <- FS.prepare(filesystem),
             do: FS.promote(prepared)

      case FS.abort(filesystem) do
        {:ok, _placement} -> result
        {:error, reason} -> {:error, {:cleanup, reason, receipt}}
      end
    end
  end

  @doc "Recovers the claim of a receipt from what is on disk, as an operator does."
  def recover(%{root: root, file_path: nil, destination: name}),
    do: FS.recover(Path.join(root, name), nil)

  def recover(%{root: root, file_path: path}), do: FS.recover(root, path)

  @doc """
  The private entries that saves below `root` have at this time: staging areas, claims
  that are in the making or have ended, and what snapshots share.
  """
  def staging(root) do
    claims = Path.join(root, ".crawler-fs-claims")

    for pattern <- [Path.join(root, ".crawler-fs-*"), Path.join(claims, "**/.crawler-fs-*")],
        path <- Path.wildcard(pattern, match_dot: true),
        path not in [claims, Path.join(claims, ".crawler-fs-owner")],
        do: Path.relative_to(path, root)
  end

  def finish(filesystem) do
    nonce = make_ref()
    :ok = FS.terminate_owned(filesystem, :finish, nonce)

    receive do
      {:crawler_filesystem_terminal, ^filesystem, ^nonce, :finish, result} -> result
    after
      5000 -> ExUnit.Assertions.flunk("filesystem did not finish")
    end
  end
end
