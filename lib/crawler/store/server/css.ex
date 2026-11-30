defmodule Crawler.Store.Server.Css do
  @moduledoc false

  # Stylesheet group settlement: revisions, owners, and bounded runners. Owns
  # `css_*`.

  alias Crawler.Frontier.Copies
  alias Crawler.Job
  alias Crawler.Store.Authority
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources
  alias Crawler.Store.Retained
  alias Crawler.Store.Server.Shared

  # A group's record and its places in the indexes of the Store.
  @record_bytes 768

  def handle({:schedule_css, opts, group, revision}, {worker, _}, state, _lease) do
    lease = opts[:execution_lease]
    key = {{opts[:scope], opts[:generation]}, group}

    if Authority.execution_current?(lease, worker) and
         Authority.export_writable?(opts[:scope], opts[:generation], opts[:queue], lease) do
      record = state.css_jobs[key]

      cond do
        record && record.settled == revision and opts[:scheduler_kind] != :css_settlement ->
          {:reply, {:ok, :settled}, state}

        record && record.owner && record.owner != lease ->
          record = %{record | revision: latest(record.revision, revision)}
          {:reply, {:ok, :queued}, put_css_record(state, key, record)}

        true ->
          {record, state} =
            record(state, key, opts, revision, opts[:css_obligation_receipt])

          record = %{
            record
            | owner: lease,
              revision: latest(record.revision, revision),
              active_revision: revision,
              queued?: false
          }

          keys =
            Map.get(state.css_executions, lease, Crawler.Frontier.Ring.new())
            |> Crawler.Frontier.Ring.put(key)

          state = put_css_record(state, key, record)

          {:reply, {:ok, :compute},
           %{
             state
             | css_run_jobs: index_css_run(state, key),
               css_executions: Map.put(state.css_executions, lease, keys)
           }}
      end
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle({:complete_css, lease, group, revision, outcome}, {worker, _}, state, _execution) do
    case state.executions[lease] do
      %{opts: %{scope: scope, generation: generation}} ->
        key = {{scope, generation}, group}

        case state.css_jobs[key] do
          %{owner: ^lease} = record ->
            complete_owned_css(state, lease, worker, key, record, revision, outcome)

          _ ->
            {:reply, {:error, :stale}, state}
        end

      _ ->
        {:reply, {:error, :stale}, state}
    end
  end

  @doc "What the Store keeps of one group for `opts`, and at most of their common part."
  def record_bytes(opts, limit) do
    with {:ok, bytes} <- Retained.bytes(opts, limit), do: {:ok, 2 * bytes + @record_bytes}
  end

  def cast({:css_revision, _cache, opts, group, revision, receipt}, state) do
    run = {opts[:scope], opts[:generation]}

    if Authority.export_writable?(opts[:scope], opts[:generation], opts[:queue]),
      do: {:noreply, revise(state, run, group, opts, revision, receipt)},
      else: {:noreply, state}
  end

  # The execution's receipt pays for what the revision adds. A revision is not
  # refused when that execution is gone.
  defp revise(state, run, group, opts, revision, receipt) do
    key = {run, group}
    {record, state} = record(state, key, opts, revision, receipt)
    origin = opts[:execution_lease]
    owner = record.owner || if(Authority.execution_current?(origin), do: origin)
    # A runner that fails can have started the revision itself.
    attempts = if opts[:scheduler_kind] == :css_settlement, do: record.attempts, else: 0
    revision = latest(record.revision, revision)
    record = %{record | revision: revision, owner: owner, attempts: attempts}

    pending =
      if owner || record.settled == revision,
        do: state.css_pending,
        else: Crawler.Frontier.Ring.put(state.css_pending, key)

    executions =
      if owner do
        Map.update(
          state.css_executions,
          owner,
          Crawler.Frontier.Ring.put(Crawler.Frontier.Ring.new(), key),
          &Crawler.Frontier.Ring.put(&1, key)
        )
      else
        state.css_executions
      end

    state = put_css_record(state, key, record)
    state = Crawler.Store.ExportRun.css_revision(state, run, group, revision, {receipt, origin})

    state = %{
      state
      | css_run_jobs: index_css_run(state, key),
        css_pending: pending,
        css_executions: executions
    }

    if is_nil(record.owner) and record.settled != revision, do: send(self(), :css_pending)
    state
  end

  # An execution can schedule its revision after a later one has been announced. The
  # cache has the later one, so a runner would never settle the earlier.
  defp latest({cache, known}, {cache, revision}) when known > revision, do: {cache, known}
  defp latest(_known, revision), do: revision

  def info(:css_pending, state), do: {:noreply, dispatch_css(state, 16)}

  def info({:css_runner_finished, pid, key, revision, outcome}, state) do
    case state.css_jobs[key] do
      %{runner: ^pid} = record ->
        current? = record.revision === revision

        record = %{
          record
          | settled: if(current?, do: revision, else: record.settled),
            outcome: if(current?, do: outcome, else: record.outcome),
            queued?: false,
            active_refresh?: false,
            runner: nil
        }

        record = if current?, do: %{record | attempts: 0}, else: attempted(record, outcome)
        state = put_css_record(state, key, record)
        state = report(state, elem(key, 0), outcome)
        state = Crawler.Store.ExportRun.progress(state, elem(key, 0))

        pending =
          if record.refresh_pending? or record.settled !== record.revision,
            do: Crawler.Frontier.Ring.put(state.css_pending, key),
            else: state.css_pending

        if Crawler.Frontier.Ring.size(pending) > 0, do: send(self(), :css_pending)
        {:noreply, %{state | css_pending: pending}}

      _ ->
        _ = pid
        {:noreply, state}
    end
  end

  def info({:release_css_owner, lease}, state),
    do: {:noreply, release_css_owner(state, lease, 32)}

  def schedule_export_refresh(state, job) do
    run = Crawler.Frontier.run_key(job)

    with %{automatic: automatic, failure: nil, helper: helper} when not is_nil(automatic) <-
           state.exports[run],
         %{dirty?: true, descriptor: descriptor, memberships: memberships}
         when not is_nil(descriptor) <- helper.targets[job.id],
         {group, _, _} <- :maps.next(:maps.iterator(memberships)),
         %{revision: _revision} = record <- state.css_jobs[{run, group}] do
      record = %{record | refresh_pending?: true}
      state = put_css_record(state, {run, group}, record)
      pending = Crawler.Frontier.Ring.put(state.css_pending, {run, group})
      if Crawler.Frontier.Ring.size(state.css_pending) == 0, do: send(self(), :css_pending)
      %{state | css_pending: pending}
    else
      _ -> state
    end
  end

  # A runner that was not admitted has no job to report its limit.
  defp report(state, {scope, generation}, {:error, {kind, _} = reason})
       when kind in [:limit, :deadline],
       do: Shared.stop_at_job_limit(state, settlement(scope, generation), reason)

  defp report(state, _run, _outcome), do: state

  defp settlement(scope, generation),
    do: %{kind: :css_settlement, authority: {scope, generation, nil}}

  @doc "Has a runner refresh what is left of one of `groups`, if the Store knows one."
  def refresh(state, run, groups) do
    case Enum.find(groups, &is_map_key(state.css_jobs, {run, &1})) do
      nil ->
        :unknown

      group ->
        record = %{state.css_jobs[{run, group}] | refresh_pending?: true}
        pending = Crawler.Frontier.Ring.put(state.css_pending, {run, group})
        send(self(), :css_pending)
        {:ok, %{put_css_record(state, {run, group}, record) | css_pending: pending}}
    end
  end

  @doc "Why the last revision of one of `groups` was not settled, if it was not."
  def unsettled(state, run, groups) do
    Enum.find_value(groups, fn group ->
      case state.css_jobs[{run, group}] do
        %{outcome: {:error, reason}} when reason != :stale -> reason
        _ -> nil
      end
    end)
  end

  defp index_css_run(state, {run, _group} = key),
    do:
      Map.update(
        state.css_run_jobs,
        run,
        Crawler.Frontier.Ring.put(Crawler.Frontier.Ring.new(), key),
        &Crawler.Frontier.Ring.put(&1, key)
      )

  def retire_css_group(state, run) do
    case Crawler.Frontier.Ring.take(Map.get(state.css_run_jobs, run, Crawler.Frontier.Ring.new())) do
      :empty ->
        {false,
         %{
           state
           | css_run_jobs: Map.delete(state.css_run_jobs, run),
             css_options: Map.delete(state.css_options, run)
         }}

      {:ok, key, ring} ->
        state = put_css_record(state, key, nil)
        jobs = state.css_jobs

        state = %{
          unpark_css(state, key)
          | css_jobs: jobs,
            css_pending: Crawler.Frontier.Ring.delete(state.css_pending, key),
            css_run_jobs: Map.put(state.css_run_jobs, run, ring)
        }

        {true, state}
    end
  end

  defp put_css_record(state, {run, _group} = key, record) do
    active = fn
      nil ->
        0

      row ->
        if row.revision === row.settled and not row.refresh_pending? and not row.active_refresh?,
          do: 0,
          else: 1
    end

    count = Map.get(state.css_unsettled, run, 0) + active.(record) - active.(state.css_jobs[key])

    counts =
      if count == 0,
        do: Map.delete(state.css_unsettled, run),
        else: Map.put(state.css_unsettled, run, count)

    jobs =
      if record, do: Map.put(state.css_jobs, key, record), else: Map.delete(state.css_jobs, key)

    %{state | css_jobs: jobs, css_unsettled: counts}
  end

  defp record(state, key, opts, revision, receipt) do
    case state.css_jobs[key] do
      nil -> new_record(state, key, opts, revision, receipt)
      record -> {record, state}
    end
  end

  # The CSS layer trims `opts` to the options its runner needs; the record
  # keeps them without the caller's execution authority. Most of them are those of
  # the run's first record, and the record keeps the rest. The frontier charges them
  # with the run, which keeps them until it ends.
  defp new_record(state, {run, _group}, opts, revision, receipt) do
    lease = opts[:execution_lease]
    opts = Map.drop(opts, [:execution_lease, :scheduler_kind, :css_obligation_receipt])
    {base, base_bytes, options} = base(state, run, opts)
    {shared, bytes, _seen} = Copies.share_options(opts, base, %{})

    record = %{
      owner: nil,
      revision: revision,
      active_revision: nil,
      committed: nil,
      settled: nil,
      outcome: nil,
      queued?: false,
      runner: nil,
      refresh_pending?: false,
      active_refresh?: false,
      attempts: 0,
      opts: shared
    }

    state = %{state | css_options: options}
    {record, charge(state, run, base_bytes + bytes + @record_bytes, {receipt, lease})}
  end

  @doc "Takes `bytes` out of what an execution's receipt reserved, as far as it has them."
  def spend(state, {receipt, lease}, bytes) do
    case Resources.receipt(state.resources, receipt) do
      %{capacity: capacity, actual: nil, lease: ^lease} ->
        left = max(capacity - bytes, 0)

        {_result, state} =
          ResourceManager.transition(
            state,
            Resources.narrow(state.resources, receipt, lease, left)
          )

        state

      _ ->
        state
    end
  end

  defp base(%{css_options: options}, run, opts) do
    case options do
      %{^run => base} -> {base, 0, options}
      _ -> {opts, Copies.bytes(opts), Map.put(options, run, opts)}
    end
  end

  defp charge(state, run, bytes, credit) do
    state = spend(state, credit, bytes)
    frontier = Crawler.Frontier.hold(state.scheduler.frontier, run, bytes)
    %{state | scheduler: %{state.scheduler | frontier: frontier}}
  end

  defp dispatch_css(state, 0) do
    if Crawler.Frontier.Ring.size(state.css_pending) > 0, do: send(self(), :css_pending)
    state
  end

  defp dispatch_css(state, remaining) do
    case Crawler.Frontier.Ring.take(state.css_pending) do
      :empty ->
        state

      {:ok, key, pending} ->
        dispatch_css_key(%{state | css_pending: pending}, remaining, key, state.css_jobs[key])
    end
  end

  # A group has one runner. Its end asks for another one if there is more to do.
  defp dispatch_css_key(
         state,
         remaining,
         key,
         %{owner: nil, queued?: false, runner: nil} = record
       )
       when record.revision != record.settled or record.refresh_pending? do
    if runner_slot?(state, key, record),
      do: dispatch_css_record(state, remaining, key, record, record.revision),
      else: dispatch_css(block_css(state, key), remaining - 1)
  end

  defp dispatch_css_key(state, remaining, _key, _record), do: dispatch_css(state, remaining - 1)

  defp runner_slot?(state, {run, _group}, record),
    do: Map.get(state.css_runs, run, 0) < runner_limit(Job.Options.all(record.opts))

  # A run settles at most as many stylesheet groups at once as it has workers.
  # Each runner's execution funds what it uses as it goes.
  defp runner_limit(opts), do: max(opts[:workers] || 1, 1)

  # Parks a group whose run has no free runner until one of its runners ends.
  defp block_css(state, {run, _group} = key) do
    ring = Map.get(state.css_blocked, run, Crawler.Frontier.Ring.new())
    %{state | css_blocked: Map.put(state.css_blocked, run, Crawler.Frontier.Ring.put(ring, key))}
  end

  # A freed slot returns every parked group of the run to the pending ring, so
  # a parked group that no longer needs a runner cannot hold back the others.
  defp unblock_css(state, run) do
    {ring, blocked} = Map.pop(state.css_blocked, run, Crawler.Frontier.Ring.new())

    pending =
      Enum.reduce(
        Crawler.Frontier.Ring.to_list(ring),
        state.css_pending,
        &Crawler.Frontier.Ring.put(&2, &1)
      )

    %{state | css_blocked: blocked, css_pending: pending}
  end

  defp unpark_css(state, {run, _group} = key) do
    case state.css_blocked[run] do
      nil ->
        state

      ring ->
        ring = Crawler.Frontier.Ring.delete(ring, key)

        blocked =
          if Crawler.Frontier.Ring.size(ring) == 0,
            do: Map.delete(state.css_blocked, run),
            else: Map.put(state.css_blocked, run, ring)

        %{state | css_blocked: blocked}
    end
  end

  @doc "Ends the runner that `ref` monitors and frees its run's slot."
  def runner_down(state, ref, pid) do
    case Map.pop(state.css_runners, ref) do
      {nil, _} ->
        state

      {{run, _group} = key, runners} ->
        state = state |> clear_css_runner(key, pid) |> give_up(key, pid, state.css_jobs[key])
        record = state.css_jobs[key]

        pending =
          if record && (record.settled != record.revision or record.refresh_pending?),
            do: Crawler.Frontier.Ring.put(state.css_pending, key),
            else: state.css_pending

        count = Map.get(state.css_runs, run, 1) - 1

        runs =
          if count > 0,
            do: Map.put(state.css_runs, run, count),
            else: Map.delete(state.css_runs, run)

        send(self(), :css_pending)
        unblock_css(%{state | css_runners: runners, css_pending: pending, css_runs: runs}, run)
    end
  end

  defp give_up(state, key, pid, %{runner: pid}) do
    record = attempted(state.css_jobs[key], {:error, :css_runner_failed})
    state = put_css_record(state, key, record)

    if record.attempts == 0,
      do: Crawler.Store.ExportRun.progress(state, elem(key, 0)),
      else: state
  end

  defp give_up(state, _key, _pid, _record), do: state

  # A runner that leaves the last revision without a result is started again, but not
  # without end.
  @runner_attempts 3

  defp attempted(%{attempts: attempts} = record, {:error, _})
       when attempts + 1 < @runner_attempts,
       do: %{record | attempts: attempts + 1}

  defp attempted(record, {:error, _} = outcome),
    do: %{
      record
      | settled: record.revision,
        outcome: outcome,
        refresh_pending?: false,
        attempts: 0
    }

  defp attempted(record, _outcome), do: record

  def release_css_owner(state, lease, 0) do
    send(self(), {:release_css_owner, lease})
    state
  end

  def release_css_owner(state, lease, remaining) do
    ring = Map.get(state.css_executions, lease, Crawler.Frontier.Ring.new())

    case Crawler.Frontier.Ring.take(ring) do
      :empty ->
        %{state | css_executions: Map.delete(state.css_executions, lease)}

      {:ok, key, ring} ->
        state = %{state | css_executions: Map.put(state.css_executions, lease, ring)}

        state =
          case state.css_jobs[key] do
            %{owner: ^lease} = record ->
              clear_css_owner_record(state, key, record)

            _ ->
              state
          end

        release_css_owner(state, lease, remaining - 1)
    end
  end

  defp complete_owned_css(state, lease, worker, key, record, revision, outcome) do
    if Authority.execution_current?(lease, worker) do
      current? =
        record.revision == revision and not match?({:superseded, _}, outcome) and
          outcome != :superseded

      record = %{
        record
        | owner: nil,
          active_revision: nil,
          committed:
            if(current? and match?({:ok, _}, outcome),
              do: revision,
              else: record.committed
            ),
          settled: if(current?, do: revision, else: record.settled),
          outcome: if(current?, do: outcome, else: record.outcome)
      }

      keys =
        Map.get(state.css_executions, lease, Crawler.Frontier.Ring.new())
        |> Crawler.Frontier.Ring.delete(key)

      pending =
        if current? and not record.refresh_pending?,
          do: state.css_pending,
          else: Crawler.Frontier.Ring.put(state.css_pending, key)

      state = put_css_record(state, key, record)

      state =
        if match?({:ok, _}, outcome),
          do: Crawler.Store.ExportRun.css_committed(state, elem(key, 0)),
          else: state

      state = %{
        state
        | css_executions: Map.put(state.css_executions, lease, keys),
          css_pending: pending
      }

      if not current? or record.refresh_pending?, do: send(self(), :css_pending)
      {:reply, if(current?, do: :ok, else: :superseded), state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  defp dispatch_css_record(state, remaining, key, record, revision) do
    {run, group} = key
    {scope, generation} = run

    opts =
      Map.drop(Job.Options.all(record.opts), [
        :execution_lease,
        :crawler_deadline,
        :scheduler_claim,
        :prepared_request
      ])

    if Authority.current?(scope, generation, opts[:queue]) do
      owner = self()

      {:ok, pid} =
        start_css_runner(state.ports.css_settlement, opts, group, revision, owner, key)

      ref = Process.monitor(pid)

      state = %{
        state
        | css_runners: Map.put(state.css_runners, ref, key),
          css_runs: Map.update(state.css_runs, run, 1, &(&1 + 1)),
          css_jobs:
            Map.put(state.css_jobs, key, %{
              record
              | queued?: true,
                runner: pid,
                active_refresh?: record.refresh_pending?,
                refresh_pending?: false
            })
      }

      dispatch_css(state, remaining - 1)
    else
      dispatch_css(state, remaining - 1)
    end
  end

  defp start_css_runner(settle, opts, group, revision, owner, key) do
    Task.Supervisor.start_child(Crawler.CssRunners, fn ->
      result = settle.(opts, group, revision)

      completed =
        case result do
          {:ok, actual} -> actual
          _ -> revision
        end

      send(owner, {:css_runner_finished, self(), key, completed, result})
    end)
  end

  def clear_css_runner(state, key, pid) do
    case state.css_jobs[key] do
      %{runner: ^pid} = record ->
        put_css_record(state, key, %{
          record
          | runner: nil,
            queued?: false,
            active_refresh?: false,
            refresh_pending?: record.refresh_pending? or record.active_refresh?
        })

      _ ->
        state
    end
  end

  defp clear_css_owner_record(state, key, record) do
    record = %{record | owner: nil, active_revision: nil, queued?: false}

    pending =
      if record.settled != record.revision or record.refresh_pending?,
        do: Crawler.Frontier.Ring.put(state.css_pending, key),
        else: state.css_pending

    send(self(), :css_pending)
    %{put_css_record(state, key, record) | css_pending: pending}
  end
end
