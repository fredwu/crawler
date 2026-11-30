defmodule Crawler.Export.Finalizer do
  @moduledoc """
  One-artifact funded rendering steps over the sealed Manifest eligible set.
  Copied artifacts are not rendered; the filesystem links them to their sources.

  Execute outside Store. The owner schedules the existing canonical :finalize
  Job, records exact IO acknowledgements and prepares publication after complete
  coverage. This module cannot promote, cancel a prepared gate or mark ready.
  It creates no processes, scheduler or authority checks that replace Store.
  """

  alias Crawler.Analysis
  alias Crawler.Analysis.Budget
  alias Crawler.Export.Manifest
  alias Crawler.Export.Plan
  alias Crawler.Export.StagedIO
  alias Crawler.MediaType

  def render(snapshot, target, staged, receipt, funding) do
    case snapshot.artifacts[target] do
      nil ->
        {:error, :ineligible_target}

      artifact ->
        case staged[artifact.source_handle] do
          %Plan{kind: :source, source_revision: revision} = source
          when revision == artifact.source_revision ->
            render_artifact(
              snapshot,
              target,
              source,
              staged[artifact.analysis_handle],
              receipt,
              funding
            )

          _ ->
            {:error, :source_revision_mismatch}
        end
    end
  end

  defp render_artifact(snapshot, target, source, metadata, receipt, funding) do
    case snapshot.artifacts[target] do
      %{render_mode: :rewrite, analysis_revision: revision} = artifact ->
        with %Plan{kind: :metadata, analysis_revision: ^revision} <- metadata,
             true <-
               source.source_revision == metadata.source_revision or
                 {:error, :source_revision_mismatch},
             true <- source.digest == metadata.source_digest or {:error, :source_digest_mismatch},
             room = room(metadata, funding),
             :ok <- StagedIO.authorized(funding, room),
             {:ok, payload} <- StagedIO.replay(metadata, receipt, funding),
             true <-
               byte_size(payload.analysis.regions[payload.analysis.root].source) == source.bytes or
                 {:error, :source_size_mismatch},
             {:ok, bound, blocked} <- confine(payload.bound, metadata, room),
             {:ok, bytes, stats} <-
               Analysis.render_with_stats(
                 payload.analysis,
                 bound,
                 &Manifest.resolve(snapshot, target, &1)
               ),
             {:ok, bytes, stats} <- output(bytes, artifact.content_type, stats),
             :ok <- StagedIO.authorized(funding, room) do
          {:ok, bytes, release(stats, payload.bound.budget, blocked)}
        else
          %Plan{} -> {:error, :analysis_revision_mismatch}
          nil -> {:error, :unstaged_metadata}
          error -> error
        end

      _copy_or_missing ->
        {:error, :ineligible_target}
    end
  end

  @doc """
  The render workspace of one rewritten artifact, above its metadata's
  unavailable lineage, as `{:ok, sized, full}`. `full` is the complete
  analysis budget, which no render can exceed. `sized` is the exact replay need
  plus a calibrated render increment, measured from the staged source size, the
  occurrence count, and the longest bound URL in `edges`. A render under the
  sized workspace that reaches its limit can retry under `full`.
  """
  def workspace(%Plan{kind: :metadata} = metadata, edges) when is_map(edges) do
    full = max(metadata.limit - metadata.unavailable, metadata.read_capacity + 1)
    longest = Enum.reduce(edges, 0, fn {{_, url}, _}, longest -> max(longest, byte_size(url)) end)
    sized = metadata.read_capacity + 1 + increment(metadata, longest)
    {:ok, min(sized, full), full}
  end

  def workspace(%Plan{}, _edges), do: {:error, :analysis_revision_mismatch}
  def workspace(nil, _edges), do: {:error, :unstaged_metadata}

  # Calibrated against the render budget peak above the replayed retained
  # bytes, and against `:erts_debug.flat_size/1` of the replayed and rendered
  # terms, over the export and snapshot suites: the increment never exceeded
  # this bound, and the charged workspace never fell below the live heap. The
  # output copies the source once (4x covers nested region batches and quote
  # mappings), each occurrence keeps its selection, edits and replacement, and
  # one resolution at a time holds 512 bytes per byte of its URL.
  defp increment(metadata, longest),
    do: 4 * metadata.source_bytes + 6_144 * metadata.occurrences + 1_024 * longest + 131_072

  # The funding's overlap pays every analysis allocation above the unavailable
  # lineage, so a render may use only the smaller of the budget and the funding.
  defp room(metadata, funding),
    do: min(metadata.limit - metadata.unavailable, funding.overlap_capacity)

  # Charges the budget room that the funding does not cover before the render
  # starts, so the render fails with the budget's own limit error instead of
  # allocating past its workspace.
  defp confine(bound, metadata, room) do
    case metadata.limit - metadata.unavailable - room do
      0 ->
        {:ok, bound, 0}

      blocked ->
        with {:ok, budget} <- Budget.charge(bound.budget, blocked),
             do: {:ok, %{bound | budget: budget}, blocked}
    end
  end

  defp release(stats, _replayed, 0), do: stats

  defp release(stats, replayed, blocked) do
    budget = %{
      stats.budget
      | retained: stats.budget.retained - blocked,
        peak: max(replayed.peak, stats.budget.peak - blocked)
    }

    %{stats | budget: budget}
  end

  def plan_output(snapshot, target, bytes) do
    with %{path: path} <- snapshot.artifacts[target] do
      StagedIO.plan_bytes(:archive, path, bytes)
    else
      nil -> {:error, :ineligible_target}
    end
  end

  # An artifact's place in the list of entries and in its sorted copy, with the
  # headers of its two texts.
  @entry_bytes 320
  # The names and the punctuation of one encoded resource or reference.
  @object_bytes 80
  @manifest_bytes 256

  @doc "The encoded entries of a public manifest, of no artifact yet."
  def entries, do: %{list: [], bytes: 0, text: 0}

  @doc """
  What `add_entries/2` takes for the artifacts of a snapshot, measured before it
  encodes them. A text counts twice, because the VM can give a binary that grows
  twice the room that it needs. All entries are bounded by `limit`.
  """
  def entry_bytes(entries, snapshot, limit) do
    {text, count} = text_bytes(snapshot)
    bytes = 2 * text + count * @entry_bytes

    if entries.bytes + bytes <= limit,
      do: {:ok, bytes},
      else: {:error, {:limit, :max_manifest_bytes}}
  end

  defp text_bytes(snapshot) do
    Enum.reduce(Manifest.artifacts(snapshot), {0, 0}, fn {source, artifact}, {text, count} ->
      references = Manifest.references(snapshot, source, artifact)
      {text + object_bytes(Manifest.resource(artifact), references), count + 1}
    end)
  end

  defp object_bytes(resource, references) do
    Enum.reduce([resource | references], 0, fn object, bytes ->
      Enum.reduce(object, bytes + @object_bytes, fn {_key, value}, bytes ->
        bytes + value_bytes(value)
      end)
    end)
  end

  defp value_bytes(value) when is_binary(value), do: escaped_bytes(value, 2)
  defp value_bytes(_value), do: 20

  defp escaped_bytes(<<byte, rest::binary>>, bytes) when byte < 0x20,
    do: escaped_bytes(rest, bytes + 6)

  defp escaped_bytes(<<byte, rest::binary>>, bytes) when byte in [?", ?\\],
    do: escaped_bytes(rest, bytes + 2)

  defp escaped_bytes(<<_byte, rest::binary>>, bytes), do: escaped_bytes(rest, bytes + 1)
  defp escaped_bytes(<<>>, bytes), do: bytes

  @doc "Encodes the artifacts of a snapshot for the public manifest."
  def add_entries(entries, snapshot) do
    Enum.reduce(Manifest.artifacts(snapshot), entries, fn {source, artifact}, entries ->
      resource = Jason.encode!(Manifest.resource(artifact))
      references = encode_all(Manifest.references(snapshot, source, artifact))
      text = byte_size(resource) + byte_size(references) + 2

      %{
        list: [{artifact.path, resource, references} | entries.list],
        bytes: entries.bytes + 2 * text + @entry_bytes,
        text: entries.text + text
      }
    end)
  end

  defp encode_all(references),
    do: Enum.reduce(references, "", &append(&2, Jason.encode!(&1)))

  defp append("", entry), do: entry
  defp append(text, entry), do: <<text::binary, ",", entry::binary>>

  @doc "The size that `public_manifest/3` can have, and the workspace that it needs."
  def manifest_bytes(entries), do: entries.text + @manifest_bytes

  @doc "The public manifest, which lists its artifacts by their paths."
  def public_manifest(id, entries, funding) do
    with :ok <- StagedIO.authorized(funding, manifest_bytes(entries)),
         sorted = Enum.sort(entries.list),
         resources = for({_path, resource, _references} <- sorted, do: resource),
         references = for({_path, _resource, text} <- sorted, text != "", do: text),
         bytes = encode(id, resources, references),
         true <- byte_size(bytes) <= manifest_bytes(entries) or {:error, :manifest_size_mismatch},
         {:ok, plan} <- StagedIO.plan_bytes(:archive, "manifest.json", bytes) do
      {:ok, plan, bytes}
    end
  end

  defp encode(id, resources, references) do
    list = fn texts ->
      %Jason.Fragment{encode: fn _opts -> ["[", Enum.intersperse(texts, ","), "]"] end}
    end

    id |> Manifest.public_manifest(list.(resources), list.(references)) |> Jason.encode!()
  end

  defp output(bytes, type, stats) do
    if MediaType.html?(type) and not MediaType.xhtml?(type) and
         not String.starts_with?(bytes, <<0xEF, 0xBB, 0xBF>>) do
      budget = struct!(Budget, stats.budget)

      with {:ok, budget} <- Budget.reserve(budget, byte_size(bytes) + 3),
           {:ok, budget} <- Budget.settle(budget, byte_size(bytes) + 3, byte_size(bytes) + 3),
           do: {:ok, <<0xEF, 0xBB, 0xBF>> <> bytes, %{stats | budget: Budget.snapshot(budget)}}
    else
      {:ok, bytes, stats}
    end
  end
end
