defmodule Crawler.Store.Server.Exports do
  @moduledoc false

  # Managed export commands, drivers, and filesystem messages, and the source
  # cache requests of managed exports. Owns `export_*` scheduling; export run
  # records live in `Crawler.Store.ExportRun`.

  alias Crawler.Job
  alias Crawler.Store.Authority
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources
  alias Crawler.Store.Server.Completion
  alias Crawler.Store.Server.Jobs
  alias Crawler.Store.Server.Shared

  def handle({:export_status, opts, paused?}, _from, state, lease) when is_boolean(paused?) do
    if Shared.current_work?(state, lease, opts[:scope], opts[:generation], opts[:queue]),
      do: {:reply, Crawler.Store.ExportRun.status(state, opts, paused?), state},
      else: {:reply, Crawler.Store.ExportRun.retired_status(state, opts, paused?), state}
  end

  def handle({:close_export, opts}, _from, state, lease) do
    if Shared.current_work?(state, lease, opts[:scope], opts[:generation], opts[:queue]) do
      {reply, state} = Crawler.Store.ExportRun.close(state, opts)
      {:reply, reply, state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle({:await_finalizer, target, deadline}, from, state, _lease) do
    with %{job: %{kind: :finalize} = job, status: {:waiting, :finalizer_driver}} <-
           state.scheduler.frontier.jobs[target],
         key = Crawler.Frontier.run_key(job),
         %{helper: %{finalizer: %{id: ^target}}, failure: nil} <- state.exports[key],
         {:ok, bytes} <- Jobs.direct_waiter_capacity(state, Job.options(job), deadline),
         {:ok, frontier} <- Crawler.Frontier.resume(state.scheduler.frontier, target) do
      state = %{
        state
        | scheduler: %{state.scheduler | frontier: frontier},
          waiting_bytes: state.waiting_bytes + bytes
      }

      {:noreply,
       Shared.schedule_frontier(Jobs.enroll_direct(state, from, target, deadline, true, bytes))}
    else
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :stale_finalizer}, state}
    end
  end

  def handle({:export, opts, command}, {worker, _} = from, state, _lease) do
    with true <- Shared.current_claim_execution?(state, opts, worker),
         %{worker: claimant, job: %{id: target}} <-
           state.scheduler_workers[opts[:scheduler_claim]],
         true <-
           claimant === worker or claimant === state.executions[opts.execution_lease].observer,
         true <- target == opts[:target_handle],
         %{job: job} <- state.scheduler.frontier.jobs[target] do
      export_request(state, opts, job, command, from)
    else
      _ ->
        {:reply, {:error, :stale},
         Shared.reject_export_pregrant(state, {:export, opts, command}, worker)}
    end
  end

  def handle({:source_cache, opts, command} = request, {worker, _}, state, _lease) do
    if Shared.current_source_execution?(state, opts, worker) do
      {reply, state} = Crawler.Store.SourceManager.request(state, opts, command, worker)
      {:reply, reply, state}
    else
      {:reply, {:error, :stale}, Shared.reject_source_pregrant(state, request, worker)}
    end
  end

  def handle({:source_witness, opts, witness, receipt}, {worker, _}, state, _lease) do
    if Shared.current_source_execution?(state, opts, worker) do
      {reply, state} = Crawler.Store.SourceWitness.record(state, opts, witness, receipt, worker)
      {:reply, reply, state}
    else
      {:reply, {:error, :stale},
       Shared.release_rejected_pregrant(state, opts, worker, receipt, :response)}
    end
  end

  def cast({:export_waiter_done, reference, worker}, state),
    do: {:noreply, Crawler.Store.ExportRun.cancel_waiter(state, reference, worker)}

  def info({:export_close_retry, key}, state),
    do: {:noreply, Crawler.Store.ExportRun.progress(state, key)}

  def info(:export_pending, state) do
    state = drive_exports(%{state | export_scheduled?: false}, 16)
    {:noreply, Crawler.Store.ExportRun.schedule_pending(state)}
  end

  def info({:crawler_export_finalized, monitor, nonce, pid, result}, state),
    do: {:noreply, Crawler.Store.ExportRun.driver_result(state, monitor, nonce, pid, result)}

  def info({:export_source_ready, run}, state),
    do: {:noreply, Crawler.Store.ExportSource.drain(state, run)}

  def info({:crawler_filesystem_staged, pid, operation, result}, state),
    do: {:noreply, Crawler.Store.ExportRun.staged(state, pid, operation, result)}

  def info(:source_cache_pending, state),
    do: {:noreply, Crawler.Store.SourceManager.drain(state)}

  def info(:source_cache_refund, state),
    do: {:noreply, Crawler.Store.SourceManager.refund(state)}

  def info({:activate_export_filesystem, key, nonce, pid}, state),
    do: {:noreply, Crawler.Store.ExportRun.activate(state, key, nonce, pid)}

  def info({:crawler_filesystem_acquired, nonce, pid, result}, state),
    do: {:noreply, Crawler.Store.ExportRun.acquired(state, nonce, pid, result)}

  def info({:crawler_filesystem_terminal, pid, nonce, operation, result}, state) do
    {:noreply, Crawler.Store.ExportRun.terminal_result(state, pid, nonce, operation, result)}
  end

  def info({:release_export_command, opts, worker, receipt}, state),
    do: {:noreply, Shared.release_rejected_pregrant(state, opts, worker, receipt, :response)}

  def info({:release_source_witness, receipt}, state),
    do: {:noreply, ResourceManager.release_owner(state, receipt)}

  defp export_request(state, opts, job, {:target_reply, receipt, {:source_info, epoch}}, from),
    do: Crawler.Store.ExportSource.info(state, opts, job, receipt, epoch, from)

  defp export_request(state, opts, job, command, _from) do
    {reply, state} = export_transition(state, opts, job, command)
    {:reply, reply, state}
  end

  defp export_transition(state, opts, job, {:target_reply, receipt, command}),
    do: Crawler.Store.ExportRun.target_reply(state, opts, job, receipt, command)

  defp export_transition(state, opts, job, {:prepare, epoch, token, cursor}),
    do: Crawler.Store.ExportRun.prepare(state, opts, job, epoch, token, cursor)

  defp export_transition(state, opts, job, {:funded_reply, receipt, {:seal, epoch, token}}),
    do: Crawler.Store.ExportRun.seal(state, opts, job, receipt, epoch, token)

  defp export_transition(
         state,
         opts,
         job,
         {:funded_reply, receipt, {:sealed, epoch, seal, cursor}}
       ),
       do: Crawler.Store.ExportRun.sealed(state, opts, job, receipt, epoch, seal, cursor)

  defp export_transition(
         state,
         opts,
         job,
         {:funded_reply, receipt, {:refresh_batch, epoch, limit, metadata}}
       ),
       do:
         Crawler.Store.ExportRun.refresh_batch(state, opts, job, receipt, epoch, limit, metadata)

  defp export_transition(
         state,
         opts,
         job,
         {:funded_command, receipt, workspace, command} = envelope
       ) do
    worker = state.executions[opts.execution_lease].worker
    send(self(), {:release_export_command, Map.take(opts, [:execution_lease]), worker, receipt})

    with true <- Authority.resource_current?(workspace, opts.execution_lease, worker),
         %{kind: :scratch, actual: nil, capacity: size} when size >= 98_304 <-
           Resources.receipt(state.resources, workspace),
         %{kind: :response, actual: actual, copy_bytes: copy, holders: holders}
         when is_integer(actual) and is_integer(copy) <-
           Resources.receipt(state.resources, receipt),
         %{status: :pending, lease: lease, origin: ^worker} when lease === opts.execution_lease <-
           holders[self()],
         {:ok, _} <- Crawler.Store.Retained.bytes({:export, opts, envelope}, actual),
         {:ok, _} <- Crawler.Store.Retained.copy_bytes({:export, opts, envelope}, copy) do
      export_funded_command(state, opts, job, command)
    else
      # A command that is larger than what the Store measures, or than its credit.
      {:error, {:limit, _key}} = error -> {error, state}
      _ -> {{:error, :unfunded_export_command}, state}
    end
  end

  defp export_transition(state, opts, job, {:commit, epoch, token, seal, prepared, operation}) do
    case Crawler.Store.ExportRun.commit(state, opts, job, epoch, token, seal, prepared, operation) do
      {{:ok, :committed} = reply, state} ->
        state =
          Completion.complete_scheduler_claim(
            state,
            opts.scheduler_claim,
            Crawler.Job.Outcome.new(:succeeded),
            :completion
          )

        {reply, state}

      result ->
        result
    end
  end

  defp export_transition(state, opts, _job, {:filesystem, epoch, reference, receipt}),
    do: Crawler.Store.ExportRun.filesystem(state, opts, epoch, reference, receipt)

  defp export_transition(state, opts, _job, {:write, epoch, operation, plan, credit, rendered}),
    do: Crawler.Store.ExportRun.write(state, opts, epoch, operation, plan, credit, rendered)

  defp export_transition(state, opts, job, {:written, epoch, operation, ticket, rendered}),
    do: Crawler.Store.ExportRun.written(state, opts, job, epoch, operation, ticket, rendered)

  defp export_transition(state, opts, _job, {:refresh_release, epoch, receipt}),
    do: Crawler.Store.ExportRun.release_refresh(state, opts, epoch, receipt)

  defp export_transition(state, opts, _job, {:refresh_failed, epoch, reason}),
    do: {:ok, Crawler.Store.ExportRun.refresh_failed(state, opts, epoch, reason)}

  defp export_transition(state, _opts, _job, _command),
    do: {{:error, :invalid_export_command}, state}

  defp export_funded_command(state, opts, job, {:arm, epoch}),
    do: Crawler.Store.ExportRun.arm(state, opts, job, epoch)

  defp export_funded_command(state, opts, _job, {:group_versions, epoch, groups, receipt}),
    do: Crawler.Store.ExportRun.group_versions(state, opts, epoch, groups, receipt)

  defp export_funded_command(
         state,
         opts,
         job,
         {:refresh_candidate, epoch, target, version, descriptor, memberships}
       ),
       do:
         Crawler.Store.ExportRun.refresh_candidate(
           state,
           opts,
           job,
           epoch,
           target,
           version,
           descriptor,
           memberships
         )

  defp export_funded_command(
         state,
         opts,
         job,
         {:refresh_discovered, epoch, target, version, groups, bound, edges}
       ),
       do:
         Crawler.Store.ExportRun.refresh_discovered(
           state,
           opts,
           job,
           epoch,
           target,
           version,
           groups,
           bound,
           edges
         )

  defp export_funded_command(state, opts, job, {:source, epoch, operation, type, final_url}) do
    case Crawler.Store.ExportRun.source(state, opts, epoch, job, operation, type, final_url) do
      {:ok, state} ->
        {:ok, Crawler.Store.ExportSource.registered(state, opts, job.representation_id)}

      result ->
        result
    end
  end

  defp export_funded_command(
         state,
         opts,
         job,
         {:candidate, epoch, version, descriptor, memberships}
       ),
       do:
         Crawler.Store.ExportRun.candidate(
           state,
           opts,
           epoch,
           job.id,
           version,
           descriptor,
           memberships
         )

  defp export_funded_command(
         state,
         opts,
         job,
         {:discovered, epoch, version, groups, bound, edges, edges_digest}
       ),
       do:
         Crawler.Store.ExportRun.discovered(
           state,
           opts,
           epoch,
           job.id,
           version,
           groups,
           bound,
           edges,
           edges_digest
         )

  defp export_funded_command(
         state,
         opts,
         job,
         {:discovered, epoch, version, groups, bound, edges}
       ),
       do:
         Crawler.Store.ExportRun.discovered(
           state,
           opts,
           epoch,
           job.id,
           version,
           groups,
           bound,
           edges,
           nil
         )

  defp export_funded_command(state, _opts, _job, _command),
    do: {{:error, :invalid_export_command}, state}

  defp drive_exports(state, 0), do: state

  defp drive_exports(state, remaining) do
    case Crawler.Store.ExportRun.next_driver(state) do
      {:empty, state} ->
        state

      {:skip, state} ->
        drive_exports(state, remaining - 1)

      {{:launch, key, nonce, options, closed}, state} ->
        state = start_export_driver(state, key, nonce, options, closed)
        drive_exports(state, remaining - 1)
    end
  end

  defp start_export_driver(state, key, nonce, options, closed) do
    args = [self(), nonce, options, closed, state.ports.finalize]

    {pid, monitor} =
      case Process.whereis(Crawler.ExportDrivers) do
        sup when is_pid(sup) ->
          {:ok, pid} =
            Task.Supervisor.start_child(sup, Crawler.Store.ExportRun, :run_driver, args)

          {pid, Process.monitor(pid)}

        nil ->
          spawn_monitor(Crawler.Store.ExportRun, :run_driver, args)
      end

    Crawler.Store.ExportRun.driver_started(state, key, nonce, pid, monitor)
  catch
    _, _ -> Crawler.Store.ExportRun.driver_failed(state, key, nonce)
  end

  def release_export_driver(state, monitor, pid, reason) do
    if Map.has_key?(state.export_drivers, monitor) do
      state = Crawler.Store.ExportRun.driver_down(state, monitor, pid, reason)
      Shared.schedule_frontier(state)
    else
      state
    end
  end
end
