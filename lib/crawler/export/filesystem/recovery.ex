defmodule Crawler.Export.Filesystem.Recovery do
  @moduledoc false
  # Ends a claim. Its own actor does that when it finishes or aborts, and
  # `recover/4` does it from the record on disk after the owner has gone.
  #
  # Everything that goes is inside the claim's own directory: a published archive
  # or file, and the directories that lead to it, always stay. Only entries that the
  # journal names go, and no directory is listed, so a directory with anything else
  # in it stays, with its claim.

  alias Crawler.Export.Filesystem.Journal
  alias Crawler.Export.Filesystem.Policy
  alias Crawler.Export.Filesystem.Record
  alias Crawler.Export.Filesystem.Registry

  @owner {__MODULE__, :owner}

  @doc "Marks this process as the owner of the claim `id`, and returns its name for the record."
  def own(id) do
    Process.put(@owner, id)
    List.to_string(:erlang.pid_to_list(self()))
  end

  @doc """
  Takes over the claim of `name`, or of the snapshot `file_path` in it, and ends it.
  Its owner in any other VM must have stopped. Only an owner in this VM is found here.
  """
  def recover(root, name, file_path, uid) do
    with {:ok, claim, id} <- Registry.locate(root, name, file_path, uid) do
      # Two recoveries of one claim must not both release its name.
      lock = {{__MODULE__, id}, self()}

      case :global.trans(lock, fn -> take_over(root, claim, uid) end, [node()], 0) do
        :aborted -> {:error, :live_owner}
        result -> result
      end
    end
  end

  defp take_over(root, claim, uid) do
    with {:ok, receipt} <- Record.load(root, claim, uid),
         :ok <- stopped(receipt),
         :ok <- same_claim(receipt),
         :ok <- validate(receipt),
         {:ok, _steps} <- Journal.read(receipt),
         {:ok, receipt} <- take_staging(receipt),
         do: settle(receipt)
  end

  # The name that the caller gave can be an alias of the name in the record.
  defp same_claim(receipt) do
    receipt.root
    |> Registry.claim_path(receipt.destination, receipt.file_path)
    |> Policy.raw_matches(receipt.claim_id)
  end

  # Another VM can have a process with the same name, but not with this mark.
  defp stopped(%{owner: owner, id: id}) do
    with {:ok, pid} <- local_pid(owner),
         {:dictionary, dictionary} <- Process.info(pid, :dictionary),
         {@owner, ^id} <- List.keyfind(dictionary, @owner, 0) do
      {:error, :live_owner}
    else
      {:error, _reason} = error -> error
      _ -> :ok
    end
  end

  defp local_pid("<0." <> _ = owner) do
    {:ok, :erlang.list_to_pid(String.to_charlist(owner))}
  rescue
    ArgumentError -> {:error, :invalid_record}
  end

  defp local_pid(_owner), do: {:error, :invalid_record}

  @doc """
  Moves the staging area away from its owner in one step. An owner that is still
  alive can then neither write nor publish. The area keeps its new name when the
  recovery does not end, and the next one continues there.
  """
  def take_staging(receipt) do
    taken = receipt.stage <> "-taken"

    case {Policy.raw_identity(receipt.stage), Policy.raw_identity(taken)} do
      {{:ok, id}, {:error, :enoent}} when id == receipt.stage_id ->
        with :ok <- Policy.raw_rename(receipt.stage, taken),
             :ok <- Policy.raw_matches(taken, receipt.stage_id),
             do: {:ok, %{receipt | stage: taken}}

      {{:error, :enoent}, {:ok, id}} when id == receipt.stage_id ->
        {:ok, %{receipt | stage: taken}}

      {{:error, :enoent}, {:error, :enoent}} ->
        {:ok, %{receipt | stage: taken}}

      _ ->
        {:error, :ownership_changed}
    end
  end

  @doc "Checks that the claim's directory and its record are the ones of the receipt."
  def validate(receipt) do
    owner = Policy.header_path(receipt.claim)

    with :ok <- Policy.isolated(receipt.root, receipt.uid),
         :ok <- Policy.server_matches(receipt.root, receipt.root_id),
         :ok <- Policy.ancestry(receipt.claim),
         :ok <- Policy.raw_matches(Registry.registry_path(receipt.root), receipt.registry_id),
         :ok <- Policy.raw_matches(receipt.claim, receipt.claim_id),
         :ok <- Policy.raw_matches(owner, receipt.header_id),
         {:ok, header} <- Policy.bounded_read(owner, byte_size(receipt.header)),
         true <- header == receipt.header or {:error, :ownership_changed} do
      Policy.stage_or_missing(receipt)
    end
  end

  @doc """
  Finds out whether the claim published, removes its staging area, and gives its name
  back. The claim of a published archive stays. Nobody can publish from the staging
  area any more when this is called.

  Returns `{:ok, :promoted}`, `{:ok, :aborted}`, or `{:ok, :released}` for an archive
  that was published and is gone.
  """
  def settle(receipt) do
    with :ok <- validate(receipt),
         {:ok, steps} <- Journal.read(receipt),
         {:ok, outcome} <- outcome(receipt, steps),
         :ok <- remove_staging(receipt, steps, outcome),
         :ok <- release(receipt, outcome),
         do: {:ok, outcome}
  end

  defp outcome(_receipt, %{promoting: nil}), do: {:ok, :aborted}

  defp outcome(receipt, %{outcome: nil, promoting: source} = steps) do
    with {:ok, staged, target, id} <- promotion(receipt, steps, source),
         {:ok, outcome} <- placement(staged, target, id),
         :ok <- Journal.outcome(receipt, steps, outcome),
         do: {:ok, outcome}
  end

  defp outcome(%{mode: :managed} = receipt, %{outcome: :promoted}) do
    case Policy.raw_identity(Policy.destination(receipt)) do
      {:error, :enoent} -> {:ok, :released}
      {:ok, id} when id == receipt.area_ids.archive -> {:ok, :promoted}
      {:ok, _id} -> {:error, :ownership_changed}
      error -> error
    end
  end

  defp outcome(_receipt, %{outcome: outcome}), do: {:ok, outcome}

  defp promotion(%{mode: :managed} = receipt, _steps, :archive) do
    {:ok, Policy.area_path(receipt, :archive), Policy.destination(receipt),
     receipt.area_ids.archive}
  end

  defp promotion(%{mode: :standalone, file_path: path} = receipt, steps, path) do
    case Enum.find(steps.entries, &match?({:archive, ^path, _id}, &1)) do
      {_area, _path, id} when not is_nil(id) ->
        staged = Path.join(Policy.area_path(receipt, :archive), path)
        {:ok, staged, Path.join(receipt.root, path), id}

      _ ->
        {:error, :invalid_journal}
    end
  end

  defp promotion(_receipt, _steps, _source), do: {:error, :invalid_journal}

  defp placement(staged, target, id) do
    case {Policy.raw_identity(staged), Policy.raw_identity(target)} do
      {{:ok, _id}, _target} -> {:ok, :aborted}
      {{:error, :enoent}, {:ok, ^id}} -> {:ok, :promoted}
      _ -> {:error, :promotion_uncertain}
    end
  end

  defp remove_staging(receipt, steps, outcome) do
    moved? = receipt.mode == :managed and outcome != :aborted
    areas = for area <- Policy.areas(), do: {area, "", receipt.area_ids[area]}
    entries = steps.entries ++ areas
    known = Map.new(Enum.reverse(entries), fn {area, path, id} -> {{area, path}, id} end)

    entries
    |> Enum.reject(fn {area, _path, _id} -> moved? and area == :archive end)
    |> Enum.reduce_while({:ok, MapSet.new()}, fn entry, {:ok, verified} ->
      case remove_entry(receipt, known, entry, verified) do
        {:ok, verified} -> {:cont, {:ok, verified}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, verified} ->
        with {:ok, _verified} <- remove(receipt.stage, receipt.stage_id, verified), do: :ok

      error ->
        error
    end
  end

  defp remove_entry(receipt, known, {area, path, id}, verified) do
    with :ok <- if(id, do: :ok, else: known_parents(receipt, known, area, path)),
         do: receipt |> Policy.area_path(area) |> Path.join(path) |> remove(id, verified)
  end

  # An entry without an identity goes because of where it is, so what is above it has
  # to be the claim's.
  defp known_parents(receipt, known, area, path) do
    path
    |> Path.split()
    |> Enum.drop(-1)
    |> Enum.scan(&Path.join(&2, &1))
    |> then(&["" | &1])
    |> Enum.reduce_while(:ok, fn parent, :ok ->
      full = receipt |> Policy.area_path(area) |> Path.join(parent)

      case {known[{area, parent}], Policy.raw_identity(full)} do
        {_id, {:error, :enoent}} -> {:halt, :ok}
        {id, {:ok, found}} when id in [nil, found] -> {:cont, :ok}
        {_id, {:ok, _other}} -> {:halt, {:error, :ownership_changed}}
        {_id, error} -> {:halt, error}
      end
    end)
  end

  defp release(%{mode: :managed}, :promoted), do: :ok

  defp release(receipt, _outcome) do
    with {:ok, released} <- Registry.release(receipt),
         {:ok, _} <- remove(Policy.journal_path(released), receipt.journal_id, MapSet.new()),
         {:ok, _} <- remove(Policy.header_path(released), receipt.header_id, MapSet.new()),
         {:ok, _} <- remove(released, receipt.claim_id, MapSet.new()),
         do: :ok
  end

  @doc "Removes `path` if it has the identity `id`. One that is missing is removed already."
  def remove(path, id) do
    with {:ok, _verified} <- remove(path, id, MapSet.new()), do: :ok
  end

  defp remove(path, id, verified) do
    case Policy.raw_info(path) do
      {:error, :enoent} -> {:ok, verified}
      {:ok, info} -> remove_verified(path, info, id, verified)
      error -> error
    end
  end

  defp remove_verified(path, info, id, verified) do
    with {:ok, verified} <- Policy.ancestry_cached(Path.dirname(path), verified),
         :ok <- removable(info, id),
         :ok <- unlink(path, elem(info, 2)),
         do: {:ok, MapSet.delete(verified, path)}
  end

  # Only the journal's entries can be without an identity, and all of them are in
  # the private staging area.
  defp removable(info, nil),
    do: if(elem(info, 2) in [:regular, :directory], do: :ok, else: {:error, :unsafe_path})

  defp removable(info, id),
    do: if(Policy.record_identity(info) == id, do: :ok, else: {:error, :ownership_changed})

  defp unlink(path, :directory), do: Policy.raw_del_dir(path)
  defp unlink(path, _type), do: Policy.raw_delete(path)
end
