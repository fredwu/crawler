defmodule Crawler.Store.Server do
  @moduledoc false

  # The Store process. It routes each request by its tag to the handler module
  # that owns that responsibility (`@calls`, `@casts`, `@infos`), applies
  # batched releases, handles process `:DOWN` for every owner, and writes the
  # Authority mirror before each reply. Handler modules depend only downward:
  # Jobs and Exports on Executions, Completion, Pages, Css, Robots, Cookies,
  # and Shared.

  use GenServer

  alias Crawler.Robots.Rules
  alias Crawler.Store.Authority
  alias Crawler.Store.Claims
  alias Crawler.Store.CreditWaits
  alias Crawler.Store.DB
  alias Crawler.Store.Holds
  alias Crawler.Store.PageCandidates
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.ResourceOps
  alias Crawler.Store.Resources
  alias Crawler.Store.Server.Completion
  alias Crawler.Store.Server.Cookies
  alias Crawler.Store.Server.Css
  alias Crawler.Store.Server.Executions
  alias Crawler.Store.Server.Exports
  alias Crawler.Store.Server.Grants
  alias Crawler.Store.Server.Jobs
  alias Crawler.Store.Server.Pages
  alias Crawler.Store.Server.Robots
  alias Crawler.Store.Server.Scopes
  alias Crawler.Store.Server.Shared
  alias Crawler.Store.Settlements
  alias Crawler.Store.State

  @impl true
  def init(opts) do
    Authority.init()
    DB.init()

    {:ok, new_state(Map.new(Keyword.get(opts, :ports, %{})))}
  end

  defp new_state(ports) do
    %State{
      incarnation: make_ref(),
      ports: ports,
      scheduler: Crawler.Store.Scheduler.new(),
      resources: Resources.new(),
      credit: %CreditWaits{},
      claims: %Claims{},
      settlements: %Settlements{},
      holds: %Holds{}
    }
  end

  @impl true
  def handle_call(request, {pid, _} = from, state) do
    state = CreditWaits.active(state, pid, request)
    request |> route_call(from, state) |> publish_call(pid, CreditWaits.observe(state, pid))
  end

  @impl true
  def handle_cast(request, state),
    do: request |> route_cast(state) |> publish(CreditWaits.observe(state))

  @impl true
  def handle_info(message, state),
    do: message |> route_info(state) |> publish(CreditWaits.observe(state))

  defp publish_call({:reply, reply, state}, pid, before) do
    state = CreditWaits.note_reply(state, pid, reply)
    {:reply, reply, settle(state, before)}
  end

  defp publish_call({:noreply, state}, _pid, before), do: {:noreply, settle(state, before)}

  # Writes the Authority mirror before the turn ends, so a reply never precedes
  # the mirror of the transition it reports.
  defp publish({:reply, reply, state}, before), do: {:reply, reply, settle(state, before)}
  defp publish({:noreply, state}, before), do: {:noreply, settle(state, before)}

  defp settle(state, before) do
    state
    |> ResourceManager.close_budget()
    |> deliver_notifications()
    |> Authority.sync()
    |> CreditWaits.settle(before)
  end

  # Whatever ended a job, its outcome is delivered, and until then its run is not quiet.
  defp deliver_notifications(state) do
    if Crawler.Frontier.Ring.size(state.scheduler.notifications) > 0,
      do: Shared.schedule_frontier(state),
      else: state
  end

  defp route_call({:execution, lease, request}, {worker, _} = from, state) do
    if Authority.execution_current?(lease, worker) do
      dispatch(request, from, state, lease)
    else
      state = Shared.reject_export_pregrant(state, request, worker)
      {:reply, {:error, :stale}, Shared.reject_source_pregrant(state, request, worker)}
    end
  end

  defp route_call({:execution, lease, request, release}, {worker, _} = from, state) do
    {reply, state} =
      case route_call({:execution, lease, request}, from, state) do
        {:reply, reply, state} -> {{:reply, reply}, state}
        {:noreply, state} -> {:noreply, state}
      end

    # A request that waits for credit keeps `release` for the caller's retry.
    state =
      if reply == {:reply, {:error, :credit_busy}},
        do: state,
        else: ResourceOps.release(state, lease, worker, release)

    case reply do
      {:reply, reply} -> {:reply, reply, state}
      :noreply -> {:noreply, state}
    end
  end

  defp route_call({:resources, authority, ops, release}, {worker, _}, state) do
    lease = authority[:execution_lease]
    execution? = Shared.resource_execution_current?(state, lease, worker)

    work? =
      execution? and
        Shared.current_work?(
          state,
          lease,
          authority[:scope],
          authority[:generation],
          authority[:queue]
        )

    {reply, state} = ResourceOps.run(state, lease, worker, ops, release, execution?, work?)
    {:reply, ResourceManager.credit_reply(state, reply, lease), state}
  end

  defp route_call(request, from, state), do: dispatch(request, from, state, nil)

  defp route_info({:DOWN, ref, :process, pid, reason}, state) do
    state = CreditWaits.pre_waiter_down(state, ref, pid)
    state = Exports.release_export_driver(state, ref, pid, reason)
    state = Crawler.Store.ExportRun.down(state, ref, pid, reason)

    state =
      case state.direct_monitors[ref] do
        nil -> state
        reference -> Jobs.abandon_direct(state, reference)
      end

    state = Css.runner_down(state, ref, pid)

    # Another monitor of the same process can report its end first.
    state =
      if Map.has_key?(state.resource_monitors, pid) do
        state |> Crawler.Store.Returns.caller_down(pid) |> ResourceManager.holder_down(pid)
      else
        state
      end

    state =
      case state.execution_monitors[ref] do
        nil -> state
        lease -> Executions.release_execution(state, lease)
      end

    state =
      case Map.pop(state.scheduler_monitors, ref) do
        {nil, _} ->
          state

        {claim, monitors} ->
          key =
            case state.scheduler.claims[claim] do
              %{run: run} -> run
              _ -> nil
            end

          state =
            case state.scheduler_workers[claim] do
              %{worker: worker, job: job} ->
                outcome =
                  Crawler.Frontier.outcome(state.scheduler.frontier, job.id) ||
                    Crawler.Job.Outcome.new(:failed, {:executor_down, reason})

                {:ok, state} =
                  Completion.complete_worker_claim(state, claim, outcome, :local, worker)

                state

              _ ->
                state
            end

          state = state |> PageCandidates.release(claim) |> Pages.release_completed_alias(claim)
          scheduler = Crawler.Store.Scheduler.release(state.scheduler, claim)

          state =
            if match?(%{retired?: true}, scheduler.frontier.runs[key]),
              do: Jobs.schedule_retirement(state, key),
              else: state

          state = %{
            state
            | scheduler: scheduler,
              scheduler_monitors: monitors,
              scheduler_workers: Map.delete(state.scheduler_workers, claim)
          }

          state |> Pages.settle_released_claim(key) |> Shared.schedule_frontier()
      end

    case State.robots_down(state, ref) do
      {waiters, state} when waiters != [] ->
        # The owner died before it stored the file. That is not permission to fetch.
        Robots.reply_robots(waiters, {:ready, Rules.disallow_all()})
        {:noreply, state}

      {[], state} ->
        if state.monitors[pid] == ref do
          state = Jobs.retire_queue(state, pid)
          {:noreply, %{state | monitors: Map.delete(state.monitors, pid)}}
        else
          {:noreply, Pages.release_claim(state, ref, pid)}
        end
    end
  end

  @calls %{
    accept_execution_return: Executions,
    add: Pages,
    add_page_data: Pages,
    admit_direct: Jobs,
    admit_job: Jobs,
    attach_owner: Scopes,
    await_direct: Jobs,
    await_finalizer: Exports,
    begin_execution: Executions,
    begin_preparation: Executions,
    bind_execution_run: Scopes,
    cache_robots_failure: Robots,
    checkout_job: Jobs,
    claim_custom_storage: Pages,
    claim_robots: Robots,
    close_export: Exports,
    commit_resource: Grants,
    extend_resource: Grants,
    narrow_resource: Grants,
    commit_response_resource: Grants,
    complete_css: Css,
    complete_job: Jobs,
    complete_page: Pages,
    complete_settlement: Pages,
    control_bytes: Cookies,
    control_document: Cookies,
    control_entity: Cookies,
    control_transport_finished: Cookies,
    control_transport_started: Cookies,
    cookie_header: Cookies,
    cookie_outcome: Cookies,
    cookie_snapshot: Cookies,
    delete: Pages,
    deliver_resource: Grants,
    discard_execution_return: Executions,
    discard_retained_alias: Pages,
    dispose_scope: Scopes,
    drop_scope: Scopes,
    end_execution: Executions,
    end_preparation: Executions,
    expire_execution: Jobs,
    export: Exports,
    export_status: Exports,
    finish_claim: Scopes,
    finish_custom_storage: Pages,
    finish_execution: Executions,
    finish_robots: Robots,
    finish_work: Scopes,
    forget_robots: Robots,
    generation: Scopes,
    inflight_count: Scopes,
    note_enqueued: Scopes,
    note_picture_type: Pages,
    note_request_result: Jobs,
    note_response: Jobs,
    ops_count: Scopes,
    ops_inc: Scopes,
    ops_reset: Scopes,
    pending_count: Scopes,
    working?: Scopes,
    prepare_control: Jobs,
    await_credit: Grants,
    end_credit_wait: Grants,
    prepare_execution_return: Executions,
    processed: Pages,
    publish_source: Jobs,
    queue_scopes: Scopes,
    register_alias: Pages,
    release_execution_return: Executions,
    release_queue: Scopes,
    release_resource: Grants,
    report_run_limit: Jobs,
    reserve_resource: Grants,
    reserve_resource_up_to: Grants,
    resource_funding: Grants,
    response_source: Jobs,
    retain_alias: Pages,
    retain_resource: Grants,
    retry_direct: Jobs,
    rollback_alias: Pages,
    run_deadline: Jobs,
    run_status: Jobs,
    save_cookies: Cookies,
    save_cookies_with_proof: Cookies,
    schedule_css: Css,
    settlement_payload: Pages,
    source_cache: Exports,
    source_witness: Exports,
    start_settlement: Pages,
    target_outcome: Jobs,
    validate_cookie_proof: Cookies,
    work_pending?: Scopes
  }

  @casts %{
    css_revision: Css,
    export_waiter_done: Exports
  }

  @infos %{
    activate_export_filesystem: Exports,
    crawler_export_finalized: Exports,
    credit_stalled: Grants,
    credit_unblocked: Grants,
    crawler_filesystem_acquired: Exports,
    crawler_filesystem_staged: Exports,
    crawler_filesystem_terminal: Exports,
    crawler_queue_credit: Jobs,
    crawler_resource_abandon: Grants,
    crawler_resource_adopted: Grants,
    crawler_resource_settled: Grants,
    css_pending: Css,
    css_runner_finished: Css,
    expire_execution: Jobs,
    expire_robots: Robots,
    expire_run: Jobs,
    export_close_retry: Exports,
    export_pending: Exports,
    export_source_ready: Exports,
    frontier_transition: Jobs,
    release_css_owner: Css,
    release_execution_returns: Executions,
    release_export_command: Exports,
    release_resource_holder: Grants,
    release_source_witness: Exports,
    resource_delivery_consumed: Grants,
    retire_frontier: Jobs,
    retire_queue_frontier: Jobs,
    scope_disposal: Jobs,
    source_cache_pending: Exports,
    source_cache_refund: Exports
  }

  defp route_info(message, state), do: route(message, @infos).info(message, state)

  defp dispatch(request, from, state, lease),
    do: route(request, @calls).handle(request, from, state, lease)

  defp route_cast(message, state), do: route(message, @casts).cast(message, state)

  defp route(request, routes) when is_tuple(request), do: Map.fetch!(routes, elem(request, 0))
  defp route(request, routes), do: Map.fetch!(routes, request)
end
