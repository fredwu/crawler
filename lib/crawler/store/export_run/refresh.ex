defmodule Crawler.Store.ExportRun.Refresh do
  @moduledoc false

  alias Crawler.Frontier
  alias Crawler.Store.Authority
  alias Crawler.Store.Export
  alias Crawler.Store.ExportRun.Shared
  alias Crawler.Store.ExportRun.Staging
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources
  alias Crawler.Store.Retained

  @refresh_bytes 8_192

  # What a refresh can be refused for now and not later.
  @passing [
    :stale,
    :stale_assignment,
    :stale_epoch,
    :stale_export,
    :stale_group_version,
    :stale_operation,
    :stale_refresh,
    :stale_resource,
    :stale_source,
    :stale_write,
    :superseded,
    :credit_busy,
    :source_busy,
    :operation_pending,
    :pending_io
  ]

  def refresh_bytes, do: @refresh_bytes

  def refresh_batch(state, opts, job, receipt, epoch, limit, metadata)
      when is_integer(limit) and limit in 1..16 do
    key = {opts[:scope], opts.generation}
    worker = state.executions[opts.execution_lease].worker

    with true <- job.kind in [:fetch, :interpret, :css_settlement],
         %{epoch: ^epoch, failure: nil} = record <- state.exports[key],
         true <- receipt !== metadata,
         true <- Authority.resource_current?(receipt, opts.execution_lease, worker),
         true <- is_nil(state.executions[opts.execution_lease][:export_refresh]),
         %{kind: :snapshot, actual: nil, capacity: capacity} <-
           Resources.receipt(state.resources, receipt) do
      refresh_reply(state, opts, record, receipt, capacity, limit, metadata)
    else
      _ -> {{:error, :stale_export}, state}
    end
  end

  def refresh_batch(state, _opts, _job, _receipt, _epoch, _limit, _metadata),
    do: {{:error, :invalid_batch_limit}, state}

  def group_versions(state, opts, epoch, groups, receipt) do
    worker = state.executions[opts.execution_lease].worker

    with %{epoch: ^epoch, failure: nil, helper: %{phase: :admitting} = helper} <-
           state.exports[{opts[:scope], opts.generation}],
         true <- Authority.resource_current?(receipt, opts.execution_lease, worker),
         %{kind: :snapshot, actual: nil, capacity: capacity} <-
           Resources.receipt(state.resources, receipt),
         {:ok, versions} <- selected_group_versions(helper, groups, capacity - 4096, 16, %{}),
         {:ok, bytes} <- Retained.copy_bytes(versions, capacity) do
      case ResourceManager.transition(
             state,
             Resources.commit(state.resources, receipt, opts.execution_lease, bytes)
           ) do
        {:ok, state} -> {{:ok, versions}, state}
        {error, state} -> {error, state}
      end
    else
      {:error, _} = error -> {error, state}
      _ -> {{:error, :stale_export}, state}
    end
  end

  defp selected_group_versions(_helper, [], _remaining, _count, versions), do: {:ok, versions}

  defp selected_group_versions(helper, [id | ids], remaining, count, versions)
       when remaining >= 0 and count > 0 do
    with %{version: version} <- helper.groups[id],
         {:ok, bytes} <- Retained.copy_bytes({id, version}, remaining),
         true <- bytes + 128 <= remaining or {:error, {:limit, :max_retained_bytes}} do
      selected_group_versions(
        helper,
        ids,
        remaining - bytes - 128,
        count - 1,
        Map.put(versions, id, version)
      )
    else
      nil -> {:error, :unknown_css_group}
      error -> error
    end
  end

  defp selected_group_versions(_helper, _ids, _remaining, _count, _versions),
    do: {:error, {:limit, :max_retained_bytes}}

  defp refresh_reply(state, opts, record, receipt, capacity, limit, metadata) do
    case reserve_refresh(state, opts, metadata) do
      {:ok, metadata, state} ->
        {reply, state} =
          select_refresh(state, opts, record, receipt, capacity, limit, metadata)

        if state.executions[opts.execution_lease][:export_refresh],
          do: {reply, state},
          else: {reply, ResourceManager.release_owner(state, metadata)}

      {error, state} ->
        {error, state}
    end
  end

  defp reserve_refresh(state, opts, receipt) do
    execution = state.executions[opts.execution_lease]
    lease = opts.execution_lease
    arena = execution.arena
    worker = execution.worker

    with true <- Authority.resource_current?(receipt, lease, worker),
         %{
           kind: :snapshot,
           lease: ^lease,
           arena: ^arena,
           executor: ^worker,
           actual: nil,
           capacity: @refresh_bytes,
           holders: holders
         } <- Resources.receipt(state.resources, receipt),
         %{status: :pending, lease: ^lease, arena: ^arena, origin: ^worker} <- holders[self()] do
      Shared.adopt_owner(state, receipt, worker)
    else
      _ -> {{:error, :unfunded_export_reply}, state}
    end
  end

  defp select_refresh(state, opts, record, receipt, capacity, limit, metadata) do
    eligible = fn target ->
      match?(%{status: :succeeded}, Frontier.outcome(state.scheduler.frontier, target))
    end

    owner = {opts.execution_lease, receipt}

    case Export.refresh_batch(record.helper, limit, eligible, owner) do
      {:ok, ids, visited, helper} ->
        ceiling = Shared.reply_ceiling(opts, capacity)

        with {:ok, rows} <- refresh_rows(record, helper, ids, ceiling),
             payload = {:batch, rows, visited},
             {:ok, bytes} <- Retained.copy_bytes(payload, ceiling),
             {:ok, grown} <- Shared.grow_owner(state, opts, %{record | helper: helper}) do
          case Shared.commit_reply(grown, opts, receipt, capacity, bytes) do
            {:ok, state} ->
              remember_refresh(state, opts, receipt, metadata, owner, ids, helper, payload)

            {error, _grown} ->
              {error, state}
          end
        else
          {:unfunded, error} ->
            {ResourceManager.shortfall_reply(state, error, opts.execution_lease), state}

          error ->
            {error, state}
        end

      # Nothing was visited, so nothing changed.
      {status, _helper} when status in [:waiting, :done] ->
        {status, state}

      error ->
        {error, state}
    end
  end

  defp remember_refresh(state, _opts, _receipt, _metadata, _owner, [], _helper, payload),
    do: {{:ok, payload}, state}

  defp remember_refresh(state, opts, receipt, metadata, owner, ids, helper, payload) do
    selected = Map.new(ids, &{&1, helper.targets[&1].version})
    run = {opts[:scope], opts.generation}

    batch = %{
      owner: owner,
      receipt: receipt,
      metadata: metadata,
      selected: selected,
      epoch: state.exports[run].epoch,
      css_epoch: state.exports[run].css_epoch,
      run: run
    }

    case Retained.bytes(batch, @refresh_bytes) do
      {:ok, _} ->
        execution = Map.put(state.executions[opts.execution_lease], :export_refresh, batch)

        {{:ok, payload},
         %{state | executions: Map.put(state.executions, opts.execution_lease, execution)}}

      {:error, reason} ->
        state =
          case Export.release_refresh(helper, owner, Map.to_list(selected)) do
            {:ok, helper} -> Shared.put(state, run, %{state.exports[run] | helper: helper})
            {:error, cleanup_reason} -> Shared.fail(state, run, cleanup_reason)
          end

        {{:error, reason}, state}
    end
  end

  @doc """
  Ends the export with the reason that a refresh failed for. The rows of a refresh that
  was refused for now wait for another one, which `unfinished/2` provides.
  """
  def refresh_failed(state, opts, epoch, reason) do
    key = {opts[:scope], opts.generation}

    case state.exports[key] do
      %{epoch: ^epoch, failure: nil, helper: %{phase: :admitting}} = record ->
        refused(state, key, record, reason)

      _ ->
        state
    end
  end

  # An attempt's time is that of the job that the refresh was in.
  defp refused(state, key, record, {:deadline, _kind} = reason),
    do: Shared.put(state, key, %{record | refresh_error: reason})

  defp refused(state, _key, _record, reason) when reason in @passing, do: state
  defp refused(state, key, _record, reason), do: Shared.fail(state, key, reason)

  def release_refresh(state, opts, epoch, receipt) do
    case state.executions[opts.execution_lease] do
      %{export_refresh: %{epoch: ^epoch, receipt: ^receipt}} ->
        release_refresh_lease(state, opts.execution_lease)

      _ ->
        {{:ok, false}, state}
    end
  end

  def release_refresh_lease(state, lease) do
    case state.executions[lease] do
      %{export_refresh: batch} = execution when not is_nil(batch) ->
        state = %{
          state
          | executions: Map.put(state.executions, lease, Map.delete(execution, :export_refresh))
        }

        {reply, state} = requeue_refresh(state, batch)
        {reply, ResourceManager.release_owner(state, batch.metadata)}

      _ ->
        {{:ok, false}, state}
    end
  end

  defp requeue_refresh(state, batch) do
    case state.exports[batch.run] do
      %{epoch: epoch, failure: nil, helper: %{phase: :admitting} = helper} = record
      when epoch === batch.epoch ->
        progressed? =
          record.css_epoch != batch.css_epoch or
            Enum.any?(batch.selected, fn {target, version} ->
              row = helper.targets[target]
              not row.dirty? or row.version != version
            end)

        case Export.release_refresh(helper, batch.owner, Map.to_list(batch.selected)) do
          {:ok, helper} ->
            {{:ok, progressed?}, Shared.put(state, batch.run, %{record | helper: helper})}

          {:error, reason} ->
            {{:error, reason}, Shared.fail(state, batch.run, reason)}
        end

      _ ->
        {{:ok, false}, state}
    end
  end

  defp refresh_rows(record, helper, ids, capacity) do
    Enum.reduce_while(ids, {:ok, [], 4096}, fn id, {:ok, rows, used} ->
      row = helper.targets[id]
      descriptor = row.descriptor
      staged = helper.staged
      source = staged[descriptor.source_operation]
      lexical = staged[descriptor.lexical_operation]
      bound = if row.bound, do: staged[row.bound.operation]

      assigned = record.target_contexts[id]
      dispatch = Shared.dispatch_context(assigned.dispatch_context)
      representation = helper.manifest.targets[id].representation_id

      assignment =
        Shared.assignment(
          %{record | helper: helper},
          id,
          representation,
          %{assigned | dispatch_context: dispatch}
        )

      raw = {descriptor, row.memberships, source, lexical, bound, row.bound, assignment}

      with {:ok, bytes} <- Retained.copy_bytes(raw, max(div(capacity - used, 2), 0)),
           next = used + 4096 + 2 * bytes,
           true <- next <= capacity or {:error, {:limit, :max_retained_bytes}} do
        groups =
          Map.new(row.memberships, fn {group, _} -> {group, helper.groups[group].version} end)

        payload = %{
          target: id,
          version: row.version,
          descriptor: descriptor,
          source: source,
          lexical: lexical,
          bound: bound,
          bound_descriptor: row.bound,
          assignment: assignment,
          groups: groups
        }

        {:cont, {:ok, [payload | rows], next}}
      else
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, rows, _} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  def refresh_candidate(state, opts, job, epoch, target, version, descriptor, memberships) do
    with {:ok, owner} <- refresh_target(state, opts, job, epoch, target, version) do
      {reply, state} =
        Staging.candidate(state, opts, epoch, target, version, descriptor, memberships, owner)

      state =
        case reply do
          {:ok, version} -> update_refresh_version(state, opts.execution_lease, target, version)
          _ -> state
        end

      {reply, state}
    else
      error -> {error, state}
    end
  end

  def refresh_discovered(
        state,
        opts,
        job,
        epoch,
        target,
        version,
        groups,
        bound,
        edges,
        edges_digest
      ) do
    case refresh_target(state, opts, job, epoch, target, version) do
      {:ok, _owner} ->
        Staging.discovered(
          state,
          opts,
          epoch,
          target,
          version,
          groups,
          bound,
          edges,
          edges_digest
        )

      :superseded ->
        superseded_refresh(state, opts, epoch, target, bound)

      error ->
        {error, state}
    end
  end

  defp refresh_target(state, opts, job, epoch, target, version) do
    run = {opts[:scope], opts.generation}

    with true <- job.kind in [:fetch, :interpret, :css_settlement],
         %{epoch: ^epoch, failure: nil, helper: %{phase: :admitting, targets: targets}} <-
           state.exports[run],
         %{epoch: ^epoch, selected: selected, owner: owner} <-
           state.executions[opts.execution_lease][:export_refresh],
         true <- selected[target] === version,
         %{job: canonical} <- state.scheduler.frontier.jobs[target],
         true <- canonical.kind in [:fetch, :interpret],
         true <- Frontier.run_key(canonical) === run do
      case targets[target] do
        %{dirty?: true, version: ^version, refresh_owner: ^owner} -> {:ok, owner}
        _ -> :superseded
      end
    else
      _ -> {:error, :stale_refresh}
    end
  end

  # The refresh lost its target before discovery; its staged bound version goes too.
  defp superseded_refresh(state, opts, epoch, target, bound) do
    case Shared.change(state, opts, epoch, &Staging.superseded(&1, target, bound)) do
      {{:superseded, released}, state} ->
        Shared.discard(state.exports[{opts[:scope], opts.generation}], released)
        {:superseded, state}

      result ->
        result
    end
  end

  defp update_refresh_version(state, lease, target, version) do
    execution = state.executions[lease]
    batch = execution.export_refresh
    batch = %{batch | selected: Map.put(batch.selected, target, version)}
    %{state | executions: Map.put(state.executions, lease, %{execution | export_refresh: batch})}
  end
end
