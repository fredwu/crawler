defmodule Crawler.Store.Server.Executions do
  @moduledoc false

  # Funded executions and preparations: arenas, deadlines, waiters for
  # credit, revocation, and execution returns. Owns `executions` and
  # `execution_*` state fields.

  alias Crawler.Store.Authority
  alias Crawler.Store.CreditWaits
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.ResourceOps
  alias Crawler.Store.Resources
  alias Crawler.Store.Scheduler
  alias Crawler.Store.Server.Completion
  alias Crawler.Store.Server.Cookies
  alias Crawler.Store.Server.Css
  alias Crawler.Store.Server.Robots
  alias Crawler.Store.Server.Shared
  alias Crawler.Store.SourceManager

  defguardp is_size(size) when is_integer(size) and size >= 0

  def handle(
        {:begin_preparation, limits, deadline, observer},
        {worker, _},
        state,
        _lease
      ) do
    with :ok <- limits(limits),
         :ok <- Crawler.Deadline.check(deadline),
         true <- is_pid(observer) and Process.alive?(observer),
         true <- is_nil(state.execution_workers[worker]) do
      lease = make_ref()

      opts =
        Map.merge(limits, %{
          scope: nil,
          generation: lease,
          queue: nil,
          execution_observer: observer,
          preparation?: true
        })

      options = ResourceManager.options(state, opts)
      acquire_execution(state, opts, deadline, worker, lease, {nil, lease}, options, true)
    else
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :stale}, state}
    end
  end

  def handle({:end_preparation, lease}, {worker, _}, state, _execution) do
    case state.executions[lease] do
      %{worker: ^worker, preparation?: true, arena: arena} ->
        {_, state} = ResourceManager.transition(state, Resources.close(state.resources, arena))
        {:reply, :ok, release_execution(state, lease)}

      _ ->
        {:reply, {:error, :stale}, state}
    end
  end

  def handle({:begin_execution, opts, deadline}, {worker, _}, state, lease) do
    with :ok <- limits(opts),
         true <-
           not is_nil(opts[:generation]) and
             Shared.current_work?(state, lease, opts[:scope], opts[:generation], opts[:queue]) and
             Crawler.Deadline.check(deadline) == :ok do
      begin_execution(state, opts, deadline, worker)
    else
      {:error, :invalid_size} = error -> {:reply, error, state}
      false -> {:reply, {:error, :stale}, state}
    end
  end

  def handle({:prepare_execution_return, opts, caller, credit}, {worker, _}, state, _lease) do
    if Shared.resource_execution_current?(state, opts[:execution_lease], worker) do
      {reply, state} = Crawler.Store.Returns.prepare(state, opts, caller, credit, worker)
      {:reply, ResourceManager.shortfall_reply(state, reply, opts[:execution_lease]), state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle({:accept_execution_return, token}, {caller, _}, state, _lease) do
    {reply, state} = Crawler.Store.Returns.accept(state, token, caller)
    {:reply, reply, state}
  end

  def handle({:accept_execution_return, token, completion}, {caller, _} = from, state, lease) do
    case handle({:accept_execution_return, token}, from, state, lease) do
      {:reply, :ok, state} ->
        {claim, outcome, origin} = completion

        {_completed, state} =
          Completion.complete_worker_claim(state, claim, outcome, origin, caller)

        {:reply, :ok, state}

      reply ->
        reply
    end
  end

  def handle({:release_execution_return, token}, {caller, _}, state, _lease) do
    refs = Crawler.Store.Returns.references_for(state, token, caller)
    {reply, state} = Crawler.Store.Returns.release(state, token, caller)
    {:reply, {reply, refs}, state}
  end

  def handle({:discard_execution_return, producer}, {caller, _}, state, _lease) do
    refs = Crawler.Store.Returns.pending_references(state, producer, caller)
    {:reply, {:ok, refs}, Crawler.Store.Returns.discard(state, producer, caller)}
  end

  def handle({:end_execution, lease}, {worker, _}, state, _execution) do
    {reply, state} = end_execution(state, lease, worker)
    {:reply, reply, state}
  end

  def handle(
        {:finish_execution, opts, caller, credit, copy_bytes, first, last, end?},
        {worker, _},
        state,
        _execution
      ) do
    lease = opts[:execution_lease]
    state = ResourceOps.release(state, lease, worker, first)

    {reply, state} =
      if Shared.resource_execution_current?(state, lease, worker) do
        prepare_return_copy(state, opts, caller, credit, copy_bytes, worker)
      else
        {{:error, :stale}, state}
      end

    # A copy that waits for credit keeps `last` and the execution; the caller
    # asks again without `first`, which this turn released.
    case ResourceManager.shortfall_reply(state, reply, lease) do
      {:error, :credit_busy} = busy ->
        {:reply, busy, state}

      reply ->
        state = ResourceOps.release(state, lease, worker, last)
        {_, state} = if end?, do: end_execution(state, lease, worker), else: {:ok, state}
        {:reply, reply, state}
    end
  end

  def info({:release_execution_returns, caller}, state),
    do: {:noreply, Crawler.Store.Returns.caller_down(state, caller)}

  def retire_run_execution(state, key) do
    ring = Map.get(state.execution_runs, key, Crawler.Frontier.Ring.new())

    case Crawler.Frontier.Ring.take(ring) do
      :empty ->
        {false, %{state | execution_runs: Map.delete(state.execution_runs, key)}}

      {:ok, lease, ring} ->
        state = %{state | execution_runs: Map.put(state.execution_runs, key, ring)}
        result = Shared.retirement_result(state, key)
        state = Robots.fail_owned_robots(state, lease, result)
        state = notify_execution_revocation(state, lease, result)
        state = debit_and_revoke_execution(state, lease)

        Shared.terminate_owned_executor(state.executions[lease])

        {true, state}
    end
  end

  defp notify_execution_revocation(state, lease, result) do
    case state.executions[lease] do
      %{status: :returned} ->
        state

      %{revocation_sent?: true} ->
        state

      %{observer: observer, worker: worker} = record when is_pid(observer) ->
        result =
          if result == {:error, :stale} and record.opts[:scheduler_kind] == :fetch,
            do: {:warn, :stale},
            else: result

        send(observer, {:crawler_execution_revoked, worker, lease, result})

        %{
          state
          | executions: Map.put(state.executions, lease, Map.put(record, :revocation_sent?, true))
        }

      _ ->
        state
    end
  end

  defp debit_and_revoke_execution(state, lease) do
    state = Cookies.debit_terminal_control(state, lease)
    Authority.revoke_execution(lease)
    state
  end

  def revoke_execution(state, lease) do
    state =
      case state.executions[lease] do
        %{deadline: deadline} ->
          result = {:error, {:deadline, deadline.kind}}
          state = Robots.fail_owned_robots(state, lease, result)
          notify_execution_revocation(state, lease, result)

        _ ->
          state
      end

    state = debit_and_revoke_execution(state, lease)

    case state.executions[lease] do
      %{opts: %{scheduler_claim: claim}, deadline: deadline} ->
        Completion.complete_scheduler_claim(
          state,
          claim,
          Crawler.Job.Outcome.new(:limited, {:deadline, deadline.kind}),
          :local
        )

      _ ->
        state
    end
  end

  def release_execution(state, lease) do
    state = Crawler.Store.CustomStorage.execution_ended(state, lease)
    state = Crawler.Store.SourceManager.execution_ended(state, lease)
    state = Crawler.Store.ExportSource.execution_ended(state, lease)
    state = Crawler.Store.ExportRun.execution_ended(state, lease)
    state = Cookies.debit_terminal_control(state, lease)

    state =
      if state.executions[lease],
        do: Crawler.Store.SourceWitness.clear_decoded(state, lease),
        else: state

    case Map.pop(state.executions, lease) do
      {nil, _} ->
        state

      {record, executions} ->
        Authority.revoke_execution(lease)
        Process.cancel_timer(record.timer)
        Process.demonitor(record.monitor, [:flush])
        state = Css.release_css_owner(state, lease, 32)

        Crawler.Store.ExportRun.progress(
          %{
            state
            | executions: executions,
              execution_monitors: Map.delete(state.execution_monitors, record.monitor),
              execution_workers: Map.delete(state.execution_workers, record.worker),
              execution_runs:
                drop_run_execution(
                  state.execution_runs,
                  {record.opts.scope, record.opts.generation},
                  lease
                ),
              execution_claims: Map.delete(state.execution_claims, record.opts[:scheduler_claim])
          },
          {record.opts.scope, record.opts.generation}
        )
    end
  end

  defp drop_run_execution(index, key, lease) do
    ring = Map.get(index, key, Crawler.Frontier.Ring.new()) |> Crawler.Frontier.Ring.delete(lease)

    if Crawler.Frontier.Ring.size(ring) == 0,
      do: Map.delete(index, key),
      else: Map.put(index, key, ring)
  end

  defp begin_execution(state, opts, deadline, worker) do
    run = {opts[:scope], opts[:generation]}

    case begins(state, opts, run) do
      {true, state} ->
        options = ResourceManager.options(state, opts)
        acquire_execution(state, opts, deadline, worker, make_ref(), run, options)

      {false, state} ->
        {_evicted?, state} = SourceManager.relieve_wait(state, run)
        waits_its_turn(state, opts, worker, deadline)
    end
  end

  # An execution that a callback waits for has its place already. One whose response
  # stays until it has ended comes before those that have none.
  defp begins(state, opts, run) do
    cond do
      opts[:scheduler_kind] != :fetch -> {true, state}
      CreditWaits.ancestors(state, opts[:execution_observer]) != [] -> {true, state}
      comes_after?(state.scheduler, run, opts) -> {false, state}
      true -> CreditWaits.begins(state, run)
    end
  end

  defp comes_after?(scheduler, run, opts),
    do:
      Scheduler.pinned?(scheduler, run) and
        not Scheduler.pinned_claim?(scheduler, opts[:scheduler_claim])

  # A worker leaves its claim for that of a job that gave way.
  defp waits_its_turn(state, opts, worker, deadline) do
    run = Map.take(opts, [:scope, :generation, :max_retained_bytes])
    free = ResourceManager.free(state, run)
    state = mark_claim(state, opts, {run, free})
    behind? = Scheduler.behind?(state.scheduler, opts[:scheduler_claim], opts[:queue])

    if requeues?(state, opts, deadline, behind?),
      do: requeue(state, opts),
      else: wait_to_begin(state, opts, {:begin, worker, deadline, run, free})
  end

  defp wait_to_begin(state, opts, reason) do
    held = CreditWaits.ancestors(state, opts[:execution_observer])
    state = Enum.reduce(held, state, &CreditWaits.block(&2, &1, reason))
    {:reply, {:error, :credit_busy}, state}
  end

  defp acquire_execution(
         state,
         opts,
         deadline,
         worker,
         lease,
         run,
         options,
         preparation? \\ false
       ) do
    case Resources.acquire(
           state.resources,
           run,
           lease,
           worker,
           0,
           Map.merge(options, %{
             arena_cap: ResourceManager.envelope(opts),
             arena_order: arena_order(state, opts),
             body_cap: ResourceManager.body_envelope(opts)
           })
         ) do
      {{:ok, arena}, resources, effects} ->
        monitor = Process.monitor(worker)
        if not preparation?, do: Authority.put_execution(lease, worker, deadline, opts)

        timer =
          Process.send_after(
            self(),
            {:expire_execution, lease},
            Crawler.Deadline.remaining(deadline)
          )

        record = %{
          preparation?: preparation?,
          control_sequence: 0,
          control_active: 0,
          control_terminal_debited?: false,
          control_entity_bytes: 0,
          max_body: opts.max_body,
          max_control_bytes: opts.max_control_bytes,
          max_control_documents: opts.max_control_documents,
          worker: worker,
          observer: opts[:execution_observer],
          arena: arena,
          monitor: monitor,
          deadline: deadline,
          timer: timer,
          opts: Map.take(opts, [:scope, :generation, :queue, :scheduler_claim, :scheduler_kind])
        }

        state = %{
          state
          | executions: Map.put(state.executions, lease, record),
            execution_monitors: Map.put(state.execution_monitors, monitor, lease),
            execution_workers: Map.put(state.execution_workers, worker, lease),
            execution_runs:
              Map.update(
                state.execution_runs,
                run,
                Crawler.Frontier.Ring.put(Crawler.Frontier.Ring.new(), lease),
                &Crawler.Frontier.Ring.put(&1, lease)
              ),
            execution_claims:
              if(opts[:scheduler_claim],
                do: Map.put(state.execution_claims, opts.scheduler_claim, lease),
                else: state.execution_claims
              )
        }

        {_, state} = ResourceManager.transition(state, {{:ok, arena}, resources, effects})
        reply_acquired(state, opts, lease, worker)

      {{:blocked, _key}, _resources, _effects} ->
        key = if preparation?, do: :max_retained_bytes, else: :production_headroom
        blocked_reply(state, opts, worker, deadline, {:error, {:limit, key}})

      {reason, _resources, _effects} ->
        reason =
          execution_acquisition_error(reason)

        {:reply, reason, state}
    end
  end

  defp arena_order(_state, %{credit_resumed: %{order: order}}), do: order
  defp arena_order(state, _opts), do: state.resources.arena_next

  defp end_execution(state, lease, worker) do
    case state.executions[lease] do
      %{worker: ^worker} ->
        state = debit_and_revoke_execution(state, lease)
        record = state.executions[lease]
        Process.cancel_timer(record.timer)

        {:ok,
         %{
           state
           | executions: Map.put(state.executions, lease, Map.put(record, :status, :returned))
         }}

      _ ->
        {{:error, :stale}, state}
    end
  end

  @limits [
    :max_body,
    :max_analysis_bytes,
    :max_control_bytes,
    :max_control_documents,
    :max_retained_bytes
  ]

  defp limits(opts) do
    if Enum.all?(@limits, &is_size(opts[&1])),
      do: :ok,
      else: {:error, :invalid_size}
  end

  # Funds the caller's copy of the return value and prepares its handoff. A
  # failed preparation releases the copy it funded.
  defp prepare_return_copy(state, opts, caller, credit, bytes, worker) do
    lease = opts[:execution_lease]
    ops = [{:reserve, :return_copy, bytes, self()}, {:commit, {:op, 0}, bytes}]

    case ResourceOps.run(state, lease, worker, ops, [], true, false) do
      {{:ok, [copy, :ok]}, state} ->
        credit = Map.put(credit, :copy_receipt, copy)

        case Crawler.Store.Returns.prepare(state, opts, caller, credit, worker) do
          {{:ok, _token}, _state} = prepared ->
            prepared

          {error, state} ->
            {error, ResourceOps.release(state, lease, worker, [{copy, self()}, copy])}
        end

      {error, state} ->
        {error, state}
    end
  end

  defp reply_acquired(state, %{execution_reserve: specs} = opts, lease, worker) do
    ops = Enum.map(specs, fn {kind, bytes} -> {:reserve, kind, bytes, worker} end)
    {reserved, state} = ResourceOps.run(state, lease, worker, ops, [], true, false)

    # A start whose first reservations wait for credit is undone, so the caller
    # starts again once credit frees.
    if reserved == {:error, {:limit, :max_retained_bytes}} do
      %{arena: arena, deadline: deadline} = state.executions[lease]
      {_, undone} = ResourceManager.transition(state, Resources.close(state.resources, arena))
      state = release_execution(undone, lease)
      blocked_reply(state, opts, worker, deadline, reserved)
    else
      {:reply, {:ok, lease, reserved}, begun(state, opts)}
    end
  end

  defp reply_acquired(state, opts, lease, _worker),
    do: {:reply, {:ok, lease}, begun(state, opts)}

  # A worker that waits to begin holds no arena. It waits while credit can still be
  # released, for which the caches that no execution uses are given up. When its
  # run's cap is what it exceeds, only credit of that run helps.
  defp blocked_reply(state, opts, worker, deadline, limit) do
    run = Map.take(opts, [:scope, :generation, :max_retained_bytes])
    held = CreditWaits.ancestors(state, opts[:execution_observer])
    domain = blocked_domain(state, opts)
    key = {opts[:scope], opts[:generation]}
    {evicted?, state} = SourceManager.relieve_wait(state, key)
    refused = mark_claim(state, opts, {run, ResourceManager.free(state, run)})

    {found, give_up_retry?, waits} =
      if ResourceManager.releasable?(refused, domain, held) do
        {:more, false, refused}
      else
        case SourceManager.give_up(refused, domain, {:begin, domain, refused.resources.used}) do
          {status, next} when status in [:more, :freed] ->
            {status, true, next}

          {status, next} ->
            {status, false, next}
        end
      end

    cond do
      found == :none and not ResourceManager.releasable?(waits, domain, held) ->
        {:reply, limit, begun(waits, opts)}

      requeues?(waits, opts, deadline, false) ->
        requeue(waits, opts)

      true ->
        waits =
          if evicted? or give_up_retry?,
            do: CreditWaits.note_retry(waits, worker),
            else: waits

        reason = {:begin, worker, deadline, run, ResourceManager.free(state, run)}
        wait_to_begin(waits, opts, reason)
    end
  end

  # A job whose worker waits to begin does nothing with the time that it has for an
  # attempt. With half of it gone, it waits in its queue instead. One whose request was
  # under way has only the rest of its attempt.
  defp requeues?(state, opts, deadline, behind?) do
    opts[:scheduler_kind] == :fetch and is_pid(opts[:queue]) and
      (behind? or half_gone?(deadline, opts)) and
      Scheduler.restart_source(state.scheduler, opts[:scheduler_claim], :start, false, nil) ==
        :none
  end

  defp half_gone?(_deadline, %{credit_resumed: %{deadline: %{}}}), do: false

  defp half_gone?(%{kind: :attempt} = deadline, opts),
    do: 2 * Crawler.Deadline.remaining(deadline) < opts[:attempt_timeout]

  defp half_gone?(_deadline, _opts), do: false

  defp requeue(state, opts) do
    {:ok, scheduler} = Scheduler.restart(state.scheduler, opts.scheduler_claim)
    state = mark_claim(%{state | scheduler: scheduler}, opts, nil)
    {:reply, {:error, :representation_deferred}, Shared.schedule_frontier(state)}
  end

  defp blocked_domain(state, opts) do
    run = {opts[:scope], opts[:generation]}
    capacity = Resources.capacity(state.resources, run, ResourceManager.options(state, opts))
    if capacity.run < capacity.global, do: run, else: :store
  end

  # The executions that wait for this one no longer wait for it to begin.
  defp begun(state, opts) do
    scheduler = Scheduler.begun(state.scheduler, opts[:scheduler_claim])
    state = %{state | scheduler: scheduler}
    ancestors = CreditWaits.ancestors(state, opts[:execution_observer])
    Enum.reduce(ancestors, mark_claim(state, opts, nil), &CreditWaits.unblock(&2, &1))
  end

  defp mark_claim(state, opts, refused) do
    case state.scheduler_workers[opts[:scheduler_claim]] do
      nil ->
        state

      record ->
        record =
          if refused, do: Map.put(record, :blocked, refused), else: Map.delete(record, :blocked)

        workers = Map.put(state.scheduler_workers, opts.scheduler_claim, record)
        %{state | scheduler_workers: workers}
    end
  end

  defp execution_acquisition_error(reason) do
    case reason do
      {:limited, key} ->
        {:error, {:limit, key}}

      error ->
        error
    end
  end

  def retire_scheduler_claim(state, claim) do
    state =
      case state.execution_claims[claim] do
        nil ->
          state

        lease ->
          state
          |> notify_execution_revocation(lease, {:error, :stale})
          |> debit_and_revoke_execution(lease)
      end

    case state.scheduler_workers[claim] do
      %{worker: worker} -> Process.exit(worker, :kill)
      _ -> :ok
    end

    state
  end
end
