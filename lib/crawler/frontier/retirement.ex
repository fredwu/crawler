defmodule Crawler.Frontier.Retirement do
  @moduledoc false

  alias Crawler.Frontier.Claims
  alias Crawler.Frontier.Core
  alias Crawler.Frontier.Ring
  alias Crawler.Job.Outcome

  def retire_run(
        state,
        key,
        outcome \\ Outcome.new(:cancelled, :run_retired),
        dispose? \\ true
      ) do
    case state.runs[key] do
      nil ->
        {:retired, state}

      run ->
        run = %{
          run
          | retired?: true,
            retired_outcome: outcome,
            dispose?: dispose?,
            queue_cursor: run.queue_order
        }

        {:retired,
         %{
           state
           | runs: Map.put(state.runs, key, run),
             stats: Map.update!(state.stats, :retired, &(&1 + 1))
         }}
    end
  end

  def retire_queue(state, queue) do
    case Map.pop(state.queue_jobs, queue) do
      {nil, _} ->
        {nil, state}

      {ring, queues} ->
        token = make_ref()

        {token,
         %{
           state
           | queue_jobs: queues,
             retired_queue_jobs: Map.put(state.retired_queue_jobs, token, ring)
         }}
    end
  end

  def retire_queue_batch(state, token, batch \\ 32),
    do: retire_queue_jobs(state, token, batch, [], [])

  def retire_claims_batch(state, key, batch \\ 64) when is_integer(batch) and batch > 0 do
    case state.runs[key] do
      %{retired?: true} -> retire_claims(state, key, batch, [])
      nil -> {:done, [], state}
      _ -> {:error, :active_run, state}
    end
  end

  def dispose_batch(state, key, batch \\ 64) when is_integer(batch) and batch > 0 do
    case state.runs[key] do
      nil -> {:done, 0, state}
      %{retired?: false} -> {:error, :active_run, state}
      _run -> dispose(state, key, batch, 0)
    end
  end

  defp retire_queue_jobs(state, token, 0, claims, ids) do
    status =
      if Ring.size(Map.get(state.retired_queue_jobs, token, Ring.new())) == 0,
        do: :done,
        else: :more

    state =
      if status == :done,
        do: %{state | retired_queue_jobs: Map.delete(state.retired_queue_jobs, token)},
        else: state

    {status, Enum.reverse(claims), Enum.reverse(ids), state}
  end

  defp retire_queue_jobs(state, token, remaining, claims, ids) do
    case Ring.take(Map.get(state.retired_queue_jobs, token, Ring.new())) do
      :empty ->
        {:done, Enum.reverse(claims), Enum.reverse(ids),
         %{state | retired_queue_jobs: Map.delete(state.retired_queue_jobs, token)}}

      {:ok, id, ring} ->
        state = %{state | retired_queue_jobs: Map.put(state.retired_queue_jobs, token, ring)}
        outcome = Outcome.new(:cancelled, :queue_retired)
        {state, claims} = retire_queue_job(state, id, outcome, claims)
        retire_queue_jobs(state, token, remaining - 1, claims, [id | ids])
    end
  end

  defp retire_queue_job(state, id, outcome, claims) do
    case state.jobs[id] do
      %{status: {:running, claim}} ->
        retire_running_job(state, claim, outcome, claims)

      %{status: status}
      when status == :pending or (is_tuple(status) and elem(status, 0) == :waiting) ->
        {:ok, state} = Claims.settle_job(state, id, outcome)
        {state, claims}

      _ ->
        {state, claims}
    end
  end

  defp retire_running_job(state, claim, outcome, claims) do
    case Claims.complete(state, claim, outcome) do
      {:ok, state} -> {state, [claim | claims]}
      _ -> {state, claims}
    end
  end

  defp retire_claims(state, key, remaining, claims) do
    run = state.runs[key]

    case Ring.take(run.claims) do
      :empty ->
        {:done, Enum.reverse(claims), state}

      _ when remaining == 0 ->
        {:more, Enum.reverse(claims), state}

      {:ok, claim, ring} ->
        state = %{state | runs: Map.put(state.runs, key, %{run | claims: ring})}
        retire_claim_entry(state, key, claim, run.retired_outcome, remaining, claims)
    end
  end

  defp retire_claim_entry(state, key, claim, outcome, remaining, claims) do
    case Claims.complete(state, claim, outcome) do
      {:ok, state} -> retire_claims(state, key, remaining - 1, [claim | claims])
      {:stale, state} -> retire_claims(state, key, remaining - 1, claims)
    end
  end

  defp dispose(state, key, remaining, count) do
    run = state.runs[key]

    cond do
      MapSet.size(run.jobs) == 0 ->
        forget_run_batch(state, key, remaining, count)

      remaining == 0 ->
        {:more, count, state}

      true ->
        dispose_next_released(state, key, run, remaining, count)
    end
  end

  defp dispose_next_released(state, key, run, remaining, count) do
    case Ring.take(run.released) do
      :empty ->
        {:waiting, count, state}

      {:ok, id, released} ->
        dispose_released(state, key, run, id, released, remaining, count)
    end
  end

  defp dispose_released(state, key, run, id, released, remaining, count) do
    record = state.jobs[id]

    if Map.get(record, :notification) == :pending do
      run = %{run | released: Ring.put(released, id)}
      state = %{state | runs: Map.put(state.runs, key, run)}
      dispose(state, key, remaining - 1, count)
    else
      state = delete_released_record(state, key, run, id, record, released)
      dispose(state, key, remaining - 1, count + 1)
    end
  end

  defp delete_released_record(state, key, run, id, record, released) do
    identities =
      if state.identities[record.identity_key] == id,
        do: Map.delete(state.identities, record.identity_key),
        else: state.identities

    references = state.representation_counts[record.representation_key] - 1

    {representations, reference_counts} =
      if references == 0,
        do:
          {Map.delete(state.representations, record.representation_key),
           Map.delete(state.representation_counts, record.representation_key)},
        else:
          {state.representations,
           Map.put(state.representation_counts, record.representation_key, references)}

    released_count =
      if references == 0 and record.representation_class == :prepared, do: 1, else: 0

    run = %{
      run
      | jobs: MapSet.delete(run.jobs, id),
        representation_count: run.representation_count - released_count,
        released: released,
        metadata_bytes: run.metadata_bytes - record.charge.metadata
    }

    %{
      state
      | runs: Map.put(state.runs, key, run),
        jobs: Map.delete(state.jobs, id),
        queue_jobs: delete_queue_job(state.queue_jobs, Core.queue(record.job), id),
        identities: identities,
        representations: representations,
        representation_counts: reference_counts,
        representation_count: state.representation_count - released_count,
        metadata_bytes: state.metadata_bytes - record.charge.metadata
    }
  end

  defp forget_run_batch(state, key, remaining, count) do
    run = state.runs[key]

    case Ring.take(run.queue_order) do
      :empty ->
        state = %{
          state
          | runs: Map.delete(state.runs, key),
            metadata_bytes: state.metadata_bytes - run.context_bytes
        }

        {:done, count, state}

      _ when remaining == 0 ->
        {:more, count, state}

      {:ok, queue, order} ->
        owners = MapSet.delete(Map.get(state.queue_runs, queue, MapSet.new()), key)
        ring = Ring.delete(Map.get(state.queues, queue, Ring.new()), key)

        {queues, owners} =
          if MapSet.size(owners) == 0,
            do: {Map.delete(state.queues, queue), Map.delete(state.queue_runs, queue)},
            else: {Map.put(state.queues, queue, ring), Map.put(state.queue_runs, queue, owners)}

        state = %{
          state
          | runs: Map.put(state.runs, key, %{run | queue_order: order}),
            queues: queues,
            queue_runs: owners
        }

        forget_run_batch(state, key, remaining - 1, count + 1)
    end
  end

  defp delete_queue_job(queues, queue, id) do
    ring = Ring.delete(Map.get(queues, queue, Ring.new()), id)
    if Ring.size(ring) == 0, do: Map.delete(queues, queue), else: Map.put(queues, queue, ring)
  end
end
