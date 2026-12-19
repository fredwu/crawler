defmodule Crawler.Export.Manifest do
  @moduledoc false
  # Pure, bounded export records. The caller owns run authority and scheduler
  # sealing.
  #
  # Target handles are caller-supplied canonical outcomes, never URLs or
  # interpretation IDs inferred here. Source, analysis, and occurrence payloads
  # remain opaque handles. All limits and random public IDs come from the caller;
  # this module has no defaults, processes, filesystem operations, hidden identity
  # generation, or request identity.
  #
  # `seal/3` only checks this manifest's records. Its epoch and seal token must be
  # supplied inside the same owner transition that excludes further admission and
  # proves scheduler/CSS/control/producer quiescence. It does not infer that proof.
  #
  # The staging envelope accounts for every reserved file, including sources,
  # analysis, archive outputs, and the public manifest. The filesystem owner
  # separately enforces actual writes. Reservations stay charged until `release/2`
  # drops an unpublished staged file that no record references, or the export
  # ends. A record charges what it takes beside the terms that other records have
  # (`Plan.entry`). A write also pays its entry in the filesystem owner. A
  # rendered output is remembered by its target alone.

  alias Crawler.Export.Paths
  alias Crawler.Export.Plan

  import Bitwise

  alias Crawler.Job.Outcome
  alias Crawler.Store.Retained

  @limit_keys [
    :max_targets,
    :max_representations,
    :max_artifacts,
    :max_edges,
    :max_manifest_bytes,
    :max_staged_bytes,
    :max_staged_metadata_bytes,
    :max_file_bytes,
    :max_files
  ]
  # An entry in a set of the manifest, beside the term that it has.
  @set_entry 40
  # What the filesystem owner keeps for a staged file beside its path.
  @file_bytes 224

  @derive {Inspect, only: [:id, :state, :bytes, :files, :metadata_bytes]}
  defstruct [
    :id,
    :epoch,
    :limits,
    :seal_token,
    :failure,
    state: :admitting,
    targets: %{},
    responses: %{},
    interpretations: %{},
    edges: %{},
    public_ids: MapSet.new(),
    representation_ids: MapSet.new(),
    writes: %{},
    paths: %{},
    rendered: %{},
    bytes: 0,
    files: 0,
    metadata_bytes: 0,
    staged_metadata_bytes: 0,
    edge_count: 0
  ]

  defmodule Snapshot do
    @moduledoc false
    @derive {Inspect, only: [:id]}
    defstruct [:id, :seal_token, :artifacts, :targets, :edges]
  end

  def new(id, epoch, limits) do
    limits = Map.new(limits)

    cond do
      not Paths.public_id?(id) ->
        {:error, :invalid_public_id}

      not handle?(epoch) ->
        {:error, :invalid_epoch}

      not Enum.all?(@limit_keys, &(is_integer(limits[&1]) and limits[&1] > 0)) ->
        {:error, :invalid_limits}

      true ->
        {:ok, %__MODULE__{id: id, epoch: epoch, limits: Map.take(limits, @limit_keys)}}
    end
  end

  def admit(state, target, representation_id, interpretation_id) do
    with :ok <- admitting(state),
         true <-
           Enum.all?([target, representation_id, interpretation_id], &handle?/1) or
             {:error, :invalid_handle},
         false <- Map.has_key?(state.targets, target),
         representations = MapSet.put(state.representation_ids, representation_id),
         :ok <-
           bound(
             MapSet.size(representations),
             state.limits.max_representations,
             :max_representations
           ) do
      record = %{
        representation_id: representation_id,
        interpretation_id: interpretation_id,
        outcome: nil
      }

      if map_size(state.targets) < state.limits.max_targets do
        with {:ok, state} <- put_record(state, :targets, target, record),
             do: {:ok, %{state | representation_ids: representations}}
      else
        {:error, {:limit, :max_targets}}
      end
    else
      true -> {:error, :target_exists}
      error -> error
    end
  end

  @doc "The charge of the record that `admit/4` stores."
  def admission_bytes(target, representation_id, interpretation_id) do
    charge(:targets, target, %{
      representation_id: representation_id,
      interpretation_id: interpretation_id,
      outcome: nil
    })
  end

  def reserve(state, ticket, area, path, bytes) do
    with :ok <- writable(state, area),
         true <- handle?(ticket) or {:error, :invalid_handle},
         true <- Paths.relative_file?(path) or {:error, :invalid_staged_path},
         true <- (is_integer(bytes) and bytes >= 0) or {:error, :invalid_size},
         false <- Map.has_key?(state.writes, ticket),
         false <- path_reserved?(state, area, path),
         :ok <- bound(bytes, state.limits.max_file_bytes, :max_file_bytes),
         :ok <- bound(state.bytes + bytes, state.limits.max_staged_bytes, :max_staged_bytes),
         :ok <- bound(state.files + 1, state.limits.max_files, :max_files),
         metadata = if(area == :metadata, do: bytes, else: 0),
         :ok <-
           bound(
             state.staged_metadata_bytes + metadata,
             state.limits.max_staged_metadata_bytes,
             :max_staged_metadata_bytes
           ),
         {:ok, state} <- put_record(state, :writes, ticket, {area, path, bytes, false}) do
      {:ok,
       %{
         state
         | bytes: state.bytes + bytes,
           files: state.files + 1,
           staged_metadata_bytes: state.staged_metadata_bytes + metadata,
           paths: put_path(state.paths, area, path)
       }}
    else
      true -> {:error, :reservation_exists}
      error -> error
    end
  end

  def written(state, ticket) do
    with :ok <- active(state), {area, path, bytes, false} <- state.writes[ticket] do
      put_record(state, :writes, ticket, {area, path, bytes, true})
    else
      nil -> {:error, :unknown_reservation}
      {_area, _path, _bytes, true} -> {:error, :already_written}
      error -> error
    end
  end

  defp path_reserved?(state, area, path),
    do: match?(%{^area => %{^path => _}}, state.paths)

  # Each area has its own paths, so that a path needs no key beside it.
  defp put_path(paths, area, path),
    do: Map.update(paths, area, %{path => true}, &Map.put(&1, path, true))

  defp drop_path(paths, area, path), do: Map.update!(paths, area, &Map.delete(&1, path))

  @doc """
  Drop a written, unreferenced staged write while admitting, refunding its budgets.
  No later version of a file has its path.
  """
  def release(state, ticket) do
    with :ok <- admitting(state),
         {area, path, bytes, true} = record <- state.writes[ticket],
         true <- area in [:source, :metadata] or {:error, :invalid_area} do
      metadata = if area == :metadata, do: bytes, else: 0

      {:ok,
       %{
         state
         | writes: Map.delete(state.writes, ticket),
           paths: drop_path(state.paths, area, path),
           metadata_bytes: state.metadata_bytes - charge(:writes, ticket, record),
           bytes: state.bytes - bytes,
           files: state.files - 1,
           staged_metadata_bytes: state.staged_metadata_bytes - metadata
       }}
    else
      nil -> {:error, :unknown_reservation}
      {_area, _path, _bytes, false} -> {:error, :unknown_reservation}
      error -> error
    end
  end

  def put_response(state, representation_id, attrs) do
    with :ok <- admitting(state),
         true <- handle?(representation_id) or {:error, :invalid_handle},
         true <-
           MapSet.member?(state.representation_ids, representation_id) or
             {:error, :unknown_representation},
         false <- Map.has_key?(state.responses, representation_id),
         true <-
           (handle?(attrs[:source_handle]) and handle?(attrs[:source_revision])) or
             {:error, :invalid_source},
         {:source, _path, _bytes, true} <- state.writes[attrs[:source_ticket]],
         {:ok, url} <- Paths.online(attrs[:final_url]),
         :ok <-
           bound(
             map_size(state.responses) + 1,
             state.limits.max_representations,
             :max_representations
           ) do
      record = %{
        source_handle: attrs.source_handle,
        source_revision: attrs.source_revision,
        content_type: Paths.content_type(attrs[:content_type]),
        url: url
      }

      put_record(state, :responses, representation_id, record)
    else
      true -> {:error, :response_exists}
      nil -> {:error, :unstaged_source}
      {_area, _path, _bytes, _written?} -> {:error, :unstaged_source}
      error -> error
    end
  end

  def put_interpretation(state, target, attrs) do
    with :ok <- admitting(state),
         {:ok, admitted} <- target_record(state, target),
         %{source_revision: revision} <- state.responses[admitted.representation_id],
         true <- attrs[:source_revision] === revision or {:error, :source_revision_mismatch},
         {:ok, payload} <- payload(attrs),
         true <- Paths.public_id?(attrs[:public_id]) or {:error, :invalid_public_id},
         false <- Map.has_key?(state.interpretations, target),
         false <- MapSet.member?(state.public_ids, attrs.public_id),
         :ok <-
           bound(map_size(state.interpretations) + 1, state.limits.max_artifacts, :max_artifacts),
         record = interpretation(payload, attrs.public_id),
         {:ok, state} <- put_record(state, :interpretations, target, record) do
      {:ok, %{state | public_ids: MapSet.put(state.public_ids, attrs.public_id)}}
    else
      true -> {:error, :artifact_exists}
      nil -> {:error, :unstaged_source}
      error -> error
    end
  end

  @doc "Stores the `edges/2` of an interpretation's occurrences."
  def put_edges(state, source, edges) when is_map(edges) do
    count = edge_count(edges)

    with :ok <- admitting(state),
         %{render_mode: mode} <- state.interpretations[source],
         true <- mode != :copy or edges == %{} or {:error, :copy_has_occurrences},
         false <- Map.has_key?(state.edges, source),
         :ok <- bound(state.edge_count + count, state.limits.max_edges, :max_edges),
         {:ok, state} <- put_record(state, :edges, source, edges) do
      {:ok, %{state | edge_count: state.edge_count + count}}
    else
      true -> {:error, :edges_exist}
      nil -> {:error, :unknown_artifact}
      error -> error
    end
  end

  defp edge_count(edges) do
    Enum.reduce(edges, 0, fn
      {_edge, indexes}, count when is_list(indexes) -> count + length(indexes)
      _edge, count -> count + 1
    end)
  end

  def settle(state, target, %Outcome{} = outcome) do
    with :ok <- admitting(state),
         {:ok, record} <- target_record(state, target),
         true <- is_nil(record.outcome) or {:error, :outcome_exists},
         true <-
           outcome.status in [:succeeded, :rejected, :failed, :limited, :cancelled] or
             {:error, :invalid_outcome},
         true <-
           ((is_nil(outcome.representation_id) or
               outcome.representation_id === record.representation_id) and
              (is_nil(outcome.interpretation_id) or
                 outcome.interpretation_id === record.interpretation_id)) or
             {:error, :outcome_identity_mismatch} do
      put_record(state, :targets, target, %{record | outcome: outcome.status})
    end
  end

  defp written?(state), do: Enum.all?(state.writes, fn {_, write} -> elem(write, 3) end)

  @doc "Whether `seal/3` would accept this manifest. It builds nothing."
  def sealable(state, epoch, token) do
    with :ok <- admitting(state),
         true <- epoch === state.epoch or {:error, :stale_epoch},
         true <- handle?(token) or {:error, :invalid_seal},
         true <- written?(state) or {:error, :pending_writes},
         true <-
           Enum.all?(state.targets, fn {_, target} -> not is_nil(target.outcome) end) or
             {:error, :pending_outcomes},
         do: eligible(state)
  end

  # A snapshot is a map of artifacts and one of edges, which a batch or a page with
  # many links makes a tree.
  @snapshot_entry Retained.entry_bytes(33, nil)

  @doc """
  The bytes that a copy of an empty snapshot takes, and what `target`, which has
  succeeded, adds to a snapshot that has it. Both are measured before the snapshot
  exists.
  """
  def snapshot_bytes(state, token, limit),
    do: Retained.copy_bytes(%{empty_snapshot(state) | seal_token: token}, limit)

  def artifact_bytes(state, target, limit) do
    record = state.targets[target]
    edges = state.edges[target]
    terms = [target, target, artifact(state, target, record), edges]

    with {:ok, bytes} <- sum_bytes(terms, 2 * @snapshot_entry, limit) do
      Enum.reduce_while(edges, {:ok, bytes}, fn {{child, _url}, _indexes}, {:ok, bytes} ->
        case child_bytes(state, child, limit - bytes) do
          {:ok, more} -> {:cont, {:ok, bytes + more}}
          error -> {:halt, error}
        end
      end)
    end
  end

  # A child that has not succeeded has only its outcome.
  defp child_bytes(state, child, limit) do
    case child(state, child) do
      nil -> {:ok, 0}
      record -> sum_bytes([child, record], @snapshot_entry, limit)
    end
  end

  defp sum_bytes(terms, base, limit) do
    Enum.reduce_while(terms, {:ok, base}, fn term, {:ok, bytes} ->
      case Retained.copy_bytes(term, max(limit - bytes, 0)) do
        {:ok, more} -> {:cont, {:ok, bytes + more}}
        error -> {:halt, error}
      end
    end)
  end

  @doc "Ends admission. `snapshot/2` then reads what the finalizer renders."
  def seal(state, epoch, token) do
    with :ok <- sealable(state, epoch, token),
         do: {:ok, %{forget_staged(state) | state: :finalizing, seal_token: token}}
  end

  @doc """
  The artifacts of `targets`, which have succeeded, with their edges, and of each
  target that an edge names, what a reference to it needs.
  """
  def snapshot(%{state: :finalizing} = state, targets) do
    edges = Map.take(state.edges, targets)

    children =
      for {_source, edges} <- edges, {{child, _url}, _indexes} <- edges, reduce: %{} do
        children -> put_child(children, child, child(state, child))
      end

    {artifacts, others} = Map.split_with(children, &is_map_key(elem(&1, 1), :path))
    own = for target <- targets, into: artifacts, do: {target, artifact(state, target)}
    %{empty_snapshot(state) | artifacts: own, targets: others, edges: edges}
  end

  defp put_child(children, _child, nil), do: children
  defp put_child(children, child, record), do: Map.put(children, child, record)

  defp child(state, target) do
    case state.targets[target] do
      nil ->
        nil

      %{outcome: :succeeded} = record ->
        artifact = artifact(state, target, record)
        %{id: artifact.id, path: artifact.path}

      %{outcome: outcome} ->
        %{outcome: outcome}
    end
  end

  defp empty_snapshot(state) do
    %Snapshot{
      id: state.id,
      seal_token: state.seal_token,
      artifacts: %{},
      targets: %{},
      edges: %{}
    }
  end

  # No file is staged before the seal any more, so no write needs its record to be
  # refunded, or its path to be refused. The plans still have the tickets and the
  # paths, and the filesystem owner the files.
  defp forget_staged(state) do
    refund =
      Enum.reduce(state.writes, 0, fn {ticket, {_area, path, _bytes, _written?} = write}, bytes ->
        {:ok, kept} = Plan.measure([ticket | path], state_limit())
        bytes + charge(:writes, ticket, write) - file_bytes(path) - kept
      end)

    %{state | writes: %{}, paths: %{}, metadata_bytes: state.metadata_bytes - refund}
  end

  defp artifact(state, target), do: artifact(state, target, state.targets[target])

  # The path follows from the ID and the content type.
  defp artifact(state, target, %{representation_id: representation}) do
    response = state.responses[representation]
    interpretation = state.interpretations[target]
    {:ok, path} = Paths.artifact(interpretation.id, response.content_type)

    %{
      id: interpretation.id,
      path: path,
      url: response.url,
      content_type: response.content_type,
      source_handle: response.source_handle,
      source_revision: response.source_revision,
      render_mode: interpretation.render_mode,
      analysis_revision: interpretation.analysis_revision,
      analysis_handle: interpretation.analysis_handle
    }
  end

  @doc "The artifacts that a snapshot is of, without those that only an edge names."
  def artifacts(%Snapshot{} = snapshot) do
    snapshot
    |> unsorted_artifacts()
    |> Enum.sort_by(fn {_, artifact} -> artifact.path end)
  end

  @doc false
  def unsorted_artifacts(%Snapshot{} = snapshot) do
    for {source, _edges} <- snapshot.edges,
        {:ok, artifact} <- [Map.fetch(snapshot.artifacts, source)],
        do: {source, artifact}
  end

  def resolve(%Snapshot{} = snapshot, source, occurrence) do
    with %{analysis_revision: revision, path: path} <- snapshot.artifacts[source],
         true <- occurrence.source_revision === revision,
         target = occurrence.target,
         {:ok, url} <- Paths.online(occurrence.url),
         true <- is_map_key(Map.get(snapshot.edges, source, %{}), {target, url}) do
      case snapshot.artifacts[target] do
        %{path: target_path} ->
          with {:ok, relative} <- Paths.relative(path, target_path), do: {:local, relative}

        nil ->
          {:online, url}
      end
    else
      _ -> {:error, :invalid_occurrence_binding}
    end
  end

  def rendered(state, token, target, ticket) do
    with :ok <- finalizing(state, token),
         %{id: id} <- state.interpretations[target],
         %{outcome: :succeeded} = record <- state.targets[target],
         {:ok, path} <-
           Paths.artifact(id, state.responses[record.representation_id].content_type),
         {:archive, ^path, _bytes, true} = write <- state.writes[ticket],
         false <- Map.has_key?(state.rendered, target),
         {:ok, state} <- put_record(state, :rendered, target, ticket) do
      {:ok,
       %{
         state
         | writes: Map.delete(state.writes, ticket),
           paths: drop_path(state.paths, :archive, path),
           metadata_bytes: state.metadata_bytes - charge(:writes, ticket, write)
       }}
    else
      true -> {:error, :already_rendered}
      nil -> {:error, :unrendered_artifact}
      %{} -> {:error, :unrendered_artifact}
      {_area, _path, _bytes, _written?} -> {:error, :unrendered_artifact}
      error -> error
    end
  end

  @doc "The charge of the record that `rendered/4` stores."
  def rendered_bytes(target, ticket), do: charge(:rendered, target, ticket)

  def validate_commit(state, token, manifest_ticket) do
    with :ok <- finalizing(state, token),
         true <-
           Enum.all?(state.targets, fn {target, record} ->
             record.outcome != :succeeded or Map.has_key?(state.rendered, target)
           end) or {:error, :unrendered_artifact},
         true <- written?(state) or {:error, :pending_writes},
         {:archive, "manifest.json", _bytes, true} <- state.writes[manifest_ticket] do
      :ok
    else
      nil -> {:error, :missing_public_manifest}
      {_area, _path, _bytes, _written?} -> {:error, :missing_public_manifest}
      error -> error
    end
  end

  @doc "Records readiness only after owner-local filesystem promotion succeeds in this same owner transition."
  def ready(state, token, manifest_ticket) do
    with :ok <- validate_commit(state, token, manifest_ticket),
         do: {:ok, %{state | state: :ready}}
  end

  def fail(state, reason) when is_atom(reason) do
    with :ok <- active(state), do: {:ok, %{state | state: :failed, failure: reason}}
  end

  def cancel(state) do
    with :ok <- active(state), do: {:ok, %{state | state: :cancelled}}
  end

  def public_manifest(id, resources, references),
    do: %{format: 1, id: id, resources: resources, references: references}

  @doc "The public entry of one artifact."
  def resource(artifact), do: Map.take(artifact, [:id, :path, :content_type, :url])

  @doc "The references of one artifact, in the order of their edges."
  def references(%Snapshot{} = snapshot, source, artifact) do
    case Map.get(snapshot.edges, source) do
      edges when is_map(edges) and map_size(edges) > 0 ->
        for {index, target, url} <- indexed(edges),
            do: reference(snapshot, artifact, index, target, url)

      _ ->
        []
    end
  end

  @doc false
  def unsorted_references(%Snapshot{} = snapshot, source, artifact) do
    case Map.get(snapshot.edges, source) do
      edges when is_map(edges) and map_size(edges) > 0 ->
        for {{target, url}, indexes} <- edges,
            index <- List.wrap(indexes),
            do: reference(snapshot, artifact, index, target, url)

      _ ->
        []
    end
  end

  defp reference(snapshot, artifact, index, target, url) do
    child = snapshot.artifacts[target]

    %{
      from: artifact.id,
      edge: index,
      target: if(child, do: child.id),
      outcome: if(child, do: :succeeded, else: outcome(snapshot, target)),
      url: url
    }
  end

  defp outcome(snapshot, target) do
    case snapshot.targets do
      %{^target => %{outcome: outcome}} -> outcome
      _ -> :absent
    end
  end

  defp indexed(edges) do
    Enum.sort(
      for {{target, url}, indexes} <- edges,
          index <- List.wrap(indexes),
          do: {index, target, url}
    )
  end

  def status(state),
    do: %{
      id: state.id,
      state: state.state,
      reason: state.failure,
      targets: map_size(state.targets),
      artifacts: map_size(state.interpretations),
      edges: state.edge_count,
      staged_bytes: state.bytes,
      staged_files: state.files
    }

  @doc """
  The edges of an analysis, by what they refer to: `{target, url}` has its index,
  or the indexes of all occurrences that refer to the same.
  """
  def edges(occurrences, revision) do
    result =
      occurrences
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, %{}, MapSet.new()}, fn {occurrence, index}, {:ok, edges, ids} ->
        with true <-
               (not is_nil(occurrence.id) and
                  (is_nil(occurrence.target) or handle?(occurrence.target))) or
                 {:error, :invalid_handle},
             true <-
               occurrence.source_revision === revision or {:error, :source_revision_mismatch},
             false <- MapSet.member?(ids, occurrence.id),
             {:ok, url} <- Paths.online(occurrence.url) do
          edges = Map.update(edges, {occurrence.target, url}, index, &[index | List.wrap(&1)])
          {:cont, {:ok, edges, MapSet.put(ids, occurrence.id)}}
        else
          true -> {:halt, {:error, :duplicate_occurrence}}
          error -> {:halt, error}
        end
      end)

    with {:ok, edges, _ids} <- result, do: {:ok, edges}
  end

  defp eligible(state) do
    Enum.reduce_while(state.targets, :ok, fn
      {target, %{outcome: :succeeded, representation_id: representation}}, :ok ->
        if Map.has_key?(state.responses, representation) and
             Map.has_key?(state.interpretations, target) and Map.has_key?(state.edges, target),
           do: {:cont, :ok},
           else: {:halt, {:error, :unstaged_success}}

      _, :ok ->
        {:cont, :ok}
    end)
  end

  defp payload(%{render_mode: :rewrite} = attrs) do
    if Enum.all?(
         [attrs[:analysis_revision], attrs[:analysis_handle]],
         &handle?/1
       ) do
      {:ok, Map.take(attrs, [:render_mode, :analysis_revision, :analysis_handle])}
    else
      {:error, :invalid_payload_handle}
    end
  end

  defp payload(%{render_mode: :copy}) do
    {:ok, %{render_mode: :copy, analysis_revision: nil, analysis_handle: nil}}
  end

  defp payload(_), do: {:error, :invalid_render_mode}

  defp interpretation(payload, id) do
    %{
      id: id,
      render_mode: payload.render_mode,
      analysis_revision: payload.analysis_revision,
      analysis_handle: payload.analysis_handle
    }
  end

  defp put_record(state, field, key, record) do
    entries = Map.fetch!(state, field)

    old =
      case Map.fetch(entries, key) do
        {:ok, value} -> charge(field, key, value)
        :error -> 0
      end

    bytes = state.metadata_bytes - old + charge(field, key, record)

    with :ok <- bound(bytes, state.limits.max_manifest_bytes, :max_manifest_bytes) do
      {:ok,
       state |> Map.put(field, Map.put(entries, key, record)) |> Map.put(:metadata_bytes, bytes)}
    end
  end

  @doc "What the filesystem owner keeps for a staged file."
  def file_bytes(path), do: @file_bytes + byte_size(path)

  # A target also names its representation in the set of them, and an
  # interpretation its ID.
  defp charge(:targets, target, record), do: entry(target, record) + @set_entry

  # The record in `targets` pays for the key of these.
  defp charge(:interpretations, _target, record),
    do: entry(nil, record) + @set_entry

  defp charge(:writes, ticket, {_area, path, _bytes, _written?} = record),
    do: entry(ticket, record) + @set_entry + file_bytes(path)

  # The output keeps its path in the filesystem owner, after the manifest forgets it.
  defp charge(:rendered, target, ticket) do
    case Plan.measure({target, ticket}, state_limit()) do
      {:ok, bytes} -> @set_entry + @file_bytes + bytes
      {:error, _} -> state_limit()
    end
  end

  defp charge(:edges, target, edges) do
    case Plan.measure({target, edges}, state_limit()) do
      {:ok, bytes} -> @set_entry + bytes
      {:error, _} -> state_limit()
    end
  end

  defp charge(:responses, _key, record), do: entry(nil, record)

  defp entry(key, record) do
    case Plan.entry(key, record, state_limit()) do
      {:ok, bytes} -> bytes
      {:error, _} -> state_limit()
    end
  end

  # Records are bounded by the manifest cap; an unmeasurable record exceeds any cap.
  defp state_limit, do: 1 <<< 40
  defp handle?(value), do: not is_nil(value) and :erlang.external_size(value) <= 256
  defp bound(value, limit, key), do: if(value <= limit, do: :ok, else: {:error, {:limit, key}})

  defp target_record(state, target) do
    case state.targets[target] do
      nil -> {:error, :unknown_target}
      record -> {:ok, record}
    end
  end

  defp admitting(%{state: :admitting}), do: :ok
  defp admitting(_), do: {:error, :closed_export}
  defp active(%{state: state}) when state in [:admitting, :finalizing], do: :ok
  defp active(_), do: {:error, :closed_export}
  defp writable(%{state: :admitting}, area) when area in [:source, :metadata], do: :ok
  defp writable(%{state: :finalizing}, :archive), do: :ok
  defp writable(_, _), do: {:error, :closed_export}
  defp finalizing(%{state: :finalizing, seal_token: token}, token), do: :ok
  defp finalizing(_, _), do: {:error, :closed_export}
end
