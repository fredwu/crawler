defmodule Crawler.Frontier.Claims do
  @moduledoc false

  alias Crawler.Frontier.Core
  alias Crawler.Frontier.Index
  alias Crawler.Frontier.Ring
  alias Crawler.Frontier.Sharing
  alias Crawler.Job.Outcome

  def checkout(state, queue, budget \\ 64) when is_integer(budget) and budget > 0,
    do: checkout_queue(state, queue, budget, false)

  def claim_target(state, id) do
    case state.jobs[id] do
      nil ->
        {:error, :stale, state}

      record ->
        run = state.runs[Core.run_key(record.job)]

        cond do
          is_nil(run) or run.retired? ->
            {:error, :stale, state}

          match?(%Outcome{}, record.outcome) ->
            {:terminal, record.outcome, state}

          record.status == :pending ->
            claim_pending_target(state, record, run)

          true ->
            {:waiting, state}
        end
    end
  end

  def complete(state, claim, %Outcome{} = outcome) do
    case state.claims[claim] do
      %{status: :running} = lease ->
        complete_claim(state, claim, outcome, lease)

      _ ->
        {:stale, state}
    end
  end

  def release(state, claim) do
    case state.claims[claim] do
      %{status: :running, run: key} ->
        run = state.runs[key]

        outcome =
          if run.retired?, do: run.retired_outcome, else: Outcome.new(:cancelled, :executor_down)

        {:ok, state} = complete(state, claim, outcome)
        release(state, claim)

      %{status: :settled, id: id} ->
        release_settled(state, claim, id)

      nil ->
        {:stale, state}
    end
  end

  def wait(state, id, dependency) do
    case state.jobs[id] do
      %{status: :pending} = record ->
        key = Core.run_key(record.job)
        run = Core.remove_ready(state.runs[key], record.job)
        record = %{record | status: {:waiting, dependency}}

        state = %{
          state
          | jobs: Map.put(state.jobs, id, record),
            runs: Map.put(state.runs, key, run)
        }

        {:ok, Core.refresh_run(state, key, Core.queue(record.job))}

      _ ->
        {:error, :not_pending, state}
    end
  end

  def resume(state, id, kind \\ nil) do
    case state.jobs[id] do
      %{status: {:waiting, _}} = record ->
        key = Core.run_key(record.job)
        job = if kind, do: %{record.job | kind: kind}, else: record.job
        run = Core.add_pending(state.runs[key], job)

        state = %{
          state
          | jobs: Map.put(state.jobs, id, %{record | status: :pending, job: job}),
            runs: Map.put(state.runs, key, run)
        }

        {:ok, Core.refresh_run(state, key, Core.queue(job))}

      _ ->
        {:error, :not_waiting, state}
    end
  end

  def settle_job(state, id, %Outcome{} = outcome) do
    case state.jobs[id] do
      %{status: status} = record
      when status == :pending or (is_tuple(status) and elem(status, 0) == :waiting) ->
        key = Core.run_key(record.job)
        state = Core.drop_pending(state, key, id, outcome)
        {:ok, Core.refresh_run(state, key, Core.queue(record.job))}

      _ ->
        {:stale, state}
    end
  end

  def park_claim(state, claim, dependency) do
    case state.claims[claim] do
      %{status: :running} = lease ->
        park_active_claim(state, claim, dependency, lease)

      _ ->
        {:stale, state}
    end
  end

  def take_wakeups(state, batch \\ 64) when is_integer(batch) and batch > 0,
    do: take_wakeups(state, batch, [])

  def ready?(state, queue), do: count_ready(state, queue, 1) > 0

  def ready_count(state, queue), do: count_ready(state, queue, state.limits.max_queue_tickets)

  def await_notification(state, id) do
    case state.jobs[id] do
      %{outcome: %Outcome{}} = record ->
        if Map.has_key?(record, :notification) do
          {false, state}
        else
          record = Map.put(record, :notification, :pending)
          {true, %{state | jobs: Map.put(state.jobs, id, record)}}
        end

      _ ->
        {false, state}
    end
  end

  def acknowledge_notification(state, id) do
    case state.jobs[id] do
      %{notification: :pending} = record ->
        %{state | jobs: Map.put(state.jobs, id, %{record | notification: :acknowledged})}

      _ ->
        state
    end
  end

  defp claim_pending_target(state, record, run) do
    job = record.job
    key = Core.run_key(job)
    queue = Core.queue(job)
    dir = run.dirs[queue]

    if Core.page?(job) do
      group = run.groups[job.logical_key]
      used = Core.logical_used(run, group)
      {ceiling, _sequence} = Map.fetch!(dir.groups[job.logical_key].entries, job.id)

      cond do
        not Map.has_key?(Map.fetch!(dir, Core.group_target(group)).entries, job.logical_key) ->
          run = Core.sync_group(run, job.logical_key, queue)

          {:maintenance,
           Core.refresh_queue(%{state | runs: Map.put(state.runs, key, run)}, key, queue)}

        ceiling == :infinity or ceiling > used ->
          claim_job(state, key, queue, record, %{Core.delete_ready(dir, job) | turn: :control})

        ceiling <= run.completed ->
          {:maintenance, state}

        true ->
          {:waiting, state}
      end
    else
      claim_job(state, key, queue, record, %{Core.delete_ready(dir, job) | turn: :fetch})
    end
  end

  defp checkout_queue(state, _queue, 0, _changed), do: {:maintenance, state}

  defp checkout_queue(state, queue, budget, changed) do
    ring = Map.get(state.queues, queue, Ring.new())

    case Ring.take(ring) do
      :empty ->
        if changed, do: {:maintenance, state}, else: :empty

      {:ok, key, ring} ->
        checkout_run(state, queue, budget, key, ring)
    end
  end

  defp checkout_run(state, queue, budget, key, ring) do
    run = state.runs[key]

    if is_nil(run) or run.retired? or not Core.directory_ready?(run, run.dirs[queue]) do
      state = %{state | queues: Map.put(state.queues, queue, ring)}
      checkout_queue(state, queue, budget - 1, true)
    else
      checkout_selected(state, queue, budget, key, run, ring)
    end
  end

  defp checkout_selected(state, queue, budget, key, run, ring) do
    case select(run, run.dirs[queue]) do
      {:repair, group} ->
        run = Core.sync_group(run, group, queue)
        state = Core.refresh_queue(%{state | runs: Map.put(state.runs, key, run)}, key, queue)
        checkout_queue(state, queue, budget - 1, true)

      {id, dir} ->
        state = %{state | queues: Map.put(state.queues, queue, ring)}
        claim_job(state, key, queue, state.jobs[id], dir)
    end
  end

  defp select(run, dir) do
    fetch? = Core.fetch_ready?(run, dir)
    controls? = not Index.empty?(dir.controls)

    if controls? and (dir.turn == :control or not fetch?) do
      {:ok, id, index} = Index.take(dir.controls, -1)
      {id, %{dir | controls: index, turn: :fetch}}
    else
      select_page(run, dir)
    end
  end

  defp select_page(run, dir) do
    used = run.completed + run.reserved

    {group_key, group_used} =
      cond do
        Index.eligible?(dir.counted, -1) ->
          {elem(Index.take(dir.counted, -1), 1), -1}

        Index.eligible?(dir.reserved, used - 1) ->
          {elem(Index.take(dir.reserved, used - 1), 1), used - 1}

        true ->
          {elem(Index.take(dir.fresh, used), 1), used}
      end

    group = run.groups[group_key]
    actual_used = Core.logical_used(run, group)

    if actual_used != group_used or not Index.eligible?(dir.groups[group_key], actual_used) do
      {:repair, group_key}
    else
      {:ok, id, index} = Index.take(dir.groups[group_key], actual_used)
      {id, %{dir | groups: Map.put(dir.groups, group_key, index), turn: :control}}
    end
  end

  defp claim_job(state, key, queue, record, dir) do
    job = record.job
    claim = make_ref()
    run = state.runs[key]
    claim_bytes = Core.claim_bytes()

    run = %{
      run
      | dirs: Map.put(run.dirs, queue, dir),
        pending_order: Ring.delete(run.pending_order, job.id),
        claims: Ring.put(run.claims, claim)
    }

    {record, run} = Core.charge_claim(record, run, claim_bytes)
    run = if Core.page?(job), do: Core.reserve_logical(run, job.logical_key, claim), else: run
    run = if Core.page?(job), do: Core.sync_group(run, job.logical_key, queue), else: run

    state = %{
      state
      | runs: Map.put(state.runs, key, run),
        jobs: Map.put(state.jobs, job.id, %{record | status: {:running, claim}}),
        claims: Map.put(state.claims, claim, %{id: job.id, run: key, status: :running}),
        metadata_bytes: state.metadata_bytes + claim_bytes,
        active_metadata_bytes: state.active_metadata_bytes + claim_bytes,
        stats: Map.update!(state.stats, :selected, &(&1 + 1))
    }

    {:ok, claim, job, Core.refresh_run(state, key, queue)}
  end

  defp complete_claim(state, claim, outcome, lease) do
    if state.runs[lease.run].retired? and outcome != state.runs[lease.run].retired_outcome do
      {:stale, state}
    else
      record = state.jobs[lease.id]
      run = state.runs[lease.run]
      job = record.job
      queue = Core.queue(job)

      run = %{
        run
        | pending: run.pending - 1,
          queue_pending: Map.update!(run.queue_pending, queue, &(&1 - 1))
      }

      run =
        if Core.page?(job),
          do: Core.finish_logical(run, job.logical_key, claim, outcome),
          else: run

      run = if Core.page?(job), do: Core.sync_group(run, job.logical_key, queue), else: run

      state = %{
        state
        | runs: Map.put(state.runs, lease.run, run),
          claims: Map.put(state.claims, claim, %{lease | status: :settled}),
          jobs: Map.put(state.jobs, lease.id, %{record | status: :settled, outcome: outcome}),
          pending: state.pending - 1
      }

      {:ok, Core.refresh_run(state, lease.run, queue)}
    end
  end

  defp release_settled(state, claim, id) do
    key = state.claims[claim].run
    claim_bytes = Core.claim_bytes()
    {record, run} = Core.charge_claim(state.jobs[id], state.runs[key], -claim_bytes)

    {run, held, copied} = Sharing.leave(run, record)
    active = record.charge.metadata + held
    payload = record.charge.payload + copied
    page = Core.page_bytes(record.job)
    record = put_in(record.charge.metadata, record.charge.metadata + page)

    run = %{
      run
      | claims: Ring.delete(run.claims, claim),
        released: Ring.put(run.released, id),
        payload_bytes: run.payload_bytes - payload,
        metadata_bytes: run.metadata_bytes + page,
        active_metadata_bytes: run.active_metadata_bytes - active
    }

    {:ok,
     %{
       state
       | claims: Map.delete(state.claims, claim),
         jobs: Map.put(state.jobs, id, Core.release_payload(record)),
         runs: Map.put(state.runs, key, run),
         payload_bytes: state.payload_bytes - payload,
         metadata_bytes: state.metadata_bytes + page - claim_bytes,
         active_metadata_bytes: state.active_metadata_bytes - claim_bytes - active
     }}
  end

  defp park_active_claim(state, claim, dependency, lease) do
    claim_bytes = Core.claim_bytes()
    {record, run} = Core.charge_claim(state.jobs[lease.id], state.runs[lease.run], -claim_bytes)
    job = record.job
    queue = Core.queue(job)

    run =
      if Core.page?(job),
        do: Core.finish_logical(run, job.logical_key, claim, Outcome.new(:cancelled)),
        else: run

    run = if Core.page?(job), do: Core.sync_group(run, job.logical_key, queue), else: run

    run = %{
      run
      | claims: Ring.delete(run.claims, claim),
        pending_order: Ring.put(run.pending_order, job.id)
    }

    state = %{
      state
      | claims: Map.delete(state.claims, claim),
        runs: Map.put(state.runs, lease.run, run),
        jobs: Map.put(state.jobs, job.id, %{record | status: {:waiting, dependency}}),
        metadata_bytes: state.metadata_bytes - claim_bytes,
        active_metadata_bytes: state.active_metadata_bytes - claim_bytes
    }

    {:ok, Core.refresh_run(state, lease.run, queue)}
  end

  defp take_wakeups(state, 0, queues),
    do: {Enum.reverse(queues), Ring.size(state.wakeups) > 0, state}

  defp take_wakeups(state, remaining, queues) do
    case Ring.take(state.wakeups) do
      :empty ->
        {Enum.reverse(queues), false, state}

      {:ok, queue, ring} ->
        take_wakeups(%{state | wakeups: ring}, remaining - 1, [queue | queues])
    end
  end

  defp count_ready(state, queue, cap) when cap > 0 do
    case Map.get(state.queues, queue) do
      nil -> 0
      ring -> count_ring_ready(state, queue, :gb_trees.iterator(ring.order), cap, 0)
    end
  end

  defp count_ring_ready(_state, _queue, _iter, cap, acc) when acc >= cap, do: cap

  defp count_ring_ready(state, queue, iter, cap, acc) do
    case :gb_trees.next(iter) do
      :none ->
        acc

      {_seq, key, next_iter} ->
        acc = acc + run_ready_count(state.runs[key], queue, cap - acc)
        count_ring_ready(state, queue, next_iter, cap, acc)
    end
  end

  defp run_ready_count(nil, _queue, _limit), do: 0
  defp run_ready_count(%{retired?: true}, _queue, _limit), do: 0

  defp run_ready_count(run, queue, limit) do
    case run.dirs[queue] do
      nil -> 0
      dir -> dir_ready_count(run, dir, limit)
    end
  end

  defp dir_ready_count(run, dir, limit) do
    used = run.completed + run.reserved
    count = min(Index.size(dir.controls), limit)
    count = count + count_index_groups(dir.groups, dir.counted, -1, limit - count)
    count = count + count_index_groups(dir.groups, dir.reserved, used - 1, limit - count)
    count + count_fresh_groups(dir.groups, dir.fresh, used, limit - count)
  end

  defp count_fresh_groups(_groups, _index, _used, 0), do: 0

  defp count_fresh_groups(groups, index, used, limit) do
    iter = :gb_trees.iterator_from({used + 1, 0}, index.classes)
    count_fresh_iter(groups, index, iter, used, limit, 0)
  end

  defp count_fresh_iter(_groups, _index, _iter, _used, limit, acc) when acc >= limit, do: limit

  defp count_fresh_iter(groups, index, iter, used, limit, acc) do
    case :gb_trees.next(iter) do
      :none ->
        acc

      {{max_pages, _seq}, _group_key, _next_iter} when max_pages <= used ->
        next_iter = :gb_trees.iterator_from({used + 1, 0}, index.classes)
        count_fresh_iter(groups, index, next_iter, used, limit, acc)

      {_place, group_key, next_iter} ->
        group_index = Map.fetch!(groups, group_key)
        added = count_eligible(group_index, used, limit - acc)
        next_used = if added > 0, do: used + 1, else: used
        count_fresh_iter(groups, index, next_iter, next_used, limit, acc + added)
    end
  end

  defp count_index_groups(_groups, _index, _used, 0), do: 0

  defp count_index_groups(groups, index, used, limit) do
    iter = :gb_trees.iterator_from({used + 1, 0}, index.classes)
    count_group_iter(groups, iter, used, limit, 0)
  end

  defp count_group_iter(_groups, _iter, _used, limit, acc) when acc >= limit, do: limit

  defp count_group_iter(groups, iter, used, limit, acc) do
    case :gb_trees.next(iter) do
      :none ->
        acc

      {_place, group_key, next_iter} ->
        group_index = Map.fetch!(groups, group_key)
        added = count_eligible(group_index, used, limit - acc)
        count_group_iter(groups, next_iter, used, limit, acc + added)
    end
  end

  defp count_eligible(index, -1, limit), do: min(Index.size(index), limit)

  defp count_eligible(index, used, limit) do
    iter = :gb_trees.iterator_from({used + 1, 0}, index.classes)
    count_entries(iter, limit, 0)
  end

  defp count_entries(_iter, limit, acc) when acc >= limit, do: limit

  defp count_entries(iter, limit, acc) do
    case :gb_trees.next(iter) do
      :none -> acc
      {_place, _id, next_iter} -> count_entries(next_iter, limit, acc + 1)
    end
  end
end
