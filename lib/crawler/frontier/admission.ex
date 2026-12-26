defmodule Crawler.Frontier.Admission do
  @moduledoc false

  alias Crawler.Frontier.Core
  alias Crawler.Frontier.Ring
  alias Crawler.Frontier.Sharing
  alias Crawler.Job
  alias Crawler.Job.Identity
  alias Crawler.Job.Outcome

  def admit(
        state,
        %Job{} = job,
        %Identity{} = identity,
        %{metadata: metadata, payload: payload}
      )
      when is_integer(metadata) and metadata >= 0 and is_integer(payload) and payload >= 0 do
    key = Core.run_key(job)
    run = Map.get(state.runs, key, Core.new_run())
    identity = Sharing.split_context(identity)
    holder = state.identities[Core.identity_key(key, identity, job)]

    cond do
      run.retired? ->
        {:error, :stale, state}

      answers?(state, holder, identity.depth) ->
        {:existing, holder, state}

      Map.has_key?(state.jobs, job.id) ->
        {:error, :job_id_reused, state}

      true ->
        first_visit = first_visit(state, holder, identity.depth)
        job = %{job | first_visit: first_visit, depth: identity.depth}
        admit_shared(state, Sharing.share(state, run, job, identity, payload), metadata)
    end
  end

  def admit(state, %Job{}, _identity, _charge), do: {:error, :unprepared_request, state}

  @doc """
  The job that an earlier visit of the page has: `{:existing, id}` if it also answers for
  a visit at the depth of `identity`, or `{:deeper, id}` if it would at that depth,
  because it is still to run.
  """
  def visited(state, key, %Identity{} = identity, kind) do
    identity = Sharing.split_context(identity)
    holder = state.identities[{key, identity.representation, identity.interpretation, kind}]

    cond do
      is_nil(holder) or state.runs[key].retired? -> nil
      answers?(state, holder, identity.depth) -> {:existing, holder}
      waiting?(state.jobs[holder]) -> {:deeper, holder}
      true -> nil
    end
  end

  # What a page links to is one step deeper than the page. So a job answers for a later
  # visit of its page only when that visit is not at a smaller depth.
  defp answers?(_state, nil, _depth), do: false
  defp answers?(state, holder, depth), do: state.jobs[holder].job.depth <= depth

  defp waiting?(%{status: :pending}), do: true
  defp waiting?(%{status: {:waiting, _dependency}}), do: true
  defp waiting?(_record), do: false

  defp first_visit(_state, nil, _depth), do: nil

  defp first_visit(state, holder, depth) do
    case state.jobs[holder].job.first_visit do
      nil -> {holder, depth}
      {first, _depth} -> {first, depth}
    end
  end

  def hold(state, key, bytes) do
    case state.runs[key] do
      nil ->
        state

      run ->
        run = %{
          run
          | metadata_bytes: run.metadata_bytes + bytes,
            context_bytes: run.context_bytes + bytes
        }

        %{
          state
          | runs: Map.put(state.runs, key, run),
            metadata_bytes: state.metadata_bytes + bytes
        }
    end
  end

  def rebind(state, id, %Identity{} = identity, opts, prepared, payload) do
    case state.jobs[id] do
      %{status: {:waiting, _}} = record ->
        rebind_waiting(state, id, record, identity, opts, prepared, payload)

      _ ->
        {:error, :stale, state}
    end
  end

  @doc "Gives a job that is still to run the smaller `depth` of a later visit."
  def bring_up(state, id, depth), do: put_in(state.jobs[id].job.depth, depth)

  def retry_unsuccessful(state, target) do
    with %{status: status, outcome: %Outcome{status: ending}} = record
         when status in [:settled, :released] and ending in [:failed, :rejected] <-
           state.jobs[target],
         %{retired?: false} = run <- state.runs[Core.run_key(record.job)],
         0 <- Map.get(run.queue_pending, Core.queue(record.job), 0),
         ^target <- state.identities[record.identity_key] do
      %{state | identities: Map.delete(state.identities, record.identity_key)}
    else
      _ -> state
    end
  end

  # What the caller charges as metadata adds to what the job keeps itself.
  defp admit_shared(state, shared, metadata) do
    %{job: job, identity: identity, run: run, context: context, active: active} = shared
    key = Core.run_key(job)
    charge = %{metadata: shared.metadata + metadata, payload: shared.payload}
    payload = charge.payload + shared.copied
    representation_key = {key, identity.representation}

    reason =
      admission_limit(
        state,
        run,
        job,
        representation_key,
        identity.representation_class,
        %{metadata: charge.metadata + context, payload: payload},
        charge.metadata + active
      )

    case reason do
      nil ->
        commit_admission(state, shared, key, charge, payload, representation_key)

      reason ->
        {:limited, reason, %{state | limited: Map.update(state.limited, reason, 1, &(&1 + 1))}}
    end
  end

  defp commit_admission(state, shared, key, charge, payload, representation_key) do
    %{job: job, identity: identity, run: run, context: context, active: active} = shared
    identity_key = Core.identity_key(key, identity, job)
    representation_id = state.representations[representation_key] || make_ref()

    growth =
      if identity.representation_class == :prepared and
           not Map.has_key?(state.representations, representation_key),
         do: 1,
         else: 0

    job = %{job | representation_id: representation_id, interpretation_id: make_ref()}

    record = %{
      job: job,
      status: :pending,
      charge: charge,
      outcome: nil,
      identity_key: identity_key,
      representation_key: representation_key,
      representation_class: identity.representation_class,
      request: shared.request,
      copy: shared.copy,
      moves: 0
    }

    queue = Core.queue(job)

    run = %{
      run
      | pending: run.pending + 1,
        representation_count: run.representation_count + growth,
        metadata_bytes: run.metadata_bytes + charge.metadata + context,
        active_metadata_bytes: run.active_metadata_bytes + charge.metadata + active,
        payload_bytes: run.payload_bytes + payload,
        queue_pending: Map.update(run.queue_pending, queue, 1, &(&1 + 1)),
        jobs: MapSet.put(run.jobs, job.id),
        pending_order: Ring.put(run.pending_order, job.id)
    }

    run = if Core.control?(job), do: %{run | controls: run.controls + 1}, else: run
    run = Core.add_pending(run, job)

    state = %{
      state
      | jobs: Map.put(state.jobs, job.id, record),
        queue_jobs:
          Map.update(
            state.queue_jobs,
            queue,
            Ring.put(Ring.new(), job.id),
            &Ring.put(&1, job.id)
          ),
        identities: Map.put(state.identities, identity_key, job.id),
        representations: Map.put(state.representations, representation_key, representation_id),
        representation_counts:
          Map.update(state.representation_counts, representation_key, 1, &(&1 + 1)),
        representation_count: state.representation_count + growth,
        runs: Map.put(state.runs, key, run),
        pending: state.pending + 1,
        metadata_bytes: state.metadata_bytes + charge.metadata + context,
        active_metadata_bytes: state.active_metadata_bytes + charge.metadata + active,
        payload_bytes: state.payload_bytes + payload
    }

    {:accepted, job, Core.refresh_run(state, key, queue)}
  end

  defp rebind_waiting(state, id, record, identity, opts, prepared, payload) do
    key = Core.run_key(record.job)
    prepared = prepared || record.job.prepared_request
    payload = payload || record.charge.payload
    identity = Sharing.split_context(identity)
    job = %{record.job | opts: opts, prepared_request: prepared, depth: identity.depth}
    {run, left, left_payload} = Sharing.leave(state.runs[key], record)
    shared = Sharing.share(state, run, job, identity, payload)
    %{job: job, identity: identity, run: run, context: context} = shared
    key = Core.run_key(job)
    representation_key = {key, identity.representation}

    # Each representation that the job was in can still have its place.
    sharer = Sharing.sharer_bytes()
    places = record.moves * sharer
    delta = max(shared.metadata - record.charge.metadata + places, 0) + sharer
    active = delta + shared.active - left
    payload_delta = shared.payload + shared.copied - record.charge.payload - left_payload

    destination = state.representations[representation_key]
    old_count = state.representation_counts[record.representation_key] - 1

    growth =
      if is_nil(destination) and identity.representation_class == :prepared, do: 1, else: 0

    released =
      if old_count == 0 and record.representation_key != representation_key and
           record.representation_class == :prepared,
         do: 1,
         else: 0

    cond do
      rebind_representations_limited?(state, key, opts, growth, released) ->
        {:limited, :max_representations, state}

      rebind_bytes_limited?(state, run, opts, delta, context, active, payload_delta) ->
        {:limited, :max_retained_bytes, state}

      true ->
        commit_rebind(
          state,
          id,
          record,
          shared,
          %{
            key: key,
            representation_key: representation_key,
            destination: destination,
            old_count: old_count,
            growth: growth,
            released: released,
            delta: delta,
            active: active,
            payload_delta: payload_delta
          }
        )
    end
  end

  defp rebind_representations_limited?(state, key, opts, growth, released) do
    state.representation_count + growth - released > state.limits.max_representations or
      (growth > released and
         state.runs[key].representation_count + growth - released >
           Map.get(opts, :max_representations, state.limits.max_representations))
  end

  defp rebind_bytes_limited?(state, run, opts, delta, context, active, payload_delta) do
    Core.retained(state) + delta + context + payload_delta > state.limits.max_retained_bytes or
      state.active_metadata_bytes + state.payload_bytes + active + payload_delta >
        state.limits.max_frontier_bytes or
      run.active_metadata_bytes + run.payload_bytes + active + payload_delta >
        Map.get(opts, :max_frontier_bytes, state.limits.max_frontier_bytes)
  end

  defp commit_rebind(state, id, record, shared, plan) do
    %{job: job, identity: identity, run: run, context: context} = shared
    %{key: key, representation_key: representation_key} = plan

    {representations, counts} =
      if plan.old_count == 0 do
        {Map.delete(state.representations, record.representation_key),
         Map.delete(state.representation_counts, record.representation_key)}
      else
        {state.representations,
         Map.put(state.representation_counts, record.representation_key, plan.old_count)}
      end

    representation = plan.destination || make_ref()
    job = %{job | representation_id: representation}
    identity_key = Core.identity_key(key, identity, job)

    identities =
      if state.identities[record.identity_key] == id,
        do: Map.delete(state.identities, record.identity_key),
        else: state.identities

    identities =
      if answers?(state, identities[identity_key], identity.depth),
        do: identities,
        else: Map.put(identities, identity_key, id)

    rep_delta = plan.growth - plan.released

    run = %{
      run
      | representation_count: run.representation_count + rep_delta,
        metadata_bytes: run.metadata_bytes + plan.delta + context,
        active_metadata_bytes: run.active_metadata_bytes + plan.active,
        payload_bytes: run.payload_bytes + plan.payload_delta
    }

    record = %{
      record
      | job: job,
        identity_key: identity_key,
        representation_key: representation_key,
        representation_class: identity.representation_class,
        request: shared.request,
        copy: shared.copy,
        moves: record.moves + 1,
        charge: %{metadata: record.charge.metadata + plan.delta, payload: shared.payload}
    }

    state = %{
      state
      | jobs: Map.put(state.jobs, id, record),
        runs: Map.put(state.runs, key, run),
        identities: identities,
        representations: Map.put(representations, representation_key, representation),
        representation_counts: Map.update(counts, representation_key, 1, &(&1 + 1)),
        representation_count: state.representation_count + rep_delta,
        metadata_bytes: state.metadata_bytes + plan.delta + context,
        active_metadata_bytes: state.active_metadata_bytes + plan.active,
        payload_bytes: state.payload_bytes + plan.payload_delta
    }

    {:ok, job, state}
  end

  defp admission_limit(
         state,
         run,
         job,
         representation_key,
         representation_class,
         charge,
         active
       ) do
    total = Core.retained(state) + charge.metadata + charge.payload
    group = Map.get(run.groups, job.logical_key, Core.new_group())

    cond do
      state.pending >= state.limits.max_pending or
          run.pending >= Job.option(job, :max_pending, state.limits.max_pending) ->
        :max_pending

      state.active_metadata_bytes + state.payload_bytes + active + charge.payload >
        state.limits.max_frontier_bytes or
          run.active_metadata_bytes + run.payload_bytes + active + charge.payload >
            Job.option(job, :max_frontier_bytes, state.limits.max_frontier_bytes) ->
        :max_frontier_bytes

      total > state.limits.max_retained_bytes ->
        :max_retained_bytes

      map_size(state.jobs) >= state.limits.max_interpretations or
          MapSet.size(run.jobs) >=
            Job.option(job, :max_interpretations, state.limits.max_interpretations) ->
        :max_interpretations

      representation_class == :prepared and
        not Map.has_key?(state.representations, representation_key) and
          (state.representation_count >= state.limits.max_representations or
             run.representation_count >=
               Job.option(job, :max_representations, state.limits.max_representations)) ->
        :max_representations

      not Map.has_key?(state.queues, Core.queue(job)) and
          map_size(state.queues) >= state.limits.max_tracked_queues ->
        :max_tracked_queues

      Core.control?(job) and
          run.controls >=
            min(
              state.limits.max_control_documents,
              Job.option(job, :max_control_documents, state.limits.max_control_documents)
            ) ->
        :max_control_documents

      Core.control?(job) and
          job.control_depth >
            min(
              state.limits.max_control_depth,
              Job.option(job, :max_control_depth, state.limits.max_control_depth)
            ) ->
        :max_control_depth

      Core.page?(job) and not group.succeeded? and Core.max_pages?(job, run) ->
        :max_pages

      true ->
        nil
    end
  end
end
