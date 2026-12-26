defmodule Crawler.Frontier.Core do
  @moduledoc false

  alias Crawler.Frontier.Copies
  alias Crawler.Frontier.Index
  alias Crawler.Frontier.Ring
  alias Crawler.Frontier.Sharing
  alias Crawler.HTTP.PreparedRequest.Equivalence
  alias Crawler.Job
  alias Crawler.Job.Outcome

  # What the Store keeps for a claim beside its job: the records of the claim, of its
  # worker, and of its execution, with their monitors, and the pages that the worker
  # can have staged. A claim has no limit of its own, so that a full frontier can
  # still run its jobs.
  @claim_bytes 4_096

  # The row of a page that ran, and its entry in the pages of its queue, beside the
  # URLs that they have. The row stays after the claim, but it is not the frontier's.
  @page_bytes 640

  def claim_bytes, do: @claim_bytes

  def page_bytes(%{logical_key: url}) when is_binary(url), do: @page_bytes + 3 * byte_size(url)
  def page_bytes(_job), do: 0

  def run_key(%{authority: {scope, generation, _queue}}), do: {scope, generation}
  def queue(%{authority: {_scope, _generation, queue}}), do: queue
  def page?(job), do: job.kind == :fetch and Job.option(job, :count_page) != false
  def control?(job), do: job.kind == :sitemap
  def bool(true), do: 1
  def bool(false), do: 0

  def max_pages?(job, run) do
    max = Job.option(job, :max_pages)
    is_integer(max) and max <= run.completed
  end

  def identity_key(key, identity, kind),
    do: {key, page_request(identity.representation), identity.interpretation, kind}

  # Two links to a page whose response is private are still links to one page.
  defp page_request({%Equivalence{private: private} = equivalence, proof})
       when not is_nil(private),
       do: {%{equivalence | private: nil}, proof}

  defp page_request(representation), do: representation

  def retained(state), do: state.metadata_bytes + state.payload_bytes

  def new_run do
    %{
      pending: 0,
      representation_count: 0,
      metadata_bytes: 0,
      active_metadata_bytes: 0,
      payload_bytes: 0,
      queue_pending: %{},
      jobs: MapSet.new(),
      pending_order: Ring.new(),
      released: Ring.new(),
      claims: Ring.new(),
      groups: %{},
      contexts: %{},
      requests: Copies.new(),
      context_bytes: 0,
      copies: Copies.new(),
      dirs: %{},
      queue_order: Ring.new(),
      queue_cursor: nil,
      queue_again?: false,
      group_tasks: Ring.new(),
      full_groups: Index.new(),
      completed: 0,
      reserved: 0,
      controls: 0,
      retired?: false,
      dispose?: true,
      retired_outcome: Outcome.new(:cancelled, :run_retired)
    }
  end

  def new_group do
    %{
      active: MapSet.new(),
      succeeded?: false,
      # The claim that earned this page its place in the page count.
      counted: nil,
      # The queues that have waiting jobs of this page, by their lowest ceiling.
      minima: Index.new(),
      # Those of them that `target` has yet to reach.
      cursor: nil,
      target: :fresh
    }
  end

  def new_dir do
    %{
      groups: %{},
      fresh: Index.new(),
      reserved: Index.new(),
      counted: Index.new(),
      controls: Index.new(),
      turn: :fetch
    }
  end

  def logical_used(run, group) do
    case group_target(group) do
      :counted -> -1
      :reserved -> run.completed + run.reserved - 1
      :fresh -> run.completed + run.reserved
    end
  end

  def group_target(group) do
    cond do
      group.succeeded? -> :counted
      MapSet.size(group.active) > 0 -> :reserved
      true -> :fresh
    end
  end

  def directory_ready?(run, dir), do: not Index.empty?(dir.controls) or fetch_ready?(run, dir)

  def fetch_ready?(run, dir) do
    used = run.completed + run.reserved

    Index.eligible?(dir.counted, -1) or Index.eligible?(dir.reserved, used - 1) or
      Index.eligible?(dir.fresh, used)
  end

  def add_pending(run, job) do
    queue = queue(job)
    dir = Map.get(run.dirs, queue, new_dir())

    if page?(job) do
      group = Map.get(run.groups, job.logical_key, new_group())
      index = Map.get(dir.groups, job.logical_key, Index.new())
      index = Index.put(index, job.id, Job.option(job, :max_pages) || :infinity)
      dir = %{dir | groups: Map.put(dir.groups, job.logical_key, index)}

      run = %{
        run
        | groups: Map.put(run.groups, job.logical_key, group),
          dirs: Map.put(run.dirs, queue, dir),
          queue_order: Ring.put(run.queue_order, queue)
      }

      sync_group(run, job.logical_key, queue)
    else
      dir = %{dir | controls: Index.put(dir.controls, job.id, :infinity)}
      %{run | dirs: Map.put(run.dirs, queue, dir), queue_order: Ring.put(run.queue_order, queue)}
    end
  end

  def remove_ready(run, job) do
    queue = queue(job)
    dir = run.dirs[queue]

    run = %{run | dirs: Map.put(run.dirs, queue, delete_ready(dir, job))}
    if page?(job), do: sync_group(run, job.logical_key, queue), else: run
  end

  def delete_ready(dir, job) do
    if page?(job),
      do: %{dir | groups: Map.update!(dir.groups, job.logical_key, &Index.delete(&1, job.id))},
      else: %{dir | controls: Index.delete(dir.controls, job.id)}
  end

  def reserve_logical(run, key, claim) do
    group = run.groups[key]
    extra = if not group.succeeded? and MapSet.size(group.active) == 0, do: 1, else: 0
    group = %{group | active: MapSet.put(group.active, claim)}
    %{run | groups: Map.put(run.groups, key, group), reserved: run.reserved + extra}
  end

  def finish_logical(run, key, claim, outcome) do
    group = run.groups[key]
    previously_reserved? = not group.succeeded? and MapSet.size(group.active) > 0

    succeeded? =
      group.succeeded? or
        (outcome.status == :succeeded and not Outcome.uncounted?(outcome))

    extra = if not group.succeeded? and succeeded?, do: 1, else: 0

    group = %{
      group
      | active: MapSet.delete(group.active, claim),
        succeeded?: succeeded?,
        counted: if(extra == 1, do: claim, else: group.counted)
    }

    reserved? = not group.succeeded? and MapSet.size(group.active) > 0
    difference = bool(reserved?) - bool(previously_reserved?)

    %{
      run
      | groups: Map.put(run.groups, key, group),
        completed: run.completed + extra,
        reserved: run.reserved + difference
    }
  end

  def sync_group(run, key, queue) do
    group = run.groups[key]
    target = group_target(group)
    dir = run.dirs[queue]
    index = dir.groups[key]
    minima = Index.delete(group.minima, queue)
    cursor = if group.target != target, do: minima, else: group.cursor
    cursor = if cursor, do: Index.delete(cursor, queue), else: nil
    cursor = if cursor && Index.empty?(cursor), do: nil, else: cursor

    dir =
      Enum.reduce(
        [:fresh, :reserved, :counted],
        dir,
        &Map.update!(&2, &1, fn idx -> Index.delete(idx, key) end)
      )

    largest = Index.maximum(index)

    dir =
      if is_nil(largest), do: dir, else: Map.update!(dir, target, &Index.put(&1, key, largest))

    minimum = Index.minimum(index)
    minima = if is_nil(minimum), do: minima, else: Index.put(minima, queue, minimum)
    group = %{group | target: target, cursor: cursor, minima: minima}
    full_groups = Index.delete(run.full_groups, key)
    minimum = Index.minimum(minima)

    full_groups =
      if not group.succeeded? and not is_nil(minimum),
        do: Index.put(full_groups, key, minimum),
        else: full_groups

    tasks = if cursor, do: Ring.put(run.group_tasks, key), else: Ring.delete(run.group_tasks, key)

    %{
      run
      | groups: Map.put(run.groups, key, group),
        dirs: Map.put(run.dirs, queue, dir),
        full_groups: full_groups,
        group_tasks: tasks
    }
  end

  def refresh_run(state, key, queue \\ nil) do
    run = state.runs[key]
    again = run.queue_again? or not is_nil(run.queue_cursor)
    cursor = run.queue_cursor || run.queue_order

    queue = queue || first_queue(run.queue_order)
    cursor = if queue, do: Ring.delete(cursor, queue), else: cursor
    {cursor, again} = next_queue_cursor(run, cursor, queue, again)

    state = %{
      state
      | runs: Map.put(state.runs, key, %{run | queue_cursor: cursor, queue_again?: again})
    }

    if queue, do: refresh_queue(state, key, queue), else: state
  end

  def refresh_queue(state, key, queue) do
    run = state.runs[key]
    ring = Map.get(state.queues, queue, Ring.new())

    ring =
      if not run.retired? and directory_ready?(run, run.dirs[queue]),
        do: Ring.put(ring, key),
        else: Ring.delete(ring, key)

    owners = Map.update(state.queue_runs, queue, MapSet.new([key]), &MapSet.put(&1, key))

    %{
      state
      | queues: Map.put(state.queues, queue, ring),
        wakeups: Ring.put(state.wakeups, queue),
        queue_runs: owners,
        stats: Map.update!(state.stats, :group_updates, &(&1 + 1))
    }
  end

  def charge_claim(record, run, bytes) do
    charge = Map.update!(record.charge, :metadata, &(&1 + bytes))

    run = %{
      run
      | metadata_bytes: run.metadata_bytes + bytes,
        active_metadata_bytes: run.active_metadata_bytes + bytes
    }

    {%{record | charge: charge}, run}
  end

  def release_payload(record) do
    job =
      struct!(
        Job,
        Map.take(record.job, [
          :id,
          :kind,
          :authority,
          :logical_id,
          :logical_key,
          :representation_id,
          :interpretation_id,
          :source_revision,
          :first_visit,
          :depth,
          :control_depth
        ])
      )

    %{
      record
      | job: job,
        status: :released,
        charge: %{record.charge | payload: 0},
        request: nil,
        copy: nil
    }
  end

  def drop_pending(state, key, id, outcome) do
    record = state.jobs[id]
    run = state.runs[key]
    job = record.job
    run = if record.status == :pending, do: remove_ready(run, job), else: run
    {run, held, copied} = Sharing.leave(run, record)
    active = record.charge.metadata + held
    payload = record.charge.payload + copied

    run = %{
      run
      | pending: run.pending - 1,
        payload_bytes: run.payload_bytes - payload,
        active_metadata_bytes: run.active_metadata_bytes - active,
        queue_pending: Map.update!(run.queue_pending, queue(job), &(&1 - 1)),
        pending_order: Ring.delete(run.pending_order, id),
        released: Ring.put(run.released, id)
    }

    record = release_payload(%{record | status: :settled, outcome: outcome})

    %{
      state
      | runs: Map.put(state.runs, key, run),
        jobs: Map.put(state.jobs, id, record),
        pending: state.pending - 1,
        payload_bytes: state.payload_bytes - payload,
        active_metadata_bytes: state.active_metadata_bytes - active,
        stats: Map.update!(state.stats, :settled, &(&1 + 1))
    }
  end

  defp first_queue(order) do
    case Ring.take(order) do
      :empty -> nil
      {:ok, first, _} -> first
    end
  end

  defp next_queue_cursor(run, cursor, queue, again) do
    cond do
      Ring.size(cursor) > 0 ->
        {cursor, again}

      again ->
        rest = if queue, do: Ring.delete(run.queue_order, queue), else: run.queue_order
        {if(Ring.size(rest) == 0, do: nil, else: rest), false}

      true ->
        {nil, false}
    end
  end
end
