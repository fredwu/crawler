defmodule Crawler.Store.ExportRun.Staging do
  @moduledoc false

  alias Crawler.Export.Plan
  alias Crawler.Frontier
  alias Crawler.Frontier.Copies
  alias Crawler.Job
  alias Crawler.Job.Outcome
  alias Crawler.Store.Authority
  alias Crawler.Store.Export
  alias Crawler.Store.ExportRun.Shared
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources
  alias Crawler.Store.Retained

  def target_reply(state, opts, job, receipt, command) do
    worker = state.executions[opts.execution_lease].worker
    key = {opts[:scope], opts.generation}

    with true <- Authority.resource_current?(receipt, opts.execution_lease, worker),
         %{kind: :snapshot, actual: nil, capacity: capacity} <-
           Resources.receipt(state.resources, receipt),
         {:ok, payload} <- target_payload(state.exports[key], job, command),
         payload =
           if(command == :context and is_map(payload),
             do: Map.put(payload, :context_receipt, receipt),
             else: payload
           ),
         {:ok, retained} <- Retained.bytes(payload, capacity),
         {:ok, copy} <- Retained.copy_bytes(payload, capacity),
         required = max(retained, copy) + 512,
         true <- required <= capacity or {:error, {:limit, :max_retained_bytes}} do
      case ResourceManager.transition(
             state,
             Resources.commit(state.resources, receipt, opts.execution_lease, required)
           ) do
        {:ok, state} -> {{:ok, payload}, state}
        {error, state} -> {error, state}
      end
    else
      false -> {{:error, :stale_resource}, state}
      {:error, _} = error -> {error, state}
      _ -> {{:error, :unfunded_export_reply}, state}
    end
  end

  defp target_payload(nil, _job, :context), do: {:ok, nil}

  defp target_payload(%{failure: reason}, _job, _command) when not is_nil(reason),
    do: {:error, reason}

  defp target_payload(
         %{helper: %{finalizer: %{id: id}}} = record,
         %{kind: :finalize, id: id} = job,
         :context
       ),
       do: context_payload(record, job)

  defp target_payload(_record, %{kind: :finalize}, :context),
    do: {:error, :stale_finalizer}

  defp target_payload(record, job, :context), do: context_payload(record, job)

  defp target_payload(%{epoch: epoch} = record, job, {:source_info, epoch}) do
    response = record.helper.manifest.responses[job.representation_id]

    info =
      if response,
        do: %{response: response, plan: record.helper.staged[response.source_handle]}

    {:ok, info}
  end

  defp target_payload(_record, _job, _command), do: {:error, :stale_export}

  defp context_payload(record, job) do
    payload =
      Map.put(Shared.context(record), :job, %{
        job
        | opts: %{},
          prepared_request: nil,
          logical_key: nil
      })

    if job.kind in [:fetch, :interpret],
      do: {:ok, Map.put(payload, :assignment, Shared.assignment(record, job))},
      else: {:ok, payload}
  end

  defp share_dispatch(%{dispatch_base: nil} = record, dispatch) do
    with {:ok, bytes} <- Retained.copy_bytes(dispatch, record.limits.max_manifest_bytes),
         {:ok, helper} <- Export.charge(record.helper, bytes),
         do: {:ok, {dispatch, 0}, %{record | helper: helper, dispatch_base: dispatch}}
  end

  defp share_dispatch(record, dispatch) do
    {dispatch, bytes, _seen} = Copies.share_options(dispatch, record.dispatch_base, %{})
    {:ok, {dispatch, bytes}, record}
  end

  defp remember_context(record, job, final_url) do
    if Map.has_key?(record.target_contexts, job.id) do
      {:ok, record}
    else
      opts = Job.options(job)

      dispatch =
        opts
        |> Crawler.Options.strip_export_dispatch()
        |> Map.put(:force, false)
        |> Map.put(:depth, opts.depth + 1)
        |> Map.put(:referrer_url, final_url)
        |> Map.put(:alias_url, final_url)
        |> Crawler.Cookies.assign_landed_site(final_url)

      dispatch =
        if dispatch[:worker_base] === opts.url,
          do: Map.put(dispatch, :worker_base, final_url),
          else: dispatch

      with {:ok, {_dispatch, own} = shared, record} <- share_dispatch(record, dispatch),
           %{public_id: public, discovery_mode: mode} = Shared.assignment(record, job),
           assigned = %{public_id: public, discovery_mode: mode, dispatch_context: shared},
           {:ok, bytes} <- assigned_bytes(record, assigned),
           {:ok, helper} <- Export.charge(record.helper, bytes + own) do
        {:ok,
         %{
           record
           | helper: helper,
             target_contexts: Map.put(record.target_contexts, job.id, assigned)
         }}
      end
    end
  end

  # The Manifest's record of the target pays for its ID.
  defp assigned_bytes(record, assigned) do
    limit = record.limits.max_manifest_bytes

    with {:error, _} <- Plan.entry(nil, assigned, limit, [:dispatch_context]),
         do: {:error, {:limit, :max_manifest_bytes}}
  end

  def source(state, opts, epoch, job, operation, content_type, final_url) do
    Shared.change(
      state,
      opts,
      epoch,
      fn record ->
        with %{source_revision: revision} when is_reference(revision) <-
               state.executions[opts.execution_lease],
             %{source_revision: ^revision} = plan <- record.helper.staged[operation],
             :ok <-
               validate_source_witness(
                 state.executions[opts.execution_lease],
                 record,
                 job,
                 operation,
                 plan,
                 content_type,
                 final_url
               ),
             {:ok, helper} <- Shared.admit(record.helper, epoch, job),
             {:ok, helper} <-
               register_response(helper, epoch, job, operation, content_type, final_url),
             record = Shared.settling(%{record | helper: helper}, job.id),
             {:ok, record} <- remember_context(record, job, final_url) do
          {:reply, :ok, record}
        else
          {:error, _} = error -> error
          _ -> {:error, :source_revision_mismatch}
        end
      end,
      true
    )
  end

  defp validate_source_witness(
         execution,
         record,
         job,
         operation,
         plan,
         content_type,
         final_url
       ) do
    case record.helper.manifest.responses[job.representation_id] do
      %{source_handle: ^operation} ->
        Crawler.Store.SourceWitness.validate_existing(execution, plan, content_type, final_url)

      _ ->
        Crawler.Store.SourceWitness.validate_registration(
          execution,
          plan,
          content_type,
          final_url
        )
    end
  end

  defp register_response(helper, epoch, job, operation, content_type, final_url) do
    case helper.manifest.responses[job.representation_id] do
      nil ->
        Export.response(helper, epoch, job.id, operation, content_type, final_url)

      response ->
        with {:ok, online} <- Crawler.Export.Paths.online(final_url),
             true <-
               (response.source_handle === operation and
                  response.source_revision === helper.staged[operation].source_revision and
                  response.content_type === Crawler.Export.Paths.content_type(content_type) and
                  response.url === online) or {:error, :source_witness_mismatch},
             do: {:ok, helper}
    end
  end

  def candidate(state, opts, epoch, target, version, descriptor, memberships, owner \\ nil) do
    case candidate_once(state, opts, epoch, target, version, descriptor, memberships, owner) do
      {{:error, :stale_group_version}, state} when is_nil(owner) ->
        retry_initial_candidate(state, opts, epoch, target, version, descriptor, memberships)

      result ->
        result
    end
  end

  defp retry_initial_candidate(state, opts, epoch, target, version, descriptor, memberships) do
    execution = state.executions[opts.execution_lease]

    with {:ok, bytes} <- Retained.copy_bytes(memberships, opts.max_manifest_bytes) do
      case ResourceManager.transition(
             state,
             Resources.reserve(
               ResourceManager.ledger(state),
               execution.arena,
               opts.execution_lease,
               :scratch,
               bytes + 4096,
               self()
             )
           ) do
        {{:ok, receipt}, state} ->
          case Shared.adopt_owner(state, receipt, execution.worker) do
            {:ok, ^receipt, state} ->
              {result, state} =
                retry_current_memberships(
                  state,
                  opts,
                  epoch,
                  target,
                  version,
                  descriptor,
                  memberships
                )

              {result, ResourceManager.release_owner(state, receipt)}

            {error, state} ->
              {error, state}
          end

        {error, state} ->
          {ResourceManager.credit_reply(state, error, opts.execution_lease), state}
      end
    else
      error -> {error, state}
    end
  end

  defp retry_current_memberships(state, opts, epoch, target, version, descriptor, memberships) do
    groups = state.exports[{opts[:scope], opts.generation}].helper.groups

    current =
      Enum.reduce_while(memberships, {:ok, %{}}, fn {id, _}, {:ok, found} ->
        case groups[id] do
          %{version: version} -> {:cont, {:ok, Map.put(found, id, version)}}
          _ -> {:halt, {:error, :unknown_css_group}}
        end
      end)

    with {:ok, current} <- current do
      case candidate_once(state, opts, epoch, target, version, descriptor, current, nil) do
        {{:ok, _}, state} -> {:superseded, state}
        result -> result
      end
    else
      error -> {error, state}
    end
  end

  defp candidate_once(state, opts, epoch, target, version, descriptor, memberships, owner) do
    Shared.change(
      state,
      opts,
      epoch,
      fn record ->
        with %{public_id: public} <- record.target_contexts[target],
             true <-
               (is_map(descriptor) and descriptor[:public_id] === public) or
                 {:error, :invalid_public_id} do
          descriptor = %{descriptor | public_id: public}

          case Export.candidate(record.helper, target, version, descriptor, memberships, owner) do
            {status, next_version, helper} when status in [:ok, :existing] ->
              {:reply, {:ok, next_version}, %{record | helper: helper}}

            error ->
              error
          end
        else
          nil -> {:error, :missing_target_source}
          error -> error
        end
      end,
      true
    )
  end

  # The files of released plans are discarded only once the owner has committed
  # the decision that released them.
  def discovered(
        state,
        opts,
        epoch,
        target,
        version,
        groups,
        bound,
        edges,
        edges_digest \\ nil
      ) do
    result =
      Shared.change(
        state,
        opts,
        epoch,
        fn record ->
          case Export.discovered(
                 record.helper,
                 target,
                 version,
                 groups,
                 bound,
                 edges,
                 edges_digest
               ) do
            {:ok, helper, released} ->
              with {:ok, record} <- Shared.rested(%{record | helper: helper}, target),
                   do: {:reply, {:ok, released}, record}

            {:existing, helper} ->
              {:reply, {:ok, []}, %{record | helper: helper}}

            {:superseded, helper} ->
              superseded(%{record | helper: helper}, target, bound)

            error ->
              error
          end
        end,
        true
      )

    case result do
      {{status, released}, state} when status in [:ok, :superseded] ->
        Shared.discard(state.exports[{opts[:scope], opts.generation}], released)
        {status, state}

      result ->
        result
    end
  end

  # A discovery that was superseded leaves the bound version it staged unused.
  def superseded(record, target, bound) do
    prefix = assignment_prefix(record, target)

    with {:ok, helper, released} <- Export.discard_bound(record.helper, target, bound, prefix),
         do: {:reply, {:superseded, released}, %{record | helper: helper}}
  end

  defp assignment_prefix(record, target) do
    case record.target_contexts[target] do
      %{} = assigned -> Shared.bound_prefix(assigned)
      nil -> nil
    end
  end

  def settle(state, %{kind: kind} = job, outcome) when kind in [:fetch, :interpret] do
    key = Crawler.Frontier.run_key(job)

    case state.exports[key] do
      nil ->
        {:ok, state}

      # A failed export holds no reservation for the growth and no longer closes.
      %{failure: failure} when not is_nil(failure) ->
        {:ok, state}

      record ->
        with {:ok, helper} <- Shared.admit(record.helper, record.epoch, job),
             {:ok, helper} <- Shared.settle_helper(helper, record.epoch, job.id, outcome),
             {:ok, record} <- Shared.rested(%{record | helper: helper}, job.id) do
          record = Shared.settling(record, job.id)
          {:ok, Shared.progress(Shared.put(state, key, record), key)}
        else
          error -> error
        end
    end
  end

  def settle(state, %{kind: :finalize} = job, %Outcome{status: status} = outcome) do
    key = Frontier.run_key(job)

    case state.exports[key] do
      %{helper: %{finalizer: %{id: target}}} = record when target === job.id ->
        if status == :succeeded and record.helper.manifest.state == :ready,
          do: {:ok, state},
          else: {:ok, Shared.fail(state, key, outcome.reason || :finalizer_failed)}

      _ ->
        {:ok, state}
    end
  end

  def settle(state, job, _outcome), do: {:ok, Shared.progress(state, Frontier.run_key(job))}
end
