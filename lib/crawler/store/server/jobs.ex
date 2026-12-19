defmodule Crawler.Store.Server.Jobs do
  @moduledoc false

  # Job admission, checkout, direct waiters, representation sources, frontier
  # maintenance, and run, queue, and scope retirement. Owns `scheduler`,
  # `scheduler_*`, `direct_*`, `retiring_*`, `scope_runs`, and
  # `scope_disposals`.

  alias Crawler.Job
  alias Crawler.Store.Authority
  alias Crawler.Store.CreditWaits
  alias Crawler.Store.DB
  alias Crawler.Store.ExportRun
  alias Crawler.Store.Holds
  alias Crawler.Store.Page
  alias Crawler.Store.PageCandidates
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources
  alias Crawler.Store.Server.Completion
  alias Crawler.Store.Server.Css
  alias Crawler.Store.Server.Executions
  alias Crawler.Store.Server.Pages
  alias Crawler.Store.Server.Robots
  alias Crawler.Store.Server.Shared
  alias Crawler.Store.Settlements
  alias Crawler.Store.SourceManager
  alias Crawler.Store.State

  defguardp is_size(size) when is_integer(size) and size >= 0

  def handle({:admit_job, %{max_frontier_bytes: bytes}, _, _, _}, _from, state, _lease)
      when not is_size(bytes),
      do: {:reply, {:error, :invalid_size}, state}

  def handle({:admit_job, opts, prepared, kind, ingress}, _from, state, lease) do
    opts = Map.delete(opts, :crawler_ingress)
    scope = opts[:scope]

    ingress =
      if ingress === :root and is_nil(lease) and State.pending(state, scope) == 0,
        do: :root,
        else: :reference

    reset? = opts[:force] == true and opts[:depth] == 0
    authorized? = Shared.admission_authorized?(state, lease, opts, reset?)
    fresh? = is_nil(opts[:generation]) or reset?

    tentative =
      cond do
        reset? ->
          %{
            State.put_scope(state, scope, Crawler.Store.Scope.new())
            | cookies: Map.delete(state.cookies, scope),
              cookie_outcomes: Map.delete(state.cookie_outcomes, scope),
              cookie_bytes:
                state.cookie_bytes - Crawler.Cookies.Jar.retained_cost(state.cookies[scope])
          }

        fresh? ->
          State.ensure_scope(state, scope)

        true ->
          state
      end

    generation = if fresh?, do: State.generation(tentative, scope), else: opts.generation
    run = tentative.scopes[scope]

    deadline =
      if run,
        do:
          run.run_deadline || if(not reset?, do: opts[:run_deadline]) ||
            Crawler.Deadline.after_ms(opts.run_timeout, :run)

    opts = Map.merge(opts, %{generation: generation, run_deadline: deadline})

    with true <- authorized? and not is_nil(run) and State.current?(tentative, scope, generation),
         true <- Shared.queue_available?(tentative, opts[:queue]),
         :ok <- Crawler.Deadline.check(deadline),
         {{:ok, _, observation}, tentative} <-
           Crawler.Store.CookieProof.snapshot(
             tentative,
             scope,
             opts.url,
             generation,
             opts,
             :unbound
           ),
         {{:ok, _export}, tentative} <- Crawler.Store.ExportRun.prepare(tentative, opts) do
      opts = Map.put(opts, :cookie_proof, observation.proof)

      prepared =
        if prepared,
          do: Crawler.HTTP.PreparedRequest.bind_cookie_proof(prepared, observation.proof)

      logical = Crawler.URL.canonical(opts.url)

      succeeded? =
        not reset? and
          case DB.lookup({logical, scope}) do
            [{_, %Page{processed: true, opts: stored, target_handle: target}}] ->
              stored[:count_page] != false and
                Shared.counted_target?(tentative, target, {scope, generation})

            _ ->
              false
          end

      frontier =
        Crawler.Frontier.seed(
          tentative.scheduler.frontier,
          {scope, generation},
          logical,
          succeeded?
        )

      tentative = %{tentative | scheduler: %{tentative.scheduler | frontier: frontier}}

      case Crawler.Store.Scheduler.admit(tentative.scheduler, opts, prepared, kind, ingress) do
        {status, handle, scheduler} when status in [:accepted, :existing] ->
          candidate =
            Crawler.Store.ExportRun.reserve_settlement(
              %{tentative | scheduler: scheduler},
              {scope, generation},
              handle
            )

          options = ResourceManager.options(candidate, opts)

          admission =
            Resources.admission(
              candidate.resources,
              {scope, generation},
              0,
              Resources.initial_arena({scope, generation}),
              options
            )

          commit_job_admission(
            state,
            candidate,
            scheduler,
            opts,
            scope,
            generation,
            reset?,
            deadline,
            handle,
            admission
          )

        {:limited, key, _scheduler} ->
          {:reply, {:error, {:limit, key}},
           ExportRun.stop_at_limit(state, scope, generation, {:limit, key})}

        {:error, reason, _scheduler} ->
          {:reply, {:error, reason}, state}
      end
    else
      false -> {:reply, {:error, :stale}, state}
      {{:error, reason}, _candidate} -> {:reply, {:error, reason}, state}
      error -> {:reply, error, state}
    end
  end

  def handle({:admit_direct, opts, prepared, deadline, kind, caller}, from, state, lease)
      when kind in [:fetch, :css_settlement] do
    bytes = 16_384
    options = ResourceManager.options(state, opts)
    available = direct_capacity(state, options)

    cond do
      map_size(state.direct_waiters) >= opts.max_pending ->
        {:reply, {:error, {:limit, :max_pending}}, state}

      bytes > available ->
        {:reply, direct_shortfall(state, options), state}

      Crawler.Deadline.check(deadline) != :ok ->
        {:reply, {:error, {:deadline, deadline.kind}}, state}

      true ->
        candidate = %{state | waiting_bytes: state.waiting_bytes + bytes}

        case handle({:admit_job, opts, prepared, kind, :reference}, from, candidate, lease) do
          {:reply, {:ok, admitted}, candidate} ->
            waiter = %{from: from, deadline: deadline, bytes: bytes, caller: caller}
            reply_direct_admission(state, candidate, admitted, waiter)

          {:reply, error, _candidate} ->
            {:reply, error, state}
        end
    end
  end

  def handle({:await_direct, target, deadline}, from, state, lease) do
    case state.scheduler.frontier.jobs[target] do
      nil ->
        {:reply, {:error, :stale}, state}

      %{outcome: %Crawler.Job.Outcome{} = outcome} ->
        {:reply, {:terminal, outcome, %{target_handle: target}}, state}

      %{job: job} = record ->
        with {:ok, bytes} <- direct_waiter_capacity(state, Job.options(job), deadline),
             true <-
               Shared.current_work?(
                 state,
                 lease,
                 elem(job.authority, 0),
                 elem(job.authority, 1),
                 elem(job.authority, 2)
               ) do
          owner? =
            is_nil(elem(job.authority, 2)) and
              record.status != {:waiting, :finalizer_driver} and
              not Map.has_key?(state.direct_owners, target)

          state = %{state | waiting_bytes: state.waiting_bytes + bytes}

          {:noreply,
           Shared.schedule_frontier(enroll_direct(state, from, target, deadline, owner?, bytes))}
        else
          {:error, _} = error -> {:reply, error, state}
          false -> {:reply, {:error, :stale}, state}
        end
    end
  end

  def handle({:retry_direct, claim, deadline}, {worker, _} = from, state, execution) do
    with %{worker: ^worker, job: job, monitor: monitor} <- state.scheduler_workers[claim],
         lease when is_reference(lease) <- state.execution_workers[worker],
         %{
           status: :returned,
           direct_retry?: reason,
           arena: arena,
           observer: caller,
           deadline: ^deadline,
           opts: %{scheduler_claim: ^claim}
         } <- state.executions[lease],
         %{job: target} <- state.scheduler.claims[claim],
         true <- target === job.id,
         {scope, generation, nil} <- job.authority,
         true <- Shared.current_work?(state, execution, scope, generation, nil),
         scheduler = Crawler.Store.Scheduler.park(state.scheduler, claim, :direct_retry),
         %{status: {:waiting, :direct_retry}} <- scheduler.frontier.jobs[job.id],
         dropped = drop_execution(state, lease, arena),
         # It had its place among those that wait, and is not one more.
         place = Map.put(Job.options(job), :max_pending, :infinity),
         {:ok, bytes} <- direct_waiter_capacity(dropped, place, deadline) do
      state = retry_representation(%{dropped | scheduler: scheduler}, job, reason)
      state = %{state | waiting_bytes: state.waiting_bytes + bytes}
      state = enroll_direct(state, from, job.id, deadline, true, bytes, caller)
      Process.demonitor(monitor, [:flush])
      state = PageCandidates.release(state, claim)

      state = %{
        state
        | scheduler_workers: Map.delete(state.scheduler_workers, claim),
          scheduler_monitors: Map.delete(state.scheduler_monitors, monitor)
      }

      {:noreply, Shared.schedule_frontier(state)}
    else
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :stale}, state}
    end
  end

  def handle({:checkout_job, queue}, {worker, _}, state, _lease) do
    case Crawler.Store.Scheduler.checkout(state.scheduler, queue) do
      {:ok, claim, :terminal, job, scheduler} ->
        {reply, state} = Completion.replay_terminal(%{state | scheduler: scheduler}, claim, job)
        {:reply, reply, Shared.schedule_frontier(state)}

      {:ok, claim, mode, job, scheduler} ->
        monitor = Process.monitor(worker)

        state = %{
          state
          | scheduler: scheduler,
            scheduler_monitors: Map.put(state.scheduler_monitors, monitor, claim),
            scheduler_workers:
              Map.put(state.scheduler_workers, claim, %{
                worker: worker,
                monitor: monitor,
                job: job
              })
        }

        opts = Completion.claimed_options(scheduler, job, claim, mode)

        {:reply, {:ok, claim, job.kind, opts}, Shared.schedule_frontier(state)}

      {:maintenance, scheduler} ->
        {:reply, :empty, Shared.schedule_frontier(%{state | scheduler: scheduler})}

      :empty ->
        Pages.checkout_settlement(state, queue, worker)
    end
  end

  def handle({:complete_job, claim, outcome, origin}, {worker, _}, state, _lease)
      when origin in [:completion, :local] do
    {reply, state} = Completion.complete_worker_claim(state, claim, outcome, origin, worker)
    {:reply, reply, state}
  end

  def handle({:run_status, opts, paused?}, _from, state, _lease) when is_boolean(paused?) do
    {:reply, Crawler.Store.RunStatus.read(state, opts, paused?), state}
  end

  def handle({:report_run_limit, reason}, {worker, _}, state, lease) do
    with %{worker: ^worker, opts: opts, observer: observer} <- state.executions[lease],
         true <-
           Shared.current_claim_execution?(state, Map.put(opts, :execution_lease, lease), worker),
         %{worker: claimant, job: job} <- state.scheduler_workers[opts[:scheduler_claim]],
         true <- claimant === worker or claimant === observer,
         true <- job.authority === {opts[:scope], opts[:generation], opts[:queue]},
         reason when not is_nil(reason) <- Crawler.Store.RunStatus.limit_reason(reason) do
      {:reply, :ok, ExportRun.stop_at_job_limit(state, job, reason)}
    else
      _ -> {:reply, {:error, :stale}, state}
    end
  end

  def handle({:run_deadline, scope, generation}, _from, state, _lease) do
    if is_nil(generation) or State.current?(state, scope, generation) do
      run = state.scopes[scope]
      {:reply, {:ok, if(run, do: run.run_deadline)}, state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle({:target_outcome, handle}, _from, state, _lease),
    do: {:reply, Crawler.Frontier.outcome(state.scheduler.frontier, handle), state}

  def handle({:publish_source, opts, receipt, source}, {worker, _}, state, _lease) do
    lease = opts[:execution_lease]

    if Authority.execution_current?(lease, worker) and
         Authority.resource_current?(receipt, lease, self()) do
      reuse = Crawler.HTTP.PreparedRequest.reuse_disposition(source)
      {valid?, state} = Shared.reusable_source(state, reuse, opts)

      reuse =
        if valid?,
          do: reuse,
          else: %{reuse | disposition: :private, reason: :cookie_state_changed}

      previous =
        case state.scheduler.claims[opts.scheduler_claim] do
          %{representation: id} -> state.scheduler.representations[id].source
          _ -> nil
        end

      response = %{
        value: source,
        receipt: receipt,
        reuse: reuse,
        cookies?: Map.get(state.executions[lease], :saved_cookies?, false)
      }

      case Crawler.Store.Scheduler.publish(state.scheduler, opts.scheduler_claim, response) do
        {:ok, scheduler} ->
          state = remember_private(state, lease, response)
          state = retire_replaced_source(%{state | scheduler: scheduler}, previous, receipt)

          operation =
            if reuse.disposition == :candidate,
              do: Resources.adopt(state.resources, receipt, self()),
              else: {:ok, state.resources, []}

          {_, state} = ResourceManager.transition(state, operation)

          state =
            if reuse.disposition == :candidate,
              do: ResourceManager.hold(state, receipt, :source),
              else: state

          state = Shared.remember_physical_source(state, lease, source)
          {:reply, :ok, Shared.schedule_frontier(state)}

        {:error, reason, _} ->
          {:reply, {:error, reason}, state}
      end
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle({:publish_source, opts, receipt, source, {bytes, copy}}, from, state, lease) do
    {reply, state} =
      if Shared.resource_execution_current?(state, opts[:execution_lease], elem(from, 0)) do
        ResourceManager.transition(
          state,
          Resources.commit_response(state.resources, receipt, opts[:execution_lease], bytes, copy)
        )
      else
        {{:error, :stale}, state}
      end

    case reply do
      :ok -> handle({:publish_source, opts, receipt, source}, from, state, lease)
      error -> {:reply, error, state}
    end
  end

  def handle({:response_source, opts}, {worker, _}, state, _lease) do
    with true <- Authority.execution_current?(opts[:execution_lease], worker),
         %{arena: arena} <- state.executions[opts.execution_lease],
         {use, source} when use in [:ok, :own] <-
           Crawler.Store.Scheduler.response(
             state.scheduler,
             opts.scheduler_claim,
             opts.representation_id
           ) do
      # The response that the job itself requested is right for it whatever changed since.
      {reusable?, state} =
        if use == :own, do: {true, state}, else: Shared.reusable_source(state, source.reuse, opts)

      cond do
        not reusable? -> defer_representation(state, opts)
        is_map_key(source, :staged) -> staged_reply(state, opts, source)
        true -> source_reply(state, opts, source, arena, worker)
      end
    else
      {:error, :response_unavailable} -> reacquire(state, opts)
      _ -> {:reply, {:error, :stale}, state}
    end
  end

  def handle({:prepare_control, opts, prepared, receipt}, {worker, _}, state, _lease) do
    lease = opts[:execution_lease]
    claim = opts[:scheduler_claim]

    with true <- Authority.execution_current?(lease, worker),
         true <- Authority.resource_current?(receipt, lease, self()),
         %{job: id} <- state.scheduler.claims[claim],
         %{job: %{kind: :sitemap, prepared_request: nil} = job} <-
           state.scheduler.frontier.jobs[id],
         {{:ok, _header, observation}, candidate} <-
           Crawler.Store.CookieProof.snapshot(
             state,
             opts.scope,
             opts.url,
             opts.generation,
             opts,
             :unbound
           ),
         prepared = Crawler.HTTP.PreparedRequest.bind_cookie_proof(prepared, observation.proof),
         stored =
           Map.merge(Job.options(job), %{
             cookie_proof: observation.proof,
             crawler_deadline: opts.crawler_deadline
           }),
         {:ok, bytes} <- Crawler.Store.Scheduler.payload_bytes(stored, prepared) do
      scheduler =
        Crawler.Store.Scheduler.prepare_control(
          candidate.scheduler,
          claim,
          prepared,
          stored,
          bytes
        )

      before = Crawler.Frontier.bytes(candidate.scheduler.frontier)
      after_bytes = Crawler.Frontier.bytes(scheduler.frontier)

      # The job gives up its claim here, and is charged for one again when it runs.
      delta =
        max(
          after_bytes.metadata + after_bytes.payload + Crawler.Frontier.claim_bytes() -
            before.metadata - before.payload,
          0
        )

      {funded, candidate} =
        ResourceManager.transition(
          candidate,
          Resources.transfer_external(
            ResourceManager.ledger(candidate),
            candidate.executions[lease].arena,
            lease,
            delta
          )
        )

      if funded == :ok do
        {_, candidate} =
          ResourceManager.transition(
            candidate,
            Resources.adopt(candidate.resources, receipt, self())
          )

        {_, candidate} =
          ResourceManager.transition(
            candidate,
            Resources.release(candidate.resources, receipt, self())
          )

        workers =
          Map.update!(
            candidate.scheduler_workers,
            claim,
            &%{&1 | job: scheduler.frontier.jobs[id].job}
          )

        candidate = %{candidate | scheduler: scheduler, scheduler_workers: workers}

        candidate =
          case Crawler.Frontier.outcome(scheduler.frontier, id) do
            %{status: :limited, reason: reason} ->
              ExportRun.stop_at_job_limit(candidate, scheduler.frontier.jobs[id].job, reason)

            _ ->
              candidate
          end

        {:reply, :ok, Shared.schedule_frontier(candidate)}
      else
        {:reply, ResourceManager.shortfall_reply(state, funded, lease), state}
      end
    else
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :stale}, state}
    end
  end

  def handle(
        {:note_request_result, opts, %Crawler.Job.Outcome{} = outcome},
        {worker, _},
        state,
        _lease
      ) do
    claim = opts[:scheduler_claim]

    if Shared.current_claim_execution?(state, opts, worker) do
      scheduler = Crawler.Store.Scheduler.note_request_result(state.scheduler, claim, outcome)
      {:reply, :ok, %{state | scheduler: scheduler}}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle({:note_response, opts, :attempt}, from, state, lease) do
    state = note_attempt(state, opts[:execution_lease])
    handle({:note_response, opts, nil}, from, state, lease)
  end

  def handle({:note_response, opts, reuse}, {worker, _}, state, _lease) do
    if Shared.current_claim_execution?(state, opts, worker) do
      {valid?, state} = Shared.reusable_source(state, reuse, opts)
      reuse = if valid?, do: reuse, else: nil

      scheduler =
        Crawler.Store.Scheduler.note_response(state.scheduler, opts.scheduler_claim, reuse)

      state = %{state | scheduler: scheduler}

      state =
        if is_nil(reuse),
          do: Shared.clear_physical_source(state, opts.execution_lease),
          else: state

      {:reply, :ok, state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle({:expire_execution, executor}, _from, state, _lease) do
    state =
      case state.direct_workers[executor] do
        nil -> state
        reference -> abandon_direct(state, reference)
      end

    state =
      case state.execution_workers[executor] do
        nil -> state
        lease -> Executions.revoke_execution(state, lease)
      end

    {:reply, :ok, state}
  end

  def info({:expire_run, scope, generation}, state) do
    if State.current?(state, scope, generation) do
      run = %{state.scopes[scope] | outcome: {:limited, {:deadline, :run}}, run_timer: nil}
      state = Authority.sync(State.put_scope(state, scope, run))
      state = ExportRun.stop_at_limit(state, scope, generation, {:deadline, :run})

      {:noreply,
       retire_frontier(
         state,
         {scope, generation},
         Crawler.Job.Outcome.new(:limited, {:deadline, :run}),
         false
       )}
    else
      {:noreply, state}
    end
  end

  def info(:scope_disposal, state),
    do: {:noreply, drain_scope_disposals(%{state | disposal_scheduled?: false}, 16)}

  def info(:retire_queue_frontier, state) do
    case Crawler.Frontier.Ring.take(state.retiring_queues) do
      :empty ->
        {:noreply, state}

      {:ok, token, ring} ->
        {status, claims, ids, frontier} =
          Crawler.Frontier.retire_queue_batch(state.scheduler.frontier, token, 16)

        state = %{
          state
          | retiring_queues: ring,
            scheduler:
              Enum.reduce(
                ids,
                %{state.scheduler | frontier: frontier},
                &Crawler.Store.Scheduler.observe_terminal(&2, &1)
              )
        }

        state = Pages.cleanup_retired_jobs(state, ids, claims)
        state = Enum.reduce(claims, state, &Executions.retire_scheduler_claim(&2, &1))

        ring = if status == :more, do: Crawler.Frontier.Ring.put(ring, token), else: ring
        if Crawler.Frontier.Ring.size(ring) > 0, do: send(self(), :retire_queue_frontier)
        {:noreply, Shared.schedule_frontier(%{state | retiring_queues: ring})}
    end
  end

  def info(:retire_frontier, state) do
    state = drain_retired(%{state | retiring_scheduled?: false}, 16)
    {:noreply, Shared.schedule_frontier(state)}
  end

  def info(:frontier_transition, state) do
    {_status, _visited, scheduler} = Crawler.Store.Scheduler.maintenance(state.scheduler, 32)
    {queues, more?, frontier} = Crawler.Frontier.take_wakeups(scheduler.frontier, 32)
    state = %{state | scheduler: %{scheduler | frontier: frontier}, scheduler_scheduled?: false}
    state = resume_representation_forks(state, 16)
    state = dispatch_direct(state, 16)
    state = notify_direct(state, 16)
    state = retire_direct(state, 16)
    state = SourceManager.release_unused(state, 16)
    scheduler = state.scheduler

    Enum.each(queues, fn queue ->
      Shared.ensure_queue_ticket(state, queue)
    end)

    pending? =
      more? or Crawler.Frontier.Ring.size(scheduler.maintenance) > 0 or
        Crawler.Frontier.Ring.size(scheduler.outcomes) > 0 or
        Crawler.Frontier.Ring.size(scheduler.forks) > 0 or
        Crawler.Frontier.Ring.size(scheduler.notifications) > 0 or
        Crawler.Frontier.Ring.size(scheduler.unused) > 0 or
        Crawler.Frontier.ready?(scheduler.frontier, nil) or
        Crawler.Frontier.Ring.size(state.retired_direct_runs) > 0

    {:noreply, if(pending?, do: Shared.schedule_frontier(state), else: state)}
  end

  def info({:crawler_queue_credit, queue}, state) do
    Shared.ensure_queue_ticket(state, queue)

    {:noreply, state}
  end

  def info({:expire_execution, lease}, state) do
    state = Executions.revoke_execution(state, lease)

    Shared.terminate_owned_executor(state.executions[lease])

    {:noreply, state}
  end

  def direct_waiter_capacity(state, opts, deadline) do
    bytes = 16_384
    options = ResourceManager.options(state, opts)
    available = direct_capacity(state, options)

    cond do
      Crawler.Deadline.check(deadline) != :ok ->
        {:error, {:deadline, deadline.kind}}

      map_size(state.direct_waiters) >= opts.max_pending ->
        {:error, {:limit, :max_pending}}

      bytes > available ->
        direct_shortfall(state, options)

      true ->
        {:ok, bytes}
    end
  end

  # The executions whose callback runs `caller`'s direct fetch wait for the target.
  def enroll_direct(state, {worker, _} = from, target, deadline, owner?, bytes, caller \\ nil) do
    reference = make_ref()
    ancestors = CreditWaits.ancestors(state, caller)
    state = Enum.reduce(ancestors, state, &CreditWaits.block(&2, &1, {:target, target}))
    monitor = Process.monitor(worker)
    run = Crawler.Frontier.run_key(state.scheduler.frontier.jobs[target].job)

    record = %{
      from: from,
      worker: worker,
      monitor: monitor,
      target: target,
      run: run,
      deadline: deadline,
      bytes: bytes,
      owner?: owner?,
      ancestors: ancestors
    }

    targets =
      Map.update(
        state.direct_targets,
        target,
        Crawler.Frontier.Ring.put(Crawler.Frontier.Ring.new(), reference),
        &Crawler.Frontier.Ring.put(&1, reference)
      )

    state = %{
      state
      | direct_waiters: Map.put(state.direct_waiters, reference, record),
        direct_runs:
          Map.update(
            state.direct_runs,
            run,
            Crawler.Frontier.Ring.put(Crawler.Frontier.Ring.new(), reference),
            &Crawler.Frontier.Ring.put(&1, reference)
          ),
        direct_targets: targets,
        direct_owners:
          if(owner?,
            do: Map.put(state.direct_owners, target, reference),
            else: state.direct_owners
          ),
        direct_workers: Map.put(state.direct_workers, worker, reference),
        direct_monitors: Map.put(state.direct_monitors, monitor, reference)
    }

    if owner?, do: claim_direct_target(state, reference), else: state
  end

  defp claim_direct_target(state, reference) do
    record = state.direct_waiters[reference]

    case Crawler.Store.Scheduler.claim_target(state.scheduler, record.target) do
      {:ok, claim, mode, job, scheduler} ->
        grant_direct(%{state | scheduler: scheduler}, reference, claim, mode, job)

      {:terminal, outcome, scheduler} ->
        GenServer.reply(record.from, {:terminal, outcome, %{target_handle: record.target}})
        remove_direct(%{state | scheduler: scheduler}, reference)

      {:error, reason, scheduler} ->
        GenServer.reply(record.from, {:error, reason})
        remove_direct(%{state | scheduler: scheduler}, reference)

      {_waiting, scheduler} ->
        %{state | scheduler: scheduler}
    end
  end

  defp grant_direct(state, reference, claim, mode, job) do
    if mode == :terminal do
      record = state.direct_waiters[reference]
      {reply, state} = Completion.replay_terminal(state, claim, job)

      case reply do
        {:terminal, outcome} ->
          GenServer.reply(record.from, {:terminal, outcome, %{target_handle: job.id}})
          remove_direct(state, reference)

        :empty ->
          state
      end
    else
      grant_direct_execution(state, reference, claim, mode, job)
    end
  end

  defp grant_direct_execution(state, reference, claim, mode, job) do
    record = state.direct_waiters[reference]
    state = remove_direct(state, reference)
    monitor = Process.monitor(record.worker)

    state = %{
      state
      | scheduler_monitors: Map.put(state.scheduler_monitors, monitor, claim),
        scheduler_workers:
          Map.put(state.scheduler_workers, claim, %{
            worker: record.worker,
            monitor: monitor,
            job: job
          })
    }

    GenServer.reply(
      record.from,
      {:ok, claim, job.kind, Completion.claimed_options(state.scheduler, job, claim, mode)}
    )

    state
  end

  defp dispatch_direct(state, 0), do: state

  defp dispatch_direct(state, remaining) do
    case Crawler.Store.Scheduler.checkout(state.scheduler, nil) do
      {:ok, claim, mode, job, scheduler} ->
        reference = Map.fetch!(state.direct_owners, job.id)
        state = grant_direct(%{state | scheduler: scheduler}, reference, claim, mode, job)
        dispatch_direct(state, remaining - 1)

      {:maintenance, scheduler} ->
        %{state | scheduler: scheduler}

      :empty ->
        state
    end
  end

  defp notify_direct(state, 0), do: state

  defp notify_direct(state, remaining) do
    case Crawler.Frontier.Ring.take(state.scheduler.notifications) do
      :empty ->
        state

      {:ok, target, _ring} ->
        state = project_terminal_outcome(state, target)
        {:ok, ^target, scheduler} = Crawler.Store.Scheduler.take_notification(state.scheduler)
        state = %{state | scheduler: scheduler}

        case Crawler.Frontier.Ring.take(
               Map.get(state.direct_targets, target, Crawler.Frontier.Ring.new())
             ) do
          :empty ->
            notify_direct(state, remaining - 1)

          {:ok, reference, _} ->
            notify_direct_waiter(state, reference, target, remaining)
        end
    end
  end

  defp project_terminal_outcome(state, target) do
    case state.scheduler.frontier.jobs[target] do
      %{job: %Crawler.Job{} = job, outcome: %Crawler.Job.Outcome{} = outcome} ->
        state =
          if outcome.status == :limited,
            do: ExportRun.stop_at_job_limit(state, job, outcome.reason),
            else: state

        case Crawler.Store.ExportRun.settle(state, job, outcome) do
          {:ok, state} ->
            Css.schedule_export_refresh(state, job)

          {:error, reason} ->
            Crawler.Store.ExportRun.fail(state, Crawler.Frontier.run_key(job), reason)
        end

      _ ->
        state
    end
  end

  defp retire_direct(state, 0), do: state

  defp retire_direct(state, remaining) do
    case Crawler.Frontier.Ring.take(state.retired_direct_runs) do
      :empty ->
        state

      {:ok, key, order} ->
        state = %{state | retired_direct_runs: order}

        case Crawler.Frontier.Ring.take(
               Map.get(state.direct_runs, key, Crawler.Frontier.Ring.new())
             ) do
          :empty ->
            retire_direct(state, remaining - 1)

          {:ok, reference, _} ->
            record = state.direct_waiters[reference]
            GenServer.reply(record.from, {:error, :stale})
            state = remove_direct(state, reference)

            state = %{
              state
              | retired_direct_runs: Crawler.Frontier.Ring.put(state.retired_direct_runs, key)
            }

            retire_direct(state, remaining - 1)
        end
    end
  end

  defp remove_direct(state, reference) do
    {record, records} = Map.pop(state.direct_waiters, reference)
    Process.demonitor(record.monitor, [:flush])
    state = Enum.reduce(record.ancestors, state, &CreditWaits.unblock(&2, &1))
    targets = Crawler.Frontier.Ring.delete(state.direct_targets[record.target], reference)
    runs = Crawler.Frontier.Ring.delete(state.direct_runs[record.run], reference)

    %{
      state
      | direct_waiters: records,
        direct_runs:
          if(Crawler.Frontier.Ring.size(runs) == 0,
            do: Map.delete(state.direct_runs, record.run),
            else: Map.put(state.direct_runs, record.run, runs)
          ),
        direct_owners:
          if(record.owner?,
            do: Map.delete(state.direct_owners, record.target),
            else: state.direct_owners
          ),
        direct_targets:
          if(Crawler.Frontier.Ring.size(targets) == 0,
            do: Map.delete(state.direct_targets, record.target),
            else: Map.put(state.direct_targets, record.target, targets)
          ),
        direct_workers: Map.delete(state.direct_workers, record.worker),
        direct_monitors: Map.delete(state.direct_monitors, record.monitor),
        waiting_bytes: state.waiting_bytes - record.bytes
    }
  end

  def abandon_direct(state, reference) do
    record = state.direct_waiters[reference]
    state = remove_direct(state, reference)

    if record.owner? do
      outcome =
        case Crawler.Deadline.check(record.deadline) do
          :ok -> Crawler.Job.Outcome.new(:cancelled, :executor_down)
          {:error, reason} -> Crawler.Job.Outcome.new(:limited, reason)
        end

      case Crawler.Frontier.settle_job(state.scheduler.frontier, record.target, outcome) do
        {:ok, frontier} ->
          scheduler =
            Crawler.Store.Scheduler.observe_terminal(
              %{state.scheduler | frontier: frontier},
              record.target
            )

          Shared.schedule_frontier(%{state | scheduler: scheduler})

        _ ->
          state
      end
    else
      state
    end
  end

  defp resume_representation_forks(state, 0), do: state

  defp resume_representation_forks(state, remaining) do
    case Crawler.Store.Scheduler.take_fork(state.scheduler) do
      :empty ->
        state

      {:ok, id, scheduler} ->
        state = %{state | scheduler: scheduler}

        case scheduler.frontier.jobs[id] do
          %{job: job, status: {:waiting, _}} ->
            resume_representation_fork(state, job, id, remaining)

          _ ->
            resume_representation_forks(state, remaining - 1)
        end
    end
  end

  defp schedule_scope_disposal(%{disposal_scheduled?: true} = state), do: state

  defp schedule_scope_disposal(state) do
    send(self(), :scope_disposal)
    %{state | disposal_scheduled?: true}
  end

  defp drain_scope_disposals(state, 0) do
    if Crawler.Frontier.Ring.size(state.disposal_order) > 0,
      do: schedule_scope_disposal(state),
      else: state
  end

  defp drain_scope_disposals(state, remaining) do
    case Crawler.Frontier.Ring.take(state.disposal_order) do
      :empty ->
        state

      {:ok, reference, order} ->
        record = state.scope_disposals[reference]

        case Crawler.Frontier.Ring.take(record.runs) do
          {:ok, key, runs} ->
            state = retire_frontier(state, key)

            state = %{
              state
              | scope_disposals:
                  Map.put(state.scope_disposals, reference, %{record | runs: runs}),
                disposal_order: Crawler.Frontier.Ring.put(order, reference)
            }

            drain_scope_disposals(state, remaining - 1)

          :empty ->
            dispose_scope_pages(state, record, reference, order, remaining)
        end
    end
  end

  defp retire_frontier(
         state,
         key,
         outcome \\ Crawler.Job.Outcome.new(:cancelled, :run_retired),
         dispose? \\ true
       ) do
    scheduler = Crawler.Store.Scheduler.retire(state.scheduler, key, outcome, dispose?)
    state = Crawler.Store.ExportRun.retire(state, key, dispose?)

    state = %{
      state
      | retired_direct_runs: Crawler.Frontier.Ring.put(state.retired_direct_runs, key)
    }

    {_, state} =
      ResourceManager.transition(
        %{state | scheduler: scheduler},
        Resources.retire_run(state.resources, key)
      )

    state |> schedule_retirement(key) |> Shared.schedule_frontier()
  end

  def schedule_retirement(state, key) do
    if not state.retiring_scheduled?, do: send(self(), :retire_frontier)

    %{
      state
      | retiring_runs: Crawler.Frontier.Ring.put(state.retiring_runs, key),
        retiring_scheduled?: true
    }
  end

  defp drain_retired(state, 0), do: state

  defp drain_retired(state, remaining) do
    case Crawler.Frontier.Ring.take(state.retiring_runs) do
      :empty ->
        state

      {:ok, key, ring} ->
        state = %{state | retiring_runs: ring}

        {claims_status, claims, frontier} =
          Crawler.Frontier.retire_claims_batch(state.scheduler.frontier, key, 1)

        {settle_status, settled, frontier} = Crawler.Frontier.settle_batch(frontier, key, 1)

        ids = Enum.map(claims, &frontier.claims[&1].id) ++ settled

        scheduler =
          Enum.reduce(
            ids,
            %{state.scheduler | frontier: frontier},
            &Crawler.Store.Scheduler.observe_terminal(&2, &1)
          )

        state = Pages.cleanup_retired_jobs(%{state | scheduler: scheduler}, ids, claims)
        state = Enum.reduce(claims, state, &Executions.retire_scheduler_claim(&2, &1))
        scheduler = state.scheduler
        frontier = scheduler.frontier

        {dispose_status, _, frontier} =
          if match?(%{dispose?: false}, frontier.runs[key]),
            do: {:done, 0, frontier},
            else: Crawler.Frontier.dispose_batch(frontier, key, 1)

        scheduler = %{scheduler | frontier: frontier}

        {source_more?, source, marker, scheduler} =
          case Crawler.Store.Scheduler.take_retired_source(scheduler, key) do
            {:empty, scheduler} -> {false, nil, nil, scheduler}
            {:ok, source, scheduler} -> {true, source, nil, scheduler}
            {:marker, marker, scheduler} -> {true, nil, marker, scheduler}
          end

        state = %{state | scheduler: scheduler}

        state =
          if marker, do: Crawler.Store.CustomStorage.retire_marker(state, marker), else: state

        state = if source, do: SourceManager.release_source(state, source), else: state

        {robots_more?, state} = Robots.retire_robots_receipt(state, key)
        {aliases_more?, state} = Settlements.retire_one(state, key)
        {css_more?, state} = Css.retire_css_group(state, key)
        {execution_more?, state} = Executions.retire_run_execution(state, key)

        more? =
          source_more? or robots_more? or aliases_more? or css_more? or execution_more? or
            claims_status == :more or
            settle_status == :more or
            dispose_status == :more

        state = if more?, do: schedule_retirement(state, key), else: state
        drain_retired(state, remaining - 1)
    end
  end

  # The job runs again with it when it gives way.
  defp remember_private(state, lease, %{reuse: %{disposition: :private}} = response) do
    execution = Map.put(state.executions[lease], :private_response, response)
    %{state | executions: Map.put(state.executions, lease, execution)}
  end

  defp remember_private(state, _lease, _response), do: state

  # What an earlier attempt did is not done again.
  defp note_attempt(state, lease) do
    case state.executions[lease] do
      nil ->
        state

      execution ->
        attempts = Map.get(execution, :attempts, 0) + 1
        execution = Map.merge(execution, %{attempts: attempts, saved_cookies?: false})
        %{state | executions: Map.put(state.executions, lease, execution)}
    end
  end

  # The source gave way before the execution began, so the job requests it again.
  defp reacquire(state, opts) do
    if Crawler.Store.Scheduler.lost_source?(state.scheduler, opts.scheduler_claim) do
      state = CreditWaits.restart(state, opts.execution_lease, :start)
      {:reply, {:error, :representation_deferred}, state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  # The process of a direct fetch runs its job again, and has dropped what it held. That
  # pays for its place among those that wait.
  defp drop_execution(state, lease, arena) do
    {:ok, state} = ResourceManager.transition(state, Resources.drop(state.resources, arena))
    Executions.release_execution(state, lease)
  end

  # A job that gave way for credit keeps its representation.
  defp retry_representation(state, job, :representation),
    do: Completion.reattempt_representation(state, job, job.id)

  defp retry_representation(state, job, :credit) do
    {:ok, scheduler} = Crawler.Store.Scheduler.resume(state.scheduler, job.id)
    %{state | scheduler: scheduler}
  end

  # The source cannot be used, so the job waits for its own response.
  defp defer_representation(state, opts) do
    scheduler = Crawler.Store.Scheduler.invalidate(state.scheduler, opts.representation_id)

    state =
      if is_nil(opts[:queue]) do
        execution =
          Map.put(state.executions[opts.execution_lease], :direct_retry?, :representation)

        %{
          state
          | executions: Map.put(state.executions, opts.execution_lease, execution),
            scheduler: scheduler
        }
      else
        %{state | scheduler: Crawler.Store.Scheduler.park(scheduler, opts.scheduler_claim)}
      end

    {:reply, {:error, :representation_deferred}, Shared.schedule_frontier(state)}
  end

  # The execution reads the body from the stage, for itself.
  defp staged_reply(state, opts, source) do
    case SourceManager.staged_source(state, source.staged, opts[:representation_id]) do
      {:ok, staged, %{} = witness} ->
        state = Shared.remember_physical_source(state, opts.execution_lease, witness)
        {:reply, {:staged, staged}, state}

      {:ok, staged, nil} ->
        response = :erlang.binary_to_term(staged.head, [:safe])
        state = Shared.remember_physical_source(state, opts.execution_lease, response)
        {:reply, {:staged, staged}, state}

      :error ->
        defer_representation(state, opts)
    end
  end

  defp source_reply(state, opts, source, arena, worker) do
    {reply, state} =
      ResourceManager.transition(
        state,
        Resources.retain_from(
          ResourceManager.ledger(state),
          source.receipt,
          arena,
          opts.execution_lease,
          self(),
          worker,
          :backing
        )
      )

    if reply == :ok do
      {_, state} =
        ResourceManager.transition(
          state,
          Resources.adopt(state.resources, source.receipt, worker)
        )

      state = Shared.remember_physical_source(state, opts.execution_lease, source.value)
      {:reply, {:ok, source.value}, state}
    else
      {:reply, ResourceManager.credit_reply(state, reply, opts.execution_lease), state}
    end
  end

  defp retire_replaced_source(state, %{receipt: ref} = source, replacement)
       when ref != replacement,
       do: SourceManager.release_source(state, source)

  defp retire_replaced_source(state, %{staged: _} = source, _replacement),
    do: SourceManager.release_source(state, source)

  defp retire_replaced_source(state, _source, _replacement), do: state

  def retire_scope(state, scope) do
    case state.scopes[scope] do
      %{run_timer: timer} when is_reference(timer) -> Process.cancel_timer(timer)
      _ -> :ok
    end

    reference = make_ref()
    {pages, holds} = Holds.take_scope(state.holds, scope)

    disposal = %{
      runs: Map.get(state.scope_runs, scope, Crawler.Frontier.Ring.new()),
      pages: pages
    }

    state = %{
      state
      | scope_runs: Map.delete(state.scope_runs, scope),
        holds: holds,
        scope_disposals: Map.put(state.scope_disposals, reference, disposal),
        disposal_order: Crawler.Frontier.Ring.put(state.disposal_order, reference)
    }

    state = schedule_scope_disposal(state)

    state =
      if Map.has_key?(state.scopes, scope),
        do: retire_frontier(state, {scope, State.generation(state, scope)}),
        else: state

    Shared.unregister_scope(scope)
    state = Settlements.drop_scope(state, scope)
    {waiters, state} = State.drop_scope(state, scope)
    state = Authority.sync(state)
    Robots.reply_robots(waiters, {:error, :stale})
    state
  end

  def retire_queue(state, queue) do
    {token, frontier} = Crawler.Frontier.retire_queue(state.scheduler.frontier, queue)

    if token && Crawler.Frontier.Ring.size(state.retiring_queues) == 0,
      do: send(self(), :retire_queue_frontier)

    ring =
      if token,
        do: Crawler.Frontier.Ring.put(state.retiring_queues, token),
        else: state.retiring_queues

    state = %{state | retiring_queues: ring, scheduler: %{state.scheduler | frontier: frontier}}
    scopes = State.queue_scopes(state, queue)

    generations =
      Map.new(scopes, &{&1, {State.generation(state, &1), state.scopes[&1].run_timer}})

    state = Settlements.drop_queue(state, queue)
    {pages, state} = State.release_queue(state, queue)

    state = Authority.sync(state)
    {waiters, state} = State.retire_robots_queue(state, queue, scopes)
    Robots.reply_robots(waiters, :retry)

    state =
      Enum.reduce(scopes, state, fn scope, state ->
        retire_rotated_scope(state, scope, generations[scope])
      end)

    state = Enum.reduce(pages, state, &ResourceManager.remove_page(&2, &1))

    state =
      Enum.reduce(scopes, state, fn scope, state ->
        if Map.has_key?(state.scopes, scope),
          do: Pages.settle_scope_work(state, scope),
          else: state
      end)

    if Process.alive?(queue) do
      state
    else
      %{state | closing: MapSet.delete(state.closing, queue)}
    end
  end

  defp retire_rotated_scope(state, scope, {generation, timer}) do
    if Map.has_key?(state.scopes, scope) and State.generation(state, scope) === generation do
      state
    else
      if is_reference(timer), do: Process.cancel_timer(timer)
      state = Shared.arm_rotated_run_timer(state, scope)
      state = retire_frontier(state, {scope, generation})
      {waiters, state} = State.clear_scope_caches(state, scope)
      Robots.reply_robots(waiters, {:error, :stale})
      state
    end
  end

  defp commit_job_admission(
         state,
         candidate,
         scheduler,
         opts,
         scope,
         generation,
         reset?,
         deadline,
         handle,
         admission
       ) do
    {evicted?, candidate} =
      if match?({:blocked, _}, admission),
        do: SourceManager.relieve_wait(candidate, {scope, generation}),
        else: {false, candidate}

    if admission == :ok or evicted? or
         (match?({:blocked, _}, admission) and ResourceManager.releasable?(candidate)) do
      candidate =
        if reset? and Map.has_key?(state.scopes, scope) do
          old_key = {scope, State.generation(state, scope)}
          retired = retire_scope(state, scope)

          Crawler.Store.ExportRun.merge_admission(
            %{
              State.put_scope(retired, scope, candidate.scopes[scope])
              | scheduler: Crawler.Store.Scheduler.retire(scheduler, old_key)
            },
            candidate,
            {scope, generation}
          )
        else
          candidate
        end

      candidate =
        candidate
        |> State.register_queue(scope, opts[:queue])
        |> Shared.monitor_queue(opts[:queue])

      run = candidate.scopes[scope]

      run = Shared.arm_run_timer(run, scope, generation, deadline)

      runs =
        Map.update(
          candidate.scope_runs,
          scope,
          Crawler.Frontier.Ring.put(Crawler.Frontier.Ring.new(), {scope, generation}),
          &Crawler.Frontier.Ring.put(&1, {scope, generation})
        )

      candidate = Authority.sync(%{State.put_scope(candidate, scope, run) | scope_runs: runs})
      candidate = Crawler.Store.ExportRun.commit_admission(candidate, opts)
      {:reply, {:ok, Map.put(opts, :target_handle, handle)}, Shared.schedule_frontier(candidate)}
    else
      reason =
        case admission do
          {:limited, key} -> {:limit, key}
          {:blocked, _} -> {:limit, :production_headroom}
          {:error, reason} -> reason
        end

      {:reply, {:error, reason}, ExportRun.stop_at_limit(state, scope, generation, reason)}
    end
  end

  defp reply_direct_admission(state, candidate, admitted, waiter) do
    %{from: from, deadline: deadline, bytes: bytes, caller: caller} = waiter
    target = admitted.target_handle
    outcome = Crawler.Frontier.outcome(candidate.scheduler.frontier, target)

    if outcome do
      {:reply, {:terminal, outcome, admitted},
       %{candidate | waiting_bytes: candidate.waiting_bytes - bytes}}
    else
      owner? = not Map.has_key?(state.scheduler.frontier.jobs, target)
      candidate = enroll_direct(candidate, from, target, deadline, owner?, bytes, caller)
      {:noreply, Shared.schedule_frontier(candidate)}
    end
  end

  defp notify_direct_waiter(state, reference, target, remaining) do
    record = state.direct_waiters[reference]
    outcome = Crawler.Frontier.outcome(state.scheduler.frontier, target)

    reply =
      if outcome,
        do: {:terminal, outcome, %{target_handle: target}},
        else: {:error, :stale}

    GenServer.reply(record.from, reply)
    state = remove_direct(state, reference)

    scheduler = Crawler.Store.Scheduler.requeue_notification(state.scheduler, target)

    notify_direct(%{state | scheduler: scheduler}, remaining - 1)
  end

  defp resume_representation_fork(state, job, id, remaining) do
    {scope, generation, queue} = job.authority

    if Shared.current_work?(state, nil, scope, generation, queue) do
      state = Completion.reattempt_representation(state, job, id)
      resume_representation_forks(state, remaining - 1)
    else
      resume_representation_forks(state, remaining - 1)
    end
  end

  defp dispose_scope_pages(state, record, reference, order, remaining) do
    case Crawler.Frontier.Ring.take(record.pages) do
      {:ok, receipt, pages} ->
        state = ResourceManager.dispose_scope_receipt(state, receipt)

        state = %{
          state
          | scope_disposals: Map.put(state.scope_disposals, reference, %{record | pages: pages}),
            disposal_order: Crawler.Frontier.Ring.put(order, reference)
        }

        drain_scope_disposals(state, remaining - 1)

      :empty ->
        drain_scope_disposals(
          %{
            state
            | scope_disposals: Map.delete(state.scope_disposals, reference),
              disposal_order: order
          },
          remaining - 1
        )
    end
  end

  # Only Store-wide credit that other work holds can come back to a direct
  # admission; a run already at its own cap gets the limit at once.
  defp direct_shortfall(state, options) do
    capacity =
      Resources.capacity(state.resources, {options[:scope], options[:generation]}, options)

    if capacity.run < capacity.global,
      do: {:error, {:limit, :max_retained_bytes}},
      else: ResourceManager.credit_reply(state, {:error, {:limit, :max_retained_bytes}})
  end

  # A direct waiter needs room in both the Store-wide and its run's retained budget.
  defp direct_capacity(state, options) do
    capacity =
      Resources.capacity(state.resources, {options[:scope], options[:generation]}, options)

    min(capacity.global, capacity.run)
  end
end
