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
    full = max(metadata.bound_budget.limit - metadata.unavailable, metadata.read_capacity + 1)
    longest = Enum.reduce(edges, 0, fn {_id, edge}, longest -> max(longest, url_bytes(edge)) end)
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
    do:
      4 * metadata.source_bytes + 6_144 * metadata.bound_budget.counts.occurrences +
        1_024 * longest + 131_072

  defp url_bytes(%{url: url}) when is_binary(url), do: byte_size(url)
  defp url_bytes(_edge), do: 0

  # The funding's overlap pays every analysis allocation above the unavailable
  # lineage, so a render may use only the smaller of the budget and the funding.
  defp room(metadata, funding),
    do: min(metadata.bound_budget.limit - metadata.unavailable, funding.overlap_capacity)

  # Charges the budget room that the funding does not cover before the render
  # starts, so the render fails with the budget's own limit error instead of
  # allocating past its workspace.
  defp confine(bound, metadata, room) do
    case metadata.bound_budget.limit - metadata.unavailable - room do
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

  @doc "The caller supplies the existing normalized manifest memory bound."
  def public_manifest(snapshot, max_bytes, funding)
      when is_integer(max_bytes) and max_bytes > 0 do
    with :ok <- StagedIO.authorized(funding, max_bytes),
         manifest = Manifest.public_manifest(snapshot),
         {:ok, metadata_bytes} <- Plan.measure(manifest, max_bytes),
         {:ok, output_bound} <- json_bound(manifest, max_bytes - metadata_bytes),
         :ok <- StagedIO.authorized(funding, metadata_bytes + output_bound),
         {:ok, bytes} <- Jason.encode(manifest),
         :ok <- StagedIO.authorized(funding, metadata_bytes + output_bound),
         true <- byte_size(bytes) <= output_bound or {:error, :manifest_size_mismatch},
         {:ok, plan} <- StagedIO.plan_bytes(:archive, "manifest.json", bytes) do
      {:ok, plan, bytes}
    end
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

  defp json_bound(value, limit) when is_map(value) do
    Enum.reduce_while(value, {:ok, 2}, fn {key, entry}, {:ok, used} ->
      with {:ok, key_bytes} <- json_bound(Atom.to_string(key), limit - used),
           {:ok, value_bytes} <- json_bound(entry, limit - used - key_bytes - 2),
           {:ok, next} <- fit(used + key_bytes + value_bytes + 2, limit) do
        {:cont, {:ok, next}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp json_bound(value, limit) when is_list(value) do
    Enum.reduce_while(value, {:ok, 2}, fn entry, {:ok, used} ->
      case json_bound(entry, limit - used - 1) do
        {:ok, bytes} -> {:cont, fit(used + bytes + 1, limit)}
        error -> {:halt, error}
      end
    end)
  end

  defp json_bound(value, limit) when is_binary(value), do: fit(2 + 6 * byte_size(value), limit)

  defp json_bound(value, limit) when is_integer(value),
    do: fit(byte_size(Integer.to_string(value)), limit)

  defp json_bound(nil, limit), do: fit(4, limit)
  defp json_bound(value, limit) when is_atom(value), do: json_bound(Atom.to_string(value), limit)

  defp fit(bytes, limit) when bytes <= limit, do: {:ok, bytes}
  defp fit(_bytes, _limit), do: {:error, {:limit, :max_manifest_bytes}}
end
